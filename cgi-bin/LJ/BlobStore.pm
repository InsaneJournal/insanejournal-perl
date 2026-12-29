#!/usr/bin/perl
#
# LJ::BlobStore — registry + dispatch over multiple blob backends.
#
# This is the public API every caller uses to store, retrieve, exist-
# check, and delete an opaque chunk of bytes by (namespace, key).
# Backends register themselves via @LJ::BLOBSTORES in priority order:
#
#   @LJ::BLOBSTORES = (
#       s3       => { bucket => 'ij-userpics', region => 'us-east-2' },
#       mogilefs => {},
#   );
#
# `store()` writes to the *first* backend that accepts the write.
# `retrieve()` tries backends in priority order, and on a hit from a
# non-first backend, *cascade-stores* the bytes back into the higher-
# priority backend(s). That's how we transparently warm S3 from
# MogileFS during the migration window: the hot read path lazily
# populates S3, even before the explicit migration script touches the
# row. The `userpic2.location` bookkeeping update is *not* done here —
# the cascade-store is byte-level only; the migration script owns the
# DB write because it has the cluster connection.
#
# `delete()` broadcasts to all configured backends so a deletion on
# the source-of-truth side doesn't leave an orphan in S3.
#
# Inert when `@LJ::BLOBSTORES` is empty; hot paths fall through to
# whatever the caller normally uses.

package LJ::BlobStore;

use strict;
use warnings;
use Carp qw(carp);

our $VERSION = '0.01';

# Per-process cache of instantiated backends, parallel to the user-
# supplied @LJ::BLOBSTORES list. Reset by reload() if config changes
# at runtime (rare; mostly useful for tests).
my @CACHE;

# Build / fetch the per-process backend list. Returns a list of
# blessed backend objects in priority order.
sub _stores {
    return @CACHE if @CACHE;

    # @LJ::BLOBSTORES is set by ljconfig.pl in deployed environments;
    # silence the "used only once" warning that fires when this module
    # is perl -c'd in isolation against an empty config.
    no warnings 'once';
    my @cfg = @LJ::BLOBSTORES;
    while (my ($type, $conf) = splice @cfg, 0, 2) {
        my $class = "LJ::BlobStore::" . _classname_for($type);
        eval "require $class; 1"
            or do { carp "BlobStore: failed to load $class: $@"; next };
        my $obj = eval { $class->new(%{ $conf || {} }) };
        if ($@ || !$obj) {
            carp "BlobStore: $class->new failed: " . ($@ || 'returned undef');
            next;
        }
        push @CACHE, $obj;
    }
    return @CACHE;
}

sub _classname_for {
    my $type = shift;
    # 's3' → 'S3', 'mogilefs' → 'MogileFS', 'foo_bar' → 'FooBar'
    my %canon = ( s3 => 'S3', mogilefs => 'MogileFS' );
    return $canon{$type} if $canon{$type};
    return join('', map { ucfirst } split /_/, $type);
}

# reload() — drop the per-process cache so the next call rebuilds
# from the current @LJ::BLOBSTORES. Useful in tests; not used in
# production hot paths.
sub reload {
    @CACHE = ();
}

# ----------------------------------------------------------------------
# store($namespace, $key, $blobref) → 1 on success, undef on failure
#
# Hands the bytes to the first backend that accepts the write. We
# don't broadcast on store — only one source of truth at a time. The
# *next* read will cascade-warm any higher-priority backend that was
# unconfigured at write time.
sub store {
    my ($class, $namespace, $key, $blobref) = @_;
    my @stores = _stores();
    return _no_store_configured() unless @stores;

    for my $store (@stores) {
        my $rv = eval { $store->store($namespace, $key, $blobref) };
        if ($@) {
            carp "BlobStore::store: " . ref($store) . " threw: $@";
            next;
        }
        return 1 if $rv;
    }
    return undef;
}

# ----------------------------------------------------------------------
# retrieve($namespace, $key) → scalar ref to bytes, or undef
#
# Try each backend in order. On a hit from a non-first backend,
# cascade-store the bytes into every higher-priority backend so future
# reads hit the warmer path. Cascade-store failures are warned but not
# fatal — the read still succeeds.
sub retrieve {
    my ($class, $namespace, $key) = @_;
    my @stores = _stores();
    return _no_store_configured() unless @stores;

    my @missed;
    for my $store (@stores) {
        my $bytes = eval { $store->retrieve($namespace, $key) };
        if ($@) {
            carp "BlobStore::retrieve: " . ref($store) . " threw: $@";
            push @missed, $store;
            next;
        }
        if (defined $bytes) {
            # Cascade-store into every higher-priority backend that
            # missed. Best-effort — don't fail the read on a
            # cascade-store failure.
            for my $miss (@missed) {
                eval { $miss->store($namespace, $key, $bytes) };
                if ($@) {
                    carp "BlobStore::retrieve: cascade-store into "
                       . ref($miss) . " failed: $@";
                }
            }
            return $bytes;
        }
        push @missed, $store;
    }
    return undef;
}

# ----------------------------------------------------------------------
# exists($namespace, $key) → 1 if any backend has it, else 0
sub exists {
    my ($class, $namespace, $key) = @_;
    my @stores = _stores();
    return 0 unless @stores;

    for my $store (@stores) {
        my $rv = eval { $store->exists($namespace, $key) };
        carp "BlobStore::exists: " . ref($store) . " threw: $@" if $@;
        return 1 if $rv;
    }
    return 0;
}

# ----------------------------------------------------------------------
# delete($namespace, $key) → number of backends that reported success
#
# Broadcast — we want the bytes gone from every backend that has them.
# Returning a count rather than a boolean lets callers detect partial
# failure (e.g. mogile reports gone but S3 errored).
sub delete {
    my ($class, $namespace, $key) = @_;
    my @stores = _stores();
    return 0 unless @stores;

    my $ok = 0;
    for my $store (@stores) {
        my $rv = eval { $store->delete($namespace, $key) };
        if ($@) {
            carp "BlobStore::delete: " . ref($store) . " threw: $@";
            next;
        }
        $ok++ if $rv;
    }
    return $ok;
}

sub _no_store_configured { return undef; }

1;
