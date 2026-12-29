# -*-perl-*-
#
# The ajax auth token used to be `ajax:<stime>:<userid>:<sessid>:<uri>:<vars>:<sig>`
# — the viewer's userid and session id in cleartext, in a string that LJ::S2
# writes straight into journal page HTML. Any journal owner could read who was
# reading their journal out of their own DOM. These tests hold the line on the
# replacement: identity goes into the HMAC and nowhere else.

use strict;
use Test::More 'no_plan';
use File::Basename ();
use File::Spec ();
use Digest::HMAC_SHA1 qw(hmac_sha1_hex);

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }

# LJ::Auth reaches into LJ:: for three things and nothing else, so stubbing
# them lets the token construction be tested without ljlib.pl's memcached and
# DBI chain -- and without an HTTP harness, which this tree has no way to run.
# The signing rules are exactly what you want to be able to check in a second.
our $SECRET_TIME;
{
    package LJ;
    sub want_user  { return $_[0] }
    sub get_remote { return undef }
    sub get_secret {
        my $time = $_[0];
        if (!$time) {
            $time = $main::SECRET_TIME;
            return wantarray ? ($time, "secret-for-$time") : "secret-for-$time";
        }
        return wantarray ? ($time, "secret-for-$time") : "secret-for-$time";
    }
}

{
    package FakeSession;
    sub new { my ($c, $id) = @_; return bless { id => $id }, $c }
    sub id  { return $_[0]->{id} }

    package FakeUser;
    sub new {
        my ($c, $userid, $sessid) = @_;
        return bless { userid => $userid, _sess => FakeSession->new($sessid) }, $c;
    }
    sub session { return $_[0]->{_sess} }
}

# rel2abs because a relative require is resolved against @INC, not the cwd.
require File::Spec->rel2abs("$repo/cgi-bin/LJ/Auth.pm");

my $HOUR = 3600;
my $NOW  = time();
$NOW -= $NOW % $HOUR;

local $LJ::AJAX_AUTH_TOKEN_MAX_AGE       = 24 * $HOUR;
local $LJ::AJAX_AUTH_TOKEN_ACCEPT_LEGACY = 1;

my $alice = FakeUser->new(51966, 8675309);
my $bob   = FakeUser->new(48879, 1234567);

# The literal strings a journal owner used to be able to grep out of their page.
my $ALICE_UID  = "51966";
my $ALICE_SESS = "8675309";

sub mint {
    my (%opts) = @_;
    local $SECRET_TIME = defined $opts{stime} ? $opts{stime} : $NOW;
    return LJ::Auth->ajax_auth_token(
        $opts{u} || $alice,
        $opts{uri} || '/__rpc_esn_subs',
        %{ $opts{vars} || {} },
    );
}

sub check {
    my (%opts) = @_;
    return LJ::Auth->check_ajax_auth_token(
        $opts{u} || $alice,
        $opts{uri} || '/__rpc_esn_subs',
        %{ $opts{vars} || {} },
        auth_token => $opts{token},
    );
}

note("the token does not carry the viewer's identity");
{
    my $token = mint();

    like($token, qr/^ajax2:\d+:[0-9a-f]{40}$/, "opaque: version, stime, hmac");
    unlike($token, qr/\Q$ALICE_UID\E/,  "no userid in the token");
    unlike($token, qr/\Q$ALICE_SESS\E/, "no session id in the token");

    # Two viewers on the same URI must not produce a token that identifies
    # either of them, and must not produce the same token.
    isnt(mint(u => $alice), mint(u => $bob), "identity still binds the token");
}

note("round trip");
{
    ok( check(token => mint()), "a freshly minted token verifies");

    my $with_vars = mint(vars => { action => 'addsub', journalid => 7 });
    ok( check(token => $with_vars, vars => { action => 'addsub', journalid => 7 }),
        "post vars round trip");
}

note("every bound input is actually checked");
{
    my $token = mint(vars => { action => 'addsub' });

    ok(!check(token => $token, vars => { action => 'addsub' }, uri => '/__rpc_ctxpopup'),
        "a token for one endpoint does not open another");
    ok(!check(token => $token, vars => { action => 'delsub' }),
        "changed post vars");
    ok(!check(token => $token, vars => {}),
        "dropped post vars");
    ok(!check(token => $token, vars => { action => 'addsub', extra => 1 }),
        "added post vars");
    ok(!check(token => $token, vars => { action => 'addsub' }, u => $bob),
        "another account cannot spend Alice's token");

    my $other_sess = FakeUser->new(51966, 999);
    ok(!check(token => $token, vars => { action => 'addsub' }, u => $other_sess),
        "same account, different session");
}

note("signature tampering");
{
    my $token = mint();
    my ($ver, $stime, $sig) = split(/:/, $token, 3);

    ok(!check(token => "$ver:$stime:" . ('0' x 40)), "forged signature");
    ok(!check(token => "$ver:$stime:" . substr($sig, 0, 39)), "truncated signature");
    ok(!check(token => "$ver:$stime"), "no signature at all");
    ok(!check(token => ""), "empty token");
    ok(!check(token => undef), "missing token");
    ok(!check(token => "ajax3:$stime:$sig"), "unknown version");

    # The stime is the only caller-supplied part of the handle; moving it must
    # invalidate, since it selects the signing secret.
    ok(!check(token => "$ver:" . ($stime - $HOUR) . ":$sig"), "moved stime");
}

