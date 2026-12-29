#!/usr/bin/perl
#
# LJ::Mail::SES — minimal Amazon SES v2 client.
#
# Thin LWP wrapper using LJ::AWS::SigV4 for credentials + signing.
# No CPAN deps beyond what ships in the base image (LWP, Digest::SHA,
# JSON::PP, Time::Local).

package LJ::Mail::SES;

use strict;
use warnings;
use LWP::UserAgent ();
use HTTP::Request ();
use URI::Escape qw(uri_escape);
use LJ::AWS::SigV4 ();

our $VERSION = '0.02';

sub new {
    my ($class, %opts) = @_;
    my $self = bless {
        region => $opts{region} || $LJ::AWS_REGION || 'us-east-2',
        ua     => $opts{ua}     || LWP::UserAgent->new(timeout => 10),
    }, $class;
    return undef unless LJ::AWS::SigV4->credentials($self->{ua});
    return $self;
}

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

# Remove an address from the SES account-level suppression list.
# Returns undef on success (including NotFoundException — not on list),
# or an error string on failure.
sub delete_suppressed_destination {
    my ($self, $address) = @_;
    my $encoded = uri_escape(lc($address));
    my $req = HTTP::Request->new(
        'DELETE',
        "https://email.$self->{region}.amazonaws.com/v2/email/suppression/addresses/$encoded",
    );
    $req->header('Content-Type' => 'application/json');
    my $res = $self->_send($req);
    return undef unless $res;
    return undef if $res->is_success;
    return undef if $res->code == 404;  # NotFoundException — not on list, fine
    return "SES API error " . $res->code . ": " . $res->decoded_content;
}

# ---------------------------------------------------------------------------
# Internals
# ---------------------------------------------------------------------------

sub _send {
    my ($self, $req) = @_;
    my $creds = LJ::AWS::SigV4->credentials($self->{ua}) or return undef;
    LJ::AWS::SigV4->sign($req, $creds, 'ses', $self->{region});
    return $self->{ua}->request($req);
}

1;
