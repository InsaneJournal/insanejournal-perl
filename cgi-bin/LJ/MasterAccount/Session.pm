package LJ::MasterAccount::Session;
use strict;

# The master session cookie. Its own version namespace, deliberately not
# LJ::Session::VERSION: the two systems share no code path, and tying them
# together would mean neither could be versioned without touching the other.
our $VERSION_TAG = 'v1';

our $COOKIE_NAME = '__Host-ijmaster';

# Tells journal pages whether to embed the switcher frame. See set_hint_cookie.
our $HINT_COOKIE_NAME = 'ijkeyring';

# 20 chars from LJ::rand_chars' alphabet (~118 bits). Journal sessions use 10;
# this credential gates every journal a person owns.
our $AUTH_LEN = 20;
my $AUTH_RE = qr/\A[a-zA-Z0-9]{$AUTH_LEN}\z/;

# v1:m<masterid>:s<sessid>:a<auth>//<COOKIE_GEN>
#
# masterid is carried so the memcached key can be built without a database
# read. It is a hint, not an authority: once the row loads, the row's own
# masterid is what everything uses, and a mismatch refuses rather than
# preferring either value.
#
# No flags field, because an unused field invites being populated later
# without anyone re-reviewing what it is trusted for. No expiry, because
# timeexpire is authoritative and a client-supplied expiry is not a control.
sub cookie_string {
    my (undef, $masterid, $sessid, $auth) = @_;
    return undef unless $masterid && $sessid && defined $auth;
    my $val = "$VERSION_TAG:m$masterid:s$sessid:a$auth";
    $val .= '//' . LJ::eurl($LJ::COOKIE_GEN) if $LJ::COOKIE_GEN;
    return $val;
}

# Strict by design, and stricter than the parsers it sits beside.
# LJ::Session::valid_domain_cookie dispatches on a leading letter and flags an
# unrecognised one -- but a *repeated* letter silently takes the last
# occurrence, the same last-wins shape the BML cookie tie has and this module
# refuses to inherit. So: every key exactly once, no unknown keys, and every
# field shape-checked before any database work, so a malformed cookie costs no
# query. Every failure refuses. There is no best-effort branch.
sub parse_cookie_value {
    my (undef, $value) = @_;
    return undef unless defined $value && length $value;

    my $gen;
    ($value, $gen) = ($1, $2) if $value =~ m!\A(.*?)//(.*)\z!s;

    return undef if $LJ::COOKIE_GEN
        && !LJ::Session->valid_cookie_generation(LJ::durl(defined $gen ? $gen : ''));

    my @parts = split /:/, $value, -1;
    return undef unless @parts == 4;

    return undef unless shift(@parts) eq $VERSION_TAG;

    my %got;
    for my $part (@parts) {
        return undef unless $part =~ /\A([msa])(.*)\z/s;
        return undef if exists $got{$1};   # repeated key: refuse, never last-wins
        $got{$1} = $2;
    }
    return undef unless keys %got == 3;    # all of m, s, a present exactly once

    return undef unless $got{m} =~ /\A\d+\z/ && $got{m} > 0;
    return undef unless $got{s} =~ /\A\d+\z/ && $got{s} > 0;
    return undef unless $got{a} =~ $AUTH_RE;

    return {
        masterid => $got{m} + 0,
        sessid   => $got{s} + 0,
        auth     => $got{a},
    };
}

# Read from the raw Cookie header, never $BML::COOKIE{}. Apache::BML collects
# duplicate cookies and hands back the last one, and the attacker controls
# ordering -- so a subdomain that plants a second cookie of this name would win
# there. __Host- makes that unsettable by a subdomain in compliant browsers;
# this is the belt to that brace, and it hard-fails rather than choosing.
#
# Returns: (value, undef) for exactly one; (undef, 'duplicate') for more than
# one; (undef, undef) for none. The caller distinguishes "no session" from
# "refuse and tell the user how to recover" -- they are different outcomes.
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

