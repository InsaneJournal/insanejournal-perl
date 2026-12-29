#!/usr/bin/perl
#
# LJ::Auth::Password
#
# Centralizes password storage + verification so credential handling never
# leaks into other systems. Credentials are bcrypt(plaintext) wrapped in AES
# under a server-side pepper key (see LJ::Auth::Helpers), stored in `password2`.
# There is no plaintext `password` table; all users are dversion 10 and
# credentials exist only as bcrypt+AES in `password2`.
#
# Ported from Dreamwidth's DW::Auth::Password (cgi-bin/DW/Auth/Password.pm,
# (c) 2020 Dreamwidth Studios, LLC). IJ adaptations: Log::Log4perl stripped
# in favour of Carp; DW::API::Key -> LJ::API::Key; namespace renamed.
#

package LJ::Auth::Password;

use strict;
use warnings;
use Carp qw( croak );

use Authen::Passphrase::Clear;
use Authen::Passphrase::BlowfishCrypt;
use Digest::MD5 qw/ md5_hex /;

use LJ::API::Key;
use LJ::Auth::Helpers;

################################################################################
#
# public methods
#

# $ok = LJ::Auth::Password->check( $u, $candidate, %opts )
#
# Returns 1 if $candidate authenticates $u, 0 otherwise. Options for
# transitional clients:
#
#   allow_hpassword   also accept md5_hex(stored_secret) — for clients that
#                     send a pre-hashed password rather than the cleartext.
#   allow_api_keys    also accept any of the user's active API keys as the
#                     candidate secret (the XML-RPC challenge-response path).
sub check {
    my ( $class, $u, $password, %opts ) = @_;

    # NOTE: DW guards this with `return 0 unless $u->is_person`. IJ does
    # NOT — LJ::auth_okay authenticates any journaltype against the stored
    # credential (community/shared journals get a blank password on conversion,
    # which simply never matches). Dropping the guard preserves that behaviour;
    # a blank/absent stored secret can't authenticate because the check helper
    # requires a non-empty value.
    return $class->_check_modern_dversion( $u, $password, %opts );
}

# LJ::Auth::Password->set( $u, $newpass, %opts )
#
# Writes the user's password as bcrypt(plaintext) wrapped in AES into
# `password2`. (The `force_bcrypt` opt is a no-op — there is no other storage
# format — but it's still accepted so callers that pass it keep working.)
sub set {
    my ( $class, $u, $password, %opts ) = @_;

    my $dbh = LJ::get_db_writer()
        or croak 'Failed to get database writer.';

    my $encrypted_password_token =
        LJ::Auth::Helpers->encrypt_token( $class->_bcrypt_password($password) );

    # INSERT ... ON DUPLICATE KEY UPDATE, not REPLACE: userid is the primary
    # key, so REPLACE deletes the whole row and re-inserts it, silently
    # discarding totp_secret. Changing a password must not unenroll 2FA.
    $dbh->do(
        q{INSERT INTO password2 (userid, version, password) VALUES (?, ?, ?)
          ON DUPLICATE KEY UPDATE version = VALUES(version), password = VALUES(password)},
        undef, $u->userid, 1, $encrypted_password_token )
        or croak 'Failed to set password hash: ' . $dbh->errstr;

    # Drop the cached cleartext/hash so the next read reloads.
    LJ::MemCache::delete( [ $u->userid, "pw:" . $u->userid ] );
    delete $u->{_password};

    return 1;
}

# LJ::Auth::Password->restore_token( $u, $version, $token )
#
# Puts back a stored credential exactly as it was read from password2 --
# the keyring's password-change undo keeps the previous row's (version,
# password) for its undo window and hands them back here. No hashing, no
# re-encoding: the value is the column's own bytes, so the pepper story is
# password2's and no second decryption path exists.
sub restore_token {
    my ( $class, $u, $version, $token ) = @_;
    croak 'restore_token needs a stored token' unless defined $token && length $token;

    my $dbh = LJ::get_db_writer()
        or croak 'Failed to get database writer.';

    $dbh->do(
        q{INSERT INTO password2 (userid, version, password) VALUES (?, ?, ?)
          ON DUPLICATE KEY UPDATE version = VALUES(version), password = VALUES(password)},
        undef, $u->userid, $version || 1, $token )
        or croak 'Failed to restore password hash: ' . $dbh->errstr;

    LJ::MemCache::delete( [ $u->userid, "pw:" . $u->userid ] );
    delete $u->{_password};

    return 1;
}

# LJ::Auth::Password->clear( $u )
#
# Removes the user's stored credential (used when a community-type change
# strips the password) and invalidates cache. password2 is the sole
# credential store; there is no legacy `password` table to DELETE from.
sub clear {
    my ( $class, $u ) = @_;

    my $dbh = LJ::get_db_writer()
        or croak 'Failed to get database writer.';

    $dbh->do( "DELETE FROM password2 WHERE userid = ?", undef, $u->userid );

    LJ::MemCache::delete( [ $u->userid, "pw:" . $u->userid ] );
    delete $u->{_password};

    return 1;
}

