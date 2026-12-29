package LJ::MasterAccount::JournalPassword;
use strict;

use LJ::MasterAccount;
use LJ::MasterAccount::Link;
use LJ::MasterAccount::Login;

# A keyring sets a new password on a journal it holds, without signing in as
# that journal. Linking is a transfer of control, so this is ordinary account
# management -- with two guardrails that make it safe to offer at all.
#
# It is refused while the link is still contestable: pending, or active but
# inside its cooling-off window, the period in which the notification is in
# flight, the undo link is live and recovery has not yet been disabled.
# Allowing it there would let someone who has just linked a stolen journal
# disarm the undo before the real owner has read their mail.
#
# And it ships its own undo. Every address that could recover the journal is
# told, with a link good for $LJ::MASTER_PW_UNDO_WINDOW that reverts the
# password to what it was AND takes the journal off the keyring, in one act.
# A revert alone would leave the journal where the same keyring could repeat
# the change; the undo has to end the relationship that authorised it.
#
# The previous credential is kept for that window in master_pw_undo, byte for
# byte as password2 stored it -- never a new encoding, never plaintext -- and
# destroyed on use, on supersession, and by the reaper on expiry -- not on
# unlink, so a keyring cannot end the link to take the undo away.

sub _db { return LJ::MasterAccount::_db() }

our $UNDO_ACTION = 'master_journalpw_undo';

# Whether this keyring may change this journal's password right now.
# Returns (1) or (0, reason, %extra).
sub may_change {
    my (undef, $masterid, $u) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled && $masterid;
    return (0, 'notlinked') unless $u;
    my $dbh = _db() or return (0, 'disabled');

    my $link = $dbh->selectrow_hashref(
        "SELECT status, timelockout FROM master_link WHERE masterid=? AND userid=?",
        undef, $masterid, $u->userid)
        or return (0, 'notlinked');

    # Guardrail 1: not while the link can still be contested.
    return (0, 'cooling', until => $link->{timelockout} || 0)
        if $link->{status} ne 'A'
        || !$link->{timelockout} || time() < $link->{timelockout};

    # Only a credential in the current store can be kept for the undo.
    return (0, 'unsupported') unless $u->dversion >= 10;

    # Durable, and per journal: a keyring may well reset every password it
    # holds in one sitting, but the same journal five times in a day is
    # either a loop or someone fighting over it, and either way five is
    # enough.
    my $today = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_log WHERE userid=? " .
        "AND action='journal_password_change' AND timecreate > ?",
        undef, $u->userid, time() - 86400) || 0;
    return (0, 'ratelimit') if $today >= ($LJ::MASTER_JOURNALPW_MAX_PER_DAY || 5);

    return (1);
}

