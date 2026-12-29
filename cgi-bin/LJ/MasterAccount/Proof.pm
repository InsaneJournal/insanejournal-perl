package LJ::MasterAccount::Proof;
use strict;

use LJ::MasterAccount;
use LJ::MasterAccount::Session;

# A one-shot authorisation carried from the keyring origin to a www page.
#
# Some things can only be decided on the keyring origin -- it is the only host
# the keyring cookie is ever sent to -- but have to be *acted on* by a page on
# www. Linking a newly created journal is one; the username swap during a
# rename is another. www cannot read the keyring cookie and must not be taught
# to, so instead the keyring origin mints a proof and the browser carries it
# over.
#
# This is not a session. It authorises exactly one named action on exactly the
# named userids, once, and stops existing when that action completes. www never
# learns who the keyring is beyond the masterid the row names, and gains no
# ability to do anything else on its behalf.
#
# The shape is lifted from __setdomsess, which solves the same problem for
# journal sessions: mint a value on the host that holds the credential, carry
# it in a redirect, have the destination validate it server-side and set its
# own cookie. The differences are that this one is single-use, lives five
# minutes rather than a week, and confers one verb rather than an identity.

our $COOKIE_NAME = '__Host-ijproof';

sub _db {
    return undef unless LJ::MasterAccount->enabled;
    return LJ::get_dbh("masteracct");
}

# The handle itself is never stored. A read of this table yields nothing
# spendable, which is why there is no signature and no key to distribute --
# the row is the authority and the hash is how it is found.
sub _hash {
    my $handle = shift;
    return undef unless defined $handle && length $handle;
    require Digest::SHA;
    return Digest::SHA::sha256_hex($handle);
}

# Where a proof may be spent. Unlike the switcher's return validator this
# refuses rather than falling back: a proof that quietly redirected somewhere
# other than the page it was minted for would be an open redirect wearing an
# authorisation.
sub validate_dest {
    my (undef, $dest) = @_;
    return undef unless defined $dest && length $dest;
    return undef if length $dest > 255;
    return undef if $dest =~ m!^//!;
    return undef if $dest =~ m!\@!;
    return undef unless $dest =~ m!^https://([^/?\#]+)(/.*)?$!;

    my $host = lc $1;
    $host =~ s/:\d+$//;

    # www only. The keyring origin can already act for itself, and a journal
    # subdomain runs user-authored JavaScript -- neither has any business
    # being handed a proof.
    return $dest if $host eq lc $LJ::DOMAIN_WEB;
    return $dest if $host eq lc $LJ::DOMAIN;
    return undef;
}

# Leg 1: mint, on the keyring origin. The caller has already established the
# keyring session and checked the form token.
sub mint {
    my (undef, %args) = @_;
    return (undef, 'disabled') unless LJ::MasterAccount->enabled;

    my $sess = $args{session} or return (undef, 'nosession');
    my $action = $args{action};
    return (undef, 'badaction')
        unless defined $action && $action =~ /\A(?:autolink|rename_moveaway)\z/;

    my $dest = LJ::MasterAccount::Proof->validate_dest($args{dest})
        or return (undef, 'baddest');

    # Ascending and comma-joined so the string the consuming page builds from
    # what it is about to do compares equal to the string stored here.
    my @targets = sort { $a <=> $b } map { $_ + 0 } @{ $args{targets} || [] };
    my $targets = join(',', @targets);
    return (undef, 'badtargets') if length $targets > 64;

    my $dbh = _db() or return (undef, 'disabled');

    my $now = time();
    my $handle = LJ::rand_chars(32);

    $dbh->do(
        "INSERT INTO master_proof (proofhash, masterid, sessid, action, " .
        "targets, dest, stepup, handoff_used, timecreate, timeexpire) " .
        "VALUES (?,?,?,?,?,?,?,0,?,?)",
        undef, _hash($handle), $sess->{masterid}, $sess->{sessid},
        $action, $targets, $dest, ($args{stepup} ? 1 : 0),
        $now, $now + $LJ::MASTER_PROOF_TTL);

    # Never redirect on a proof that was not stored: the failure would surface
    # at the far end of a round trip, as an unexplained refusal on a page that
    # had no part in it.
    return (undef, 'dberr') if $dbh->err;

    return ($handle, undef);
}