# --- storage -----------------------------------------------------------------

# Shorter than a journal session's 14/60 days, deliberately. This credential
# gates every journal a person owns, so an abandoned browser should cost less.
sub session_length {
    my (undef, $exptype) = @_;
    return {
        short => 60*60*24*2,    # 2 days
        long  => 60*60*24*30,   # 30 days
    }->{$exptype};
}

# The backstop for the kill switch. Every database-touching path comes through
# here, so a function added later inherits the gate whether or not its author
# remembers to. The explicit checks at each entry point below are the belt to
# this brace -- they also cover the cache, which never reaches the database.
sub _db {
    return undef unless LJ::MasterAccount->enabled;
    return LJ::get_dbh("masteracct");
}

# Every master key buckets on the master, so the switcher and dashboard read a
# master's session, account, links and hotlist from one node.
sub _memkey {
    my ($masterid, $sessid) = @_;
    my $prefix = LJ::MasterAccount->memcache_prefix or return undef;
    return [ $masterid, "$prefix:sess:$masterid:$sessid" ];
}

sub create {
    my (undef, $masterid, %opts) = @_;
    return undef unless LJ::MasterAccount->enabled;
    return undef unless $masterid;

    my $exptype = $opts{exptype} eq 'long' ? 'long' : 'short';
    my $now     = time();
    my $expire  = $now + LJ::MasterAccount::Session->session_length($exptype);
    my $auth    = LJ::rand_chars($AUTH_LEN);

    my $dbh = _db() or return undef;
    # No IP binding, and no column for one. A stored address that nothing
    # compares to the request is worse than not offering it: it reads as a
    # live control in the schema and in support tooling. If IP binding is
    # wanted later it needs an enforcement point in from_cookie_value and a
    # decision about roaming mobile clients, not just a write here.
    $dbh->do("INSERT INTO master_session (masterid, auth, exptype, " .
             "timecreate, timeexpire) VALUES (?,?,?,?,?)",
             undef, $masterid, $auth, $exptype, $now, $expire);
    return undef if $dbh->err;

    my $sessid = $dbh->{mysql_insertid} or return undef;

    return {
        masterid   => $masterid,
        sessid     => $sessid,
        auth       => $auth,
        exptype    => $exptype,
        timecreate => $now,
        timeexpire => $expire,
    };
}

# Resolve a cookie value to a session, or undef. Refuses on every mismatch --
# there is no branch that repairs a cookie rather than rejecting it.
sub from_cookie_value {
    my (undef, $value) = @_;
    return undef unless LJ::MasterAccount->enabled;
    my $parsed = LJ::MasterAccount::Session->parse_cookie_value($value)
        or return undef;

    my $sess;
    my $memkey = _memkey($parsed->{masterid}, $parsed->{sessid});
    $sess = LJ::MemCache::get($memkey) if $memkey;

    unless ($sess) {
        my $dbh = _db() or return undef;
        $sess = $dbh->selectrow_hashref(
            "SELECT masterid, sessid, auth, exptype, timecreate, timeexpire " .
            "FROM master_session WHERE sessid=?",
            undef, $parsed->{sessid});
        return undef unless $sess;
        LJ::MemCache::set($memkey, $sess, $sess->{timeexpire}) if $memkey;
    }

    # The cookie's masterid is a hint for the cache key. If it disagrees with
    # the row, refuse rather than preferring either -- a session that does not
    # know whose it is has no business authenticating anyone.
    return undef unless $sess->{masterid} == $parsed->{masterid};

    return undef if $sess->{timeexpire} <= time();
    return undef unless LJ::Auth::_ct_eq($sess->{auth}, $parsed->{auth});

    return $sess;
}

