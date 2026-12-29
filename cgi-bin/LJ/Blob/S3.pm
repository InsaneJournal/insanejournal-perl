#!/usr/bin/perl
#
# LJ::Blob::S3 — minimal Amazon S3 client.
#
# A thin wrapper around LWP::UserAgent that signs requests with AWS
# Signature Version 4 and exposes get/put/delete/head against a single
# bucket. No CPAN deps beyond what already ships in the base image
# (LWP, Digest::SHA, Time::Piece).
#
# Credential resolution order:
#   1. ECS task role  — fetched from
#      http://169.254.170.2$AWS_CONTAINER_CREDENTIALS_RELATIVE_URI
#      and cached until the returned Expiration timestamp.
#   2. EC2 instance role — IMDSv2 fetch from 169.254.169.254 (kept here
#      for local-on-EC2 dev; not used by the ECS task path).
#   3. Environment variables AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY
#      (+ optional AWS_SESSION_TOKEN).
#   4. ~/.aws/credentials, profile from $ENV{AWS_PROFILE} (default
#      "default"). Convenience for local Docker dev.
#
# When none of the above yields credentials we return undef from new()
# so callers can degrade gracefully (e.g. profile CSS just doesn't
# render in dev with no creds).
#
# This is intentionally a small, focused implementation. If we ever
# need multipart upload, presigned URLs, or per-request retry policy
# we'll either extend this or pull in Net::Amazon::S3.

package LJ::Blob::S3;

use strict;
use warnings;
use LWP::UserAgent ();
use HTTP::Request ();
use Digest::SHA qw(sha256_hex hmac_sha256 hmac_sha256_hex);
use Time::HiRes ();
use POSIX qw(strftime);
use JSON::PP ();

our $VERSION = '0.01';

# Per-process cache of {access_key, secret_key, session_token, expires_at}
my $CRED_CACHE;

sub new {
    my ($class, %opts) = @_;
    my $bucket = $opts{bucket} or die "LJ::Blob::S3: bucket required";
    my $self = bless {
        bucket => $bucket,
        region => $opts{region} || $LJ::AWS_REGION || 'us-east-2',
        ua     => $opts{ua}     || LWP::UserAgent->new(timeout => 10),
    }, $class;

    # If we can't resolve creds at construction time, return undef so
    # the caller can detect "S3 is unavailable here" without dying.
    return undef unless $self->_creds;

    return $self;
}

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

sub put {
    my ($self, $key, $bytes, %opts) = @_;
    my $ct = $opts{content_type} || 'application/octet-stream';
    my $req = HTTP::Request->new('PUT', $self->_url($key));
    $req->header('Content-Type', $ct);
    # Optional Cache-Control override. Most callers (e.g. ProfileCSS)
    # reuse the same key when content changes, so they want S3's
    # default behaviour (no Cache-Control header → browsers may
    # revalidate). Content-addressed callers (userpics via
    # LJ::BlobStore::S3) pass an explicit cache_control = "public,
    # max-age=..., immutable" because their keys never collide on
    # different bytes.
    $req->header('Cache-Control', $opts{cache_control})
        if defined $opts{cache_control} && length $opts{cache_control};
    $req->content($bytes);
    return $self->_send($req);
}

sub get {
    my ($self, $key) = @_;
    my $req = HTTP::Request->new('GET', $self->_url($key));
    my $res = $self->_send($req);
    return undef unless $res && $res->is_success;
    return $res->decoded_content;
}

sub delete {
    my ($self, $key) = @_;
    my $req = HTTP::Request->new('DELETE', $self->_url($key));
    return $self->_send($req);
}

sub exists {
    my ($self, $key) = @_;
    my $req = HTTP::Request->new('HEAD', $self->_url($key));
    my $res = $self->_send($req);
    return $res && $res->is_success ? 1 : 0;
}

# ---------------------------------------------------------------------------
# Internals
# ---------------------------------------------------------------------------

sub _url {
    my ($self, $key) = @_;
    # Path-style addressing avoids DNS-name SSL cert problems for
    # bucket names with dots; for our flat bucket name virtual-host
    # style would also be fine. Path-style is simpler.
    $key =~ s!^/+!!;
    return "https://s3.$self->{region}.amazonaws.com/$self->{bucket}/$key";
}

# Sign and send a request, returning the HTTP::Response.
sub _send {
    my ($self, $req) = @_;
    my $creds = $self->_creds or return undef;

    $self->_sign($req, $creds);
    return $self->{ua}->request($req);
}

# Resolve AWS credentials. Returns hashref { access_key, secret_key,
# session_token, expires_at } or undef.
sub _creds {
    my ($self) = @_;

    if ($CRED_CACHE && (!$CRED_CACHE->{expires_at}
                        || $CRED_CACHE->{expires_at} > time() + 60)) {
        return $CRED_CACHE;
    }

    my $c = $self->_creds_ecs_task_role
         || $self->_creds_ec2_instance_role
         || $self->_creds_env
         || $self->_creds_file;

    return undef unless $c;
    $CRED_CACHE = $c;
    return $c;
}

