# -*-perl-*-
#
# Provider sign-in buttons.
#
# Google and Microsoft both publish rules for these: their own mark, on white,
# with wording from a short allowed list. Following them is not only a brand
# obligation -- a sign-in button that looks unofficial is what a phishing page
# looks like, so the familiar shape is doing security work too.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::OIDC;

$LJ::IMGPREFIX = 'https://www.example.com/img';

# ehtml lives in ljlib, which this test does not load -- the button helper is
# pure markup and needs nothing else from it.
{
    no warnings 'once','redefine';
    *LJ::ehtml = sub {
        my $s = shift;
        return '' unless defined $s;
        $s =~ s/&/&amp;/g; $s =~ s/</&lt;/g; $s =~ s/>/&gt;/g;
        $s =~ s/"/&quot;/g; $s =~ s/'/&#39;/g;
        return $s;
    };
}

sub btn { LJ::MasterAccount::OIDC->button_html(@_) }

note("each provider gets its own mark, not a generic one");
{
    my $g = btn(provider => 'google', href => '/go', label => 'Sign in with Google');
    like($g, qr{/img/keyring/google\.svg}, "google uses the google asset");
    like($g, qr/Sign in with Google/, "and the allowed wording");

    my $m = btn(provider => 'microsoft', href => '/go', label => 'Sign in with Microsoft');
    like($m, qr{/img/keyring/microsoft\.svg}, "microsoft uses the microsoft asset");
    isnt($g, $m, "the two buttons are not the same markup");
}

note("the assets exist, and are what they claim to be");
{
    foreach my $p (qw(google microsoft)) {
        my $f = "$repo/htdocs/img/keyring/$p.svg";
        ok(-f $f, "$p.svg is present");
        my $svg = do { local $/; open my $fh, "<", $f or die $!; <$fh> };
        like($svg, qr/<svg[^>]*viewBox=/, "$p.svg is an svg with a viewBox");
        # a mark that scales wrong is a brand violation and looks broken
        unlike($svg, qr/<script/i, "$p.svg carries no script");
    }
    my $ms = do { local $/; open my $fh,"<","$repo/htdocs/img/keyring/microsoft.svg" or die $!; <$fh> };
    # the four squares, in Microsoft's own colours
    like($ms, qr/#f25022/i, "microsoft red");
    like($ms, qr/#7fba00/i, "microsoft green");
    like($ms, qr/#00a4ef/i, "microsoft blue");
    like($ms, qr/#ffb900/i, "microsoft yellow");
}

note("the button is drawn on white, at the size the providers require");
{
    my $g = btn(provider => 'google', href => '/go', label => 'Sign in with Google');
    like($g, qr/background:#fff/, "white field");
    like($g, qr/height:40px/, "full-size button, not shrunk to fit");
    like($g, qr/width='18'/, "google's mark at its specified size");
    my $m = btn(provider => 'microsoft', href => '/go', label => 'Sign in with Microsoft');
    like($m, qr/width='20'/, "microsoft's at its own");
}

note("the mark is decorative to a screen reader; the words carry the meaning");
{
    my $g = btn(provider => 'google', href => '/go', label => 'Sign in with Google');
    like($g, qr/alt=''/, "empty alt on the mark");
    like($g, qr/<span>Sign in with Google<\/span>/, "the label is real text");
}

note("an unknown provider still gets something usable");
{
    my $x = btn(provider => 'somethingelse', href => '/go', label => 'Sign in');
    like($x, qr/<a /, "a link, rather than nothing at all");
    unlike($x, qr/\.svg/, "with no mark it has no asset for");
}

note("bad input produces nothing, not broken markup");
{
    is(btn(provider => 'google'), '', "no href");
    is(btn(href => '/go'), '', "no provider");
}

note("the href is escaped");
{
    my $b = btn(provider => 'google', href => "/go?a=1&b=2", label => 'x');
    like($b, qr/&amp;b=2/, "ampersand escaped in the href");
}

note("the sign-in page names the providers this site actually has");
{
    my $repo2 = ($ENV{LJHOME} || "."); 
    my $src = do { local $/; open my $fh, "<", "$repo2/htdocs/keyring/login.bml" or die $!; <$fh> };
    my $txt = do { local $/; open my $fh, "<", "$repo2/htdocs/keyring/login.bml.text" or die $!; <$fh> };
    like($src, qr/LJ::MasterAccount::OIDC->providers/, "the list comes from the configured providers");
    like($src, qr/\$ML\{"\.provider\.\$_"\}/, "named from the same strings the buttons use");
    like($txt, qr/^\.nokeyring=.*\[\[providers\]\]/m, "the sentence takes them as a variable");
    unlike($txt, qr/^\.nokeyring=.*Google/m, "and hardcodes no provider name");
    like($txt, qr/^\.nokeyring\.emailonly=/m, "a site with none configured gets its own sentence");
    like($txt, qr/^\.provider\.or=/m, "and the joining word is translatable");
}
