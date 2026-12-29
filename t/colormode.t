# -*-perl-*-
#
# Site color modes (dark, deuteranopia, protanopia) for Dramatic,
# Monodramatic and Worksafe.
#
# The palettes are plain CSS custom properties, so the browser reports none
# of the ways they can break: a token one palette forgets to set silently
# turns its declarations invalid, and a color pair that drops below WCAG AA
# looks fine to the person editing it. Both are checked here, along with
# the request plumbing that decides which mode a page renders in.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }

sub slurp { my $f = shift; open my $fh, '<', $f or die "$f: $!"; local $/; <$fh> }

my @SCHEMES = qw(dramatic monodramatic worksafe);
my @MODES   = qw(dark deutan protan);

# Tokens each mode's stylesheets read, from the files LJ::ColorMode links.
sub tokens_used {
    my %used;
    foreach my $f (@_) {
        my $css = slurp("$repo/htdocs/files/$f");
        $used{$1} = 1 while $css =~ /var\(\s*--(cm-[a-z0-9-]+)\s*\)/g;
    }
    return \%used;
}
my %FILES = (
    dark   => [qw(colormode.css colormode-dark.css)],
    deutan => [qw(colormode.css colormode-cvd.css colormode-deutan.css)],
    protan => [qw(colormode.css colormode-cvd.css colormode-protan.css)],
);
ok(scalar(keys %{ tokens_used('colormode.css') }) > 20, "found the tokens the structure uses");

sub palettes {
    my $css = shift;
    my %p;
    while ($css =~ /html\[data-ij-scheme="([a-z]+)"\]\s*\{(.*?)\}/sg) {
        my ($scheme, $body) = ($1, $2);
        $p{$scheme}{$1} = lc $2 while $body =~ /--([a-z0-9-]+)\s*:\s*([^;]+?)\s*;/g;
    }
    return \%p;
}

sub lum {
    my $h = shift;
    $h =~ s/^#//;
    $h = join '', map { $_ x 2 } split //, $h if length $h == 3;
    my @c = map { hex($_) / 255 } ($h =~ /(..)(..)(..)/);
    @c = map { $_ <= 0.03928 ? $_ / 12.92 : (($_ + 0.055) / 1.055) ** 2.4 } @c;
    return 0.2126 * $c[0] + 0.7152 * $c[1] + 0.0722 * $c[2];
}
sub contrast {
    my ($x, $y) = map { lum($_) } @_;
    ($x, $y) = ($y, $x) if $y > $x;
    return ($x + 0.05) / ($y + 0.05);
}

# Text-on-background pairs the structure actually draws.
my @PAIRS = (
    [qw(fg bg)], [qw(fg surface)], [qw(fg surface-alt)], [qw(fg header-band)],
    [qw(fg ok-bg)], [qw(fg warn-bg)], [qw(fg bad-bg)], [qw(fg picked-bg)],
    [qw(fg portal-row1)], [qw(fg portal-row2)], [qw(fg portal-row-hover)],
    [qw(fg-muted bg)], [qw(fg-muted surface)], [qw(fg-muted surface-alt)],
    [qw(link bg)], [qw(link surface)], [qw(link surface-alt)], [qw(link accent-bg)],
    [qw(link-visited bg)], [qw(link-visited surface)], [qw(link-visited surface-alt)],
    [qw(link-visited accent-bg)],
    [qw(link-hover bg)], [qw(error bg)], [qw(error surface)],
    [qw(title-fg header-band)],
    [qw(bar-fg bar-bg)], [qw(bar-hover-fg bar-hover-bg)],
    [qw(chrome-fg chrome-bg)], [qw(chrome-head-fg chrome-bg)],
    [qw(chrome-hover-fg chrome-hover-bg)],
    [qw(accent-fg accent-bg)], [qw(on-accent-line accent-line)], [qw(th-fg th-bg)],
);

