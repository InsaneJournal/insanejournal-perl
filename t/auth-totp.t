# -*-perl-*-
#
# RFC 6238 is a standard with published test vectors, so this checks the module
# against them directly rather than against itself. The seed is the RFC's own
# ASCII "12345678901234567890"; the expected codes are Appendix B, truncated to
# six digits. If any of these drift, the module has stopped speaking TOTP and
# every authenticator app in the world will disagree with it.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/..";
}) }
require "$repo/cgi-bin/LJ/Auth/TOTP.pm";

# The RFC seed is raw ASCII; the module speaks Base32, so encode it the same
# way enrolment will.
my $seed_b32 = do {
    require Crypt::Misc;
    my $s = Crypt::Misc::encode_b32r("12345678901234567890");
    $s =~ s/=+\z//; uc $s;
};

note("RFC 6238 Appendix B vectors (6-digit)");
my %vec = (
    59          => '287082',
    1111111109  => '081804',
    1111111111  => '050471',
    1234567890  => '005924',
    2000000000  => '279037',
    20000000000 => '353130',
);
for my $t (sort { $a <=> $b } keys %vec) {
    is(LJ::Auth::TOTP->code_at($seed_b32, $t), $vec{$t}, "code at t=$t");
}

note("check() accepts the current window and reports the offset");
{
    my $t = 1111111111;
    is(LJ::Auth::TOTP->check($seed_b32, '050471', time => $t), 0,
       "the exact-window code matches at offset 0");
    # one step earlier / later, within skew
    is(LJ::Auth::TOTP->check($seed_b32, '050471', time => $t + 30), -1,
       "a code from the previous step still matches, at offset -1");
    is(LJ::Auth::TOTP->check($seed_b32, '050471', time => $t - 30), 1,
       "and from the next step, at offset +1");
    is(LJ::Auth::TOTP->check($seed_b32, '050471', time => $t + 90), undef,
       "two steps away is refused");
}

note("garbage in, refusal out -- never a match, never a crash");
{
    is(LJ::Auth::TOTP->check($seed_b32, 'abcdef'), undef, "non-numeric code");
    is(LJ::Auth::TOTP->check($seed_b32, undef),    undef, "undef code");
    is(LJ::Auth::TOTP->check($seed_b32, ''),       undef, "empty code");
    is(LJ::Auth::TOTP->check('not!valid!base32', '000000'), undef,
       "a secret that will not decode matches nothing");
    is(LJ::Auth::TOTP->code_at(undef, 59), undef, "no secret, no code");
}

note("a short numeric code is zero-padded, not rejected");
{
    # 005924 at t=1234567890; a user typing "5924" should still work.
    is(LJ::Auth::TOTP->check($seed_b32, '5924', time => 1234567890), 0,
       "a code missing its leading zeros still matches");
}

note("new_secret is well formed");
{
    my $s = LJ::Auth::TOTP->new_secret;
    like($s, qr/\A[A-Z2-7]+\z/, "Base32, unpadded, uppercase");
    cmp_ok(length($s), '>=', 32, "at least 160 bits of secret");
    isnt(LJ::Auth::TOTP->new_secret, LJ::Auth::TOTP->new_secret, "two draws differ");
    # a freshly minted secret verifies its own current code
    my $t = time();
    my $code = LJ::Auth::TOTP->code_at($s, $t);
    is(LJ::Auth::TOTP->check($s, $code, time => $t), 0, "round-trips against itself");
}

note("otpauth URI is importable");
{
    my $uri = LJ::Auth::TOTP->otpauth_uri(
        issuer => 'InsaneJournal', account => 'me@example.com', secret => $seed_b32);
    like($uri, qr{\Aotpauth://totp/InsaneJournal:me%40example\.com\?}, "label is issuer:account, escaped");
    like($uri, qr/secret=$seed_b32/, "carries the secret");
    like($uri, qr/issuer=InsaneJournal/, "and the issuer parameter apps show");
    like($uri, qr/period=30/, "and the 30-second period");
}

note("the shared secret comes from a CSPRNG");
{
    # The secret is the credential the pepper-wrapping and the HMAC tag both
    # exist to protect; drawing it from CORE::rand would make all of that
    # ornamental. A source check, because the property is about
    # where the bytes come from and cannot be observed from the output.
    my $src = do {
        local $/;
        open my $fh, "<", "$repo/cgi-bin/LJ/Auth/TOTP.pm" or die $!;
        <$fh>;
    };
    my ($fn) = $src =~ /sub new_secret \{(.*?)\n\}/s;
    ok($fn, "found new_secret");
    like($fn, qr/Math::Random::Secure/, "new_secret draws from Math::Random::Secure");
    unlike($fn, qr/(?<!Secure::)\brand\b(?!om)/, "no bare CORE::rand in new_secret");

    # and it still produces a usable secret of the right width
    my $sec = LJ::Auth::TOTP->new_secret;
    like($sec, qr/\A[A-Z2-7]{32}\z/, "160-bit secret, unpadded base32");
    isnt(LJ::Auth::TOTP->new_secret, $sec, "two calls differ");
}

