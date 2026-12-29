# -*-perl-*-
#
# The keyring link in the site navigation.
#
# Two things make this worth pinning. The label comes from the ml_* tables, and
# a missing string there renders as empty rather than as an error -- which on a
# navigation bar is an invisible link, not a visible fault. And the schemes
# call the helper unconditionally, so with the feature off it has to return
# nothing at all rather than a link to a 404.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }

{
    no warnings 'once', 'redefine';
    *LJ::ehtml = sub { my $s = shift; $s =~ s/&/&amp;/g; $s =~ s/</&lt;/g;
                       $s =~ s/>/&gt;/g; $s =~ s/"/&quot;/g; $s };
    # stands in for a string that has not been through texttool yet
    *LJ::Lang::ml = sub { '' };
}
require "$repo/cgi-bin/LJ/MasterAccount.pm";

# nav_label requires ljlang.pl by absolute path, so the %INC key has to be that
# same path or the real module loads and replaces the stub above.
$INC{"$repo/cgi-bin/ljlang.pl"} = 1;

local $LJ::DOMAIN          = "insanejournal.com";
local $LJ::MASTER_DOMAIN   = "auth.insanejournal.com";
local $LJ::MASTER_SITEROOT = "https://auth.insanejournal.com";
local $ENV{LJHOME}         = $repo;

note("with keyrings off, the schemes emit nothing");
{
    local $LJ::MASTER_ACCOUNTS = 0;
    is(LJ::MasterAccount->nav_url(), undef, "no destination");
    is(LJ::MasterAccount->nav_link_html(), '', "and no markup, not an empty anchor");
    is(LJ::MasterAccount->nav_link_html(sep => ' | '), '',
       "the separator is not emitted either, or every navbar grows a stray pipe");
}

local $LJ::MASTER_ACCOUNTS = 1;

note("with them on");
{
    is(LJ::MasterAccount->nav_url(),
       "https://auth.insanejournal.com/keyring/index.bml",
       "it points at the dashboard, which invites a sign-in when there is no session");

    # The whole reason for a fallback: without it a missing translation row
    # renders <a href="...."></a>, which is unclickable and looks like nothing.
    is(LJ::MasterAccount->nav_label(), 'Keyring',
       "an unpopulated string still yields a visible label");

    my $html = LJ::MasterAccount->nav_link_html();
    like($html, qr{<a href="https://auth\.insanejournal\.com/keyring/index\.bml">Keyring</a>},
         "the default form is a plain anchor");

    like(LJ::MasterAccount->nav_link_html(sep => ' | '), qr{^ \| <a },
         "a separator goes before the link");
    like(LJ::MasterAccount->nav_link_html(after => ' |'), qr{</a> \|$},
         "and a trailing one after it");
    like(LJ::MasterAccount->nav_link_html(class => 'nav2'), qr{<a href="[^"]+" class="nav2">},
         "a class lands on the anchor");
    like(LJ::MasterAccount->nav_link_html(inner_class => 'navlinks'),
         qr{><span class="navlinks">Keyring</span></a>},
         "and an inner class wraps the label instead");
}

note("nothing a scheme passes reaches the page unescaped");
{
    my $html = LJ::MasterAccount->nav_link_html(class => 'a" onmouseover="x');
    unlike($html, qr/onmouseover="x"/, "a class cannot break out of its attribute");
    like($html, qr/&quot;/, "it is escaped instead");
}

note("every scheme the site actually offers carries the link");
{
    # Mirrors @LJ::SCHEMES in the EFS config, which is identical on beta and
    # production and is not readable from here. The other .look files in the
    # tree are not selectable. Adding a scheme to the config means adding it
    # to this list -- which is the point: it fails here rather than shipping
    # as the one theme with no way into the keyring.
    my @offered = qw(lynx tweak worksafe worksafedropdown dramatic
                     dramaticsidebar monodramaticdropdown monodramaticsidebar
                     facebook);

    foreach my $s (@offered) {
        my $path = "$repo/cgi-bin/bml/scheme/$s.look";
        ok(-e $path, "$s.look exists");
        open my $fh, '<', $path or next;
        my $src = do { local $/; <$fh> };
        close $fh;

        # Either the scheme names the helper itself, or it inherits the
        # sidebar entry global.look pushes.
        my $direct = $src =~ /MasterAccount->nav_(?:link_html|url|label)/;
        my $viasb  = $src =~ /\@sidebar|dump_entry/;
        ok($direct || $viasb, "$s reaches the keyring nav link");
    }
}
