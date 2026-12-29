#!/usr/bin/perl
#
# LJ::CloudFront — minimal CloudFront API client. Currently
# CreateInvalidation only. No-ops when $LJ::CLOUDFRONT_DISTRIBUTION_ID
# is unset (local dev).

package LJ::CloudFront;

use strict;
use warnings;
use LWP::UserAgent ();
use HTTP::Request ();
use LJ::AWS::SigV4 ();

our $VERSION = '0.01';

my $API_VERSION  = '2020-05-31';
# CloudFront is global and signs as us-east-1 regardless of caller region.
my $HOST         = 'cloudfront.amazonaws.com';
my $SIGN_REGION  = 'us-east-1';
my $SIGN_SERVICE = 'cloudfront';

# invalidate(@paths) — returns undef on success, error string on failure.
# Soft-fails when $LJ::CLOUDFRONT_DISTRIBUTION_ID is unset.
sub invalidate {
    my ($class, @paths) = @_;
    return undef unless @paths;
    my $dist_id = $LJ::CLOUDFRONT_DISTRIBUTION_ID;
    return undef unless $dist_id;

    my $caller_ref = "ij-$$-" . time() . '-' . int(rand(1_000_000));
    my $items_xml  = join('', map { '<Path>' . _xml_escape($_) . '</Path>' } @paths);
    my $body =
        qq{<?xml version="1.0" encoding="UTF-8"?>}
      . qq{<InvalidationBatch xmlns="http://cloudfront.amazonaws.com/doc/$API_VERSION/">}
      . qq{<CallerReference>$caller_ref</CallerReference>}
      . qq{<Paths><Quantity>} . scalar(@paths) . qq{</Quantity>}
      . qq{<Items>$items_xml</Items></Paths>}
      . qq{</InvalidationBatch>};

    my $url = "https://$HOST/$API_VERSION/distribution/$dist_id/invalidation";
    my $req = HTTP::Request->new('POST', $url);
    $req->header('Content-Type' => 'text/xml');
    $req->content($body);

    my $ua    = LWP::UserAgent->new(timeout => 10);
    my $creds = LJ::AWS::SigV4->credentials($ua);
    return "no AWS credentials" unless $creds;
    LJ::AWS::SigV4->sign($req, $creds, $SIGN_SERVICE, $SIGN_REGION);

    my $res = $ua->request($req);
    return undef if $res->is_success;
    return "CloudFront API error " . $res->code . ": " . $res->decoded_content;
}

sub invalidate_userpic {
    my ($class, $u, $picid) = @_;
    return undef unless $u && $picid;
    my $userid = ref $u ? $u->{userid} : $u + 0;
    return $class->invalidate("/userpic/$picid/$userid");
}

sub _xml_escape {
    my ($s) = @_;
    $s =~ s/&/&amp;/g;
    $s =~ s/</&lt;/g;
    $s =~ s/>/&gt;/g;
    return $s;
}

1;
