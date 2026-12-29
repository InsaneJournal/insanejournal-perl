package LJ::API::Key;

# Per-user API keys for XML-RPC clients. Users paste the key into
# their client's "password" field; ljprotocol.pl::check_login
# iterates active keys for the challenge-response check.
#
# The 32-char `hash` column is plaintext (revocable via state='D'),
# scoped to XML-RPC.

use strict;
use warnings;
use Carp;

# Per-key prop ids stored in the `key_props` table. Tinyint range,
# pick small numbers and document them here. Adding a new prop is a
# code-only change (no schema migration needed).
use constant {
    PROP_LABEL      => 1,    # user-supplied human-readable name
    PROP_CREATED_AT => 2,    # epoch seconds, set by new_for_user
};

# new_for_user( $u, %opts )
#   Creates a new API key for $u, persists it, returns the key obj.
#   Recognized opts:
#     label => 'human-readable name for this key'  (optional)
sub new_for_user {
    my ( $self, $u, %opts ) = @_;
    my $user = LJ::want_user($u)
        or croak "need a user!";

    my $id = LJ::alloc_user_counter( $user, 'B' )
        or croak 'Unable to allocate user counter for API key.';

    my $key = LJ::rand_chars(32);
    my $dbw = LJ::get_db_writer() or croak "Failed to get database";
    $dbw->do(
        q{INSERT INTO api_key (userid, keyid, hash, state)
            VALUES (?, ?, ?, 'A')},
        undef, $user->{userid}, $id, $key,
    );
    if ( $dbw->err ) {
        carp "Failed to insert api_key row: " . $dbw->errstr;
        return undef;
    }

    # Always stamp the creation time so the delete UI can show
    # "Created YYYY-MM-DD" when the user didn't bother labelling.
    _write_prop( $dbw, $user->{userid}, $id, PROP_CREATED_AT, time() );

    if ( defined $opts{label} && length $opts{label} ) {
        my $label = $opts{label};
        $label =~ s/^\s+|\s+$//g;
        # Cap at 100 chars; reduces accidental megabytes-of-junk
        # writes without being so tight that "MyJournal-Crossposter
        # for DW" doesn't fit.
        $label = substr( $label, 0, 100 );
        _write_prop( $dbw, $user->{userid}, $id, PROP_LABEL, $label )
            if length $label;
    }

    return $self->_create(
        $user, $id, $key,
        { PROP_LABEL() => $opts{label}, PROP_CREATED_AT() => time() },
    );
}

# Internal — write/replace a single prop row.
sub _write_prop {
    my ( $dbw, $userid, $keyid, $propid, $value ) = @_;
    $dbw->do(
        q{REPLACE INTO key_props (userid, keyid, propid, value)
            VALUES (?, ?, ?, ?)},
        undef, $userid, $keyid, $propid, $value,
    );
}

# get_key( $hash )
#   Class method. Looks up a key by the secret string. Returns the
#   key obj on hit, undef on miss. Memcache-backed (24h TTL). Used
#   by the auth path (challenge_check_login / auth_okay) and by the
#   revoke widget when validating ownership.
sub get_key {
    my ( $class, $hash ) = @_;
    return undef unless $hash;
    my $memkey = "api_key:$hash";

    my $keydata = LJ::MemCache::get($memkey);
    unless ( defined $keydata ) {
        my $dbh = LJ::get_db_writer() or croak "Failed to get database";
        $keydata = $dbh->selectrow_hashref(
            "SELECT keyid, userid, hash FROM api_key WHERE hash = ? AND state = 'A'",
            undef, $hash,
        );
        carp $dbh->errstr if $dbh->err;
        LJ::MemCache::set( $memkey, $keydata, 60 * 60 * 24 );
    }

    return undef unless $keydata;
    my $user = LJ::want_user( $keydata->{userid} ) or return undef;
    return $class->_create( $user, $keydata->{keyid}, $keydata->{hash} );
}

# get_for_user_keyid( $u, $keyid )
#   Class method. Returns the key obj for ($user, keyid), or undef
#   if not found / not active / not owned by $u. Used by the revoke
#   widget so the user is operating on stable per-user ids rather
#   than the secret hash itself.
sub get_for_user_keyid {
    my ( $class, $u, $keyid ) = @_;
    my $user = LJ::want_user($u) or return undef;
    return undef unless defined $keyid && $keyid =~ /^\d+$/;

    my $dbh = LJ::get_db_writer() or croak "Failed to get database";
    my $row = $dbh->selectrow_hashref(
        "SELECT keyid, hash FROM api_key WHERE userid = ? AND keyid = ? AND state = 'A'",
        undef, $user->{userid}, $keyid + 0,
    );
    return undef unless $row;
    return $class->_create( $user, $row->{keyid}, $row->{hash} );
}

