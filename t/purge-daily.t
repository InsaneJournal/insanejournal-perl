# -*-perl-*-
#
# The daily parking pass (LJ::Purge::Daily) and the loops it shares with the
# bin/purge scripts (LJ::Purge::Batch). What this pins:
#
#   nothing happens until $LJ::PURGE_DAILY is set, 'dry' writes nothing, and
#   it never runs with a beta or test config;
#
#   an account is parked only once its notice is 31 days old, and only if the
#   live re-check still finds it idle; one with a working address is always
#   emailed first, even after 10+ years;
#
#   the run stops before touching anyone if logins aren't being recorded, and
#   holds rather than parks when too many accounts look unreachable;
#
#   rows in their notice period are never restarted, and an account its owner
#   restored is left alone for as long as a used one;
#
#   an inbox gets one email for all its journals, and an asylum's other
#   maintainers still get theirs.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
BEGIN {
    $ENV{LJHOME} ||= File::Basename::dirname(__FILE__) . "/..";
    $INC{"$ENV{LJHOME}/cgi-bin/ljlib.pl"} = 1;
}
require LJ::Purge::Daily;

my $D   = 'LJ::Purge::Daily';
my $DAY = 86400;
my $NOW = 1_800_000_000;   # Friday 2027-01-15

# purge_candidate rows by userid, and just enough SQL to work on them.
my (%PC, @WRITES, $LOCK, $TRACKED, @IDS);
package FakeDB;
sub new { bless {}, shift }
sub err { 0 }
sub errstr { '' }
sub selectrow_array {
    my ($s, $sql, undef, @a) = @_;
    return $LOCK if $sql =~ /GET_LOCK/;
    return 1 if $sql =~ /RELEASE_LOCK/;
    return $TRACKED if $sql =~ /MAX\(timeactive\)/;
    return 0;
}
sub selectcol_arrayref {
    my ($s, $sql, undef, $last) = @_;
    return [ grep { $_ > $last } @IDS ];
}
sub selectall_hashref {
    my ($s, $sql) = @_;
    my ($in) = $sql =~ /IN \(([\d,]+)\)/;
    return { map { $_ => { %{ $PC{$_} } } } grep { $PC{$_} } split /,/, $in };
}
sub selectall_arrayref {
    my ($s, $sql, undef, @a) = @_;
    my $want =
        $sql =~ /WHERE mailbox=\?/ ? sub { $_[0]{mailbox} eq $a[0] && $_[0]{tier} eq 'notice'
                                               && $_[0]{state} eq 'queued' && $_[0]{userid} != $a[1] } :
        $sql =~ /IN \('noticed','bounced'\) AND time_noticed < \?/
            ? sub { $_[0]{state} =~ /^(noticed|bounced)$/ && $_[0]{time_noticed} < $a[0] } :
        $sql =~ /state='noticed' AND time_noticed >= \?/
            ? sub { $_[0]{state} eq 'noticed' && $_[0]{time_noticed} >= $a[0] } :
        $sql =~ /state='bounced'/ ? sub { $_[0]{state} eq 'bounced' } :
        $sql =~ /state='queued' AND tier='undeliverable'/
            ? sub { $_[0]{state} eq 'queued' && $_[0]{tier} eq 'undeliverable' } :
        $sql =~ /tier='notice' AND state='queued'/
            ? sub { $_[0]{state} eq 'queued' && $_[0]{tier} eq 'notice' } :
        die "unexpected query: $sql";
    return [ map { +{ %$_ } } grep { $want->($_) } map { $PC{$_} } sort { $a <=> $b } keys %PC ];
}
sub do {
    my ($s, $sql, undef, @a) = @_;
    push @WRITES, $sql;
    if ($sql =~ /^INSERT INTO purge_candidate/) {
        my %n; @n{qw(userid batch user tier parkname mailbox newest_signal time_exported)} = @a;
        my $old = $PC{ $n{userid} };
        return 0 if $old && $old->{state} =~ /^(noticed|bounced)$/;
        $PC{ $n{userid} } = { %n, state => 'queued' };
        return 1;
    }
    if ($sql =~ /SET state='noticed', time_noticed=\?/) {
        my $r = $PC{ $a[1] };
        return '0E0' unless $r->{state} eq 'queued';
        @$r{qw(state time_noticed)} = ('noticed', $a[0]);
        return 1;
    }
    if ($sql =~ /SET state='(\w+)'/) {
        my $new = $1;
        my $was = $sql =~ /AND state=\?/ ? $a[1] : $sql =~ /AND state='(\w+)'/ ? $1 : undef;
        my $r = $PC{ $a[0] };
        return '0E0' if defined $was && $r->{state} ne $was;
        $r->{state} = $new;
        return 1;
    }
    if ($sql =~ /SET tier=\?/) { $PC{ $a[1] }{tier} = $a[0]; return 1; }
    die "unexpected write: $sql";
}