# Leg 2: the URL leg, claimed on www. Atomic, so a replayed redirect link
# affects nothing rather than re-setting the cookie.
sub claim {
    my (undef, $handle) = @_;
    return undef unless LJ::MasterAccount->enabled;
    my $hash = _hash($handle) or return undef;

    my $dbh = _db() or return undef;

    my $rows = $dbh->do(
        "UPDATE master_proof SET handoff_used=1 WHERE proofhash=? " .
        "AND handoff_used=0 AND timeexpire > ?",
        undef, $hash, time());
    return undef unless $rows && $rows == 1;

    return $dbh->selectrow_hashref(
        "SELECT masterid, sessid, action, targets, dest, stepup " .
        "FROM master_proof WHERE proofhash=?", undef, $hash);
}

# Read a proof without spending it, for a page that needs to say who it is
# about before asking anything. Deliberately separate from consume: rendering
# a confirmation screen is not the action.
sub peek {
    my (undef, $handle) = @_;
    return undef unless LJ::MasterAccount->enabled;
    my $hash = _hash($handle) or return undef;

    my $dbh = _db() or return undef;

    my $row = $dbh->selectrow_hashref(
        "SELECT masterid, sessid, action, targets, dest, stepup, timeexpire " .
        "FROM master_proof WHERE proofhash=? AND handoff_used=1",
        undef, $hash);
    return undef unless $row && $row->{timeexpire} > time();
    return undef unless _session_alive($row->{sessid});
    return $row;
}

# Revocation has to reach outstanding proofs, or it is not revocation: signing
# out of the keyring everywhere must not leave a spendable authorisation behind.
sub _session_alive {
    my ($sessid) = @_;
    my $dbh = _db() or return 0;
    my ($n) = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_session WHERE sessid=? AND timeexpire > ?",
        undef, $sessid, time());
    return $n ? 1 : 0;
}