# get_keys_for_user( $u )
#   Returns arrayref of key objects (oldest first) or undef if none.
#   Pulls all key_props in a single query so display-name lookups
#   on the delete UI don't fan out to N queries per render.
sub get_keys_for_user {
    my ( $self, $u ) = @_;
    my $user = LJ::want_user($u)
        or croak "need a user!";

    my $dbh  = LJ::get_db_writer() or croak "Failed to get database";
    my $rows = $dbh->selectall_arrayref(
        q{SELECT keyid, hash FROM api_key WHERE userid = ? AND state = 'A'
            ORDER BY keyid ASC},
        { Slice => {} }, $user->{userid},
    );
    carp $dbh->errstr if $dbh->err;
    return undef unless $rows && @$rows;

    # Bulk-load all props for this user's active keys.
    my $propmap = $dbh->selectall_hashref(
        q{SELECT keyid, propid, value FROM key_props WHERE userid = ?},
        [ 'keyid', 'propid' ], undef, $user->{userid},
    ) || {};

    return [
        map {
            my $props = {};
            if ( my $kp = $propmap->{ $_->{keyid} } ) {
                $props->{$_} = $kp->{$_}{value} for keys %$kp;
            }
            $self->_create( $user, $_->{keyid}, $_->{hash}, $props );
        } @$rows
    ];
}

# get_one( $u )
#   Returns the user's first existing key; if they have none, creates
#   one. Useful for "give me a key, generate if missing" callsites.
sub get_one {
    my ( $self, $u ) = @_;
    my $list = $self->get_keys_for_user($u);
    return $list->[0] if $list && @$list;
    return $self->new_for_user($u);
}

# _create( $user, $keyid, $hash, $props )
#   Internal — assemble the key object. Don't call from outside this
#   module; goes through neither persistence nor validation. $props
#   is a hashref keyed on PROP_* constants (label, created_at).
sub _create {
    my ( $class, $user, $keyid, $keyhash, $props ) = @_;
    $props ||= {};
    return bless {
        user       => $user,
        keyid      => $keyid,
        keyhash    => $keyhash,
        label      => $props->{ PROP_LABEL() },
        created_at => $props->{ PROP_CREATED_AT() },
    }, $class;
}

# $key->valid_for_user( $u )
#   True iff the key belongs to $u. Used to gate delete operations.
sub valid_for_user {
    my ( $self, $u ) = @_;
    return 0 unless ref $u && $self->{user};
    return $self->{user}->{userid} == $u->{userid};
}

# $key->hash
#   Returns the secret string (used by ljprotocol's check_login to
#   compute the expected challenge-response).
sub hash { $_[0]->{keyhash} }

# $key->keyid
#   Returns the per-user numeric id (for UI / display).
sub keyid { $_[0]->{keyid} }

# $key->user
#   Returns the LJ::User this key belongs to.
sub user { $_[0]->{user} }

# $key->label
#   Returns the user-supplied label or undef. May be empty string.
sub label { $_[0]->{label} }

# $key->created_at
#   Returns the epoch creation time, or undef on legacy rows that
#   predate prop tracking.
sub created_at { $_[0]->{created_at} }

# $key->display_name
#   Pretty name for UI: the user's label if they gave one, otherwise
#   "Created YYYY-MM-DD HH:MM" from the creation timestamp, otherwise
#   "Key #<id>" as a last-resort fallback.
sub display_name {
    my ($self) = @_;
    return $self->{label} if defined $self->{label} && length $self->{label};
    if ( my $t = $self->{created_at} ) {
        my @lt = localtime($t);
        return sprintf( "Created %04d-%02d-%02d %02d:%02d",
                        $lt[5] + 1900, $lt[4] + 1, $lt[3], $lt[2], $lt[1] );
    }
    return "Key #" . $self->{keyid};
}

# $key->delete( $u )
#   Marks the key as inactive (state='D'). $u must own the key.
#   Invalidates the memcache entry. Returns 1 on success, undef on
#   error.
sub delete {
    my ( $self, $u ) = @_;
    my $user = LJ::want_user($u)
        or croak "need a user!";

    $self->valid_for_user($user)
        or croak "key doesn't belong to user";

    my $memkey = "api_key:" . $self->{keyhash};
    my $dbw = LJ::get_db_writer() or croak "Failed to get database";
    $dbw->do(
        q{UPDATE api_key SET state = 'D' WHERE state = 'A' AND hash = ?},
        undef, $self->{keyhash},
    );
    LJ::MemCache::delete($memkey);

    return undef if $dbw->err;
    return 1;
}

# Permission stubs — every active key is currently full-access.
# Reserved for future per-key scoping.
sub can_read  { 1 }
sub can_write { 1 }

1;
