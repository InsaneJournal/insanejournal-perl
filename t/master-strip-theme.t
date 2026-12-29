# -*-perl-*-
#
# The keyring strip's colour presets. The strip carries text, a menu and a
# button, so every preset is a set of colours that must all stay readable
# together. This computes WCAG contrast for every pair that matters, so a
# preset added or tweaked later cannot ship unreadable -- 4.5:1 for anything
# that is text, 3:1 for the outlines and underlines that mark out controls and
# links (WCAG 1.4.3 and 1.4.11).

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
my %T = %LJ::MasterAccount::Appearance::THEMES;

sub lum {
    my ($r, $g, $b) = map { hex($_) / 255 } (shift =~ /^#(..)(..)(..)$/);
    my $f = sub { my $c = shift; $c <= 0.03928 ? $c / 12.92 : (($c + 0.055) / 1.055) ** 2.4 };
    return 0.2126 * $f->($r) + 0.7152 * $f->($g) + 0.0722 * $f->($b);
}
sub contrast {
    my ($x, $y) = sort { $b <=> $a } (lum(shift), lum(shift));
    return ($x + 0.05) / ($y + 0.05);
}

note("the set");
{
    is_deeply([ $A->choices ],
              [ qw(auto black charcoal navy forest plum burgundy lightgrey white sky sand) ],
              "follow-the-device and the ten presets, in the order offered");
    is($LJ::MasterAccount::Appearance::DEFAULT, 'black', "black is the default");
    is_deeply([ sort keys %T ], [ sort @LJ::MasterAccount::Appearance::ORDER ],
              "every preset is offered and every offered preset exists");
    ok($T{$_}, "auto switches to a real preset: $_")
        for values %LJ::MasterAccount::Appearance::AUTO;
    ok(!$A->valid($_), "not a choice: " . (defined $_ ? "'$_'" : 'undef'))
        for (undef, '', 'red', 'BLACK', "black'", '<script>');
}

note("every preset is readable");
foreach my $name (@LJ::MasterAccount::Appearance::ORDER) {
    my $t = $T{$name};
    is_deeply([ sort keys %$t ], [ sort qw(bg fg muted line ctl border hover scheme) ],
              "$name: every colour is set");
    like($t->{$_}, qr/^#[0-9a-f]{6}$/, "$name: $_ is a plain hex colour")
        for grep { $_ ne 'scheme' } keys %$t;
    like($t->{scheme}, qr/^(light|dark)$/, "$name: says whether it is light or dark");

    my @text = ([ fg => 'bg', 'text on the strip' ], [ muted => 'bg', 'the label' ],
                [ fg => 'ctl', 'text on the menu and button' ],
                [ fg => 'hover', 'text on the button under the pointer' ]);
    my @ui   = ([ border => 'bg', 'the outline of the menu and button' ],
                [ line => 'bg', 'separators and link underlines' ]);
    foreach my $p (@text) {
        my $c = contrast($t->{ $p->[0] }, $t->{ $p->[1] });
        cmp_ok($c, '>=', 4.5, sprintf("%s: %s %.1f:1", $name, $p->[2], $c));
    }
    foreach my $p (@ui) {
        my $c = contrast($t->{ $p->[0] }, $t->{ $p->[1] });
        cmp_ok($c, '>=', 3, sprintf("%s: %s %.1f:1", $name, $p->[2], $c));
    }
    my $dark = lum($t->{bg}) < lum($t->{fg});
    is($t->{scheme}, $dark ? 'dark' : 'light', "$name: scheme matches its background");
}

note("the CSS is only ever built from the table");
{
    my %known = map { $_ => 1 } map { grep { /^#/ } values %$_ } values %T;
    foreach my $choice ($A->choices) {
        my $css = $A->css($choice);
        my @hex = $css =~ /(#[0-9a-fA-F]{3,8})\b/g;
        ok(@hex, "$choice: has colours");
        is_deeply([ grep { !$known{$_} } @hex ], [], "$choice: every colour is from the table");
        unlike($css, qr/[<>"'\\]/, "$choice: nothing that could leave a style element");
    }
    is($A->css('nonsense'), $A->css('black'), "an unknown choice gets the default");
    is($A->css(undef), $A->css('black'), "so does none at all");
    like($A->css('navy'), qr/color-scheme:dark/, "a dark preset asks for dark native controls");
    like($A->css('sand'), qr/color-scheme:light/, "a light one for light");
    my $auto = $A->css('auto');
    like($auto, qr/^:root\{color-scheme:light dark\}/, "auto lets the browser use either");
    like($auto, qr/^:root\{color-scheme:light dark\}body\{background:#000000/,
         "auto is black by default");
    like($auto, qr/\@media \(prefers-color-scheme: light\)\{body\{background:#ffffff/,
         "and white where the device asks for light");
}

note("reading and saving a keyring's choice");
our ($ENABLED, %MC, $DBVAL, $DBERR, @DID) = (1);
{
    package FakeDBH;
    sub new { bless {}, shift }
    sub selectrow_array { return $main::DBVAL }
    sub do { shift; push @main::DID, [@_]; 1 }
    sub err { $main::DBERR }
}
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled         = sub { $ENABLED };
    *LJ::MasterAccount::memcache_prefix = sub { $ENABLED ? 'ma' : undef };
    *LJ::MasterAccount::_db             = sub { FakeDBH->new };
    *LJ::MemCache::get    = sub { $MC{$_[0]} };
    *LJ::MemCache::set    = sub { $MC{$_[0]} = $_[1]; 1 };
}
{
    local (%MC, $DBERR, @DID); local $DBVAL = 'plum';
    is($A->theme_for(7), 'plum', "the stored choice");
    is($MC{'ma:striptheme:7'}, 'plum', "and it is cached");
    local $DBVAL = 'navy';
    is($A->theme_for(7), 'plum', "the cache answers next time");
}
{
    local (%MC, @DID); local $DBVAL = undef; local $DBERR = 0;
    is($A->theme_for(7), 'black', "never chosen: the default");
}
{
    local (%MC, @DID); local $DBVAL = 'sand'; local $DBERR = 1;
    is($A->theme_for(7), 'black', "a failed read falls back to the default");
    ok(!exists $MC{'ma:striptheme:7'}, "and is not cached, so it recovers once the read works");
}
{
    local (%MC, @DID); local $DBVAL = 'neon'; local $DBERR = 0;
    is($A->theme_for(7), 'black', "a stored value that is not a preset is not used");
    local $MC{'ma:striptheme:7'} = 'neon';
    is($A->theme_for(7), 'black', "nor a cached one");
}
{
    local (%MC, @DID, $DBERR);
    ok(!$A->set_theme(7, 'neon'), "saving something that is not a choice is refused");
    is(scalar @DID, 0, "and writes nothing");
    ok($A->set_theme(7, 'forest'), "a real choice is saved");
    like($DID[0][0], qr/^UPDATE master_account SET strip_theme=\? WHERE masterid=\?$/, "to the keyring's row");
    is_deeply([ @{ $DID[0] }[2, 3] ], [ 'forest', 7 ], "with the choice and the keyring");
    is($MC{'ma:striptheme:7'}, 'forest', "and the strip sees it straight away");
}

note("the strip and the page use it");
{
    my $strip = slurp("htdocs/keyring/strip.bml");
    is(scalar(() = $strip =~ /#[0-9a-fA-F]{3,6}\b/g), 0, "the strip hard-codes no colours of its own");
    like($strip, qr/LJ::MasterAccount::Appearance->css\(\$theme\)/, "it takes them from the presets");
    like($strip, qr/\$doc->\(\$body \. \$tell_parent,\s*LJ::MasterAccount::Appearance->theme_for\(\$sess->\{masterid\}\)\)/,
         "chosen by the signed-in keyring");

    my $page = slurp("htdocs/keyring/index.bml");
    my ($post) = $page =~ /(if \(LJ::did_post\(\) && \(\$POST\{action\} \|\| ''\) eq 'strip_theme'\) \{.*?\n    \})/s;
    ok($post, "found the save handler");
    my $check = index($post // '', 'check_form_auth(');
    my $save  = index($post // '', 'set_theme(');
    ok($check >= 0 && $save > $check, "the keyring's form token is checked before anything is saved");
    like($post // '', qr/target => 'strip_theme'/, "a token for this form, not another");
    like($post // '', qr/BML::redirect\(/, "and it goes back to a GET");
    like($page, qr/form_auth\(session => \$sess, target => 'strip_theme',\s*uri => '\/keyring\/index\.bml'\)/,
         "the form carries that token");
    my $custom = index($page, "'.custom.head'");
    my $last   = index($page, "'.deletelink'");
    ok($custom > $last, "the section sits at the bottom of the page");

    my $text = slurp("htdocs/keyring/index.bml.text");
    like($text, qr/^\.custom\.theme\.\Q$_\E=\S/m, "a name for $_") for $A->choices;
}

note("the column");
{
    my $schema = slurp("bin/upgrading/update-db-general.pl");
    my ($table) = $schema =~ /(CREATE TABLE master_account \(.*?\n\))/s;
    like($table, qr/\n  strip_theme  VARCHAR\(20\),/, "new installs get it");
    like($schema, qr/column_type\("master_account", "strip_theme"\).*?ADD strip_theme VARCHAR\(20\)/s,
         "existing ones get it added, once");
}