# Read a single Apache subprocess_env value if running under mod_perl.
# Falls back to undef on non-Apache callers (workers, CLI scripts).
sub _subprocess_env {
    my ($name) = @_;
    my $val;
    eval {
        require Apache2::RequestUtil;
        my $r = Apache2::RequestUtil->request;
        $val = $r->subprocess_env($name) if $r;
    };
    return $val;
}

sub _creds_ecs_task_role {
    my ($self) = @_;
    # ECS Fargate injects AWS_CONTAINER_CREDENTIALS_RELATIVE_URI at
    # task startup. Sources, in preference order:
    #   1. %ENV — works for workers and CLI scripts (non-Apache)
    #   2. $r->subprocess_env — mod_perl 2 path; httpd.conf PassEnv
    #      lands the value here, NOT in %ENV (which is why the env
    #      probe always shows unset under apache despite PassEnv)
    #   3. /home/lj/etc/container-aws-env — file written by
    #      startup_script-apache2.sh while it still had root + env;
    #      belt-and-suspenders, kept so a future mod_perl config
    #      change can't silently lose creds before we notice
    my $key = 'AWS_CONTAINER_CREDENTIALS_RELATIVE_URI';
    my $rel = $ENV{$key} // _subprocess_env($key) // _read_container_env($key);
    return undef unless $rel;
    my $url = "http://169.254.170.2$rel";
    my $res = $self->{ua}->get($url);
    return undef unless $res->is_success;
    my $j = eval { JSON::PP::decode_json($res->decoded_content) } or return undef;
    return {
        access_key    => $j->{AccessKeyId},
        secret_key    => $j->{SecretAccessKey},
        session_token => $j->{Token},
        expires_at    => $self->_parse_iso8601($j->{Expiration}),
    };
}

# Read a single value from /home/lj/etc/container-aws-env (written by
# startup_script-apache2.sh while it still had access to the original
# container env). Belt-and-suspenders fallback after %ENV + subprocess_env.
sub _read_container_env {
    my ($name) = @_;
    open my $fh, '<', '/home/lj/etc/container-aws-env' or return undef;
    while (my $line = <$fh>) {
        chomp $line;
        if ($line =~ /^\Q$name\E=(.*)$/) {
            close $fh;
            return $1;
        }
    }
    close $fh;
    return undef;
}


sub _creds_ec2_instance_role {
    my ($self) = @_;
    # IMDSv2 — fetch a token first, then use it to fetch the role and creds.
    my $token_req = HTTP::Request->new('PUT', 'http://169.254.169.254/latest/api/token');
    $token_req->header('X-aws-ec2-metadata-token-ttl-seconds' => 60);
    my $tok_res = eval { $self->{ua}->request($token_req) };
    return undef unless $tok_res && $tok_res->is_success;
    my $token = $tok_res->decoded_content;

    my $role_req = HTTP::Request->new('GET', 'http://169.254.169.254/latest/meta-data/iam/security-credentials/');
    $role_req->header('X-aws-ec2-metadata-token' => $token);
    my $role_res = eval { $self->{ua}->request($role_req) };
    return undef unless $role_res && $role_res->is_success;
    my $role = $role_res->decoded_content;
    chomp $role;
    return undef unless $role;

    my $cred_req = HTTP::Request->new('GET', "http://169.254.169.254/latest/meta-data/iam/security-credentials/$role");
    $cred_req->header('X-aws-ec2-metadata-token' => $token);
    my $cred_res = eval { $self->{ua}->request($cred_req) };
    return undef unless $cred_res && $cred_res->is_success;
    my $j = eval { JSON::PP::decode_json($cred_res->decoded_content) } or return undef;
    return {
        access_key    => $j->{AccessKeyId},
        secret_key    => $j->{SecretAccessKey},
        session_token => $j->{Token},
        expires_at    => $self->_parse_iso8601($j->{Expiration}),
    };
}

sub _creds_env {
    return undef unless $ENV{AWS_ACCESS_KEY_ID} && $ENV{AWS_SECRET_ACCESS_KEY};
    return {
        access_key    => $ENV{AWS_ACCESS_KEY_ID},
        secret_key    => $ENV{AWS_SECRET_ACCESS_KEY},
        session_token => $ENV{AWS_SESSION_TOKEN},
        expires_at    => 0,
    };
}

