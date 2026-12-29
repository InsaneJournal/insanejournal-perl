# -*-perl-*-
#
# The order a keyring's journals are listed in: newest added first (the
# default, and the order links() keeps) or alphabetical by username. Someone
# with dozens of roleplay journals cannot find one in a list sorted by when it
# was added. Applied where the lists are built, so the keyring page, the strip's
# switcher and the full-page switcher all agree, with pinned journals still on
# top of the switcher.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Appearance;

sub slurp { my $f = shift; local $/; open my $fh, "<", "$repo/$f" or die "$f: $!"; return <$fh>; }

my $A = 'LJ::MasterAccount::Appearance';
our ($ENABLED, %MC, $DBVAL, $DBERR, @DID) = (1);
{
    package FakeDBH;
    sub new { bless {}, shift }
    sub selectrow_array { return $main::DBVAL }
    sub do { shift; push @main::DID, [@_]; 1 }
    sub err { $main::DBERR }
    package FakeU;
    sub new { my ($c, $id, $n) = @_; bless { userid => $id, user => $n }, $c }
    sub user { $_[0]{user} }
    sub name_raw { "Name of $_[0]{user}" }
}
# newest linked first, as links() returns them
my %U = (5 => FakeU->new(5, 'zephyr'), 4 => FakeU->new(4, 'Alder'),
         3 => FakeU->new(3, 'moth'),   2 => FakeU->new(2, 'brook'), 1 => FakeU->new(1, 'cinder'));
our @HOT = ();
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled         = sub { $ENABLED };
    *LJ::MasterAccount::memcache_prefix = sub { $ENABLED ? 'ma' : undef };
    *LJ::MasterAccount::_db             = sub { FakeDBH->new };
    *LJ::MemCache::get    = sub { $MC{$_[0]} };
    *LJ::MemCache::set    = sub { $MC{$_[0]} = $_[1]; 1 };
    *LJ::MasterAccount::links   = sub { [ 5, 4, 3, 2, 1 ] };
    *LJ::MasterAccount::hotlist = sub { [ @HOT ] };
    *LJ::load_userids = sub { +{ map { $_ => $U{$_} } @_ } };
}

note("the setting");
{
    ok($A->valid_order($_), "a choice: $_") for qw(recent alpha);
    ok(!$A->valid_order($_), "not a choice: " . (defined $_ ? "'$_'" : 'undef'))
        for (undef, '', 'newest', 'ALPHA', "alpha'");
    local (%MC, @DID); local $DBVAL = undef; local $DBERR = 0;
    is($A->order_for(7), 'recent', "never chosen: newest first, so nobody's lists change unasked");
    ok(!$A->set_order(7, 'random'), "saving something that is not a choice is refused");
    is(scalar @DID, 0, "and writes nothing");
    ok($A->set_order(7, 'alpha'), "a real choice is saved");
    like($DID[0][0], qr/^UPDATE master_account SET journal_order=\? WHERE masterid=\?$/, "to the keyring's row");
    is($A->order_for(7), 'alpha', "and read back from the cache straight away");
}
{
    local (%MC, @DID); local $DBVAL = 'alpha'; local $DBERR = 1;
    is($A->order_for(7), 'recent', "a failed read falls back to newest first");
    ok(!exists $MC{'ma:journalorder:7'}, "and is not cached, so it recovers");
}

note("the lists");
{
    local %MC = ('ma:journalorder:7' => 'recent');
    is_deeply([ map { $_->user } @{ LJ::MasterAccount->linked_users(7) } ],
              [ qw(zephyr Alder moth brook cinder) ], "newest first: the order the links come in");
    local $MC{'ma:journalorder:7'} = 'alpha';
    is_deeply([ map { $_->user } @{ LJ::MasterAccount->linked_users(7) } ],
              [ qw(Alder brook cinder moth zephyr) ], "alphabetical, ignoring case");
}
{
    local %MC = ('ma:journalorder:7' => 'alpha');
    local @HOT = (3, 5);
    my $e = LJ::MasterAccount->switcher_entries(7);
    is_deeply([ map { $_->{user} } @$e ], [ qw(moth zephyr Alder brook cinder) ],
              "the switcher: pinned first, then the rest, each group alphabetical");
    is_deeply([ map { $_->{hot} } @$e ], [ 1, 1, 0, 0, 0 ], "and the pins are still marked");
    local $MC{'ma:journalorder:7'} = 'recent';
    is_deeply([ map { $_->{user} } @{ LJ::MasterAccount->switcher_entries(7) } ],
              [ qw(zephyr moth Alder brook cinder) ], "newest first keeps the order it always had");
}

note("the keyring page");
{
    my $page = slurp("htdocs/keyring/index.bml");
    my ($post) = $page =~ /(if \(LJ::did_post\(\) && \(\$POST\{action\} \|\| ''\) eq 'journal_order'\) \{.*?\n    \})/s;
    ok($post, "found the save handler");
    my $check = index($post // '', 'check_form_auth(');
    my $save  = index($post // '', 'set_order(');
    ok($check >= 0 && $save > $check, "the keyring's form token is checked before anything is saved");
    like($post // '', qr/target => 'journal_order'/, "a token for this form, not another");
    like($post // '', qr/BML::redirect\(/, "and it goes back to a GET");
    like($page, qr/form_auth\(session => \$sess, target => 'journal_order',\s*uri => '\/keyring\/index\.bml'\)/,
         "the form carries that token");
    ok(index($page, "'.custom.order.intro'") > index($page, "'.custom.head'"),
       "it sits under Customization");
    my $text = slurp("htdocs/keyring/index.bml.text");
    like($text, qr/^\.custom\.order\.$_=\S/m, "a string for .custom.order.$_") for qw(intro recent alpha saved);
}

note("the column");
{
    my $schema = slurp("bin/upgrading/update-db-general.pl");
    my ($table) = $schema =~ /(CREATE TABLE master_account \(.*?\n\))/s;
    like($table, qr/\n  journal_order VARCHAR\(10\),/, "new installs get it");
    like($schema, qr/column_type\("master_account", "journal_order"\).*?ADD journal_order VARCHAR\(10\)/s,
         "existing ones get it added, once");
}
