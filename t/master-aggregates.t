# -*-perl-*-
#
# The paid-items and invite-code views across a keyring.
#
# Two properties carry the weight. The set of journals is the keyring's active
# links and nothing else: a journal that was unlinked disappears, and a filter
# naming a journal from outside the keyring answers as though it had nothing.
# And the paid-items email arm matches only a linked journal's CURRENT,
# VALIDATED address -- never an unvalidated one -- because validating means
# clicking a link sent there, so a keyring cannot read a stranger's codes by
# pointing a linked journal at that stranger's address. Both are asserted
# against the SQL the module actually issues, on a handle that records every
# statement.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/..";
}) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Aggregate;

$LJ::MASTER_AGGREGATE_PAGESIZE     = 100;
$LJ::MASTER_AGGREGATE_PAGESIZE_MAX = 500;
$LJ::MASTER_AGGREGATE_IN_CHUNK     = 2;

# --- a handle that answers from fixtures and remembers what it was asked ------
package FakeDBR;
sub new { bless { sql => [], binds => [], data => $_[1] }, $_[0] }
sub selectall_arrayref {
    my ($s, $sql, undef, @binds) = @_;
    push @{ $s->{sql} }, $sql;
    push @{ $s->{binds} }, [ @binds ];
    my $d = $s->{data};
    if ($sql =~ /FROM payitems pi JOIN payments.*rcptid IN/s) {
        my %in = map { $_ => 1 } @binds;
        return [ grep { $in{ $_->{rcptid} } } @{ $d->{payitems} } ];
    }
    if ($sql =~ /FROM payitems pi JOIN payments.*LOWER\(pi\.rcptemail\) IN/s) {
        my %in = map { $_ => 1 } @binds;
        return [ grep { $in{ lc($_->{rcptemail} // '') } } @{ $d->{payitems} } ];
    }
    if ($sql =~ /FROM acctpayitem api JOIN acctcode/) {
        my %in = map { $_ => 1 } @binds;
        return [ grep { $in{ $_->{piid} } } @{ $d->{acct} } ];
    }
    if ($sql =~ /FROM renames/) {
        my @out;
        while (@binds) {
            my ($payid, $lo, $hi) = splice @binds, 0, 3;
            push @out, grep { $_->{payid} == $payid && $_->{renid} >= $lo && $_->{renid} <= $hi } @{ $d->{renames} };
        }
        return \@out;
    }
    if ($sql =~ /FROM coupon/) {
        my %in = map { $_ => 1 } @binds;
        return [ grep { $in{ $_->{cpid} } } @{ $d->{coupon} } ];
    }
    if ($sql =~ /FROM acctcode ac/) {
        my %in = map { $_ => 1 } @binds;
        return [ grep { $in{ $_->{userid} } } @{ $d->{acctcode} } ];
    }
    die "unexpected statement: $sql";
}
sub do { die "the aggregates must never write, and one just tried: $_[1]" }
package main;

package FakeU;
sub new { my ($c,%o)=@_; bless {%o}, $c }
sub userid { $_[0]{userid} }
sub email_raw { $_[0]{email} }
sub is_validated { $_[0]{validated} ? 1 : 0 }
package main;

our ($DBR, @LINKS, %USERS);
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::MasterAccount::links   = sub { [ @LINKS ] };
    *LJ::get_db_reader          = sub { $DBR };
    *LJ::acct_code_encode       = sub { "CODE$_[0]-$_[1]" };
    *LJ::load_userids           = sub { return { map { $_ => $USERS{$_} } grep { $USERS{$_} } @_ } };
}
# 10 has a validated address; 11's address is NOT validated; 12 has none
%USERS = (
    10 => FakeU->new(userid => 10, email => 'Ten@Example.test', validated => 1),
    11 => FakeU->new(userid => 11, email => 'eleven@example.test', validated => 0),
    12 => FakeU->new(userid => 12, email => undef, validated => 0),
    99 => FakeU->new(userid => 99, email => 'stranger@example.test', validated => 1),
);

my %data = (
    payitems => [
        # journal 10: a paid account code, used by 77
        { piid => 1, payid => 100, item => 'paidacct', qty => 6, amt => 0, token => undef, tokenid => undef, rcptid => 10, daterecv => '2026-09-01 10:00:00' },
        # journal 11: a single rename, used
        { piid => 2, payid => 101, item => 'rename', qty => 1, amt => 0, token => undef, tokenid => 500, rcptid => 11, daterecv => '2026-09-02 10:00:00' },
        # journal 11: a 5-pack ending at renid 510, one used
        { piid => 3, payid => 102, item => 'rename5', qty => 1, amt => 0, token => undef, tokenid => 510, rcptid => 11, daterecv => '2026-09-03 10:00:00' },
        # journal 12: a coupon, spent
        { piid => 4, payid => 103, item => 'coupon', qty => 1, amt => 5, token => 'CPN-ABC', tokenid => 900, rcptid => 12, daterecv => '2026-09-04 10:00:00' },
        # journal 12: an item type the per-account page does not show either
        { piid => 5, payid => 104, item => 'userpic', qty => 1, amt => 0, token => undef, tokenid => undef, rcptid => 12, daterecv => '2026-09-05 10:00:00' },
        # journal 99: NOT on the keyring
        { piid => 6, payid => 105, item => 'perm', qty => 1, amt => 0, token => undef, tokenid => undef, rcptid => 99, daterecv => '2026-09-06 10:00:00' },
        # delivered to journal 10's VALIDATED address only, rcptid 0
        { piid => 7, payid => 106, item => 'perm', qty => 1, amt => 0, token => undef, tokenid => undef, rcptid => 0, rcptemail => 'ten@example.test', daterecv => '2026-09-07 10:00:00' },
        # delivered to journal 11's UNVALIDATED address only
        { piid => 8, payid => 107, item => 'perm', qty => 1, amt => 0, token => undef, tokenid => undef, rcptid => 0, rcptemail => 'eleven@example.test', daterecv => '2026-09-08 10:00:00' },
        # delivered to a stranger's address, which no linked journal holds
        { piid => 9, payid => 108, item => 'perm', qty => 1, amt => 0, token => undef, tokenid => undef, rcptid => 0, rcptemail => 'stranger@example.test', daterecv => '2026-09-09 10:00:00' },
    ],
    acct => [
        { piid => 1, acid => 1001, auth => 'aaa', used_by => 77 },
        { piid => 6, acid => 1006, auth => 'fff', used_by => undef },
        { piid => 7, acid => 1007, auth => 'ggg', used_by => undef },
        { piid => 8, acid => 1008, auth => 'hhh', used_by => undef },
        { piid => 9, acid => 1009, auth => 'iii', used_by => undef },
    ],
    renames => [
        { payid => 101, renid => 500, token => 'tok500', fromuser => 'old', touser => 'new', rendate => '2026-09-02 12:00:00' },
        (map { { payid => 102, renid => $_, token => "tok$_", fromuser => undef, touser => undef, rendate => undef } } 506..509),
        { payid => 102, renid => 510, token => 'tok510', fromuser => 'a', touser => 'b', rendate => '2026-09-03 12:00:00' },
    ],
    coupon => [ { cpid => 900, payid => 777 } ],
    acctcode => [
        { acid => 2001, userid => 10, rcptid => undef, auth => 'x', item => undef, qty => undef },
        { acid => 2002, userid => 10, rcptid => 55, auth => 'y', item => 'perm', qty => 1 },
        { acid => 2003, userid => 11, rcptid => undef, auth => 'z', item => 'paidacct', qty => 12 },
        { acid => 2004, userid => 99, rcptid => undef, auth => 'q', item => undef, qty => undef },
    ],
);

note("paid items: every row belongs to a linked journal and names it");
{
    @LINKS = (10, 11, 12);
    $DBR = FakeDBR->new(\%data);
    $LJ::MASTER_AGGREGATE_PAGESIZE = 100;
    my $res = LJ::MasterAccount::Aggregate->paid_items(5);
    ok($res, "answered");
    is($res->{total}, 5, "five items: the paid code, the rename, the 5-pack, the coupon, and one by validated email");
    is_deeply([ sort map { $_->{userid} } @{ $res->{rows} } ], [10, 10, 11, 11, 12],
              "each row carries the journal it is attributed to");
    ok(!(grep { $_->{userid} == 99 } @{ $res->{rows} }), "a journal not on the keyring is absent");
    ok(!(grep { $_->{piid} == 5 } @{ $res->{rows} }), "an item type the per-account page hides stays hidden");
    is($res->{rows}[0]{piid}, 7, "newest delivery first, across both arms");
    my ($mail) = grep { $_->{piid} == 7 } @{ $res->{rows} };
    is($mail->{userid}, 10, "an item delivered to a validated address is attributed to that journal");
    ok($mail->{via_email}, "and marked as matched by email");
    ok(!(grep { $_->{piid} == 8 } @{ $res->{rows} }), "an item delivered to an UNVALIDATED address is absent");
    ok(!(grep { $_->{piid} == 9 } @{ $res->{rows} }), "an item delivered to a stranger's address is absent");
    is_deeply([ sort map { $_->{kind} } @{ $res->{rows} } ], [qw(acct acct coupon rename rename5)], "each row says what kind it is");

    my ($paid) = grep { $_->{piid} == 1 } @{ $res->{rows} };
    is($paid->{code}, 'CODE1001-aaa', "the account code is rendered from acid and auth");
    is($paid->{used_by}, 77, "and who used it");
    my ($rn) = grep { $_->{piid} == 2 } @{ $res->{rows} };
    is($rn->{code}, sprintf("%06x%s", 500, 'tok500'), "a rename token is renid plus token");
    is($rn->{used_rename}{from}, 'old', "with the rename it was spent on");
    my ($pack) = grep { $_->{piid} == 3 } @{ $res->{rows} };
    is(scalar @{ $pack->{sub_codes} }, 5, "a 5-pack lists its five codes");
    is(scalar(grep { $_->{used} } @{ $pack->{sub_codes} }), 1, "one of them used");
    my ($cp) = grep { $_->{piid} == 4 } @{ $res->{rows} };
    is($cp->{code}, 'CPN-ABC', "a coupon shows its token");
    like($cp->{used_note}, qr/777/, "and the payment it was spent in");
}

note("the email arm binds validated addresses only, lower-cased, and nothing else");
{
    @LINKS = (10, 11, 12);
    $DBR = FakeDBR->new(\%data);
    LJ::MasterAccount::Aggregate->paid_items(5);
    my @q = grep { /FROM payitems pi JOIN payments/ } @{ $DBR->{sql} };
    is(scalar(grep { /rcptemail/ } @q), 1, "one statement by email");
    ok(scalar(grep { /rcptid IN/ } @q) >= 1, "and the userid arm");
    my @email_binds = @{ $DBR->{binds}[ (grep { $DBR->{sql}[$_] =~ /rcptemail/ } 0..$#{ $DBR->{sql} })[0] ] };
    is_deeply(\@email_binds, ['ten@example.test'], "only the validated address, lower-cased -- not 11's unvalidated one, not 12's absent one");

    # with no validated address on the keyring the email arm is not queried at all
    local $USERS{10} = FakeU->new(userid => 10, email => 'ten@example.test', validated => 0);
    $DBR = FakeDBR->new(\%data);
    my $res = LJ::MasterAccount::Aggregate->paid_items(5);
    ok(!(grep { /rcptemail/ } @{ $DBR->{sql} }), "no validated address, no email statement");
    is($res->{total}, 4, "and only the userid-matched items remain");
}

note("the scope is the keyring's links, re-read each time");
{
    @LINKS = (10, 11, 12);
    $DBR = FakeDBR->new(\%data);
    my $before = LJ::MasterAccount::Aggregate->paid_items(5)->{total};
    @LINKS = (10, 12);                     # journal 11 unlinked
    $DBR = FakeDBR->new(\%data);
    my $after = LJ::MasterAccount::Aggregate->paid_items(5);
    is($before - $after->{total}, 2, "an unlinked journal's items disappear");
    ok(!(grep { $_->{userid} == 11 } @{ $after->{rows} }), "none of its rows remain");
}

note("a per-journal filter narrows to that journal, and only if it is on the keyring");
{
    @LINKS = (10, 11, 12);
    $DBR = FakeDBR->new(\%data);
    my $one = LJ::MasterAccount::Aggregate->paid_items(5, userid => 11);
    is($one->{total}, 2, "only journal 11's items");
    is_deeply([ map { $_->{userid} } @{ $one->{rows} } ], [11, 11], "all of them journal 11's");
    my $ten = LJ::MasterAccount::Aggregate->paid_items(5, userid => 10);
    is($ten->{total}, 2, "journal 10: its code plus the item at its validated address");

    $DBR = FakeDBR->new(\%data);
    my $out = LJ::MasterAccount::Aggregate->paid_items(5, userid => 99);
    is($out->{total}, 0, "a journal outside the keyring answers as empty");
    is(scalar @{ $DBR->{sql} }, 0, "and no query is issued for it");
}

note("the IN list is chunked");
{
    @LINKS = (10, 11, 12);
    $LJ::MASTER_AGGREGATE_IN_CHUNK = 2;
    $DBR = FakeDBR->new(\%data);
    my $res = LJ::MasterAccount::Aggregate->paid_items(5);
    my @item_q = grep { /FROM payitems pi JOIN payments.*rcptid IN/s } @{ $DBR->{sql} };
    is(scalar @item_q, 2, "three userids at a chunk of two is two statements");
    like($item_q[0], qr/IN \(\?,\?\)/, "the first carries two placeholders");
    like($item_q[1], qr/IN \(\?\)/, "the second carries one");
    is($res->{total}, 5, "and the results are merged");
    $LJ::MASTER_AGGREGATE_IN_CHUNK = 200;
}

note("pagination honours the page size and its ceiling");
{
    @LINKS = (10, 11, 12);
    $LJ::MASTER_AGGREGATE_PAGESIZE = 3;
    $DBR = FakeDBR->new(\%data);
    my $p1 = LJ::MasterAccount::Aggregate->paid_items(5, page => 1);
    is(scalar @{ $p1->{rows} }, 3, "page one holds the page size");
    is($p1->{pages}, 2, "two pages for five rows");
    my $p2 = LJ::MasterAccount::Aggregate->paid_items(5, page => 2);
    is(scalar @{ $p2->{rows} }, 2, "page two holds the remainder");
    my $pp = LJ::MasterAccount::Aggregate->paid_items(5, page => 1, per => 2);
    is(scalar @{ $pp->{rows} }, 2, "a caller may ask for a smaller page");
    is($pp->{pages}, 3, "and the page count follows");
    my $p9 = LJ::MasterAccount::Aggregate->paid_items(5, page => 9);
    is($p9->{page}, 2, "a page past the end clamps to the last");
    my $pz = LJ::MasterAccount::Aggregate->paid_items(5, page => 'zero; DROP');
    is($pz->{page}, 1, "garbage is page one");

    $LJ::MASTER_AGGREGATE_PAGESIZE = 1000;
    $LJ::MASTER_AGGREGATE_PAGESIZE_MAX = 2;
    is(LJ::MasterAccount::Aggregate::pagesize(), 2, "the ceiling wins over a larger page size");
    is(LJ::MasterAccount::Aggregate::pagesize(9999), 2, "and over anything a request asks for");
    is(LJ::MasterAccount::Aggregate::pagesize('x'), 2, "garbage falls to the default, still capped");
    $LJ::MASTER_AGGREGATE_PAGESIZE = 100;
    $LJ::MASTER_AGGREGATE_PAGESIZE_MAX = 500;
}

note("invite codes: every code belongs to a linked journal, with its type and who used it");
{
    @LINKS = (10, 11, 12);
    $DBR = FakeDBR->new(\%data);
    my $res = LJ::MasterAccount::Aggregate->invite_codes(5);
    is($res->{total}, 3, "three codes across the keyring");
    ok(!(grep { $_->{userid} == 99 } @{ $res->{rows} }), "a journal not on the keyring is absent");
    is_deeply([ map { $_->{userid} } @{ $res->{rows} } ], [10, 10, 11], "journals in keyring order");
    my ($free) = grep { $_->{acid} == 2001 } @{ $res->{rows} };
    is($free->{type}, 'Free Patient', "a code with no paid item is a free one");
    ok(!$free->{used}, "unused");
    my ($perm) = grep { $_->{acid} == 2002 } @{ $res->{rows} };
    is($perm->{type}, 'Permanently Insane', "a perm code says so");
    is($perm->{used_by}, 55, "and names who used it");
    my ($paid) = grep { $_->{acid} == 2003 } @{ $res->{rows} };
    like($paid->{type}, qr/12 Months/, "a paid code carries its months");
    is($free->{code}, 'CODE2001-x', "codes are rendered from acid and auth");

    my ($q) = grep { /FROM acctcode ac/ } @{ $DBR->{sql} };
    like($q, qr/LEFT JOIN acctpayitem/, "one join, not a lookup per code");
    is(scalar(grep { /FROM acctcode/ } @{ $DBR->{sql} }), 1, "one statement for the whole set");
}

note("unused only: used rows drop out, and a 5-pack keeps just its unused codes");
{
    @LINKS = (10, 11, 12);
    $DBR = FakeDBR->new(\%data);
    my $res = LJ::MasterAccount::Aggregate->paid_items(5, unused => 1);
    # fixture: piid 1 used (by 77), piid 2 rename used, piid 4 coupon spent,
    # piid 7 unused, piid 3 pack with one of five used
    is_deeply([ sort { $a <=> $b } map { $_->{piid} } @{ $res->{rows} } ], [3, 7], "only the unused paid code and the pack remain");
    my ($pack) = grep { $_->{piid} == 3 } @{ $res->{rows} };
    is(scalar @{ $pack->{sub_codes} }, 4, "the pack shows only its four unused codes");
    ok(!(grep { $_->{used} } @{ $pack->{sub_codes} }), "and none of them is used");

    $DBR = FakeDBR->new(\%data);
    my $inv = LJ::MasterAccount::Aggregate->invite_codes(5, unused => 1);
    is_deeply([ sort { $a <=> $b } map { $_->{acid} } @{ $inv->{rows} } ], [2001, 2003], "the used invite code is gone");

    $DBR = FakeDBR->new(\%data);
    my $all = LJ::MasterAccount::Aggregate->paid_items(5);
    is($all->{total}, 5, "without the filter everything is back");
}

note("the page run offers the ends and a window around the current page");
{
    my $run = sub { join " ", map { defined $_ ? $_ : "..." } LJ::MasterAccount::Aggregate->page_run(@_) };
    is($run->(1, 23),  "1 2 3 ... 22 23",          "page 1 of 23");
    is($run->(11, 23), "1 2 3 ... 10 11 12 ... 22 23", "the middle");
    is($run->(23, 23), "1 2 3 ... 22 23",          "the last page");
    is($run->(2, 3),   "1 2 3",                    "no gaps when there is nothing to skip");
    is($run->(1, 1),   "1",                        "one page");
}

note("nothing is written");
{
    @LINKS = (10, 11, 12);
    $DBR = FakeDBR->new(\%data);
    LJ::MasterAccount::Aggregate->paid_items(5);
    LJ::MasterAccount::Aggregate->invite_codes(5);
    unlike($_, qr/^\s*(INSERT|UPDATE|DELETE|REPLACE)/i, "read only: $_") for @{ $DBR->{sql} };
}

note("with the feature off, nothing is read");
{
    no warnings 'redefine';
    local *LJ::MasterAccount::enabled = sub { 0 };
    @LINKS = (10);
    $DBR = FakeDBR->new(\%data);
    ok(!LJ::MasterAccount::Aggregate->paid_items(5), "paid items refuse");
    ok(!LJ::MasterAccount::Aggregate->invite_codes(5), "invite codes refuse");
    is(scalar @{ $DBR->{sql} }, 0, "and no query ran");
}

1;