package main;

# %U: userid => { user, idle (years), mail (addresses), bounced, hold }.
my (%U, @MAIL, @PARKED, @LOG, %RATES);
my $db = FakeDB->new;
{
    no warnings qw(redefine once);
    *LJ::get_db_writer = *LJ::get_db_reader = *LJ::get_cluster_reader = sub { $db };
    *LJ::start_request = sub { 1 };
    *LJ::load_userid = sub { $U{ $_[0] } };
    *LJ::load_userids = sub { +{ map { $_ => $U{$_} } grep { $U{$_} } @_ } };
    *LJ::send_mail = sub { push @MAIL, $_[0]; 1 };
    *LJ::Purge::exclusion_reason = sub { $_[1]{excluded} };
    *LJ::Purge::signals = sub { my $n = $NOW - $_[1]{idle} * $LJ::Purge::SECONDS_PER_YEAR;
                                +{ newest => $n, login_from => 0 } };
    *LJ::Purge::notice_addresses = sub { map { +{ email => $_, mailbox => $_ } } @{ $_[1]{mail} || [] } };
    *LJ::Purge::complaint_hold = sub { $_[1]{hold} ? 1 : 0 };
    *LJ::Purge::bounced_since = sub { $_[1]{bounced} ? 1 : 0 };
    *LJ::Purge::notice_rates = sub { @{ $RATES{ defined $_[2] ? 'week' : 'run' } || [ 0, 0, 0 ] } };
    *LJ::Purge::_username_taken = sub { 0 };
    # the real re-check decides; only the rename itself is faked
    *LJ::Purge::park = sub {
        my ($c, $u, %o) = @_;
        my ($tier, $why) = $c->recheck($u, allow => $o{allow}, now => $NOW, no_immediate => $o{no_immediate});
        unless ($tier) { ${ $o{errref} } = "not parked: $why"; return undef; }
        return $o{preferred} if $o{dry_run};
        push @PARKED, $u->{user};
        $PC{ $u->{userid} }{state} = 'parked';
        return $o{preferred};
    };
}
$LJ::SITEROOT = 'https://www.insanejournal.com';
$LJ::SITENAMESHORT = 'InsaneJournal';
$LJ::BOGUS_EMAIL = 'noreply@example.com';
$LJ::ADMIN_EMAIL = 'admin@example.com';
@LJ::CLUSTERS = (1, 3);
$LJ::Purge::Daily::PARKS_PER_SECOND = 0;

sub reset_all {
    %PC = %U = %RATES = ();
    @WRITES = @MAIL = @PARKED = @LOG = @IDS = ();
    ($LOCK, $TRACKED) = (1, $NOW - 60);
}
sub acct {
    my ($id, %a) = @_;
    $U{$id} = { userid => $id, user => "user$id", journaltype => 'P', idle => 3, %a };
}
sub row {
    my ($id, %a) = @_;
    $PC{$id} = { userid => $id, user => "user$id", batch => 7, tier => 'notice', state => 'queued',
                 parkname => "ex_user$id", mailbox => ($U{$id}{mail} || [''])->[0], time_exported => 1, %a };
}
sub run_day {
    my %o = @_;
    my $rv = eval { $D->run(now => $NOW, log => sub { push @LOG, $_[0] }, %o) };
    return $rv ? '' : $@;
}
sub notices { grep { $_->{subject} =~ /will be freed/ } @MAIL }
sub reports { grep { $_->{to} eq 'admin@example.com' } @MAIL }

# --- switch, config and lock ------------------------------------------------

{
    reset_all();
    acct(1, mail => ['a@x.org']); row(1, state => 'noticed', time_noticed => $NOW - 40 * $DAY);
    local $LJ::PURGE_DAILY;
    is(run_day(), '', 'unset: runs clean');
    is_deeply([ @PARKED, @WRITES ], [], 'and does nothing');

    $LJ::PURGE_DAILY = 'yes please';
    run_day();
    is_deeply([ @PARKED, @WRITES ], [], 'an unknown value counts as off');

    $LJ::PURGE_DAILY = 'on';
    {
        local $LJ::SITEROOT = 'https://www.insanejournal.biz';
        like(run_day(), qr/prod config/, 'refuses the beta site root');
        local ($LJ::SITEROOT, $LJ::SITENAMESHORT) = ('https://www.insanejournal.com', 'InsaneJournal-Beta');
        like(run_day(), qr/prod config/, 'and the beta site name');
    }
    $LOCK = 0;
    is(run_day(), '', 'a second run steps aside');
    is_deeply([ @PARKED, @WRITES ], [], 'without doing anything');
}

