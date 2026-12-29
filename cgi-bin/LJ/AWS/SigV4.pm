#!/usr/bin/perl
#
# LJ::AWS::SigV4 — AWS credential resolution + SigV4 signing.
# Shared across all AWS API clients (LJ::Mail::SES, LJ::CloudFront, ...).
#
# Public API:
#   my $creds = LJ::AWS::SigV4->credentials($ua);
#       returns { access_key, secret_key, session_token, expires_at }
#       or undef. Cached process-wide until ~60s before expiry.
#
#   LJ::AWS::SigV4->sign($req, $creds, $service, $region);
#       mutates HTTP::Request in place, adding x-amz-date,
#       x-amz-content-sha256, and Authorization headers.
#
# Credential resolution: ECS task role → EC2 IMDSv2 → env vars →
# ~/.aws/credentials.

package LJ::AWS::SigV4;

use strict;
use warnings;
use LWP::UserAgent ();
use HTTP::Request ();
use Digest::SHA qw(sha256_hex hmac_sha256 hmac_sha256_hex);
use POSIX qw(strftime);
use JSON::PP ();

our $VERSION = '0.01';

my $CRED_CACHE;

# ---------------------------------------------------------------------------
# Credentials
# ---------------------------------------------------------------------------

sub credentials {
    my ($class, $ua) = @_;
    if ($CRED_CACHE && (!$CRED_CACHE->{expires_at}
                        || $CRED_CACHE->{expires_at} > time() + 60)) {
        return $CRED_CACHE;
    }
    $ua ||= LWP::UserAgent->new(timeout => 10);
    my $c = _creds_ecs_task_role($ua)
         || _creds_ec2_instance_role($ua)
         || _creds_env()
         || _creds_file();
    return undef unless $c;
    $CRED_CACHE = $c;
    return $c;
}

sub _creds_ecs_task_role {
    my ($ua) = @_;
    # See LJ::Blob::S3::_creds_ecs_task_role for the source-priority
    # rationale. tl;dr: under mod_perl 2, PassEnv lands the value in
    # $r->subprocess_env, not %ENV.
    my $key = 'AWS_CONTAINER_CREDENTIALS_RELATIVE_URI';
    my $rel = $ENV{$key} // _subprocess_env($key) // _read_container_env($key);
    return undef unless $rel;
    my $res = $ua->get("http://169.254.170.2$rel");
    return undef unless $res->is_success;
    my $j = eval { JSON::PP::decode_json($res->decoded_content) } or return undef;
    return {
        access_key    => $j->{AccessKeyId},
        secret_key    => $j->{SecretAccessKey},
        session_token => $j->{Token},
        expires_at    => _parse_iso8601($j->{Expiration}),
    };
}

sub _creds_ec2_instance_role {
    my ($ua) = @_;
    my $token_req = HTTP::Request->new('PUT', 'http://169.254.169.254/latest/api/token');
    $token_req->header('X-aws-ec2-metadata-token-ttl-seconds' => 60);
    my $tok_res = eval { $ua->request($token_req) };
    return undef unless $tok_res && $tok_res->is_success;
    my $token = $tok_res->decoded_content;

    my $role_req = HTTP::Request->new('GET', 'http://169.254.169.254/latest/meta-data/iam/security-credentials/');
    $role_req->header('X-aws-ec2-metadata-token' => $token);
    my $role_res = eval { $ua->request($role_req) };
    return undef unless $role_res && $role_res->is_success;
    my $role = $role_res->decoded_content;
    chomp $role;
    return undef unless $role;

    my $cred_req = HTTP::Request->new('GET', "http://169.254.169.254/latest/meta-data/iam/security-credentials/$role");
    $cred_req->header('X-aws-ec2-metadata-token' => $token);
    my $cred_res = eval { $ua->request($cred_req) };
    return undef unless $cred_res && $cred_res->is_success;
    my $j = eval { JSON::PP::decode_json($cred_res->decoded_content) } or return undef;
    return {
        access_key    => $j->{AccessKeyId},
        secret_key    => $j->{SecretAccessKey},
        session_token => $j->{Token},
        expires_at    => _parse_iso8601($j->{Expiration}),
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
        if ($line =~ /^\s*\[([^\]]+)\]\s*$/) { $section = $1 }
        elsif (defined $section && $section eq $profile
               && $line =~ /^\s*(\w+)\s*=\s*(.+?)\s*$/) {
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

sub _parse_iso8601 {
    my ($s) = @_;
    return 0 unless $s;
    my @t = $s =~ /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})/ or return 0;
    require Time::Local;
    return Time::Local::timegm($t[5], $t[4], $t[3], $t[2], $t[1] - 1, $t[0]);
}

# ---------------------------------------------------------------------------
# SigV4
# ---------------------------------------------------------------------------

sub sign {
    my ($class, $req, $creds, $service, $region) = @_;
    my $now        = time();
    my $amzdate    = strftime('%Y%m%dT%H%M%SZ', gmtime($now));
    my $datestamp  = strftime('%Y%m%d',          gmtime($now));

    my $body         = defined $req->content ? $req->content : '';
    my $payload_hash = sha256_hex($body);

    my $uri            = $req->uri;
    my $host           = $uri->host;
    my $canonical_uri  = $uri->path || '/';
    $canonical_uri = join('/', map {
        (my $p = $_) =~ s/([^A-Za-z0-9\-._~])/sprintf('%%%02X', ord($1))/ge;
        $p;
    } split('/', $canonical_uri, -1));

    my @qs;
    if (defined $uri->query) {
        for my $kv (split /&/, $uri->query) {
            my ($k, $v) = split /=/, $kv, 2;
            push @qs, [$k, $v // ''];
        }
    }
    my $canonical_qs = join('&', map { "$_->[0]=$_->[1]" }
                             sort { $a->[0] cmp $b->[0] } @qs);

    $req->header('Host'                 => $host) unless $req->header('Host');
    $req->header('x-amz-content-sha256' => $payload_hash);
    $req->header('x-amz-date'           => $amzdate);
    $req->header('x-amz-security-token' => $creds->{session_token})
        if $creds->{session_token};

    my @signed_hdrs = sort { $a cmp $b } ('host', 'x-amz-content-sha256', 'x-amz-date');
    push @signed_hdrs, 'x-amz-security-token' if $creds->{session_token};
    @signed_hdrs = sort { $a cmp $b } @signed_hdrs;
    my $signed_hdrs_str  = join(';', @signed_hdrs);
    my $canonical_headers = join('', map {
        my $v = $req->header($_) // '';
        $v =~ s/^\s+|\s+$//g;
        "$_:$v\n";
    } @signed_hdrs);

    my $canonical_request = join("\n",
        $req->method, $canonical_uri, $canonical_qs,
        $canonical_headers, $signed_hdrs_str, $payload_hash);

    my $algorithm        = 'AWS4-HMAC-SHA256';
    my $credential_scope = "$datestamp/$region/$service/aws4_request";
    my $string_to_sign   = join("\n",
        $algorithm, $amzdate, $credential_scope, sha256_hex($canonical_request));

    my $k_date    = hmac_sha256($datestamp,     'AWS4' . $creds->{secret_key});
    my $k_region  = hmac_sha256($region,        $k_date);
    my $k_service = hmac_sha256($service,       $k_region);
    my $k_signing = hmac_sha256('aws4_request', $k_service);
    my $signature = hmac_sha256_hex($string_to_sign, $k_signing);

    $req->header(Authorization =>
        "$algorithm Credential=$creds->{access_key}/$credential_scope, "
      . "SignedHeaders=$signed_hdrs_str, Signature=$signature");
}

1;
