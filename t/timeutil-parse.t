# -*-perl-*-
#
# Unit tests for LJ::parse_duration_or_date (cgi-bin/ljtimeutil.pl) — the
# user-friendly time parser behind `suspend ... for/until`. Pure parser;
# no LJ runtime required beyond Time::Local (core).

use strict;
use Test::More 'no_plan';
use Time::Local ();
use File::Basename ();

my $cgi = $ENV{LJHOME} ? "$ENV{LJHOME}/cgi-bin"
        : File::Basename::dirname(__FILE__) . "/../cgi-bin";
require "$cgi/ljtimeutil.pl";

ok(LJ->can('parse_duration_or_date'), "parser is defined");

# --- relative durations (counted from now, allow a couple seconds of slop) ---
my %rel = (
    '30m'        => 1800,
    '45 min'     => 2700,
    '2h'         => 7200,
    '36 hours'   => 129600,
    '7d'         => 604800,
    '7 days'     => 604800,
    'in 7 days'  => 604800,
    '2w'         => 1209600,
    '2 weeks'    => 1209600,
    '3mo'        => 3 * 2592000,
    '3 months'   => 3 * 2592000,
    '1y'         => 31536000,
);
foreach my $spec (sort keys %rel) {
    my $t0 = time();
    my ($epoch, $err) = LJ::parse_duration_or_date($spec);
    ok(!$err && defined $epoch, "relative '$spec' parses") or diag($err);
    if (defined $epoch) {
        my $want = $t0 + $rel{$spec};
        ok($epoch >= $want && $epoch <= $want + 3, "relative '$spec' ~= now + $rel{$spec}")
            or diag("got $epoch want ~$want");
    }
}

# --- absolute dates/datetimes ---
my $jun18 = Time::Local::timelocal(0, 0, 0, 18, 5, 2026);   # 2026-06-18 00:00 local
my $jun18_0930 = Time::Local::timelocal(0, 30, 9, 18, 5, 2026);
my %abs = (
    '2026-06-18'        => $jun18,
    '2026/06/18'        => $jun18,
    '06/18/2026'        => $jun18,
    '2026-06-18 09:30'  => $jun18_0930,
    '2026-06-18T09:30'  => $jun18_0930,
    'June 18 2026'      => $jun18,
    'Jun 18, 2026'      => $jun18,
    '18 June 2026'      => $jun18,
);
foreach my $spec (sort keys %abs) {
    my ($epoch, $err) = LJ::parse_duration_or_date($spec);
    is($epoch, $abs{$spec}, "absolute '$spec'") or diag($err // "no epoch");
}

# --- 'tomorrow' ---
{
    my ($epoch, $err) = LJ::parse_duration_or_date('tomorrow');
    ok(!$err && $epoch > time() && $epoch <= time() + 2 * 86400, "'tomorrow' is ~a day out")
        or diag($err // "got $epoch");
}

# --- hints force a mode ---
{
    my ($e1, $err1) = LJ::parse_duration_or_date('7d', 'until');     # duration, but want date
    ok($err1 && !defined $e1, "hint 'until' rejects a bare duration");

    my ($e2, $err2) = LJ::parse_duration_or_date('2026-06-18', 'for'); # date, but want duration
    ok($err2 && !defined $e2, "hint 'for' rejects a date");

    my ($e3, $err3) = LJ::parse_duration_or_date('7d', 'for');
    ok(!$err3 && defined $e3, "hint 'for' accepts a duration");
}

# --- error cases ---
foreach my $bad ('', '   ', 'whenever', '7 squigs', '2026-13-01', '2026-06-40', '99:99') {
    my ($epoch, $err) = LJ::parse_duration_or_date($bad);
    ok($err && !defined $epoch, "rejects '$bad'") or diag("unexpectedly got " . ($epoch // 'undef'));
}
