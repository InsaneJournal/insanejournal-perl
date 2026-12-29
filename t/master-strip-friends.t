# -*-perl-*-
#
# The strip links to the signed-in journal's friends page. It has to be the
# journal the menu shows -- the remote, not the keyring's first or newest
# journal -- it has to leave the frame rather than load inside a strip one
# line tall, and it has to be absent when no journal is signed in.
#
# There is no way to render a BML page here, so this reads the source.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }

sub slurp { my $f = shift; local $/; open my $fh, "<", "$repo/$f" or die "$f: $!"; return <$fh>; }

my $src = slurp("htdocs/keyring/strip.bml");
my ($block) = $src =~ /(if \(\$remote\) \{\n[^}]*?\$t->\('friends'\)[^}]*?\n    \})/s;
ok($block, "the friends link is built inside an if (\$remote) block");
like($block // '', qr/\$remote->journal_base \. "\/friends\/"/,
     "it points at the signed-in journal's own friends page");
like($block // '', qr/LJ::ehtml\(\$remote->journal_base/, "the address is escaped");
like($block // '', qr/target='_top'/, "it opens in the page, not inside the strip");

my $menu    = index($src, "</select>");
my $friends = index($src, "\$t->('friends')");
my $keyring = index($src, "\$t->('keyring')");
ok($menu >= 0 && $friends > $menu && $keyring > $friends,
   "it sits after the journal menu and before the keyring link");

my $text = slurp("htdocs/keyring/strip.bml.text");
like($text, qr/^\.friends=\S/m, "the label has a string");
