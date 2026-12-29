package LJ::MasterAccount::Support;
use strict;

use LJ::MasterAccount;
use LJ::MasterAccount::Link;
use LJ::MasterAccount::Login;

# What support may do to a keyring, and the limits on it.
#
# Support may unlink a journal, and may delete a keyring that holds nothing.
# Never take one over, re-point a link, or change a journal's password: an
# unlink re-arms the journal's own email recovery after the usual hold, and
# that is the whole of the recovery support can offer. It is also why the
# limits exist. Unlink is exactly the operation that turns a keyring-protected
# journal back into an email-recoverable one, so a talked-into mass unlink is
# a bulk takeover done entirely through the "safe" tool. Hence a daily cap per
# agent, and a second agent's approval once one keyring has lost several
# journals to support in a month: two people have then seen the evidence.
#
# Notices are deliberately quiet: the journal's current address and the
# keyring's, once each, and once in total if they are the same. Support has
# just dealt with the owner; the fan-out the keyring-side unlink does is for
# an owner nobody has spoken to.

sub _db { return LJ::MasterAccount::_db() }

sub _cap_per_day { $LJ::MASTER_SUPPORT_UNLINK_MAX_PER_DAY || 20 }
sub _second_agent_after { $LJ::MASTER_SUPPORT_UNLINK_K || 3 }

# Support unlinks this agent has done today, and this keyring has had in
# thirty days. Both read from master_log, which is durable and already written.
sub agent_unlinks_today {
    my (undef, $agentid) = @_;
    my $dbh = _db() or return 0;
    return $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_log WHERE actorid=? AND actortype='P' " .
        "AND action='unlink' AND timecreate > ?", undef, $agentid, time() - 86400) || 0;
}
sub master_unlinks_month {
    my (undef, $masterid) = @_;
    my $dbh = _db() or return 0;
    return $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_log WHERE masterid=? AND actortype='P' " .
        "AND action='unlink' AND timecreate > ?", undef, $masterid, time() - 30*86400) || 0;
}

