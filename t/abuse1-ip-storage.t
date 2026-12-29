# -*-perl-*-
#
# regression guard. loginstall.ip and ratelog.ip were
# INT UNSIGNED written/read via MySQL INET_ATON(), which returns NULL for any
# IPv6 literal. That silently disabled the per-IP failed-login lockout
# (login_ip_banned / handle_bad_login) and the per-IP rate limiter
# (rate_log / rate_check) for EVERY IPv6 client -- v6 credential-stuffing was
# never throttled.
#
# The fix stores the client IP as TEXT (varchar(45)) and drops INET_ATON in all
# four LJ::User sites. If a future edit re-adds INET_ATON to any of these
# functions, or narrows the columns back to an integer/short type, the v6
# bypass returns silently -- so guard both the code and the schema here.
#
# Pure source introspection -- no LJ runtime, no DB.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }
my $userpm = "$repo/cgi-bin/LJ/User.pm";
my $schema = "$repo/bin/upgrading/update-db-general.pl";

ok(-f $userpm, "User.pm present")               or BAIL_OUT("no User.pm");
ok(-f $schema, "update-db-general.pl present")  or BAIL_OUT("no update-db-general.pl");

sub slurp { local $/; open my $fh, "<", $_[0] or return ""; my $s = <$fh>; close $fh; $s }

# strip Perl line-comments so the explanatory comments (which mention INET_ATON by
# name to explain the old bug) don't false-trip the "must not contain INET_ATON"
# assertions below.
sub strip_comments {
    my $s = shift;
    $s =~ s/(?<!\$)#[^\n]*//g;
    return $s;
}

# extract the balanced body of `sub NAME { ... }`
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

my $user_src = strip_comments(slurp($userpm));

for my $fn (qw(rate_log rate_check login_ip_banned handle_bad_login)) {
    my $body = sub_body($user_src, $fn);
    ok(defined $body && length $body, "found sub $fn in User.pm")
        or next;
    unlike($body, qr/INET_ATON/i,
           "$fn must NOT use INET_ATON (IPv4-only -> silently disables v6 throttling)");
    unlike($body, qr/INET_NTOA/i,
           "$fn must NOT use INET_NTOA (IPv4-only)");
}

# Schema: both columns must be varchar wide enough for IPv6 (45 chars), not an
# integer type (which cannot hold a v6 address at all).
my $schema_src = slurp($schema);

for my $tbl (qw(ratelog loginstall)) {
    # grab the CREATE TABLE <tbl> ( ... ) block
    my ($block) = $schema_src =~ /CREATE\s+TABLE\s+\Q$tbl\E\s*\((.*?)\)\s*EOC/is;
    ok(defined $block && length $block, "found CREATE TABLE $tbl")
        or next;
    my ($ipline) = $block =~ /^\s*ip\s+([^,\n]+)/im;
    ok(defined $ipline, "$tbl has an ip column definition") or next;
    like($ipline, qr/varchar\(\s*45\s*\)/i,
         "$tbl.ip must be varchar(45) for IPv6 (got: " . ($ipline // '') . ")");
    unlike($ipline, qr/\bINT\b/i,
           "$tbl.ip must NOT be an integer type (cannot hold IPv6)");
}
