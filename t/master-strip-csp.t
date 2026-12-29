# -*-perl-*-
#
# The frame sets its own Content-Security-Policy and also carries the inline
# script that reports its height to the parent. Those two facts have to agree.
# If they do not -- default-src 'self' with no script-src blocks inline script
# -- the reporter never runs, the parent never grows the frame, and the whole
# strip is invisible while looking perfectly correct in the page source.
#
# There is no way to render a BML page here, so this reads the source and
# asserts the agreement directly.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }

my $file = "$repo/htdocs/keyring/strip.bml";
open my $fh, '<', $file or die "cannot read $file: $!";
my $src = do { local $/; <$fh> };
close $fh;

my ($csp) = $src =~ /'Content-Security-Policy'\s*=>\s*(.+?)\);/s;
ok($csp, "the page sets a Content-Security-Policy");

# The policy is built by concatenating string literals; recover the text.
my $policy = join '', $csp =~ /"([^"]*)"/g;
ok(length $policy, "the policy text could be recovered from the source");

note("policy: $policy");

like($policy, qr/frame-ancestors/, "it still constrains who may frame this page");
like($policy, qr/default-src 'self'/, "it still defaults to same-origin");

my @tags = $src =~ /(<script\b[^>]*>)/g;
note("inline script tags emitted: " . scalar(@tags));

SKIP: {
    skip "the page emits no script, so nothing needs a script-src", 3 unless @tags;

    # Any script-src at all, or the default-src fallback would refuse them.
    like($policy, qr/script-src/,
         "a page that emits script names a script-src rather than falling back to default-src");

    if ($policy =~ /script-src\s+'nonce-([^']+)'/) {
        my $header_nonce = $1;
        is(scalar(grep { /nonce=/ } @tags), scalar(@tags),
           "every script tag carries a nonce when the policy requires one");

        # The header and the tags must interpolate the *same* variable, or the
        # browser refuses a script the policy was written to allow.
        my ($hvar) = $header_nonce =~ /(\$\w+)/;
        my %tagvars = map { /nonce=\\?"(\$\w+)\\?"/ ? ($1 => 1) : () } @tags;
        ok($hvar && $tagvars{$hvar},
           "the nonce in the header is the same variable as the one on the tags");
    } else {
        like($policy, qr/script-src[^;]*'unsafe-inline'/,
             "without a nonce, inline script is only allowed by 'unsafe-inline'");
        pass("nonce variable check not applicable");
    }
}

# Inline style is used by the page's own <style> block for the same reason.
like($policy, qr/style-src[^;]*'unsafe-inline'/,
     "the inline stylesheet the page emits is still permitted");