# peek, narrowed to one exact authorisation: this verb, these journals, this
# keyring, and a re-authentication if one is demanded. For a page that must
# decide what to show before anything is spent -- the rename form's first
# POST renders a confirmation screen, and only the second spends the proof.
sub peek_for {
    my (undef, %args) = @_;
    my $row = LJ::MasterAccount::Proof->peek($args{handle}) or return undef;
    my $want = join(',', sort { $a <=> $b } map { $_ + 0 } @{ $args{targets} || [] });
    return undef unless $row->{action} eq ($args{action} // '');
    return undef unless $row->{targets} eq $want;
    return undef if $args{masterid} && $row->{masterid} != $args{masterid};
    return undef if $args{require_stepup} && !$row->{stepup};
    return $row;
}

# Leg 3: consume, in the page performing the action.
#
# action and targets come from the caller -- from what it is about to do, not
# from the row. A proof for the wrong verb or the wrong journals matches
# nothing and the operation is refused, rather than the page finding out
# afterwards that it did something it was not authorised to.
sub consume {
    my (undef, %args) = @_;
    return undef unless LJ::MasterAccount->enabled;
    my $hash = _hash($args{handle}) or return undef;

    my $dbh = _db() or return undef;

    my @targets = sort { $a <=> $b } map { $_ + 0 } @{ $args{targets} || [] };
    my $targets = join(',', @targets);

    my $row = $dbh->selectrow_hashref(
        "SELECT masterid, sessid, stepup FROM master_proof " .
        "WHERE proofhash=? AND action=? AND targets=? " .
        "AND handoff_used=1 AND timeexpire > ?",
        undef, $hash, $args{action}, $targets, time());
    return undef unless $row;
    return undef unless _session_alive($row->{sessid});
    return undef if $args{require_stepup} && !$row->{stepup};

    # The claim precedes the state change, so a replay writes nothing at all
    # rather than half of something.
    #
    # stepup is in the claim as well as checked above, so a proof minted for
    # an action that asks no re-authentication can never satisfy one that
    # does, even if the check above were loosened. Two independent places
    # have to be wrong.
    my $rows = $dbh->do(
        "DELETE FROM master_proof WHERE proofhash=? AND action=? " .
        "AND targets=? AND handoff_used=1 AND timeexpire > ? AND stepup >= ?",
        undef, $hash, $args{action}, $targets, time(),
        ($args{require_stepup} ? 1 : 0));
    return undef unless $rows && $rows == 1;

    return $row;
}

# The www end of the redirect. Mirrors LJ::Session::setdomsess_handler: take a
# value out of the URL, validate it server-side, set a cookie scoped to this
# host, and send the browser on to the real destination.
#
# Returns the URL to redirect to; the caller turns that into the 302.
sub handoff_handler {
    my (undef, $r) = @_;
    my %get = $r->args;

    # no-referrer because the handle is in this URL's query string, and the
    # destination has no business learning it. It is single-use and minutes
    # old, so what leaks is a spent token -- but a spent token in someone
    # else's logs is still worth not sending.
    $r->err_headers_out->set('Referrer-Policy' => 'no-referrer');

    my $handle = $get{p};
    return $LJ::SITEROOT
        unless defined $handle && $handle =~ /\A[a-zA-Z0-9]{1,64}\z/;

    my $row = LJ::MasterAccount::Proof->claim($handle) or return $LJ::SITEROOT;

    # The dest is checked twice over: it must be the one stored at mint time,
    # and it must still pass the allowlist on its own. Arriving through our own
    # redirect is not a reason to trust it.
    my $dest = $get{dest};
    return $LJ::SITEROOT unless defined $dest && $dest eq $row->{dest};
    return $LJ::SITEROOT
        unless LJ::MasterAccount::Proof->validate_dest($dest);

    LJ::MasterAccount::Proof->set_cookie($handle);
    return $dest;
}

# Read from the raw Cookie header rather than %BML::COOKIE, which keeps the
# last of a repeated name. Two values mean someone is trying to decide for us
# which one wins, so neither does.
sub value_from_header {
    my (undef, $header) = @_;
    return (undef, undef) unless defined $header && length $header;

    my @found;
    for my $pair (split /;/, $header) {
        $pair =~ s/\A\s+//;
        next unless $pair =~ /\A\Q$COOKIE_NAME\E=(.*)\z/s;
        push @found, $1;
    }

    return (undef, undef)       unless @found;
    return (undef, 'duplicate') if @found > 1;
    return ($found[0], undef);
}

sub current_handle {
    my $r = eval { Apache2::RequestUtil->request } or return undef;
    my ($val, $err) =
        LJ::MasterAccount::Proof->value_from_header($r->headers_in->{'Cookie'});
    return undef if $err;
    return undef unless defined $val && $val =~ /\A[a-zA-Z0-9]{1,64}\z/;
    return $val;
}

# No Domain, so a journal subdomain cannot set one that www would accept; no
# expires, so it dies with the browser session.
sub set_cookie {
    my (undef, $handle) = @_;
    return 0 unless defined $handle && length $handle;
    LJ::Session::set_cookie(
        $COOKIE_NAME => $handle,
        path      => '/',
        http_only => 1,
        secure    => 1,
        samesite  => 'Lax',
    );
    return 1;
}

sub clear_cookie {
    LJ::Session::set_cookie(
        $COOKIE_NAME => "",
        path      => '/',
        http_only => 1,
        secure    => 1,
        samesite  => 'Lax',
        delete    => 1,
    );
    return 1;
}

1;
