# -*-perl-*-
#
# IPv6 helper tests.
#
# The abuse toolchain was IPv4-only: dotted-quad validation regexes, per-/128
# rate keys, and an exact-match sysban table. These helpers are the shared
# primitives that make it v6-aware, and the /64 policy is a security decision
# (a subscriber gets a whole /64, so per-/128 handling is free to bypass).
#
# Loads the REAL sub definitions out of cgi-bin/ljlib.pl and exercises them --
# no LJ runtime, no DB, but no reimplementation either.

use strict;
use Test::More 'no_plan';
use File::Basename ();
use Socket ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }
my $ljlib = "$repo/cgi-bin/ljlib.pl";
ok(-f $ljlib, "ljlib.pl present") or BAIL_OUT("no ljlib.pl");

# Pull the helper subs out of the source and define them for real.
my $src = do { local $/; open my $fh, "<", $ljlib or BAIL_OUT("open: $!"); <$fh> };

sub sub_src {
    my $name = shift;
    return undef unless $src =~ /\n(sub\s+\Q$name\E\s*\{)/g;
    my $start = pos($src) - length($1);
    my $i = index($src, "{", $start);
    my $depth = 1;
    $i++;
    while ($i < length($src) && $depth > 0) {
        my $ch = substr($src, $i, 1);
        $depth++ if $ch eq "{";
        $depth-- if $ch eq "}";
        $i++;
    }
    return substr($src, $start, $i - $start);
}

my @names = qw(ip_is_v6 ip_v6_prefix64 ip_is_valid_v4 ip_rate_key ip_ban_normalize);
my $code = "package LJ;\n";
for my $n (@names) {
    my $s = sub_src($n);
    ok(defined $s && length $s, "extracted LJ::$n from ljlib.pl") or BAIL_OUT("missing $n");
    $code .= "$s\n";
}
$code .= "1;\n";
eval $code;
BAIL_OUT("eval of helpers failed: $@") if $@;

# ---- ip_is_v6 -----------------------------------------------------------
ok( LJ::ip_is_v6("2a10:1fc0:6::e2b:9fa0"), "v6 detected");
ok( LJ::ip_is_v6("::1"),                   "loopback v6 detected");
ok(!LJ::ip_is_v6("192.0.2.5"),             "v4 is not v6");
ok(!LJ::ip_is_v6(undef),                   "undef is not v6");

# ---- ip_is_valid_v4 -----------------------------------------------------
ok( LJ::ip_is_valid_v4("192.0.2.5"),   "valid v4");
ok( LJ::ip_is_valid_v4("0.0.0.0"),     "0.0.0.0 valid (rate_log default)");
ok( LJ::ip_is_valid_v4("255.255.255.255"), "max v4 valid");
ok(!LJ::ip_is_valid_v4("256.0.0.1"),   "octet > 255 rejected");
ok(!LJ::ip_is_valid_v4("192.0.2"),     "3 octets rejected");
ok(!LJ::ip_is_valid_v4("192.0.2.5.6"), "5 octets rejected");
ok(!LJ::ip_is_valid_v4("2a10:1fc0::1"),"v6 not valid v4");
ok(!LJ::ip_is_valid_v4("1.2.3.010"),   "leading-zero octet rejected");

# ---- ip_v6_prefix64: the security-relevant one --------------------------
is(LJ::ip_v6_prefix64("2a10:1fc0:6::e2b:9fa0"), "2a10:1fc0:6::/64",
   "the 2026-07-20 doxxing address collapses to its /64");
is(LJ::ip_v6_prefix64("2a10:1fc0:6:0:ffff:ffff:ffff:ffff"), "2a10:1fc0:6::/64",
   "different host in the same /64 -> same prefix (rotation does not evade)");
isnt(LJ::ip_v6_prefix64("2a10:1fc0:7::1"), LJ::ip_v6_prefix64("2a10:1fc0:6::1"),
   "a different /64 is a different key (no over-blocking of neighbours)");
is(LJ::ip_v6_prefix64("2802:8010:4500:aa01:dc26:7754:21e8:9f68"), "2802:8010:4500:aa01::/64",
   "full 8-group address masks correctly");
is(LJ::ip_v6_prefix64("192.0.2.5"), undef, "v4 has no v6 prefix");
is(LJ::ip_v6_prefix64("not:an:ip"), undef, "garbage rejected");

# uppercase / compressed forms must canonicalize to the same key, or bans and
# rate buckets would silently split
is(LJ::ip_v6_prefix64("2A10:1FC0:6::E2B:9FA0"), LJ::ip_v6_prefix64("2a10:1fc0:6::e2b:9fa0"),
   "uppercase canonicalizes to the same /64");

# ---- ip_rate_key --------------------------------------------------------
is(LJ::ip_rate_key("192.0.2.5"), "192.0.2.5", "v4 rate key unchanged");
is(LJ::ip_rate_key("2a10:1fc0:6::e2b:9fa0"), "2a10:1fc0:6::/64", "v6 rate key is the /64");
is(LJ::ip_rate_key("2a10:1fc0:6::e2b:9fa0"), LJ::ip_rate_key("2a10:1fc0:6::dead:beef"),
   "two hosts in one /64 share a rate bucket (the actual bypass being closed)");
is(LJ::ip_rate_key("bogus:::x"), "bogus:::x", "unparseable v6 falls back to the raw string");

# ---- ip_ban_normalize ---------------------------------------------------
is(LJ::ip_ban_normalize("192.0.2.5"), "192.0.2.5", "v4 ban stored as-is");
is(LJ::ip_ban_normalize("  192.0.2.5  "), "192.0.2.5", "whitespace trimmed");
is(LJ::ip_ban_normalize("2a10:1fc0:6::e2b:9fa0"), "2a10:1fc0:6::/64",
   "bare v6 ban defaults to the /64");
is(LJ::ip_ban_normalize("2a10:1fc0:6::/64"), "2a10:1fc0:6::/64",
   "explicit /64 accepted and canonicalized");
is(LJ::ip_ban_normalize("2a10:1fc0:6::e2b:9fa0/64"), "2a10:1fc0:6::/64",
   "/64 of a host address masks to the prefix");
# widths sysban_check cannot match must be refused, not silently stored
is(LJ::ip_ban_normalize("2a10:1fc0:6::/48"), undef, "v6 /48 refused (check path cannot match it)");
is(LJ::ip_ban_normalize("192.0.2.0/24"), undef, "v4 CIDR refused (check path cannot match it)");
is(LJ::ip_ban_normalize("garbage"), undef, "garbage refused");
is(LJ::ip_ban_normalize(""), undef, "empty refused");
is(LJ::ip_ban_normalize(undef), undef, "undef refused");

# a normalized ban must equal the rate/check key derived from a member address,
# otherwise a stored ban would never fire
is(LJ::ip_ban_normalize("2a10:1fc0:6::e2b:9fa0"),
   LJ::ip_v6_prefix64("2a10:1fc0:6::9999:1"),
   "ban created from one host matches the /64 lookup of another host in it");

# ---- reserved prefixes must never become bans ---------------------------
# ::/64 holds ::, ::1 and the whole IPv4-mapped space; 64:ff9b::/96 is NAT64.
# Storing a ban on either would cover loopback / every v4-mapped address, and
# @req_hosts is built from a client-supplied X-Forwarded-For.
is(LJ::ip_ban_normalize("::1"),                  undef, "loopback refused as a ban");
is(LJ::ip_ban_normalize("::"),                   undef, "unspecified address refused");
is(LJ::ip_ban_normalize("::ffff:203.0.113.5"),   undef, "IPv4-mapped refused (would widen to ::/64)");
is(LJ::ip_ban_normalize("::ffff:8.8.8.8"),       undef, "IPv4-mapped refused (2)");
is(LJ::ip_ban_normalize("0:0:0:0:0:0:0:1"),      undef, "expanded loopback refused");
is(LJ::ip_ban_normalize("::0.0.0.1"),            undef, "IPv4-compatible refused");
is(LJ::ip_ban_normalize("64:ff9b::1.2.3.4"),     undef, "NAT64 refused (would cover all of IPv4)");
is(LJ::ip_ban_normalize("::/64"),                undef, "explicit ::/64 refused");
# ...but a real subscriber prefix that merely starts with zeros is still fine
isnt(LJ::ip_ban_normalize("64:ff9c::1"), undef, "a non-NAT64 prefix is still bannable");