# Perform the change. The caller has checked the keyring session, the
# target-bound token and the step-up; this checks the gates above and does
# the work. Returns (1) or (0, reason, %extra).
sub change {
    my (undef, $masterid, $u, $password, %args) = @_;
    my ($may, @why) = LJ::MasterAccount::JournalPassword->may_change($masterid, $u);
    return (0, @why) unless $may;
    return (0, 'badpassword') unless defined $password && length $password && length $password <= 30;

    my $dbh = _db() or return (0, 'dberr');
    my $gdbh = LJ::get_db_writer() or return (0, 'dberr');
    my $now = time();

    # What the journal's password is now, exactly as stored, so the undo can
    # put it back exactly.
    my ($pwversion, $pwprev) = $gdbh->selectrow_array(
        "SELECT version, password FROM password2 WHERE userid=?", undef, $u->userid);
    return (0, 'unsupported') unless defined $pwprev && length $pwprev;

    # One outstanding undo per journal. A second change supersedes the first
    # rather than sitting beside it: two live undos would let the older one
    # revert to a credential two changes stale.
    $dbh->do("DELETE FROM master_pw_undo WHERE userid=?", undef, $u->userid);

    # The emailed link is an ordinary authaction, keyed on the journal like
    # the link-confirm and undo tokens; the credential lives in its own row.
    my $aa = LJ::register_authaction($u->userid, $UNDO_ACTION, $masterid)
        or return (0, 'dberr');
    my $expire = $now + ($LJ::MASTER_PW_UNDO_WINDOW || 7*24*60*60);
    $dbh->do("INSERT INTO master_pw_undo (aaid, masterid, userid, pwversion, pwprev, " .
             "timecreate, timeexpire) VALUES (?,?,?,?,?,?,?)",
             undef, $aa->{aaid}, $masterid, $u->userid, $pwversion, $pwprev, $now, $expire);
    return (0, 'dberr') if $dbh->err;

    # The same path a self-service change takes: same hashing, same pepper,
    # same cache drop, then the old sessions die -- a password change that
    # leaves them alive is not one.
    require Digest::MD5;
    LJ::infohistory_add($u, 'password', Digest::MD5::md5_hex($pwprev . "change"));
    $u->set_password($password);
    $u->kill_all_sessions;

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, userid => $u->userid,
        action => 'journal_password_change', actorid => $masterid, actortype => 'S',
        sessid => $args{sessid});

    # Every recoverable address, not just the current one: the current one
    # may be the very address that made the link possible.
    LJ::MasterAccount::Link->send_notice($masterid, $u, 'journal_password_change', {
        undo_url => "$LJ::MASTER_SITEROOT/keyring/linkconfirm.bml" .
                    "?mode=pwundo&a=$aa->{aaid}&c=$aa->{authcode}",
        days     => int(($LJ::MASTER_PW_UNDO_WINDOW || 7*24*60*60) / 86400),
    });
    return (1);
}

# What the undo link is about, for the page that shows it before acting.
# Returns { masterid, userid, timeexpire } or undef.
sub peek_undo {
    my (undef, $aaid, $authcode) = @_;
    return undef unless LJ::MasterAccount->enabled;
    my $aa = LJ::is_valid_authaction($aaid, $authcode) or return undef;
    return undef unless $aa->{action} eq $UNDO_ACTION && $aa->{used} ne 'Y';
    my $dbh = _db() or return undef;
    my $row = $dbh->selectrow_hashref(
        "SELECT masterid, userid, timeexpire FROM master_pw_undo WHERE aaid=?",
        undef, $aaid) or return undef;
    return undef unless $row->{timeexpire} > time();
    return $row;
}

# Revert and unlink, from the emailed link. The row is claimed by a DELETE
# that must affect exactly one row -- expiry is in the predicate, so an
# unreaped row is still refused -- and only then is anything changed.
# Returns (1, $u) or (0, reason).
sub undo {
    my (undef, $aaid, $authcode) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    my $aa = LJ::is_valid_authaction($aaid, $authcode) or return (0, 'badtoken');
    return (0, 'badtoken') unless $aa->{action} eq $UNDO_ACTION;
    return (0, 'used') if $aa->{used} eq 'Y';

    my $dbh = _db() or return (0, 'dberr');
    my $row = $dbh->selectrow_hashref(
        "SELECT masterid, userid, pwversion, pwprev FROM master_pw_undo " .
        "WHERE aaid=? AND timeexpire > ?", undef, $aaid, time())
        or return (0, 'expired');
    my $claimed = $dbh->do("DELETE FROM master_pw_undo WHERE aaid=? AND timeexpire > ?",
                           undef, $aaid, time());
    return (0, 'expired') unless $claimed && $claimed == 1;

    my $u = LJ::load_userid($row->{userid}) or return (0, 'nouser');

    # The credential goes back exactly as it was, and whoever was signed in
    # under the changed one is signed out.
    require LJ::Auth::Password;
    LJ::Auth::Password->restore_token($u, $row->{pwversion}, $row->{pwprev});
    $u->kill_all_sessions;
    LJ::mark_authaction_used($aaid);

    LJ::MasterAccount::Login->log_event(
        masterid => $row->{masterid}, userid => $u->userid,
        action => 'journal_password_undo', actortype => 'S');

    # And the relationship that authorised the change ends, by the ordinary
    # unlink path with its recovery hold and notices.
    LJ::MasterAccount::Link->unlink_journal(
        u => $u, route => 'pwundo', masterid => $row->{masterid});

    return (1, $u);
}

1;