$LJ::PURGE_DAILY = 'on';

# --- the notice period ------------------------------------------------------

{
    reset_all();
    acct($_, mail => ["u$_\@x.org"]) for 1 .. 6;
    row($_, state => 'noticed') for 1 .. 6;
    $PC{1}{time_noticed} = $NOW - 31 * $DAY - 60;
    $PC{2}{time_noticed} = $NOW - 31 * $DAY + 60;
    $PC{3}{time_noticed} = $NOW - 32 * $DAY; $U{3}{idle} = 0.01;
    $PC{4}{time_noticed} = $NOW - 32 * $DAY; $U{4}{excluded} = 'protected caps';
    $PC{5}{time_noticed} = $NOW - 32 * $DAY; $U{5}{user} = 'renamed5';
    $PC{6}{time_noticed} = $NOW - 32 * $DAY; $PC{6}{state} = 'bounced';
    is(run_day(), '', 'run finishes');
    is_deeply([ sort @PARKED ], [ 'user1', 'user6' ], 'parked once the notice is 31 days old');
    is($PC{2}{state}, 'noticed', 'not a minute sooner');
    is($PC{3}{state}, 'kept', 'an account used since its notice is kept');
    is($PC{4}{state}, 'kept', 'so is one that has since been paid for');
    is($PC{5}{state}, 'kept', 'and one that has another username now');
}

# --- finding idle accounts --------------------------------------------------

{
    reset_all();
    acct(1, mail => ['a@x.org']);
    acct(2, mail => ['b@x.org'], idle => 15);
    acct(3, idle => 15);
    acct(4, mail => ['c@x.org'], idle => 1);
    acct(5, hold => 1);
    acct(6, mail => ['d@x.org'], excluded => 'site account');
    @IDS = (1 .. 6);
    run_day();
    is($PC{1}{state}, 'noticed', 'idle over two years: emailed');
    is($PC{2}{state}, 'noticed', 'idle 15 years: emailed too, not parked unannounced');
    is_deeply([ sort map { $_->{to} } notices() ], [ 'a@x.org', 'b@x.org' ], 'one email each');
    is("$PC{3}{state} $PC{3}{tier}", 'queued undeliverable', 'no working address: listed');
    is_deeply(\@PARKED, [], 'but nobody is parked the day they are found');
    ok(!$PC{4}, 'an active account is not listed');
    is($PC{5}{state}, 'noticed', 'a complaint starts the 30 days without an email');
    ok(!$PC{6}, 'an excluded account is not listed');
    cmp_ok($PC{1}{batch}, '>', 42, 'batch number clear of the hand-run ones');
    cmp_ok($PC{1}{batch}, '<', 65536, 'and fits the column');

    @MAIL = ();
    run_day();
    is_deeply(\@PARKED, [ 'user3' ], 'the next run parks the one with no address');
    is(scalar(notices()), 0, 'and nobody is emailed twice');
}

{
    my $cut = $NOW - 2 * $LJ::Purge::SECONDS_PER_YEAR;
    my $look = sub { $D->wants_look({ tier => 'notice', @_ }, $cut) };
    ok($D->wants_look(undef, $cut), 'never listed: look');
    ok(!$look->(state => $_), "$_: left alone") for qw(noticed bounced queued);
    ok(!$look->(state => 'undone', time_resolved => $NOW - 30 * $DAY), 'recently restored: left alone');
    ok($look->(state => 'undone', time_resolved => $cut - 1), 'restored over two years ago: look');
    ok($look->(state => 'kept', time_resolved => $NOW), 'kept once: judged afresh');
}

# --- unreachable accounts ---------------------------------------------------