sub _creds_file {
    my $profile = $ENV{AWS_PROFILE} || 'default';
    my $home = $ENV{HOME} || (getpwuid($<))[7];
    return undef unless $home;
    my $path = "$home/.aws/credentials";
    return undef unless -r $path;
    open my $fh, '<', $path or return undef;
    my ($section, %p);
    while (my $line = <$fh>) {
        chomp $line;
        if ($line =~ /^\s*\[([^\]]+)\]\s*$/) {
            $section = $1;
        } elsif (defined $section && $section eq $profile && $line =~ /^\s*(\w+)\s*=\s*(.+?)\s*$/) {
            $p{lc $1} = $2;
        }
    }
    close $fh;
    return undef unless $p{aws_access_key_id} && $p{aws_secret_access_key};
    return {
        access_key    => $p{aws_access_key_id},
        secret_key    => $p{aws_secret_access_key},
        session_token => $p{aws_session_token},
        expires_at    => 0,
    };
}

sub _parse_iso8601 {
    my ($self, $s) = @_;
    return 0 unless $s;
    # YYYY-MM-DDTHH:MM:SSZ
    my @t = $s =~ /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})/ or return 0;
    require Time::Local;
    return Time::Local::timegm($t[5], $t[4], $t[3], $t[2], $t[1] - 1, $t[0]);
}

# ---------------------------------------------------------------------------
# AWS Signature Version 4
# Reference: https://docs.aws.amazon.com/general/latest/gr/sigv4_signing.html
# ---------------------------------------------------------------------------
sub _sign {
    my ($self, $req, $creds) = @_;
    my $now = time();
    my $amzdate   = strftime('%Y%m%dT%H%M%SZ', gmtime($now));
    my $datestamp = strftime('%Y%m%d',         gmtime($now));
    my $service   = 's3';
    my $region    = $self->{region};

    # Compute the payload hash. Always sign the body — UNSIGNED-PAYLOAD
    # is allowed but signing is simpler and works for our small writes.
    my $body = defined $req->content ? $req->content : '';
    my $payload_hash = sha256_hex($body);

    my $uri = $req->uri;
    my $host = $uri->host;
    # Canonical URI is the path portion, URI-encoded except for `/`.
    my $canonical_uri = $uri->path;
    $canonical_uri = '/' unless length $canonical_uri;
    # Re-encode each path segment so spaces and special chars become %xx,
    # but keep the slashes that separate them intact.
    $canonical_uri = join('/', map {
        my $p = $_;
        $p =~ s/([^A-Za-z0-9\-._~])/sprintf('%%%02X', ord($1))/ge;
        $p;
    } split('/', $canonical_uri, -1));

    # Canonical query: sorted by key, value-encoded
    my @qs;
    if (defined $uri->query) {
        for my $kv (split /&/, $uri->query) {
            my ($k, $v) = split /=/, $kv, 2;
            $v //= '';
            push @qs, [$k, $v];
        }
    }
    my $canonical_qs = join('&', map { "$_->[0]=$_->[1]" }
                             sort { $a->[0] cmp $b->[0] } @qs);

    # Canonical headers — host, x-amz-content-sha256, x-amz-date are
    # required. x-amz-security-token added when using temporary creds.
    $req->header('Host'                  => $host)               unless $req->header('Host');
    $req->header('x-amz-content-sha256'  => $payload_hash);
    $req->header('x-amz-date'            => $amzdate);
    $req->header('x-amz-security-token'  => $creds->{session_token})
        if $creds->{session_token};

    my @signed_hdrs = sort { $a cmp $b } map { lc } qw(host x-amz-content-sha256 x-amz-date);
    push @signed_hdrs, 'x-amz-security-token' if $creds->{session_token};
    @signed_hdrs = sort { $a cmp $b } @signed_hdrs;
    my $signed_hdrs_str = join(';', @signed_hdrs);

    my $canonical_headers = '';
    for my $h (@signed_hdrs) {
        my $v = $req->header($h);
        $v = '' unless defined $v;
        $v =~ s/^\s+|\s+$//g;
        $canonical_headers .= "$h:$v\n";
    }

    my $canonical_request = join("\n",
        $req->method,
        $canonical_uri,
        $canonical_qs,
        $canonical_headers,
        $signed_hdrs_str,
        $payload_hash,
    );

    my $algorithm     = 'AWS4-HMAC-SHA256';
    my $credential_scope = "$datestamp/$region/$service/aws4_request";
    my $string_to_sign = join("\n",
        $algorithm,
        $amzdate,
        $credential_scope,
        sha256_hex($canonical_request),
    );

    # Derive the signing key
    my $k_date    = hmac_sha256($datestamp,    'AWS4' . $creds->{secret_key});
    my $k_region  = hmac_sha256($region,       $k_date);
    my $k_service = hmac_sha256($service,      $k_region);
    my $k_signing = hmac_sha256('aws4_request', $k_service);
    my $signature = hmac_sha256_hex($string_to_sign, $k_signing);

    my $auth = "$algorithm Credential=$creds->{access_key}/$credential_scope, "
             . "SignedHeaders=$signed_hdrs_str, "
             . "Signature=$signature";
    $req->header(Authorization => $auth);
}

1;
