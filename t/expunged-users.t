# -*-perl-*-
#
# The purged usernames list: which names it offers and how its filters
# become SQL. What this pins: every query keeps only names whose holder is
# still purged under that name (so claimed and restored parked names drop
# off), ex_ names never show, filters bind their values, and "contains"
# can't smuggle in LIKE wildcards.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::ExpungedUsers;

package FakeDBR;
sub new { bless { rows => $_[1] || [], err => 0 }, $_[0] }
sub err { $_[0]{err} }
sub errstr { $_[0]{errstr} || '' }
sub selectall_arrayref {
    my ($s, $sql, undef, @b) = @_;
    $s->{sql} = $sql; $s->{bind} = [ @b ];
    if ($s->{fail}) { $s->{err} = 1; $s->{errstr} = $s->{fail}; return undef }
    return [ @{ $s->{rows} } ];
}

package main;

my $DBR;
{
    no warnings qw(redefine once);
    *LJ::get_db_reader = sub { $DBR };
    *LJ::MemCache::get = sub { undef };
    *LJ::MemCache::set = sub { 1 };
    *LJ::canonical_username = sub { my $u = lc shift; $u =~ /^\w{1,15}$/ ? $u : '' };
}
my $E = 'LJ::ExpungedUsers';

my ($w, @b) = $E->filter_sql;
is($w, "e.user NOT LIKE 'ex\\_%'", 'no filters: only ex_ names are left out');

($w, @b) = $E->filter_sql(letter => 'T', plain => 1, maxlen => 5, contains => 'a_b%');
like($w, qr/e\.user LIKE \?/, 'starting letter is a bound LIKE');
like($w, qr/REGEXP '\^\[a-z\]\+\$'/, 'letters only');
like($w, qr/CHAR_LENGTH\(e\.user\) <= \?/, 'length limit');
is_deeply(\@b, [ 't%', 5, '%a\\_b%' ], 'binds: lowercased letter, length, escaped underscore, % stripped');

($w) = $E->filter_sql(letter => '0');
like($w, qr/REGEXP '\^\[0-9\]'/, "'0' means any digit");
($w, @b) = $E->filter_sql(letter => 'ab', maxlen => 'x');
is_deeply(\@b, [], 'bad letter and length are ignored');

$DBR = FakeDBR->new([ map { [ "name$_", 1000 - $_ ] } 1..4 ]);
my ($rows, $more) = $E->search(limit => 3, page => 2, sort => 'az', letter => 'n');
like($DBR->{sql}, qr/^SET STATEMENT max_statement_time=\d+ FOR SELECT/, 'list query has a time limit');
like($DBR->{sql}, qr/JOIN user u ON u\.userid=e\.userid AND u\.user=e\.user AND u\.statusvis='X'/,
     'only names still purged under that name are listed');
like($DBR->{sql}, qr/ORDER BY e\.user LIMIT 4 OFFSET 3/, 'A-Z, one extra row to see a next page, page 2 offset');
is(scalar @$rows, 3, 'page trimmed to the limit');
ok($more, 'and a next page is flagged');

$E->search(sort => 'bogus; DROP');
like($DBR->{sql}, qr/ORDER BY e\.expunge_time DESC, e\.user /, 'unknown sort falls back to most recent');

$DBR = FakeDBR->new; $DBR->{fail} = 'Query execution was interrupted (max_statement_time exceeded)';
ok(!eval { $E->search; 1 } && $@ =~ /^too slow/, 'a timed-out search says so');

{
    my %mc;
    no warnings 'redefine';
    local *LJ::MemCache::get = sub { $mc{ $_[0] } };
    local *LJ::MemCache::set = sub { $mc{ $_[0] } = $_[1]; 1 };
    $DBR = FakeDBR->new([ [ 'cached', 1 ] ]);
    $E->search(letter => 'q');
    $DBR = FakeDBR->new([ [ 'fresh', 1 ] ]);
    my ($r) = $E->search(letter => 'q');
    is($r->[0][0], 'cached', 'a repeated search is served from cache');
    ok(!$DBR->{sql}, 'without touching the database');
    $DBR = FakeDBR->new; $DBR->{fail} = 'max_statement_time exceeded';
    eval { $E->search(maxlen => 3, plain => 1) };
    $DBR = FakeDBR->new;
    ok(!eval { $E->search(maxlen => 3, plain => 1); 1 } && !$DBR->{sql},
       'a timed-out search is remembered, not re-run');
}

$DBR = FakeDBR->new([ [ 'recent1', 5 ] ]);
my @r = $E->load_recent(within => 86400, limit => 21);
like($DBR->{sql}, qr/statusvis='X'.*ORDER BY e\.expunge_time DESC LIMIT 21/s, 'recent list is newest first and still purged');
is($r[0][0], 'recent1', 'rows are [ name, time ]');

$DBR = FakeDBR->new;
$E->fuzzy_load_user('foo_b');
is_deeply($DBR->{bind}, [ 'foo\\_b%' ], 'similar-name search escapes underscores');

# the widget's query-string handling (LJ::Widget needs the whole site, so stub it)
{
    no warnings 'once';
    $INC{'LJ/Widget.pm'} = 1; @LJ::Widget::ISA = ();
    $INC{'Class/Autouse.pm'} = 1; *Class::Autouse::import = sub {};
    *LJ::eurl = sub { my $s = shift; $s =~ s/([^\w])/sprintf("%%%02X", ord $1)/ge; $s };
}
require LJ::Widget::ExpungedUsers;
my $W = 'LJ::Widget::ExpungedUsers';
my %f = $W->clean_filters({ letter => '0', plain => 'on', maxlen => 7, contains => 'A-b%', sort => 'az',
                            page => 9999, user => 'Bob!' });
is($f{letter}, '0', 'digit filter survives cleaning');
is($f{maxlen}, 0, 'only offered lengths are accepted');
is($f{contains}, 'ab', 'contains keeps username characters only');
is($f{page}, 1, 'absurd page numbers reset');
is($f{user}, 'bob', 'username check is cleaned');
is($W->query_string(%f, page => 2), '?letter=0&plain=1&contains=ab&sort=az&page=2',
   'paging links keep every filter, including the digit filter');
is($W->query_string($W->clean_filters({})), '', 'defaults need no query string');
