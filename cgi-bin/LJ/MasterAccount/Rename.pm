package LJ::MasterAccount::Rename;
use strict;

use LJ::MasterAccount;

# Taking a username that another of your own journals already holds.
#
# The rename page allows this between two journals with the same email
# address, proven by the displaced journal's password. That excludes exactly
# the people keyrings exist for -- one mailbox per character -- so two
# journals settled on the same keyring may do it too, proven instead by the
# keyring itself: its owner re-authenticates on the keyring origin, which mints
# a one-shot proof naming both journals, and the rename page spends it.
#
# Two rules shape everything here.
#
# Settled, not merely linked. A link that can still be undone from the mail
# confers nothing; both must be active and past their cooling-off. That is the
# same rule JournalPassword applies to changing a journal's password, for the
# same reason: someone who has just linked a stolen journal must not be able
# to swap its name away before the real owner has read the notice that names
# it.
#
# Strictly additive. This is one more way to succeed, tried before the email
# route and falling through to it whenever it does not apply. It never turns
# a success into a refusal, and it never touches the displaced journal's
# password or login counters -- the requester chooses which journal that is,
# so anything that could lock it would be a remote-lockout button.

our $ACTION = 'rename_moveaway';

sub _db { return undef unless LJ::MasterAccount->enabled; return LJ::get_dbh("masteracct"); }

# The keyring a journal is settled on, or 0.
sub settled_keyring {
    my (undef, $u) = @_;
    return 0 unless LJ::MasterAccount->enabled && $u;
    my $dbh = _db() or return 0;
    my $row = $dbh->selectrow_hashref(
        "SELECT masterid, status, timelockout FROM master_link WHERE userid=?",
        undef, $u->userid) or return 0;
    return 0 unless $row->{status} eq 'A';
    return 0 unless $row->{timelockout} && time() >= $row->{timelockout};
    return $row->{masterid};
}

