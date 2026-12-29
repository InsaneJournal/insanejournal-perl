# -*-perl-*-
#
# The master session cookie is the credential that gates every journal a person
# owns, so its parser refuses rather than guesses. These assertions exist
# because the parsers it sits beside are more forgiving than it can afford to
# be: LJ::Session::valid_domain_cookie dispatches on a leading letter but lets
# a *repeated* letter silently win, and Apache::BML hands back the last of any
# duplicated cookie. Both are last-wins shapes an attacker can steer.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }

# Stubs, so this runs without the memcached/DBI chain. Only the cookie-
# generation path reaches outside the module at all.
our $GEN_OK = 1;
{
    no warnings 'once';
    *LJ::eurl = sub { my $s = shift; $s =~ s/([^\w\-\.])/sprintf("%%%02X", ord($1))/ge; $s };
    *LJ::durl = sub { my $s = shift; $s =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge; $s };
    *LJ::Session::valid_cookie_generation = sub { $GEN_OK };
}
require "$repo/cgi-bin/LJ/MasterAccount/Session.pm";
my $S = 'LJ::MasterAccount::Session';

my $AUTH = 'K3xq7Lm2ZbW9tRc0vHn1';           # 20 chars, rand_chars alphabet
is(length($AUTH), 20, "fixture auth is the real width");

note("round trip");
{
    local $LJ::COOKIE_GEN = '';
    my $v = $S->cookie_string(4021, 90183, $AUTH);
    is($v, "v1:m4021:s90183:a$AUTH", "serialises to the documented shape");
    my $p = $S->parse_cookie_value($v);
    is($p->{masterid}, 4021, "masterid round-trips");
    is($p->{sessid},   90183, "sessid round-trips");
    is($p->{auth},     $AUTH, "auth round-trips");
    is(ref $p->{masterid} ? 1 : 0, 0, "masterid is a plain scalar");
}

note("the cookie generation is carried and checked");
{
    local $LJ::COOKIE_GEN = 'ij1';
    my $v = $S->cookie_string(4021, 90183, $AUTH);
    like($v, qr{//ij1\z}, "generation is appended");
    ok($S->parse_cookie_value($v), "accepted while the generation is current");

    local $GEN_OK = 0;
    ok(!$S->parse_cookie_value($v), "refused once the generation is retired");
}

note("version is its own namespace and must match");
{
    local $LJ::COOKIE_GEN = '';
    ok(!$S->parse_cookie_value("v2:m1:s1:a$AUTH"), "a future version is refused, not guessed at");
    ok(!$S->parse_cookie_value("m1:s1:a$AUTH"),    "a missing version is refused");
}

note("every key exactly once — the last-wins hazard");
{
    local $LJ::COOKIE_GEN = '';
    # If this ever passes, a planted duplicate field could override the real
    # one, which is the whole reason this parser exists.
    ok(!$S->parse_cookie_value("v1:m1:m4021:s90183:a$AUTH"), "a repeated masterid is refused");
    ok(!$S->parse_cookie_value("v1:m1:s1:s90183:a$AUTH"),    "a repeated sessid is refused");
    ok(!$S->parse_cookie_value("v1:m1:s1:a$AUTH:a$AUTH"),    "a repeated auth is refused");
    ok(!$S->parse_cookie_value("v1:m1:s1:x9:a$AUTH"),        "an unknown key is refused");
    ok(!$S->parse_cookie_value("v1:m1:s1"),                  "a missing key is refused");
    ok(!$S->parse_cookie_value("v1:m1:s1:a$AUTH:extra"),     "a trailing field is refused");
}

note("fields are shape-checked before any database work");
{
    local $LJ::COOKIE_GEN = '';
    ok(!$S->parse_cookie_value("v1:mx:s1:a$AUTH"),      "non-numeric masterid");
    ok(!$S->parse_cookie_value("v1:m1:sx:a$AUTH"),      "non-numeric sessid");
    ok(!$S->parse_cookie_value("v1:m0:s1:a$AUTH"),      "zero masterid");
    ok(!$S->parse_cookie_value("v1:m1:s0:a$AUTH"),      "zero sessid");
    ok(!$S->parse_cookie_value("v1:m-1:s1:a$AUTH"),     "negative masterid");
    ok(!$S->parse_cookie_value("v1:m1:s1:a" . ('a' x 19)), "auth one char short");
    ok(!$S->parse_cookie_value("v1:m1:s1:a" . ('a' x 21)), "auth one char long");
    ok(!$S->parse_cookie_value("v1:m1:s1:a" . ('!' x 20)), "auth outside the alphabet");
    ok(!$S->parse_cookie_value("v1:m1:s1:a"),           "empty auth");
    ok(!$S->parse_cookie_value(""),                     "empty value");
    ok(!$S->parse_cookie_value(undef),                  "undef value");
}

note("reading from the raw Cookie header");
{
    my ($v, $err) = $S->value_from_header("__Host-ijmaster=v1:m1:s1:a$AUTH");
    is($v, "v1:m1:s1:a$AUTH", "the only cookie");
    is($err, undef, "no error");

    ($v, $err) = $S->value_from_header("foo=1; __Host-ijmaster=abc; ljsession=xyz");
    is($v, "abc", "found among others");

    ($v, $err) = $S->value_from_header("foo=1; ljsession=xyz");
    is($v, undef, "absent yields no value");
    is($err, undef, "and is not an error — that is just a logged-out request");

    # The tossed-cookie case. Refusing is the point: choosing either value
    # hands the attacker a coin flip, and choosing the last hands them the win.
    ($v, $err) = $S->value_from_header("__Host-ijmaster=aaa; __Host-ijmaster=bbb");
    is($v, undef, "two cookies yield no value");
    is($err, 'duplicate', "and are reported as a duplicate, not silently resolved");

    ($v, $err) = $S->value_from_header("__Host-ijmasterx=aaa; other=1");
    is($v, undef, "a name that merely starts the same is not ours");

    ($v, $err) = $S->value_from_header(undef);
    is($v, undef, "undef header");
}

1;
