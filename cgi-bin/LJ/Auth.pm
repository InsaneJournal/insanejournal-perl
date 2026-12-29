# This is the LiveJournal Authentication module.
# It contains useful authentication methods.

package LJ::Auth;
use strict;
use Digest::HMAC_SHA1 qw(hmac_sha1_hex);
use Carp qw (croak);

# Constant-time string compare. Returns 1 if equal, 0 otherwise.
# Resists timing-leak attacks against signature verification.
sub _ct_eq {
    my ($a, $b) = @_;
    return 0 unless defined $a && defined $b;
    return 0 if length($a) != length($b);
    my $diff = 0;
    for (my $i = 0; $i < length($a); $i++) {
        $diff |= ord(substr($a, $i, 1)) ^ ord(substr($b, $i, 1));
    }
    return $diff == 0 ? 1 : 0;
}

# Build the canonical postvars string. Includes the KEY in the join
# (was values-only) so two requests with the same value set but
# different keys can't share a signed token.
sub _postvars_canonical {
    my ($vars) = @_;
    return join('&', map { "$_=" . ($vars->{$_} // '') } sort keys %$vars);
}

# Generate an auth token for AJAX requests to use.
# Arguments: ($remote, $action, %postvars)
#   $remote: remote user object
#   $uri: what uri this is for
#   %postvars: the expected post variables
# Returns: opaque auth token
#
# The token is `ajax2:<stime>:<hmac>`. Nothing about the viewer appears in it:
# the userid and session id are inputs to the HMAC only, and the verifier
# recomputes the signature from the server's own notion of who is asking.
# The previous shape carried both in cleartext, which made every token a
# durable identity correlator for whatever page could read it -- and journal
# pages hand these to user-authored layouts.
sub ajax_auth_token {
    my ($class, $remote, $uri, %postvars) = @_;

    $remote = LJ::want_user($remote) || LJ::get_remote()
        or croak "Invalid remote";

    croak "No URI specified" unless $uri;

    # Not fatal when the secret is unavailable: LJ::get_secret needs the db
    # writer, and the busiest callers mint during page render (LJ::S2 puts six
    # of these in every journal page). Dying there would turn a writer blip into
    # a site-wide 500 instead of a feature that degrades. An empty token
    # interpolates harmlessly and check_ajax_auth_token rejects it.
    my ($stime, $secret) = LJ::get_secret();
    return '' unless $stime && $secret;

    my $sig = _ajax_sig($stime, $secret, $remote, $uri, \%postvars);
    return "ajax2:$stime:$sig";
}

# Mint tokens for several URIs at once, sharing one LJ::get_secret call.
# res_includes mints one of these per viewer-data endpoint on every page render,
# and get_secret is a memcache round trip each time it is called.
# Returns: (uri => token, ...). Binds no post vars.
sub ajax_auth_tokens {
    my ($class, $remote, @uris) = @_;

    $remote = LJ::want_user($remote) || LJ::get_remote()
        or croak "Invalid remote";

    # Non-fatal for the same reason as ajax_auth_token: this runs in
    # res_includes, on every page render.
    my ($stime, $secret) = LJ::get_secret();
    return () unless $stime && $secret;

    return map { $_ => "ajax2:$stime:" . _ajax_sig($stime, $secret, $remote, $_, {}) } @uris;
}

# The signed material. NUL-joined rather than colon-joined: a colon is legal
# inside a URI and inside a post value, so a colon-delimited encoding lets two
# different (uri, postvars) pairs canonicalize to the same string.
sub _ajax_sig {
    my ($stime, $secret, $remote, $uri, $postvars) = @_;

    my $sessid = $remote && $remote->session ? $remote->session->id : '';

    my $canon = join("\0", 'ajax2', $stime, $remote->{userid}, $sessid,
                     $uri, _postvars_canonical($postvars));
    return hmac_sha1_hex($canon, $secret);
}

# A token is only as fresh as the `secrets` row it was signed against, and
# nothing in this tree reaps that table -- so without this an hour-old secret
# keeps validating tokens indefinitely. Hour granularity comes from
# LJ::get_secret, which buckets stime down; allow a bucket of slack on the
# future side to cover that plus clock skew between web nodes.
sub _ajax_stime_ok {
    my ($stime) = @_;

    return 0 unless defined $stime && $stime =~ /^\d+$/;

    my $now = time();
    return 0 if $stime > $now + 3600;

    my $max_age = $LJ::AJAX_AUTH_TOKEN_MAX_AGE || 86400;
    return 0 if $now - $stime > $max_age;

    return 1;
}

# Checks an auth token sent by an ajax request
# Arguments: $remote, $uri, %POST variables
# Returns: bool whether or not key is good
sub check_ajax_auth_token {
    my ($class, $remote, $uri, %postvars) = @_;

    $remote = LJ::want_user($remote) || LJ::get_remote()
        or croak "Invalid remote";

    # get auth token out of post vars
    my $auth_token = delete $postvars{auth_token} or return 0;

    my ($c_ver) = split(/:/, $auth_token, 2);
    return 0 unless defined $c_ver;

    return _check_ajax_v2($remote, $uri, $auth_token, \%postvars)
        if $c_ver eq 'ajax2';

    # Tokens minted before the rebuild are sitting in browser tabs that are
    # still open. Accept them until the soak window closes, then set
    # $LJ::AJAX_AUTH_TOKEN_ACCEPT_LEGACY = 0 and delete _check_ajax_legacy.
    return _check_ajax_legacy($remote, $uri, $auth_token, \%postvars)
        if $c_ver eq 'ajax' && $LJ::AJAX_AUTH_TOKEN_ACCEPT_LEGACY;

    return 0;
}

sub _check_ajax_v2 {
    my ($remote, $uri, $auth_token, $postvars) = @_;

    my (undef, $stime, $chalsig) = split(/:/, $auth_token, 3);

    return 0 unless _ajax_stime_ok($stime);

    my $secret = LJ::get_secret($stime) or return 0;

    my $realsig = _ajax_sig($stime, $secret, $remote, $uri, $postvars);
    return _ct_eq($realsig, $chalsig);
}

# The pre-rebuild shape: ajax:<stime>:<userid>:<sessid>:<uri>:<postvars>:<sig>.
# Kept byte-for-byte compatible on purpose -- a token this rejected before the
# rebuild must still be rejected now, so the colon-split fragility is preserved
# rather than repaired. Delete this whole sub when the soak window closes.
sub _check_ajax_legacy {
    my ($remote, $uri, $auth_token, $postvars) = @_;

    my $postvars_canon = _postvars_canonical($postvars);

    my ($c_ver, $stime, $remoteid, $sessid, $chal_uri, $chal_postvars, $chalsig)
        = split(':', $auth_token);

    # A short token leaves the tail fields undef; bail before interpolating.
    return 0 if grep { !defined } ($stime, $remoteid, $sessid, $chal_uri,
                                   $chal_postvars, $chalsig);

    return 0 unless _ajax_stime_ok($stime);

    my $secret = LJ::get_secret($stime);
    return 0 unless $stime && $secret;

    return 0 unless $c_ver eq 'ajax';

    my $chalbare = qq {$c_ver:$stime:$remoteid:$sessid:$chal_uri:$chal_postvars};
    my $realsig  = hmac_sha1_hex($chalbare, $secret);
    return 0 unless _ct_eq($realsig, $chalsig);

    # The old code compared these numerically without checking they were
    # numbers; a non-numeric field made it 0 == userid, which is false, plus a
    # warning. Same verdict, no warning.
    return 0 unless $remoteid =~ /^\d+$/ && $sessid =~ /^\d+$/;

    return 0 unless $remoteid == $remote->{userid} &&
        $remote && $remote->session && $sessid == $remote->session->id &&
        $uri eq $chal_uri &&
        $postvars_canon eq $chal_postvars;

    return 1;
}

# this is similar to the above methods but doesn't require a session or remote
sub sessionless_auth_token {
    my ($class, $uri, %reqvars) = @_;

    croak "No URI specified" unless $uri;

    my ($stime, $secret) = LJ::get_secret();
    my $reqvars = _postvars_canonical(\%reqvars);

    my $chalbare = qq {sessionless:$stime:$uri:$reqvars};
    my $chalsig = hmac_sha1_hex($chalbare, $secret);
    return qq{$chalbare:$chalsig};
}

sub check_sessionless_auth_token {
    my ($class, $uri, %reqvars) = @_;

    # get auth token out of post vars
    my $auth_token = delete $reqvars{auth_token} or return 0;

    # recompute post vars
    my $reqvars = _postvars_canonical(\%reqvars);

    # get vars out of token string
    my ($c_ver, $stime, $chal_uri, $chal_reqvars, $chalsig) = split(':', $auth_token);

    # get secret based on $stime
    my $secret = LJ::get_secret($stime);

    # no time?
    return 0 unless $stime && $secret;

    # right version?
    return 0 unless $c_ver eq 'sessionless';

    # do signatures match? (HMAC, constant-time compare)
    my $chalbare = qq {$c_ver:$stime:$chal_uri:$chal_reqvars};
    my $realsig  = hmac_sha1_hex($chalbare, $secret);
    return 0 unless _ct_eq($realsig, $chalsig);

    # do other vars match?
    return 0 unless $uri eq $chal_uri && $reqvars eq $chal_reqvars;

    return 1;
}

1;
