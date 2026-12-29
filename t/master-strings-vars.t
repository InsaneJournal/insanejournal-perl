# -*-perl-*-
#
# A string with [[placeholders]] has to go through BML::ml, which fills them
# in. Read raw with $ML{'.key'} it reaches the page as literal "[[journal]]",
# and nothing fails -- it just looks broken to whoever reads it. Cheap to
# check for mechanically, easy to reintroduce by hand.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }

my @pages = (glob("$repo/htdocs/keyring/*.bml"),
             map { "$repo/htdocs/$_" } qw(rename/use.bml create.bml admin/keyring.bml lostinfo.bml));

my $checked = 0;
foreach my $bml (sort @pages) {
    my $txt = "$bml.text";
    next unless -e $txt;
    my %str;
    open my $tfh, "<", $txt or die "$txt: $!";
    while (my $line = <$tfh>) {
        chomp $line;
        $str{$1} = $2 if $line =~ /^(\.[\w.]+)=(.*)$/;
    }
    close $tfh;

    open my $bfh, "<", $bml or die "$bml: $!";
    my $n = 0;
    while (my $line = <$bfh>) {
        $n++;
        while ($line =~ /\$ML\{'(\.[\w.]+)'\}/g) {
            my $key = $1;
            next unless defined $str{$key} && $str{$key} =~ /\[\[\w+\]\]/;
            (my $short = $bml) =~ s{^\Q$repo\E/}{};
            fail("$short:$n reads $key raw, but it has placeholders -- use BML::ml");
        }
    }
    close $bfh;
    $checked++;
}
cmp_ok($checked, '>=', 20, "checked the keyring pages and the pages that host keyring flows");
pass("no raw lookup of a string with placeholders");

1;