note("the colon delimiter is gone from the signed material");
{
    # ajax:<stime>:<uid>:<sess>:<uri>:<vars>:<sig> was ambiguous — a colon is
    # legal in both a URI and a post value, so two different requests could
    # canonicalize to the same signed string. The NUL join makes these distinct.
    local $SECRET_TIME = $NOW;
    my $a = LJ::Auth->ajax_auth_token($alice, '/x:y');
    my $b = LJ::Auth->ajax_auth_token($alice, '/x', 'y' => '');
    isnt($a, $b, "uri and post vars cannot be shifted across the boundary");
}

note("age is bounded");
{
    my $fresh = mint(stime => $NOW);
    ok( check(token => $fresh), "current hour");

    ok( check(token => mint(stime => $NOW - 23 * $HOUR)), "inside the window");
    ok(!check(token => mint(stime => $NOW - 25 * $HOUR)), "past the window");

    # Nothing reaps `secrets`, so before this check a token stayed good forever.
    ok(!check(token => mint(stime => $NOW - 365 * 24 * $HOUR)), "a year old");

    # Hour bucketing means a token minted at :59 carries the hour's start, so
    # one bucket of future slack is legitimate; more is not.
    ok( check(token => mint(stime => $NOW + $HOUR)), "one bucket of skew");
    ok(!check(token => mint(stime => $NOW + 6 * $HOUR)), "further into the future");

    local $LJ::AJAX_AUTH_TOKEN_MAX_AGE = 2 * $HOUR;
    ok( check(token => mint(stime => $NOW - $HOUR)),     "a shorter window is honoured");
    ok(!check(token => mint(stime => $NOW - 3 * $HOUR)), "and enforced");
}

note("legacy tokens are accepted for the soak window, then not");
{
    # Built the way the old ajax_auth_token built them, so the test does not
    # depend on the old code still existing.
    my $legacy = sub {
        my ($u, $uri, $stime, %vars) = @_;
        my $canon = join('&', map { "$_=" . ($vars{$_} // '') } sort keys %vars);
        my $bare  = qq {ajax:$stime:$u->{userid}:} . $u->session->id . qq{:$uri:$canon};
        return $bare . ':' . hmac_sha1_hex($bare, "secret-for-$stime");
    };

    my $old = $legacy->($alice, '/__rpc_esn_subs', $NOW);
    ok( check(token => $old), "an old token still opens the door");

    ok(!check(token => $legacy->($bob, '/__rpc_esn_subs', $NOW)),
        "but only for the account it was minted for");
    ok(!check(token => $legacy->($alice, '/__rpc_ctxpopup', $NOW)),
        "and only for its own endpoint");
    ok(!check(token => $legacy->($alice, '/__rpc_esn_subs', $NOW - 25 * $HOUR)),
        "the age ceiling applies to the old shape too");

    {
        local $LJ::AJAX_AUTH_TOKEN_ACCEPT_LEGACY = 0;
        ok(!check(token => $old), "closing the soak window turns them off");
        ok( check(token => mint()), "new tokens are unaffected");
    }
}

note("a missing secret degrades rather than dies");
{
    # LJ::get_secret wants the db writer, and LJ::S2 mints six of these into
    # every journal page render. Dying here would make a writer blip a
    # site-wide 500.
    local $SECRET_TIME = 0;
    my $token = eval { LJ::Auth->ajax_auth_token($alice, '/__rpc_esn_subs') };
    is($@, '', "no exception");
    is($token, '', "an empty token instead");
    ok(!check(token => $token), "which does not verify");
}

note("the batch mint matches the single mint");
{
    # res_includes mints one token per viewer-data endpoint on every page
    # render, so the batch form shares a get_secret call. It must agree
    # exactly with the single-token path, or half the site fails verification.
    my @uris = map { "/__rpc_$_" }
               qw(ctxpopup controlstrip esn_inbox userpics_list userpicselect);

    local $SECRET_TIME = $NOW;
    my %tok = LJ::Auth->ajax_auth_tokens($alice, @uris);

    is(scalar keys %tok, scalar @uris, "one token per uri");

    foreach my $uri (@uris) {
        is($tok{$uri}, mint(uri => $uri), "$uri matches the single mint");
        ok( check(token => $tok{$uri}, uri => $uri), "$uri verifies");
    }

    # The gating in commit (b) leans on this: a token handed to the page for
    # one endpoint must not open any of the others.
    foreach my $uri (@uris) {
        foreach my $other (grep { $_ ne $uri } @uris) {
            ok(!check(token => $tok{$uri}, uri => $other),
                "$uri does not open $other");
        }
    }
}

note("sessionless tokens are untouched");
{
    local $SECRET_TIME = $NOW;
    my $token = LJ::Auth->sessionless_auth_token('/some/uri', foo => 'bar');
    ok( LJ::Auth->check_sessionless_auth_token('/some/uri', foo => 'bar', auth_token => $token),
        "round trip");
    ok(!LJ::Auth->check_sessionless_auth_token('/other/uri', foo => 'bar', auth_token => $token),
        "uri bound");
}

1;