# Whether renaming $u to $name can go by the keyring, and if so how far along
# it is. Returns {} when it cannot -- the caller then takes the email route
# unchanged -- or:
#
#   { masterid, tou, name, url, handle }
#
# where url is the keyring page that confirms it and handle is set only when
# this browser already holds a proof that can be spent on exactly this pair.
sub route {
    my (undef, $u, $want) = @_;
    return {} unless LJ::MasterAccount->enabled && $u;
    my $name = LJ::canonical_username($want // '') or return {};
    my $tou  = LJ::load_user($name) or return {};
    return {} if $tou->userid == $u->userid || $tou->is_expunged;
    # The same conditions the email route puts on the journal being moved
    # aside; the keyring changes how ownership is proven, nothing else.
    return {} unless $tou->is_visible && $tou->is_person;

    my $m1 = LJ::MasterAccount::Rename->settled_keyring($u)   or return {};
    my $m2 = LJ::MasterAccount::Rename->settled_keyring($tou) or return {};
    return {} unless $m1 == $m2;

    require LJ::MasterAccount::Proof;
    my $h = LJ::MasterAccount::Proof->current_handle;
    my $spendable = $h && LJ::MasterAccount::Proof->peek_for(
        handle => $h, action => $ACTION, targets => [ $u->userid, $tou->userid ],
        require_stepup => 1, masterid => $m1);

    return {
        masterid => $m1,
        tou      => $tou,
        name     => $name,
        handle   => ($spendable ? $h : undef),
        url      => "$LJ::MASTER_SITEROOT/keyring/rename.bml?journal=" .
                    LJ::eurl($u->user) . "&name=" . LJ::eurl($name),
    };
}

# Spend the proof, at the moment the move-away is actually done. Everything is
# re-proved here from the database rather than trusted from the earlier POST:
# both links must still be settled on the proof's keyring, and the proof must
# be for this verb, these two journals, and a re-authentication. Returns the
# proof row (masterid, sessid) or undef.
sub consume {
    my (undef, $u, $tou) = @_;
    return undef unless LJ::MasterAccount->enabled && $u && $tou;
    my $mid = LJ::MasterAccount::Rename->settled_keyring($u) or return undef;
    return undef unless $mid == LJ::MasterAccount::Rename->settled_keyring($tou);

    require LJ::MasterAccount::Proof;
    my $h = LJ::MasterAccount::Proof->current_handle or return undef;
    my $row = LJ::MasterAccount::Proof->consume(
        handle => $h, action => $ACTION, targets => [ $u->userid, $tou->userid ],
        require_stepup => 1) or return undef;
    return undef unless $row->{masterid} == $mid;
    LJ::MasterAccount::Proof->clear_cookie();
    return $row;
}

# Both journals get a row: the displaced one because its owner may notice only
# much later and will want to know who moved it and from where; the renamed
# one because that is the act the keyring authorised.
sub log_rename {
    my (undef, %a) = @_;
    require LJ::MasterAccount::Login;
    my $proof = $a{proof};
    LJ::MasterAccount::Login->log_event(
        masterid => $proof->{masterid}, userid => $a{tou}->userid,
        action => $ACTION, actorid => $proof->{masterid}, actortype => 'S',
        sessid => $proof->{sessid},
        detail => "from=$a{moved_from} to=$a{moved_to} for=$a{renamed_from}");
    LJ::MasterAccount::Login->log_event(
        masterid => $proof->{masterid}, userid => $a{u}->userid,
        action => 'rename', actorid => $proof->{masterid}, actortype => 'S',
        sessid => $proof->{sessid},
        detail => "from=$a{renamed_from} to=$a{renamed_to} displaced=$a{moved_from}");
    LJ::MasterAccount->clear_links_cache($proof->{masterid});
}

# --- the rename form's own state, across the trip to the keyring --------------
#
# Confirming on the keyring means leaving the rename page and coming back, and
# by then the user has usually typed their rename token. It must not ride in
# the trip itself: a URL ends up in logs and history, and the keyring's proof
# row is readable on another origin. So it stays on www, where it was typed --
# in the cache, under a random handle in a host-only cookie on www, for a
# quarter of an hour -- and the rename page puts it back when they return.
# Losing it costs a retype, nothing more; nothing here authorises anything.

our $STASH_COOKIE = '__Host-ijrename';
our @STASH_FIELDS = qw(token opt_delfriends opt_delfriendofs opt_redir);
sub _stash_ttl { $LJ::MASTER_RENAME_STASH_TTL || 15*60 }

sub _stash_key {
    my $handle = shift;
    my $prefix = LJ::MasterAccount->memcache_prefix or return undef;
    return undef unless defined $handle && $handle =~ /\A[a-zA-Z0-9]{32}\z/;
    return "$prefix:renamestash:$handle";
}

sub stash_form {
    my (undef, $u, $newuser, $form) = @_;
    return undef unless LJ::MasterAccount->enabled && $u && defined $newuser;
    my $handle = LJ::rand_chars(32);
    my $key = _stash_key($handle) or return undef;
    my %keep = map { $_ => $form->{$_} } grep { defined $form->{$_} } @STASH_FIELDS;
    LJ::MemCache::set($key, { userid => $u->userid, newuser => $newuser, form => \%keep },
                      _stash_ttl());
    LJ::Session::set_cookie($STASH_COOKIE => $handle, path => '/',
        http_only => 1, secure => 1, samesite => 'Lax');
    return $handle;
}

# The stashed fields, if this browser left some for exactly this journal and
# this name; otherwise nothing. Left in place so a reload still finds them.
sub restore_form {
    my (undef, $u, $newuser) = @_;
    return undef unless LJ::MasterAccount->enabled && $u && defined $newuser;
    my $r = eval { Apache2::RequestUtil->request } or return undef;
    my ($handle) = ($r->headers_in->{'Cookie'} || '') =~
        /(?:^|;\s*)\Q$STASH_COOKIE\E=([a-zA-Z0-9]{32})(?:;|$)/;
    my $key = _stash_key($handle) or return undef;
    my $st = LJ::MemCache::get($key) or return undef;
    return undef unless ref $st eq 'HASH'
        && $st->{userid} == $u->userid && $st->{newuser} eq $newuser;
    return $st->{form};
}

sub clear_stash {
    return unless LJ::MasterAccount->enabled;
    my $r = eval { Apache2::RequestUtil->request } or return;
    my ($handle) = ($r->headers_in->{'Cookie'} || '') =~
        /(?:^|;\s*)\Q$STASH_COOKIE\E=([a-zA-Z0-9]{32})(?:;|$)/;
    if (my $key = _stash_key($handle)) { LJ::MemCache::delete($key) }
    LJ::Session::set_cookie($STASH_COOKIE => "", path => '/', http_only => 1,
        secure => 1, samesite => 'Lax', delete => 1);
}

1;