# LJ::Auth::Password->copy_from( $dest_u, $src_u )
#
# Gives $dest_u the same login as $src_u. Used by ChangeJournalType when an
# account adopts its owner's credential. Credentials are one-way (bcrypt under
# an AES pepper), so we cannot recover and re-set the cleartext — we copy the
# stored `password2` token verbatim (it is not user-keyed, so it transfers
# safely).
sub copy_from {
    my ( $class, $dest, $src ) = @_;

    # Copy the encrypted password2 token straight across.
    my $dbh = LJ::get_db_writer()
        or croak 'Failed to get database writer.';

    my ( $version, $stored ) = $dbh->selectrow_array(
        q{SELECT version, password FROM password2 WHERE userid = ? AND version = 1},
        undef, $src->userid );

    unless ( defined $stored && length $stored ) {
        # Source has no credential to copy — leave $dest with none.
        return $class->clear($dest);
    }

    # Same reason as ->set: REPLACE would drop $dest's totp_secret along with
    # the row. $dest keeps its own 2FA enrollment -- only the credential moves.
    $dbh->do(
        q{INSERT INTO password2 (userid, version, password) VALUES (?, ?, ?)
          ON DUPLICATE KEY UPDATE version = VALUES(version), password = VALUES(password)},
        undef, $dest->userid, $version, $stored )
        or croak 'Failed to copy password hash: ' . $dbh->errstr;

    # (No legacy `password` DELETE here — there is no such table; auth reads
    # only password2.)
    LJ::MemCache::delete( [ $dest->userid, "pw:" . $dest->userid ] );
    delete $dest->{_password};

    return 1;
}

################################################################################
#
# internal methods
#

sub _check_modern_dversion {
    my ( $class, $u, $password, %opts ) = @_;

    my $token = $class->_get_password_token($u);
    if ( defined $token && length $token ) {
        my $crypt = Authen::Passphrase::BlowfishCrypt->from_crypt($token);
        return 1 if $crypt->match($password);
    }

    if ( $opts{allow_api_keys} ) {
        return 1 if $class->_check_api_keys( $u, $password, %opts );
    }

    return 0;
}

sub _check_api_keys {
    my ( $class, $u, $password, %opts ) = @_;

    my @keys = @{ LJ::API::Key->get_keys_for_user($u) || [] };
    foreach my $key (@keys) {
        my $crypt = Authen::Passphrase::Clear->new( $key->hash );
        return 1 if $crypt->match($password);

        if ( $opts{allow_hpassword} ) {
            my $hcrypt = Authen::Passphrase::Clear->new( md5_hex( $key->hash ) );
            return 1 if $hcrypt->match($password);
        }
    }

    return 0;
}

# Defunct. Retained only for method resolution.
sub _get_password {
    # There is no plaintext `password` table; cleartext passwords no longer
    # exist — credentials are bcrypt+AES in `password2`. This stub is retained
    # only so callers that referenced it still resolve the method; it must never
    # be reached at runtime. Fail loudly if it is.
    croak 'LJ::Auth::Password::_get_password is defunct: the legacy `password` '
        . 'table was dropped in Phase 3e; cleartext passwords no longer exist.';
}

# Decrypted bcrypt token for a migrated (dversion >= 10) user.
sub _get_password_token {
    my ( $class, $u ) = @_;

    croak 'User password hash is unavailable (dversion < 10).'
        unless $u->dversion >= 10;

    my $dbh = LJ::get_db_writer() or croak "Couldn't get db master";

    my $stored = $dbh->selectrow_array(
        q{SELECT password FROM password2 WHERE userid = ? AND version = 1},
        undef, $u->userid );
    return undef unless defined $stored && length $stored;

    return LJ::Auth::Helpers->decrypt_token($stored);
}

# Storage-agnostic halves of the credential logic, for callers that keep their
# secrets somewhere other than password2.
#
# Master accounts need exactly this and nothing else: the same bcrypt cost, the
# same pepper-wrapped storage format, and the same comparison. Threading a
# storage target through check/set instead would mean changing the signature of
# shipped authentication code, and duck-typing a master as an LJ::User to reuse
# them as-is would cross the boundary LJ::MasterAccount keeps -- a master is a
# credential, not a user, and it has no userid to lend.
#
# One copy of the crypto, two places it is stored.
sub hash_password {
    my ( $class, $password ) = @_;
    return LJ::Auth::Helpers->encrypt_token( $class->_bcrypt_password($password) );
}

# $stored is the wrapped token exactly as it came out of a database column.
# Returns false on anything malformed rather than dying: an unreadable
# credential is a failed login, not a 500 on the login page.
sub token_matches {
    my ( $class, $stored, $password ) = @_;
    return 0 unless defined $stored && length $stored;
    return 0 unless defined $password && length $password;

    my $token = eval { LJ::Auth::Helpers->decrypt_token($stored) };
    return 0 unless defined $token && length $token;

    my $crypt = eval { Authen::Passphrase::BlowfishCrypt->from_crypt($token) };
    return 0 unless $crypt;

    return $crypt->match($password) ? 1 : 0;
}

sub _bcrypt_password {
    my ( $class, $password ) = @_;

    my $crypt = Authen::Passphrase::BlowfishCrypt->new(
        cost        => $LJ::BCRYPT_COST,
        salt_random => 1,
        passphrase  => $password,
    );

    return $crypt->as_crypt;
}

1;