# Unlink a journal for its owner. Returns (1, 'done'), (1, 'queued', $qid),
# or (0, reason).
sub unlink {
    my (undef, %args) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    my $agent = $args{agent} or return (0, 'noagent');
    my $u     = $args{u}     or return (0, 'nouser');
    my $dbh = _db() or return (0, 'disabled');

    my $link = $dbh->selectrow_hashref(
        "SELECT masterid, status FROM master_link WHERE userid=?", undef, $u->userid)
        or return (0, 'notlinked');

    return (0, 'agentcap')
        if LJ::MasterAccount::Support->agent_unlinks_today($agent->userid) >= _cap_per_day();

    # Past the threshold the request waits for a second agent rather than
    # being refused: a corroborated theft of several journals at once is
    # exactly the case this should approve promptly, not slow down.
    if (LJ::MasterAccount::Support->master_unlinks_month($link->{masterid}) >= _second_agent_after()
        && !$args{approved}) {
        $dbh->do("INSERT INTO master_support_queue (masterid, userid, action, " .
                 "requested_by, note, timecreate) VALUES (?,?,?,?,?,?)",
                 undef, $link->{masterid}, $u->userid, 'unlink', $agent->userid,
                 substr($args{note} // '', 0, 255), time());
        return (0, 'dberr') if $dbh->err;
        my $qid = $dbh->{mysql_insertid};
        LJ::MasterAccount::Login->log_event(
            masterid => $link->{masterid}, userid => $u->userid, action => 'support_queue',
            actorid => $agent->userid, actortype => 'P', detail => "unlink queued q=$qid");
        return (1, 'queued', $qid);
    }

    my ($ok, $why) = LJ::MasterAccount::Link->unlink_journal(
        u => $u, route => 'support', support => 1, actorid => $agent->userid);
    return (0, $why) unless $ok;

    LJ::MasterAccount::Login->log_event(
        masterid => $link->{masterid}, userid => $u->userid, action => 'support_unlink',
        actorid => $agent->userid, actortype => 'P',
        detail => substr(($args{approved} ? "approved q=$args{approved} " : '') .
                         ($args{note} // ''), 0, 255));

    # The journal's current address was told by unlink_journal. The keyring
    # is told too, unless it is the same address: one person, one mail.
    LJ::MasterAccount::Support->_notify_keyring($link->{masterid}, 'support_unlink', $u);
    return (1, 'done');
}

# The queue: what waits for a second agent.
sub queue {
    my (undef, %args) = @_;
    my $dbh = _db() or return [];
    my $sql = "SELECT qid, masterid, userid, action, requested_by, note, timecreate " .
              "FROM master_support_queue";
    my @bind;
    if ($args{masterid}) { $sql .= " WHERE masterid=?"; push @bind, $args{masterid} }
    $sql .= " ORDER BY timecreate";
    return $dbh->selectall_arrayref($sql, { Slice => {} }, @bind) || [];
}

# A second agent performs what the first proposed. The two must differ;
# that is the entire point of the queue.
sub approve {
    my (undef, %args) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    my $agent = $args{agent} or return (0, 'noagent');
    my $dbh = _db() or return (0, 'disabled');

    my $q = $dbh->selectrow_hashref(
        "SELECT qid, masterid, userid, action, requested_by FROM master_support_queue WHERE qid=?",
        undef, $args{qid}) or return (0, 'noqueue');
    return (0, 'sameagent') if $q->{requested_by} == $agent->userid;

    # Claimed before acting, so two approvers cannot both perform it.
    my $claimed = $dbh->do("DELETE FROM master_support_queue WHERE qid=?", undef, $q->{qid});
    return (0, 'noqueue') unless $claimed && $claimed == 1;

    my $u = LJ::load_userid($q->{userid}) or return (0, 'nouser');
    return LJ::MasterAccount::Support->unlink(
        agent => $agent, u => $u, approved => $q->{qid}, note => $args{note});
}

sub discard {
    my (undef, %args) = @_;
    my $dbh = _db() or return 0;
    my $q = $dbh->selectrow_hashref(
        "SELECT qid, masterid, userid FROM master_support_queue WHERE qid=?",
        undef, $args{qid}) or return 0;
    $dbh->do("DELETE FROM master_support_queue WHERE qid=?", undef, $q->{qid});
    LJ::MasterAccount::Login->log_event(
        masterid => $q->{masterid}, userid => $q->{userid}, action => 'support_queue',
        actorid => $args{agent}->userid, actortype => 'P', detail => "discarded q=$q->{qid}");
    return 1;
}

# Delete a keyring that holds no journals. One that still holds any is
# refused outright: the journals come off first, each through the unlink
# above with its own limits and notices, and only then is there nothing
# left to protect.
sub delete_keyring {
    my (undef, %args) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    my $agent = $args{agent} or return (0, 'noagent');
    my $masterid = $args{masterid} or return (0, 'nomaster');
    my $dbh = _db() or return (0, 'disabled');

    my $acct = LJ::MasterAccount->load($masterid) or return (0, 'nomaster');
    return (0, 'alreadygone') if $acct->{status} eq 'D';
    my $active = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_link WHERE masterid=? AND status='A'", undef, $masterid) || 0;
    return (0, 'haslinks', count => $active) if $active;

    my $email = $acct->{email};
    my ($ok, $why) = LJ::MasterAccount->delete_account(
        $masterid, support => 1, actorid => $agent->userid);
    return (0, $why) unless $ok;

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'support_delete',
        actorid => $agent->userid, actortype => 'P',
        detail => substr($args{note} // '', 0, 255));
    LJ::MasterAccount::Support->_mail($email, 'support_delete', {});
    return (1);
}

# --- notices -----------------------------------------------------------------

sub _notify_keyring {
    my (undef, $masterid, $event, $u) = @_;
    my $acct = LJ::MasterAccount->load($masterid) or return;
    return if $acct->{status} eq 'D' || $acct->{email} !~ /\@/;
    return if lc($acct->{email}) eq lc($u->email_raw // '');
    LJ::MasterAccount::Support->_mail($acct->{email}, $event, { user => $u->user });
}

sub _mail {
    my (undef, $to, $event, $vars) = @_;
    require "$ENV{LJHOME}/cgi-bin/ljlang.pl";
    require LJ::Mail::Suppression;
    return if LJ::Mail::Suppression::is_suppressed($to);
    my $subject = LJ::Lang::ml("/keyring/linkconfirm.bml.mail.$event.subject",
                               { sitename => $LJ::SITENAME });
    my $body = LJ::Lang::ml("/keyring/linkconfirm.bml.mail.$event.body", {
        %$vars, sitename => $LJ::SITENAME, siteroot => $LJ::SITEROOT,
        hours => int(($LJ::MASTER_UNLINK_HOLD || 0) / 3600),
    });
    return unless length($subject || '') && length($body || '');
    LJ::send_mail({ to => $to, from => $LJ::BOGUS_EMAIL, fromname => $LJ::SITENAME,
                    subject => $subject, body => $body });
}

1;
