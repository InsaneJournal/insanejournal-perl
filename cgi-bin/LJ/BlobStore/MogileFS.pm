#!/usr/bin/perl
#
# LJ::BlobStore::MogileFS — MogileFS backend for the LJ::BlobStore registry.
#
# Thin shim over LJ::mogclient(): just enough surface to satisfy the
# store/retrieve/exists/delete contract that LJ::BlobStore::dispatch
# expects. We intentionally do NOT touch cgi-bin/MogileFS.pm or
# cgi-bin/MogileFS/Client.pm — those files keep working unchanged for
# the bytes-flowing path during the migration window, and they get
# deleted wholesale in phase 6 when this shim goes with them.
#
# Namespace → MogileFS class mapping comes from %LJ::MOGILEFS_CONFIG
# (the existing config dial — `userpics` is class id 3 per
# ljdefaults.pl line 194). We don't duplicate that table here; we
# resolve symbolically (`'userpic'` → `'userpics'`) and let the
# MogileFS::Client API handle the int-id mapping.
#
# Inert unless @LJ::BLOBSTORES includes `mogilefs => {}`.

package LJ::BlobStore::MogileFS;

use strict;
use warnings;
use Carp qw(carp);

our $VERSION = '0.01';

# Default IJ namespace → MogileFS class-name mapping. Override per-
# instance via `class_map` in the @LJ::BLOBSTORES config block if a
# new namespace ever wants a different class.
my %DEFAULT_CLASS_MAP = (
    userpic => 'userpics',
    captcha => 'captcha',
);

sub new {
    my ($class, %opts) = @_;
    my $self = bless {
        class_map => $opts{class_map} || { %DEFAULT_CLASS_MAP },
    }, $class;
    return $self;
}

sub _client {
    # Defer to ljlib.pl's lazy singleton. mogclient() returns undef if
    # %LJ::MOGILEFS_CONFIG isn't populated (e.g. on dev without
    # MogileFS), in which case every call short-circuits to undef.
    return LJ::mogclient();
}

sub _class_for {
    my ($self, $namespace) = @_;
    return $self->{class_map}{$namespace};
}

# ----------------------------------------------------------------------
# Public API

sub store {
    my ($self, $namespace, $key, $blobref) = @_;
    my $mog = $self->_client or return undef;
    my $cls = $self->_class_for($namespace);
    return undef unless defined $cls;
    my $bytes = ref($blobref) ? $$blobref : $blobref;

    my $fh = eval { $mog->new_file($key, $cls) };
    if ($@ || !$fh) {
        carp "BlobStore::MogileFS::store: new_file($key,$cls) failed: "
           . ($@ || 'undef fh');
        return undef;
    }
    $fh->print($bytes);
    my $rv = eval { $fh->close };
    if ($@ || !$rv) {
        carp "BlobStore::MogileFS::store: close($key) failed: "
           . ($@ || 'rv=false');
        return undef;
    }
    return 1;
}

sub retrieve {
    my ($self, $namespace, $key) = @_;
    my $mog = $self->_client or return undef;
    my $bytes_ref = eval { $mog->get_file_data($key) };
    if ($@) {
        carp "BlobStore::MogileFS::retrieve: get_file_data($key) failed: $@";
        return undef;
    }
    return undef unless defined $bytes_ref;
    # MogileFS::Client returns a scalar ref already.
    return $bytes_ref;
}

sub exists {
    my ($self, $namespace, $key) = @_;
    my $mog = $self->_client or return 0;
    # get_paths returns a list of URLs that serve the bytes. Empty list
    # / undef = the key isn't tracked.
    my @paths = eval { $mog->get_paths($key) };
    return @paths ? 1 : 0;
}

sub delete {
    my ($self, $namespace, $key) = @_;
    my $mog = $self->_client or return undef;
    # MogileFS::Client::delete returns true on success; raises on
    # transport error. Treat "key wasn't there" as success — same
    # semantics LJ::BlobStore::delete relies on for broadcast deletes.
    my $rv = eval { $mog->delete($key) };
    if ($@ && $@ !~ /unknown_key/i) {
        carp "BlobStore::MogileFS::delete: delete($key) failed: $@";
        return undef;
    }
    return 1;
}

1;
