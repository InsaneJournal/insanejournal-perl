# -*-perl-*-
#
# go.bml is the prev/next-entry redirector every entry page links to. A purged
# journal keeps its user row but loses its cluster (clusterid 0), so looking
# up a neighbouring entry found no database handle and the page died halfway
# through rendering. Crawlers replay prev/next links to journals purged years
# ago, so this path is hit daily.
#
# The page's code block is compiled here the way BML compiles it and run
# against stubs, so what is checked is what the page does, not what its
# source happens to look like.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }
require "$repo/cgi-bin/LJ/User.pm";
require "$repo/cgi-bin/LJ/Entry.pm";

package FakeDBH;
sub new { my ($class, @rows) = @_; return bless { rows => [ @rows ] }, $class }
sub selectrow_array {
    my $self = shift;
    my $row = shift @{ $self->{rows} } || [];
    return wantarray ? @$row : $row->[0];
}

# Every string comes back as its own key, so the test can tell which message
# the page chose without depending on its English wording.
package EchoML;
sub TIEHASH { return bless {}, shift }
sub FETCH   { return $_[1] }
sub EXISTS  { return 1 }

package main;

our (%USERS, @READER_FOR, %ROWS, $STATUS, $REDIRECT);
{
    no warnings 'once', 'redefine';
    *LJ::load_user          = sub { return $USERS{ $_[0] } };
    *LJ::journal_base       = sub { return "https://$_[0]{user}.insanejournal.com" };
    *LJ::get_cluster_reader = sub {
        my $u = shift;
        push @READER_FOR, $u->{user};
        return undef unless $u->{clusterid};
        return FakeDBH->new(@{ $ROWS{ $u->{user} } || [] });
    };
    *BML::set_status = sub { $STATUS = $_[0] };
    *BML::redirect   = sub { $REDIRECT = $_[0]; return "" };
}
tie %BML::ML, 'EchoML';

my $page = do { local (@ARGV, $/) = ("$repo/htdocs/go.bml"); <> };
my ($code) = $page =~ /<\?_code(.*?)_code\?>/s;
ok($code, "go.bml has a code block") or BAIL_OUT("nothing to run");

eval join('',
    "package GoBML; no strict;",
    "use vars qw(%ML %COOKIE %POST %GET %FORM);",
    "*ML = *BML::ML; *GET = *BMLCodeBlock::GET; *POST = *BMLCodeBlock::POST;",
    "sub handler {", $code, "\n}",
    "1;") or BAIL_OUT("go.bml does not compile: $@");

sub go {
    my %get = @_;
    %BMLCodeBlock::GET  = %get;
    %BMLCodeBlock::POST = ();
    ($STATUS, $REDIRECT, @READER_FOR) = ();
    my $died = eval { GoBML::handler(); 1 } ? '' : $@;
    no warnings 'once';
    return { died => $died, status => $STATUS, redirect => $REDIRECT,
             title => $GoBML::title, body => $GoBML::body };
}

sub user { return bless { journaltype => 'P', statusvis => 'V', @_ }, 'LJ::User' }

%USERS = (
    purged  => user(user => 'purged',  userid => 4182472, clusterid => 0, statusvis => 'X', journaltype => 'C'),
    nocluster => user(user => 'nocluster', userid => 11, clusterid => 0),
    alive   => user(user => 'alive',   userid => 12, clusterid => 4),
    outage  => user(user => 'outage',  userid => 13, clusterid => 3),
);

note("a purged journal answers like the journal itself instead of dying");
foreach my $dir (qw(next prev)) {
    my $r = go(journal => 'purged', itemid => 758136, dir => $dir);
    is($r->{died}, '', "dir=$dir does not die");
    is($r->{status}, 410, "dir=$dir is 410 Gone, as the journal's own pages are");
    is($r->{title}, 'error.purged.title', "dir=$dir says the journal was purged");
    like($r->{body}, qr/error\.purged\.text/, "dir=$dir explains it");
    is($r->{redirect}, undef, "dir=$dir redirects nowhere");
    is_deeply(\@READER_FOR, [], "dir=$dir never looks for the journal's cluster");
}

note("a journal with no cluster is purged whatever its status says");
{
    my $r = go(journal => 'nocluster', itemid => 2560, dir => 'next');
    is($r->{status}, 410, "clusterid 0 alone is enough");
    is_deeply(\@READER_FOR, [], "and its cluster is never looked for");
}

note("live journals navigate as before");
{
    local $ROWS{alive} = [ [1000], [5, 42] ];
    my $r = go(journal => 'alive', itemid => 1024, dir => 'next');
    is($r->{redirect}, "https://alive.insanejournal.com/1322.html", "the next entry is redirected to");
    is($r->{status}, undef, "with no error status");

    local $ROWS{alive} = [ [1000] ];
    $r = go(journal => 'alive', itemid => 1024, dir => 'prev');
    is($r->{redirect}, undef, "the first entry has nowhere to go");
    is($r->{title}, '.error.noentrytitle', "so the page says there is no entry");
    is($r->{body}, '.error.noentry.prev', "in that direction");
    is($r->{status}, undef, "which is not an error status");
}

note("an unknown journal is unchanged");
{
    my $r = go(journal => 'nobody', itemid => 1024, dir => 'next');
    is($r->{body}, '.error.usernotfound', "user not found");
    is($r->{status}, undef, "with the status it always had");
}

note("the lookup itself survives a cluster with no reader");
{
    # get_cluster_reader returns undef when every handle for a cluster is
    # down; that is a missing neighbour, not a reason to take the page with it.
    no warnings 'redefine';
    local *LJ::get_cluster_reader = sub { return undef };
    my $u = $USERS{outage};
    foreach my $sub (qw(get_itemid_after2 get_itemid_before2)) {
        my $got = eval { no strict 'refs'; &{"LJ::$sub"}($u, 5) };
        is($@, '', "$sub does not die");
        is($got, 0, "$sub reports no neighbouring entry");
    }
}