foreach my $mode (@MODES) {
    my $p = palettes(slurp("$repo/htdocs/files/colormode-$mode.css"));
    my $used = tokens_used(@{ $FILES{$mode} });
    is_deeply([sort keys %$p], [sort @SCHEMES], "$mode: one palette per base scheme");

    foreach my $scheme (@SCHEMES) {
        my $pal = $p->{$scheme} || {};
        my @missing = grep { !exists $pal->{$_} } sort keys %$used;
        is("@missing", "", "$mode/$scheme sets every token the structure uses");

        foreach my $pair (@PAIRS) {
            my ($fg, $bg) = map { $pal->{"cm-$_"} } @$pair;
            next unless $fg && $bg;
            my $cr = contrast($fg, $bg);
            cmp_ok($cr, '>=', 4.5,
                   sprintf("%s/%s: %s %s on %s %s is %.2f:1", $mode, $scheme,
                           $pair->[0], $fg, $pair->[1], $bg, $cr));
        }

        # "Match my device" lays the dark palette over a red-green one, so
        # dark has to replace every token the red-green palette sets.
        if ($mode ne 'dark') {
            my $dark = palettes(slurp("$repo/htdocs/files/colormode-dark.css"))->{$scheme} || {};
            my @left = grep { /^cm-/ && !exists $dark->{$_} } sort keys %$pal;
            is("@left", "", "$mode/$scheme: dark mode overrides all of it when the device is dark");
        }

        # In the red-green modes the visited color is one of the cues the
        # palette exists to keep apart.
        if ($mode ne 'dark') {
            isnt($pal->{'cm-link'}, $pal->{'cm-link-visited'},
                 "$mode/$scheme: visited links look different from unvisited ones");
        }
    }
}

note("the six layouts carry the hook");
foreach my $look (qw(dramatic dramaticsidebar monodramaticdropdown
                     monodramaticsidebar worksafe worksafedropdown)) {
    my $src = slurp("$repo/cgi-bin/bml/scheme/$look.look");
    my ($scheme) = $look =~ /^(dramatic|monodramatic|worksafe)/;
    like($src, qr/<html data-ij-scheme="$scheme">/, "$look names its base scheme");
    like($src, qr/LJ::res_includes\(\) _code\?>\s*<\?colormodecss\?>\s*<\/head>/,
         "$look links the color mode last in <head>");
}

note("which mode a request renders with");
{
    no warnings 'once', 'redefine';
    package BML::FakeCookies;
    sub TIEHASH { bless {}, shift }
    sub FETCH   { $_[0]{$_[1]} }
    sub STORE   { $_[0]{$_[1]} = ref $_[2] ? $_[2][0] : $_[2] }
    sub DELETE  { delete $_[0]{$_[1]} }
    sub EXISTS  { exists $_[0]{$_[1]} }
    package main;
    tie %BML::COOKIE, 'BML::FakeCookies';
    *LJ::schemecss_link = sub { "<link $_[0]>" };
}
require "$repo/cgi-bin/LJ/ColorMode.pm";

{
    package Fake::User;
    sub new { my ($c, %p) = @_; bless { %p }, $c }
    sub prop { $_[0]{$_[1]} }
    sub set_prop { $_[0]{$_[1]} = $_[2]; 1 }
}

my $remote;
{ no warnings 'redefine'; *LJ::get_remote = sub { $remote }; }

%BMLCodeBlock::GET = ();
is(LJ::ColorMode->current, '', "nothing chosen: the scheme's own colors");
is(LJ::ColorMode->head_html, '', "...and nothing in <head>");

$BML::COOKIE{BMLcolormode} = 'deutan';
is(LJ::ColorMode->current, 'deutan', "logged out: the cookie decides");

$remote = Fake::User->new(colormode => 'dark');
is(LJ::ColorMode->current, 'dark', "logged in: the account setting beats the cookie");

$remote = Fake::User->new(colormode => '');
is(LJ::ColorMode->current, 'deutan', "an account with no setting falls back to the cookie");

$BMLCodeBlock::GET{usecolormode} = 'protan';
is(LJ::ColorMode->current, 'protan', "?usecolormode= previews over everything");
is(LJ::ColorMode->saved, 'deutan', "...without changing what the picker shows as saved");

$BMLCodeBlock::GET{usecolormode} = 'standard';
is(LJ::ColorMode->current, '', "?usecolormode=standard previews the scheme's own colors");
$BMLCodeBlock::GET{usecolormode} = 'javascript:alert(1)';
is(LJ::ColorMode->current, '', "an unknown preview value is ignored, not echoed");
%BMLCodeBlock::GET = ();

$BML::COOKIE{BMLcolormode} = '../../etc/passwd';
$remote = undef;
is(LJ::ColorMode->current, '', "an unknown cookie value is ignored");

my $D = '(prefers-color-scheme: dark)';
is_deeply([LJ::ColorMode->stylesheets('dark')],
          [['colormode.css', undef], ['colormode-dark.css', undef]],
          "dark loads the structure and its palette");