# The session a flow recorded when it began, for a callback that arrives
# without the cookie. Unlike from_cookie_value this proves nothing on its own:
# it takes the pair on trust and only checks the session is still real and
# unexpired. The caller must have established that the browser is the one that
# started the flow -- which for OIDC is the single-use binding cookie, and is
# why the pair can be trusted at all. Do not call it from anywhere that has no
# such proof.
sub from_flow {
    my (undef, $masterid, $sessid) = @_;
    return undef unless LJ::MasterAccount->enabled;
    return undef unless $masterid && $sessid;

    my $sess;
    my $memkey = _memkey($masterid, $sessid);
    $sess = LJ::MemCache::get($memkey) if $memkey;

    unless ($sess) {
        my $dbh = _db() or return undef;
        $sess = $dbh->selectrow_hashref(
            "SELECT masterid, sessid, auth, exptype, timecreate, timeexpire " .
            "FROM master_session WHERE sessid=?", undef, $sessid);
        return undef unless $sess;
    }

    # Signed out, or the session was destroyed while the user was at the
    # provider: there is nothing to go back to and the callback falls through
    # to the ordinary signed-out path.
    return undef unless $sess->{masterid} == $masterid;
    return undef if $sess->{timeexpire} <= time();
    return $sess;
}

sub destroy {
    my (undef, $masterid, $sessid) = @_;
    return 0 unless LJ::MasterAccount->enabled;
    my $dbh = _db() or return 0;

    $dbh->do("DELETE FROM master_session WHERE sessid=? AND masterid=?",
             undef, $sessid, $masterid);
    return 0 if $dbh->err;

    my $memkey = _memkey($masterid, $sessid);
    LJ::MemCache::delete($memkey) if $memkey;
    return 1;
}

# "Sign out everywhere". Reads the ids first so every cache entry can be
# dropped -- a DELETE alone would leave sessions validating from cache until
# they expired, which is exactly the case this exists for.
sub destroy_all {
    my (undef, $masterid, %opts) = @_;
    return 0 unless LJ::MasterAccount->enabled;
    my $dbh = _db() or return 0;

    my $sql = "SELECT sessid FROM master_session WHERE masterid=?";
    my @bind = ($masterid);
    if ($opts{except}) {
        $sql .= " AND sessid<>?";
        push @bind, $opts{except};
    }
    my $ids = $dbh->selectcol_arrayref($sql, undef, @bind) or return 0;
    return 0 if $dbh->err;

    foreach my $sessid (@$ids) {
        LJ::MasterAccount::Session->destroy($masterid, $sessid);
    }
    return scalar @$ids;
}

# --- the request ------------------------------------------------------------

# __Host- requires Secure, Path=/ and NO Domain attribute. Omitting domain is
# not an oversight: it is the half of the prefix contract a browser enforces,
# and it is what stops a journal subdomain minting one of these.
sub set_cookie {
    my (undef, $sess) = @_;
    return 0 unless LJ::MasterAccount->enabled && $sess;

    my $value = LJ::MasterAccount::Session->cookie_string(
        $sess->{masterid}, $sess->{sessid}, $sess->{auth}) or return 0;

    LJ::Session::set_cookie(
        $COOKIE_NAME => $value,
        path      => '/',
        http_only => 1,
        secure    => 1,
        samesite  => 'Lax',
        # 'short' deliberately gets no expires, so it dies with the browser
        # session the way a short journal session cookie does.
        ($sess->{exptype} eq 'long' ? (expires => $sess->{timeexpire}) : ()),
    );
    LJ::MasterAccount::Session->set_hint_cookie($sess);
    return 1;
}

sub clear_cookie {
    LJ::Session::set_cookie(
        $COOKIE_NAME => '',
        path => '/', http_only => 1, secure => 1, samesite => 'Lax', delete => 1,
    );
    LJ::MasterAccount::Session->clear_hint_cookie;
    return 1;
}

