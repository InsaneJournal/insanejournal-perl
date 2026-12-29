# -*-perl-*-
# Links typed with typographic quotes (href=”...”) must come out pointing at
# the intended absolute URL, not at a relative path on the journal.

use strict;
use utf8;
use Test::More 'no_plan';
use Encode ();
use lib "$ENV{LJHOME}/cgi-bin";
require 'ljlib.pl';
require 'cleanhtml.pl';

my $want = 'https://www.example.com/wp-content/uploads/dog.jpg';

# canonical_url, character strings
for my $q (["\x{201D}", "\x{201D}"], ["\x{201C}", "\x{201D}"],
           ["\x{2018}", "\x{2019}"], ["\x{201E}", "\x{201C}"]) {
    my $in = "$q->[0]$want$q->[1]";
    is(LJ::CleanHTML::canonical_url($in, 1), $want, "chars: strips $q->[0]...$q->[1]");
    is(LJ::CleanHTML::canonical_url($in),    $want, "chars: strips $q->[0]...$q->[1] (strict)");
}

# canonical_url, undecoded UTF-8 bytes
my $bytes = Encode::encode_utf8("\x{201D}$want\x{201D}");
is(LJ::CleanHTML::canonical_url($bytes, 1), $want, "bytes: strips curly quotes");

# untouched cases
is(LJ::CleanHTML::canonical_url($want, 1), $want, "plain URL unchanged");
is(LJ::CleanHTML::canonical_url("https://example.com/it\x{2019}s-here", 1),
   "https://example.com/it\x{2019}s-here", "inner apostrophe kept");

# end to end through the comment cleaner, as bytes (how form posts arrive)
for my $html (qq{<a href=\x{201D}$want\x{201D}>a dog</a>},
              qq{<a href=\x{201C}$want\x{201D}>a dog</a>},
              qq{<img src=\x{201D}$want\x{201D} />}) {
    my $raw = Encode::encode_utf8($html);
    LJ::CleanHTML::clean_comment(\$raw, {});
    like($raw, qr/(?:href|src)="\Q$want\E"/, "comment cleaner: $html");
}