is_deeply([LJ::ColorMode->stylesheets('protan')],
          [['colormode.css', undef], ['colormode-cvd.css', undef], ['colormode-protan.css', undef]],
          "red-green modes add the shared non-color cues");
is_deeply([LJ::ColorMode->stylesheets('auto')],
          [['colormode.css', $D], ['colormode-dark.css', $D]],
          "match-my-device alone loads nothing unless the device is dark");
is_deeply([LJ::ColorMode->stylesheets('auto-deutan')],
          [['colormode.css', undef], ['colormode-cvd.css', undef],
           ['colormode-deutan.css', undef], ['colormode-dark.css', $D]],
          "match-my-device with red-green keeps that palette and darkens over it");
is_deeply([LJ::ColorMode->stylesheets('nope')], [], "unknown modes load nothing");
is_deeply([LJ::ColorMode->stylesheets('')], [], "standard loads nothing");

$BML::COOKIE{BMLcolormode} = 'auto-protan';
is(LJ::ColorMode->current, 'auto-protan', "a match-my-device setting is read back");
like(LJ::ColorMode->head_html, qr/<meta name="color-scheme" content="light dark">/,
     "...and tells the browser either is fine");

$BML::COOKIE{BMLcolormode} = 'dark';
like(LJ::ColorMode->head_html, qr/<meta name="color-scheme" content="dark">/,
     "dark mode tells the browser (and the editor) it is dark");
$BML::COOKIE{BMLcolormode} = 'deutan';
unlike(LJ::ColorMode->head_html, qr/color-scheme/, "red-green modes stay light");

note("saving");
is(LJ::ColorMode->from_post('standard'), '', "posting Standard clears the mode");
is(LJ::ColorMode->from_post('dark'), 'dark', "posting a mode keeps it");
is(LJ::ColorMode->from_post('evil'), undef, "an unknown posted value changes nothing");
is(LJ::ColorMode->from_post('auto'), undef, "the stored form isn't accepted as a radio value");
is(LJ::ColorMode->from_post('standard', 1), 'auto', "Standard + Match my device");
is(LJ::ColorMode->from_post('deutan', 1), 'auto-deutan', "red-green + Match my device");
is(LJ::ColorMode->from_post('dark', 1), 'dark', "Dark + Match my device is just Dark");
is(LJ::ColorMode->from_post(undef), undef, "a form without the picker changes nothing");

my $have_prop = 1;
{ no warnings 'redefine'; *LJ::get_prop = sub { $have_prop ? { id => 1 } : undef }; }

$have_prop = 0;
$remote = Fake::User->new(_session => { exptype => 'short' });
{
    no warnings 'redefine';
    local *Fake::User::set_prop = sub { die "Invalid userprop colormode" };
    ok(eval { LJ::ColorMode->save($remote, 'auto'); 1 },
       "before the userproplist row exists, saving doesn't die");
}
is($BML::COOKIE{BMLcolormode}, 'auto', "...and the choice still lands in the cookie");
$have_prop = 1;

$remote = Fake::User->new(_session => { exptype => 'short' });
LJ::ColorMode->save($remote, 'protan');
is($remote->prop('colormode'), 'protan', "logged in: saved on the account");
is($BML::COOKIE{BMLcolormode}, 'protan', "...and in the cookie");
LJ::ColorMode->save($remote, '');
is($remote->prop('colormode'), '', "Standard clears the account setting");
ok(!exists $BML::COOKIE{BMLcolormode}, "...and removes the cookie");

note("the picker");
{
    no warnings 'redefine';
    *LJ::ehtml = sub { my $s = shift; $s =~ s/&/&amp;/g; $s =~ s/</&lt;/g; $s };
    *LJ::html_check = sub { my $o = shift; "<input name='$o->{name}' value='$o->{value}'" . ($o->{selected} ? " checked" : "") . ">" };
}
my $html = LJ::ColorMode->picker_html(selected => 'dark');
like($html, qr/value='standard'>/, "offers Standard");
like($html, qr/value='dark' checked>/, "marks the saved mode");
like($html, qr/name='colormode_follow' value='1'>/, "offers Match my device, unticked");
$html = LJ::ColorMode->picker_html(selected => 'auto-protan');
like($html, qr/value='protan' checked>/, "a match-my-device setting marks its light-time mode");
like($html, qr/name='colormode_follow' value='1' checked>/, "...and ticks the box");
like($html, qr/value='$_'/, "offers $_") foreach @MODES;
like($html, qr/Dramatic, Monodramatic and Worksafe/, "says which schemes it works with");