# --- the hint journal pages read ---------------------------------------------
#
# Journal pages embed the switcher frame only for a browser that holds a
# keyring. They cannot see the keyring cookie, so the keyring origin also sets
# this one on the whole site. It carries no credential -- the value is just
# "1" -- and grants nothing: the frame still reads the real cookie and shows
# nothing without a session. Forging it, or keeping it past the session, only
# loads an empty frame.
#
# Why not embed the frame for everyone, as before: an invisible frame from
# auth. that may submit forms and navigate the top page, on every page of
# every journal, is what Google Safe Browsing reads as phishing. It flagged
# journals whose own content had not changed in years.
#
# What a journal's own scripts can learn is unchanged: the frame growing
# already told them this browser has a keyring. HttpOnly keeps them from
# reading the cookie directly.
sub _hint_cookie {
    my (undef, %opts) = @_;
    my $r = eval { Apache2::RequestUtil->request } or return 0;

    # current() runs more than once on some pages; one header per state is enough.
    my $state = $opts{delete} ? 'clear' : 'set';
    my $done = $r->pnotes('kr_hint_cookie');
    return 1 if defined $done && $done eq $state;
    $r->pnotes(kr_hint_cookie => $state);

    LJ::Session::set_cookie(
        $HINT_COOKIE_NAME => ($opts{delete} ? '' : '1'),
        # Not $LJ::COOKIE_DOMAIN: that may be an arrayref, which set_cookie
        # would print as "ARRAY(0x...)" and every browser would reject.
        domain    => ".$LJ::DOMAIN",
        path      => '/',
        http_only => 1,
        secure    => 1,
        samesite  => 'Lax',
        %opts,
    );
    return 1;
}

sub set_hint_cookie {
    my (undef, $sess) = @_;
    return 0 unless LJ::MasterAccount->enabled && $sess;
    return LJ::MasterAccount::Session->_hint_cookie(
        ($sess->{exptype} eq 'long' ? (expires => $sess->{timeexpire}) : ()));
}

sub clear_hint_cookie {
    return LJ::MasterAccount::Session->_hint_cookie(delete => 1);
}

sub hint_in_header {
    my (undef, $header) = @_;
    return 0 unless defined $header && length $header;
    for my $pair (split /;/, $header) {
        $pair =~ s/\A\s+//;
        return 1 if $pair eq "$HINT_COOKIE_NAME=1";
    }
    return 0;
}

# Whether this request came from a browser that holds a keyring, as far as a
# journal page can tell.
sub hint_present {
    my $r = eval { Apache2::RequestUtil->request } or return 0;
    return LJ::MasterAccount::Session->hint_in_header($r->headers_in->{"Cookie"});
}

# The session for this request, or undef.
#
# In list context also returns why there is none, because the caller has to
# tell three cases apart: no cookie is an ordinary logged-out visitor;
# 'duplicate' needs the interstitial that clears site data, since a second
# cookie of this name cannot be removed from this origin alone; and 'invalid'
# is a stale or forged value that should simply be dropped.
sub current {
    return wantarray ? (undef, undef) : undef unless LJ::MasterAccount->enabled;

    my $r = eval { Apache2::RequestUtil->request } or
        return wantarray ? (undef, undef) : undef;

    my ($value, $err) = LJ::MasterAccount::Session->value_from_header(
        $r->headers_in->{"Cookie"});

    return wantarray ? (undef, 'duplicate') : undef if $err;

    # Keeps the hint in step with the session on every keyring page, the strip
    # included: browsers signed in before the hint existed pick it up, and one
    # whose session expired stops loading the frame.
    my $hinted = LJ::MasterAccount::Session->hint_in_header($r->headers_in->{"Cookie"});

    my $sess = defined $value
        ? LJ::MasterAccount::Session->from_cookie_value($value) : undef;
    unless ($sess) {
        LJ::MasterAccount::Session->clear_hint_cookie if $hinted;
        return wantarray ? (undef, undef) : undef unless defined $value;
        return wantarray ? (undef, 'invalid') : undef;
    }

    LJ::MasterAccount::Session->set_hint_cookie($sess) unless $hinted;
    return wantarray ? ($sess, undef) : $sess;
}

1;
