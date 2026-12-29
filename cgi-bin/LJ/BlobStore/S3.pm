#!/usr/bin/perl
#
# LJ::BlobStore::S3 — S3 backend for the LJ::BlobStore registry.
#
# Wraps LJ::Blob::S3 (the existing Sigv4 client used by ProfileCSS) so
# we don't reimplement signing, credential resolution, or HTTP
# plumbing. One LJ::Blob::S3 instance per (bucket, region); cached in
# module state so a long-running mod_perl child doesn't churn UAs.
#
# Key layout: `<namespace>/<aa>/<bb>/<md5(key)>` where `aa`/`bb` are
# the first two byte-pairs of md5(key). The hashed prefix avoids S3
# hot-prefix throttling and is CloudFront-friendly (lexical
# distribution stays uniform). Modeled on Dreamwidth's
# DW::BlobStore::S3::get_location_for_key.
#
# `_get_object_url($key)` is the *only* place a publicly-visible URL
# is constructed. When CloudFront eventually fronts the bucket, we
# flip this one helper from `https://s3.<region>.amazonaws.com/...`
# to `https://<cf-dist>.cloudfront.net/...` and every caller picks
# up the change for free. The byte-access path (read/write to S3
# from the apache2 process or the migration dispatcher) keeps using
# the raw S3 endpoint regardless — CF is for outbound traffic, not
# server-side reads.

package LJ::BlobStore::S3;

use strict;
use warnings;
use Carp qw(carp);
use Digest::MD5 qw(md5_hex);
use LJ::Blob::S3 ();

our $VERSION = '0.01';

# Per-process LJ::Blob::S3 cache, keyed by "<bucket>|<region>".
my %CLIENT_CACHE;

sub new {
    my ($class, %opts) = @_;
    my $bucket = $opts{bucket} or do {
        carp "LJ::BlobStore::S3: bucket required";
        return undef;
    };
    my $region = $opts{region} || $LJ::AWS_REGION || 'us-east-2';

    my $self = bless {
        bucket => $bucket,
        region => $region,
    }, $class;

    # We don't construct the LJ::Blob::S3 client until the first
    # operation, so a misconfigured @LJ::BLOBSTORES entry that
    # would error at credential resolution time doesn't break the
    # whole registry at module load.
    return $self;
}

# ----------------------------------------------------------------------
# Internals

sub _client {
    my $self = shift;
    my $cache_key = "$self->{bucket}|$self->{region}";
    return $CLIENT_CACHE{$cache_key} if $CLIENT_CACHE{$cache_key};
    my $cli = LJ::Blob::S3->new(
        bucket => $self->{bucket},
        region => $self->{region},
    );
    if (!$cli) {
        carp "LJ::BlobStore::S3: LJ::Blob::S3 client construction "
           . "returned undef (no AWS creds resolvable?) for "
           . "bucket=$self->{bucket} region=$self->{region}";
        return undef;
    }
    $CLIENT_CACHE{$cache_key} = $cli;
    return $cli;
}

# Build the on-disk-equivalent S3 object key for ($namespace, $key).
# md5 keeps the prefix uniform regardless of the namespace's natural
# distribution (userpic keys are `up:<userid>:<picid>` which sorts by
# userid — without hashing, big users would land on adjacent prefixes
# and hot-spot S3).
sub _object_key {
    my ($self, $namespace, $key) = @_;
    my $hash = md5_hex("$namespace:$key");
    my $aa   = substr($hash, 0, 2);
    my $bb   = substr($hash, 2, 2);
    return "$namespace/$aa/$bb/$hash";
}

# Externally-visible URL for an object. Single seam for any future
# CDN substitution.
sub _get_object_url {
    my ($self, $namespace, $key) = @_;
    my $okey = $self->_object_key($namespace, $key);
    return "https://s3.$self->{region}.amazonaws.com/$self->{bucket}/$okey";
}

# Content-Type for a stored object. An explicit `content_type` in the
# `extras` arg to store() always wins; otherwise sniff the leading
# magic bytes.
#
# Sniffing rather than guessing per namespace: userpics are PNG, JPEG
# or GIF in roughly 79:19:2 proportion, so any single fixed guess
# mislabels most of them. Mislabeling still *renders* — browsers sniff
# <img> bodies and ignore the header — but Content-Type is what
# "Save image as..." names the downloaded file, so an animated GIF
# lands on disk as a .jpeg that the user's image tools then reject.
sub _content_type_for {
    my ($self, $namespace, $extras, $bytesref) = @_;
    return $extras->{content_type} if $extras && $extras->{content_type};

    my $head = ref $bytesref ? substr($$bytesref, 0, 8) : '';
    return 'image/gif'  if $head =~ /^GIF8[79]a/;
    return 'image/png'  if $head =~ /^\x89PNG\r\n\x1a\n/;
    return 'image/jpeg' if $head =~ /^\xff\xd8\xff/;

    return 'application/octet-stream';
}

# ----------------------------------------------------------------------
# Public API expected by LJ::BlobStore

sub store {
    my ($self, $namespace, $key, $blobref, %extras) = @_;
    my $cli = $self->_client or return undef;
    my $bytes = ref($blobref) ? $$blobref : $blobref;
    my $okey  = $self->_object_key($namespace, $key);
    my $ct    = $self->_content_type_for($namespace, \%extras, \$bytes);

    # Cache-Control on userpic objects: the (namespace, key) tuple is
    # content-addressed (`up:<userid>:<picid>` for userpics — picids
    # never get reused with different bytes), so clients can cache
    # forever. `immutable` tells the browser not to even revalidate on
    # reload. A future CloudFront layer in front of the bucket re-emits
    # these headers automatically. Other namespaces fall back to S3's
    # default (no Cache-Control), which is the right answer for keys
    # that may be overwritten with different bytes (ProfileCSS calls
    # LJ::Blob::S3 directly and isn't affected).
    my $cache_control = $extras{cache_control};
    if (!defined $cache_control && $namespace eq 'userpic') {
        $cache_control = 'public, max-age=31536000, immutable';
    }

    my $res = $cli->put(
        $okey, $bytes,
        content_type => $ct,
        (defined $cache_control ? (cache_control => $cache_control) : ()),
    );
    # LJ::Blob::S3->put returns the HTTP::Response. Treat 2xx as success.
    return 1 if $res && $res->is_success;
    carp sprintf("BlobStore::S3 store failed: namespace=%s key=%s status=%s body=%s",
        $namespace, $okey,
        ($res ? $res->status_line : 'no response'),
        substr($res ? ($res->decoded_content // '') : '', 0, 200));
    return undef;
}

sub retrieve {
    my ($self, $namespace, $key) = @_;
    my $cli = $self->_client or return undef;
    my $okey = $self->_object_key($namespace, $key);
    my $bytes = $cli->get($okey);
    return undef unless defined $bytes;
    return \$bytes;
}

sub exists {
    my ($self, $namespace, $key) = @_;
    my $cli = $self->_client or return 0;
    my $okey = $self->_object_key($namespace, $key);
    return $cli->exists($okey) ? 1 : 0;
}

sub delete {
    my ($self, $namespace, $key) = @_;
    my $cli = $self->_client or return undef;
    my $okey = $self->_object_key($namespace, $key);
    my $res = $cli->delete($okey);
    # S3 returns 204 No Content on successful delete; LWP treats 204
    # as success. A delete of a non-existent object also returns 204
    # (idempotent), which is what we want for the broadcast-delete
    # semantics in LJ::BlobStore::delete.
    return ($res && $res->is_success) ? 1 : undef;
}

1;
