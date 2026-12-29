# -*-perl-*-
#
# mask_email is a plain function, not a method. Called with an arrow it takes
# the class name as its address, finds nothing email-shaped to mask, and
# returns that string unchanged -- so the page renders a label reading
# "LJ::MasterAccount::Link" where the user's address should be. It is silent,
# it looks like a wording problem rather than a bug, and the string is present
# in the database throughout, so every check for a *missing* string passes.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }
use lib "$repo/cgi-bin";

{
    no warnings 'once', 'redefine';
    *LJ::get_dbh = sub { undef };
}
require "$repo/cgi-bin/LJ/MasterAccount.pm";
require "$repo/cgi-bin/LJ/MasterAccount/Login.pm";
require "$repo/cgi-bin/LJ/MasterAccount/Link.pm";

note("it masks an address");
{
    is(LJ::MasterAccount::Link::mask_email('jason@example.com'),
       'j****@e******.com', "the local part and the domain are both covered");
    like(LJ::MasterAccount::Link::mask_email('a@b.co'), qr/\@/,
         "a very short address still returns something address-shaped");
    is(LJ::MasterAccount::Link::mask_email(undef), '', "undef masks to empty");
}

note("the failure that actually shipped");
{
    # This is what the method-call form passes in. The point is not that the
    # function should handle it -- it is that anything not email-shaped comes
    # back verbatim, so a caller that gets the calling convention wrong renders
    # its mistake into the page instead of failing.
    my $out = LJ::MasterAccount::Link::mask_email('LJ::MasterAccount::Link');
    is($out, 'LJ::MasterAccount::Link',
       "a non-address is returned unchanged, which is why the bug was silent");
    unlike($out, qr/\*/, "and nothing about it looks masked");
}

note("no caller uses the arrow form");
{
    # The real guard. Enumerated over the tree rather than spot-checked, so a
    # new page that gets it wrong fails here rather than on someone's screen.
    my @files = split /\n/, `cd "$repo" && grep -rl 'mask_email' cgi-bin htdocs 2>/dev/null`;
    ok(scalar(@files), "found files referencing mask_email");

    my @bad;
    foreach my $f (@files) {
        open my $fh, '<', "$repo/$f" or next;
        my $n = 0;
        while (my $line = <$fh>) {
            $n++;
            push @bad, "$f:$n" if $line =~ /->\s*mask_email\s*\(/;
        }
        close $fh;
    }
    is_deeply(\@bad, [],
              "mask_email is never called as a method (it would mask the class name)");
}
