# -*-perl-*-
#
# developer/embedding.bml shows example code for putting a journal on another
# site, with the signed-in user's name filled into the examples.  It looked
# that user up with a function that no longer exists, so every method page
# died and only the introduction worked.
#
# The page's code block is compiled here the way BML compiles it and run for
# every method group the introduction links to, signed in and signed out.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }
require "$repo/cgi-bin/Apache/BML.pm";
require "$repo/cgi-bin/LJ/User.pm";
require "$repo/cgi-bin/ljtextutil.pl";

our $REMOTE;
{
    no warnings 'once', 'redefine';
    *LJ::get_remote = sub { return $REMOTE };
}

my $page = do { local (@ARGV, $/) = ("$repo/htdocs/developer/embedding.bml"); <> };
my ($code) = $page =~ /<\?_code(.*?)_code\?>/s;
ok($code, "embedding.bml has a code block") or BAIL_OUT("nothing to run");

eval join('',
    "package EmbeddingBML; no strict;",
    "use vars qw(%ML %COOKIE %POST %GET %FORM);",
    "*GET = *BMLCodeBlock::GET; *POST = *BMLCodeBlock::POST; *FORM = *BMLCodeBlock::FORM;",
    "sub handler {", $code, "\n}",
    "1;") or BAIL_OUT("embedding.bml does not compile: $@");

sub view {
    my ($remote, %get) = @_;
    local $REMOTE = $remote;
    %BMLCodeBlock::GET = %BMLCodeBlock::FORM = %get;
    my $died = eval { EmbeddingBML::handler(); 1 } ? '' : $@;
    no warnings 'once';
    return { died => $died, title => $EmbeddingBML::title, body => $EmbeddingBML::body };
}

my $someone = bless { user => 'exampleuser', userid => 42 }, 'LJ::User';

note("the introduction lists the method groups");
my $intro = view(undef);
is($intro->{died}, '', "introduction does not die");
my @groups = $intro->{body} =~ /embedding\.bml\?method=(\w+)/g;
my %seen;
@groups = grep { !$seen{$_}++ } @groups;
cmp_ok(scalar @groups, '>=', 10, "introduction links every method group");
ok($seen{all}, "and the page showing them all");

note("every method page renders, signed out and signed in");
foreach my $group (@groups) {
    my $out = view(undef, method => $group);
    is($out->{died}, '', "method=$group signed out does not die");
    like($out->{title}, qr/^Embedding InsaneJournal - \S/, "method=$group has its own title");
    unlike($out->{body}, qr/\[\[username\]\]/, "method=$group leaves no placeholder behind");

    my $in = view($someone, method => $group);
    is($in->{died}, '', "method=$group signed in does not die");
    unlike($in->{body}, qr/<var>username<\/var>/, "method=$group signed in never asks for a username");
}

note("examples carry the signed-in user's name, or a placeholder for visitors");
{
    my $out = view($someone, method => 'all');
    like($out->{body}, qr/exampleuser/, "signed in: the user's own name is in the examples");

    $out = view(undef, method => 'all');
    like($out->{body}, qr/<var>username<\/var>/, "signed out: examples say where the username goes");
    unlike($out->{body}, qr/exampleuser/, "signed out: nobody else's name leaks in");
}

note("an unknown method shows the introduction rather than an empty page");
{
    my $out = view(undef, method => 'nosuchmethod');
    is($out->{died}, '', "unknown method does not die");
    like($out->{body}, qr/embedding\.bml\?method=all/, "it gets the introduction");
}
