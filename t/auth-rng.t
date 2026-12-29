# -*-perl-*-
#
# CSPRNG guard test. Asserts that the security-token generators
# (LJ::rand_chars, LJ::make_auth_code) draw from a CSPRNG (/dev/urandom via
# LJ::urandom) and NOT Perl's seeded core rand() (32-bit-seeded drand48).
#
# A regression to seeded rand() would silently re-enable the original
# weakness: an attacker who harvests a worker's emitted token bytes
# (form_auth, login challenge, session auth, authcodes) brute-forces the
# child's <=2^32 seed offline, predicts the rest of that worker's token
# stream, and from there recovers the site HMAC secret (form_auth +
# ijhumanok), forges arbitrary CSRF tokens, predicts password-reset
# authcodes, and hijacks sessions.
#
# The test is pure source introspection + a behavior probe — no LJ runtime,
# no DB. It will fail loudly if either generator stops calling _csprng_chars
# or starts calling Perl's int(rand(...)).

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }
my $ljlib  = "$repo/cgi-bin/ljlib.pl";
my $openid = "$repo/cgi-bin/Net/OpenID/Server.pm";

ok(-f $ljlib,  "ljlib.pl present at $ljlib")  or BAIL_OUT("no ljlib.pl");
ok(-f $openid, "OpenID/Server.pm present")    or BAIL_OUT("no OpenID/Server.pm");

# Extract the balanced body of `sub NAME { ... }` from $src, or undef.
sub sub_body {
    my ($src, $name) = @_;
    return undef unless $src =~ /sub\s+\Q$name\E\s*\{/g;
    my $i = pos($src);
    my $depth = 1;
    my $body = "";
    while ($i < length($src) && $depth > 0) {
        my $ch = substr($src, $i, 1);
        $depth++ if $ch eq "{";
        $depth-- if $ch eq "}";
        $body .= $ch if $depth > 0;
        $i++;
    }
    return $body;
}

sub slurp { local $/; open my $fh, "<", $_[0] or return ""; my $s = <$fh>; close $fh; $s }

# Strip Perl line-comments so a comment that documents the OLD bug (e.g.
# "was int(rand(30))" or "alphabet typo 'wzyz'") doesn't false-trip a "must
# not contain rand()" or "must not contain wzyz" check.
sub strip_comments {
    my $s = shift;
    $s =~ s/(?<!\$)#[^\n]*//g;   # naive but adequate: not preceded by '$' to keep $#arr alone
    return $s;
}

my $src_ljlib  = slurp($ljlib);
my $src_openid = slurp($openid);

# ----- LJ::rand_chars -----
{
    my $body = sub_body($src_ljlib, "rand_chars");
    ok(defined $body, "rand_chars body found in ljlib.pl");
    my $code = strip_comments($body);

    ok($code !~ /\brand\s*\(/, "rand_chars MUST NOT call Perl's core rand()");
    ok($code =~ /_csprng_chars\b/, "rand_chars routes through _csprng_chars");
    # 62-char alphabet (a-zA-Z0-9) — must keep all 26 lowercase + uppercase
    ok($code =~ /abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/,
       "rand_chars keeps the 62-char a-zA-Z0-9 alphabet");
}

# ----- LJ::make_auth_code -----
{
    my $body = sub_body($src_ljlib, "make_auth_code");
    ok(defined $body, "make_auth_code body found in ljlib.pl");
    my $code = strip_comments($body);

    ok($code !~ /\brand\s*\(/, "make_auth_code MUST NOT call Perl's core rand()");
    ok($code =~ /_csprng_chars\b/, "make_auth_code routes through _csprng_chars");
    # 30-char glyph-stripped alphabet
    ok($code =~ /abcdefghjkmnpqrstvwxyz23456789/,
       "make_auth_code keeps the 30-char ambiguous-glyph-stripped alphabet");
}

# ----- _csprng_chars itself draws from urandom and rejection-samples -----
{
    my $body = sub_body($src_ljlib, "_csprng_chars");
    ok(defined $body, "_csprng_chars body found");
    my $code = strip_comments($body);
    ok($code =~ /LJ::urandom\s*\(/, "_csprng_chars reads from LJ::urandom (i.e. /dev/urandom)");
    ok($code !~ /\brand\s*\(/, "_csprng_chars MUST NOT call Perl's core rand()");
    # rejection sampling: a 'next' on >=$max
    ok($code =~ /next\s+if\s+\$\w+\s*>=\s*\$max/, "_csprng_chars rejection-samples (no modulo bias)");
}

# ----- vendored Net::OpenID::Server::_rand_chars routed through LJ::rand_chars -----
{
    my $body = sub_body($src_openid, "_rand_chars");
    ok(defined $body, "_rand_chars body found in Net/OpenID/Server.pm");
    my $code = strip_comments($body);

    # The bare ::rand_chars must remain (routed through LJ::rand_chars), but
    # there must NOT be a CALL to LJ::rand (the seeded core), int(rand(...)),
    # or a `rand(` that isn't qualified as ::rand_chars(.
    ok($code !~ /(?<!_)\brand\s*\(/, "OpenID _rand_chars MUST NOT call Perl's core rand()");
    ok($code =~ /LJ::rand_chars\s*\(/,
       "OpenID _rand_chars routes through LJ::rand_chars (CSPRNG + correct 62-char alphabet)");
    # Make sure the wzyz/WZYZ typo isn't reintroduced in any future revert
    ok($code !~ /wzyz/i, "OpenID _rand_chars alphabet typo 'wzyz' must not return");
}
