# -*-perl-*-
#
# The support how-to page is prose with the limits filled in from config. Two
# ways it can go wrong without failing anything else: a placeholder with no
# value reaches the agent as literal [[name]], or the page stops being behind
# the same privilege as the tool and the second-agent threshold is public.
# So this renders the page's code block and looks at the output.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }

sub slurp { my $f = shift; local $/; open my $fh, "<", $f or die "$f: $!"; return <$fh>; }

my $src = slurp("$repo/htdocs/admin/keyring_help.bml");
my ($code) = $src =~ /<\?_code\s*(.*?)_code\?>/s;
ok($code, "found the page's code block");

my ($remote, %privs);
{
    no warnings 'once', 'redefine';
    *LJ::get_remote = sub { $remote };
    *LJ::check_priv = sub { my ($u, $p) = @_; $privs{$p} };
    *LJ::ehtml = sub { my $s = shift; $s =~ s/&/&amp;/g; $s =~ s/</&lt;/g;
                       $s =~ s/>/&gt;/g; $s =~ s/"/&quot;/g; $s };
}
my $page = eval "sub { $code }" or die $@;

local $LJ::SITEROOT        = "https://www.insanejournal.biz";
local $LJ::MASTER_SITEROOT = "https://auth.insanejournal.biz";
local $LJ::MASTER_LINK_EMAIL_GUARD          = 14*86400;
local $LJ::MASTER_LINK_COOLOFF              = 7*86400;
local $LJ::MASTER_UNLINK_HOLD               = 24*3600;
local $LJ::MASTER_SUPPORT_UNLINK_MAX_PER_DAY = 17;
local $LJ::MASTER_SUPPORT_UNLINK_K          = 4;
local $LJ::MASTER_SUPPORT_VERIFY_MAX_PER_DAY = 9;
local $LJ::MASTER_SUPPORT_VERIFIED_TTL      = 25*60;

note("the gate");
like($page->(), qr/Please login/, "nobody signed in sees nothing");
$remote = bless {}, 'Fake';
like($page->(), qr/No access/, "signed in without the keyring priv sees nothing");
unlike($page->(), qr/second agent/, "and in particular not the limits");

note("the page");
$privs{keyring} = 1;
my $html = $page->();
unlike($html, qr/\[\[\w+\]\]/, "every placeholder was filled");
like($html, qr{href="https://www\.insanejournal\.biz/admin/keyring\.bml"}, "links back to this site's tool");
like($html, qr{href="https://auth\.insanejournal\.biz/keyring/recover\.bml"}, "and to this site's keyring recovery");
like($html, qr/at most <b>17 journals a day/, "the agent cap comes from config");
like($html, qr/After <b>4 support removals/, "so does the second-agent threshold");
like($html, qr/<b>24 hours later/, "and the recovery hold");
like($html, qr/changed in the last 14 days/, "and the email-change guard");
like($html, qr/21 days or more/, "and the warning window built from both");
like($html, qr/for 25 minutes\. Every check is logged, and 9 wrong/, "and the phrase-check limits");

note("the tool points at it");
like(slurp("$repo/htdocs/admin/keyring.bml"), qr{/admin/keyring_help\.bml}, "the tool links to the page");