{
    reset_all();
    acct(1, bounced => 1); row(1, state => 'noticed', time_noticed => $NOW - $DAY);
    acct(2, mail => ['ok@x.org']); row(2, state => 'noticed', time_noticed => $NOW - $DAY);
    acct(3, mail => ['new@x.org'], idle => 15); row(3, tier => 'undeliverable');
    run_day();
    is_deeply(\@PARKED, [ 'user1' ], 'a bounced notice means nobody to wait for');
    is($PC{2}{state}, 'noticed', 'a delivered one waits');
    is($PC{3}{state}, 'kept', 'an address validated since it was listed is not parked unannounced');

    reset_all();
    local $LJ::PURGE_DAILY_MAX_UNNOTIFIED = 3;
    acct($_) for 1 .. 4;
    row($_, tier => 'undeliverable') for 1 .. 4;
    is(run_day(), '', 'over the limit is not a failure');
    is_deeply(\@PARKED, [], 'but none of them are parked');
    like((reports())[0]{body}, qr/4 accounts have no working email/, 'and the report says so');

}

# --- notices ----------------------------------------------------------------

{
    reset_all();
    acct(1, mail => ['a@x.org']); acct(2, mail => ['a@x.org']);
    acct(3, mail => [ 'a@x.org', 'b@x.org' ], journaltype => 'C');
    row($_) for 1 .. 3;
    run_day();
    my %by = map { $_->{to} => $_->{body} } notices();
    is_deeply([ sort keys %by ], [ 'a@x.org', 'b@x.org' ], "every maintainer hears about an asylum");
    like($by{'a@x.org'}, qr/user1\b.*user2\b.*user3\b/s, "one email lists all of an inbox's journals");
    is(scalar(notices()), 2, 'one email per inbox');

    reset_all();
    local $LJ::PURGE_DAILY_MAX_EMAILS = 2;
    acct($_, mail => ["u$_\@x.org"]) for 1 .. 5;
    row($_) for 1 .. 5;
    run_day();
    is(scalar(notices()), 2, 'stops at the daily limit');
    is(scalar(grep { $_->{state} eq 'queued' } values %PC), 3, 'the rest wait for tomorrow');

    reset_all();
    acct(1, mail => ['a@x.org']); row(1);
    $RATES{week} = [ 1000, 900, 50 ];
    run_day();
    is(scalar(notices()), 1, 'bounce and complaint rates do not hold notices');
    is(scalar(reports()), 0, 'or get reported');
}

# --- safety stops -----------------------------------------------------------

{
    reset_all();
    acct(1); row(1, state => 'noticed', time_noticed => $NOW - 40 * $DAY);
    $TRACKED = $NOW - 2 * $DAY;
    like(run_day(), qr/no login recorded/, 'logins not being recorded: the run fails');
    is_deeply([ @PARKED, @WRITES ], [], 'before touching anyone');
    like((reports())[0]{subject}, qr/needs a look/, 'and says so');

    reset_all();
    acct($_) for 1 .. 5;
    row($_, state => 'noticed', time_noticed => $NOW - 40 * $DAY) for 1 .. 5;
    is(run_day(stop => sub { @PARKED >= 2 ? 'asked to shut down' : undef }), '', 'a shutdown is not a failure');
    is(scalar(@PARKED), 2, 'it stops between accounts');
    is(scalar(grep { $_->{state} eq 'noticed' } values %PC), 3, 'and leaves the rest for the next run');
}

{
    reset_all();
    local $LJ::PURGE_DAILY = 'dry';
    acct(1, mail => ['a@x.org']); row(1);
    acct(2); row(2, state => 'noticed', time_noticed => $NOW - 40 * $DAY);
    acct(3); row(3, tier => 'undeliverable');
    acct(4, mail => ['d@x.org']);
    acct(5, bounced => 1); row(5, state => 'noticed', time_noticed => $NOW - $DAY);
    @IDS = (4);
    is(run_day(), '', 'dry run finishes');
    is_deeply([ @PARKED, @WRITES, @MAIL ], [], 'and parks, writes and sends nothing');
    my $log = join("\n", @LOG);
    like($log, qr/would park user2/, 'says who would be parked');
    like($log, qr/would notice \@x\.org: user1/, 'who would be emailed');
    like($log, qr/idle: user4/, 'and who was found');
}

{
    reset_all();
    my $monday = $NOW + 3 * $DAY;
    is(((gmtime($monday))[6]), 1, 'a Monday');
    $TRACKED = $monday;
    run_day(now => $monday);
    is(scalar(reports()), 1, 'a quiet Monday gets the weekly summary');
    unlike((reports())[0]{body}, qr/Needs a look/, 'with nothing flagged');
    @MAIL = ();
    $TRACKED = $NOW;
    run_day();
    is(scalar(reports()), 0, 'other quiet days send nothing');
}
