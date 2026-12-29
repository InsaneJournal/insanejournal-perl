package LJ::Auth::TOTP;
use strict;
use Math::Random::Secure ();
use Digest::HMAC_SHA1 ();
use Crypt::Misc ();

# RFC 6238 time-based one-time passwords, and nothing else.
#
# Subject-agnostic on purpose: it takes a shared secret and a code and says
# whether they agree at some time. It knows nothing about keyrings or journals,
# so the same module can verify a journal account's second factor later --
# pointed at a different table, unchanged.
#
# No new dependency: HMAC-SHA1 is what LJ::Session already signs with, and the
# Base32 the shared secret is displayed in comes from CryptX, already in the
# image.

our $DIGITS = 6;
our $STEP   = 30;   # seconds
our $SKEW   = 1;    # steps of clock difference tolerated either way

# A fresh shared secret, as the Base32 string that goes into the otpauth URI
# and the QR code. 20 bytes = 160 bits, the RFC 6238 reference width.
#
# Drawn from a CSPRNG, never CORE::rand. This secret is the credential every
# other protection around it exists to defend -- wrapping it under the pepper
# and tagging it buys nothing if the bytes themselves are predictable. CORE::rand
# is seeded narrowly enough to enumerate, and a predictable secret hands an
# attacker every future code for an account whose secret they never saw.
sub new_secret {
    my (undef, $bytes) = @_;
    $bytes ||= 20;
    my $raw = pack('C*', map { Math::Random::Secure::irand(256) } 1 .. $bytes);
    my $b32 = Crypt::Misc::encode_b32r($raw);
    $b32 =~ s/=+\z//;   # otpauth secrets are unpadded
    return uc $b32;
}

# The 6-digit code for a given Base32 secret at a given unix time. Undef if the
# secret will not decode, so a corrupt secret can never be coaxed into matching.
sub code_at {
    my (undef, $b32secret, $time, %opts) = @_;
    my $digits = $opts{digits} || $DIGITS;
    my $step   = $opts{step}   || $STEP;

    my $key = _decode_secret($b32secret);
    return undef unless defined $key && length $key;

    my $counter = int($time / $step);

    # 8-byte big-endian counter. pack 'Q>' would do it on 64-bit Perl, but the
    # two-32-bit-halves form has no such dependency and matches the RFC's test
    # vectors exactly.
    my $bin = pack('N2', int($counter / (2**32)), $counter % (2**32));

    my $hmac = Digest::HMAC_SHA1::hmac_sha1($bin, $key);
    my $offset = ord(substr($hmac, -1)) & 0x0f;
    my $dt = unpack('N', substr($hmac, $offset, 4)) & 0x7fffffff;

    return sprintf("%0${digits}d", $dt % (10 ** $digits));
}

# Does $code match $b32secret near $time (default now)?
#
# Returns the matched step offset (an integer in -SKEW..SKEW, so 0 is "this
# window") on success, or undef. The offset lets the caller record which step
# was spent so it cannot be replayed -- a captured code is valid for its whole
# window otherwise.
#
# Compared digit-string to digit-string in constant time: a length or per-byte
# short-circuit here leaks how close a guess was.
sub check {
    my (undef, $b32secret, $code, %opts) = @_;
    return undef unless defined $code && $code =~ /\A\d+\z/;
    my $digits = $opts{digits} || $DIGITS;
    my $step   = $opts{step}   || $STEP;
    my $skew   = defined $opts{skew} ? $opts{skew} : $SKEW;
    my $time   = defined $opts{time} ? $opts{time} : time();

    $code = sprintf("%0${digits}d", $code) if length($code) < $digits;

    for my $s (-$skew .. $skew) {
        my $want = LJ::Auth::TOTP->code_at($b32secret, $time + $s * $step,
                                           digits => $digits, step => $step);
        next unless defined $want;
        return $s if _ct_eq($want, $code);
    }
    return undef;
}

# The otpauth:// URI an authenticator app imports, rendered client-side into a
# QR. The label is issuer:account and the issuer is repeated as a parameter,
# which is what makes apps show it as "InsaneJournal (address)".
sub otpauth_uri {
    my (undef, %args) = @_;
    my $issuer  = $args{issuer}  // 'InsaneJournal';
    my $account = $args{account} // '';
    my $secret  = $args{secret}  // '';

    # issuer and account are escaped separately so the ":" that separates them
    # in the label stays literal, which is what apps parse it on.
    my $label = _uri_escape($issuer) . ':' . _uri_escape($account);
    return "otpauth://totp/$label?secret=$secret"
         . "&issuer=" . _uri_escape($issuer)
         . "&algorithm=SHA1&digits=$DIGITS&period=$STEP";
}

sub _decode_secret {
    my $b32 = shift;
    return undef unless defined $b32 && length $b32;
    $b32 = uc $b32;
    $b32 =~ s/\s+//g;
    my $raw = eval { Crypt::Misc::decode_b32r($b32) };
    return (defined $raw && length $raw) ? $raw : undef;
}

sub _uri_escape {
    my $s = shift;
    $s =~ s/([^A-Za-z0-9_.~-])/sprintf('%%%02X', ord($1))/ge;
    return $s;
}

# Constant-time string compare. Mirrors LJ::Auth::_ct_eq; kept local so the
# module has no load-order dependency on the rest of the auth stack.
sub _ct_eq {
    my ($a, $b) = @_;
    return 0 unless defined $a && defined $b;
    return 0 unless length $a == length $b;
    my $diff = 0;
    $diff |= ord(substr($a, $_, 1)) ^ ord(substr($b, $_, 1)) for 0 .. length($a) - 1;
    return $diff == 0;
}

1;
