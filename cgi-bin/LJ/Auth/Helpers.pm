#!/usr/bin/perl
#
# LJ::Auth::Helpers
#
# Shared crypto helpers for the password subsystem. Wraps a bcrypt hash
# (the "token") in AES-CBC under a server-side "pepper key" that lives in
# ljconfig.pl, NOT in the database. An attacker with only a DB dump holds
# AES-wrapped bcrypt and cannot mount an offline attack without also
# obtaining the pepper key from a separate access surface (EFS ljconfig).
#
# Ported from Dreamwidth's DW::Auth::Helpers (cgi-bin/DW/Auth/Helpers.pm,
# (c) 2020 Dreamwidth Studios, LLC). IJ adaptations: Log::Log4perl stripped
# in favour of Carp; namespace renamed.
#

package LJ::Auth::Helpers;

use strict;
use warnings;
use Carp qw( croak );

use Crypt::Mode::CBC;
use MIME::Base64 qw/ encode_base64 decode_base64 /;
use Math::Random::Secure qw( rand );

# Look up the pepper key for a given keyid (defaults to the current id).
# Returns the key value in scalar context, or (keyid, keyval) in list
# context. The keyid is encoded into the stored token as a single byte,
# so it MUST fit in 0..255.
sub _get_pepper_key {
    my ( $class, $keyid ) = @_;

    $keyid //= $LJ::PASSWORD_PEPPER_KEY_CURRENT_ID;

    croak 'Pepper key ID must be in the range 0..255'
        if !defined $keyid || $keyid < 0 || $keyid > 255;

    my $keyval = $LJ::PASSWORD_PEPPER_KEYS{$keyid}
        or croak 'Pepper key ID invalid, key not found?';

    # Keys are stored base64-encoded in ljconfig.pl (44 chars for 32 bytes).
    # Decode to the raw bytes Crypt::Mode::CBC expects.
    $keyval = decode_base64($keyval);

    return wantarray ? ( $keyid, $keyval ) : $keyval;
}

# Symmetric-encrypt a token (a bcrypt hash string) under the current
# pepper key with a fresh random IV. The stored blob is base64 of
# chr(keyid) . iv(16) . ciphertext, so decrypt can recover the right key
# and IV regardless of future key rotation.
sub encrypt_token {
    my ( $class, $token ) = @_;

    my $aes = Crypt::Mode::CBC->new('AES');

    # Fresh 16-byte IV every encrypt.
    my $iv = pack( 'C*', map { int rand 256 } 1 .. 16 );

    my ( $pkeyid, $pkey ) = $class->_get_pepper_key;

    my $ciphertext = $aes->encrypt( $token, $pkey, $iv );
    return encode_base64( chr($pkeyid) . $iv . $ciphertext, '' );
}

# Reverse of encrypt_token. The 1-byte keyid prefix selects the pepper key,
# so old hashes keep verifying after a key rotation adds a new current id.
sub decrypt_token {
    my ( $class, $encrypted_token ) = @_;

    my $aes = Crypt::Mode::CBC->new('AES');
    $encrypted_token = decode_base64($encrypted_token);

    my $pkey       = $class->_get_pepper_key( ord( substr( $encrypted_token, 0, 1 ) ) );
    my $iv         = substr( $encrypted_token, 1, 16 );
    my $ciphertext = substr( $encrypted_token, 17 );

    return $aes->decrypt( $ciphertext, $pkey, $iv );
}

# An HMAC-SHA256 tag over arbitrary data, under the current pepper key.
#
# encrypt_token is unauthenticated AES-CBC, which is fine when the plaintext is
# a bcrypt hash (a corrupt decrypt just fails to match) but not when it is key
# material like a TOTP secret -- there a flipped bit yields an attacker-
# influenced key rather than a clean failure. Callers wrapping key material tag
# the ciphertext with this and verify the tag before decrypting, so tampering
# is caught first. The keyid is included so the tag survives key rotation the
# way encrypt_token's own keyid prefix does.
sub mac {
    my ( $class, $data ) = @_;
    require Digest::SHA;
    my ( $pkeyid, $pkey ) = $class->_get_pepper_key;
    return Digest::SHA::hmac_sha256_hex( chr($pkeyid) . $data, $pkey );
}

1;
