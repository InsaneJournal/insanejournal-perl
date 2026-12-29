#!/usr/bin/perl
#
# LJ::AWS::SQS — minimal Amazon SQS client.
#
# Thin LWP wrapper using LJ::AWS::SigV4 for credentials + signing.
# Uses the JSON (AmazonSQS) protocol — same deps as LJ::Mail::SES.
# No Paws required.

package LJ::AWS::SQS;

use strict;
use warnings;
use LWP::UserAgent ();
use HTTP::Request ();
use LJ::AWS::SigV4 ();
use JSON::PP qw(decode_json encode_json);

our $VERSION = '0.01';

sub new {
    my ($class, %opts) = @_;
    # Long-poll calls block for up to WaitTimeSeconds (default 20).
    # UA timeout must exceed that, so default to 30s.
    my $ua = $opts{ua} || LWP::UserAgent->new(timeout => 30);
    my $self = bless {
        region => $opts{region} || $LJ::AWS_REGION || 'us-east-2',
        ua     => $ua,
    }, $class;
    return undef unless LJ::AWS::SigV4->credentials($ua);
    return $self;
}

# Returns { Messages => [ { Body, ReceiptHandle, MessageId, ... }, ... ] }
sub receive_message {
    my ($self, %args) = @_;
    return $self->_call('ReceiveMessage', {
        QueueUrl            => $args{QueueUrl},
        MaxNumberOfMessages => $args{MaxNumberOfMessages} || 1,
        WaitTimeSeconds     => $args{WaitTimeSeconds}     || 0,
        VisibilityTimeout   => $args{VisibilityTimeout}   || 30,
    });
}

# Returns {} on success, dies on error.
sub delete_message {
    my ($self, %args) = @_;
    return $self->_call('DeleteMessage', {
        QueueUrl      => $args{QueueUrl},
        ReceiptHandle => $args{ReceiptHandle},
    });
}

sub _call {
    my ($self, $action, $params) = @_;
    my $body = encode_json($params);
    my $req  = HTTP::Request->new(
        'POST',
        "https://sqs.$self->{region}.amazonaws.com/",
        [
            'Content-Type' => 'application/x-amz-json-1.0',
            'X-Amz-Target' => "AmazonSQS.$action",
        ],
        $body,
    );
    my $creds = LJ::AWS::SigV4->credentials($self->{ua})
        or die "LJ::AWS::SQS: could not obtain AWS credentials";
    LJ::AWS::SigV4->sign($req, $creds, 'sqs', $self->{region});
    my $res = $self->{ua}->request($req);
    die "SQS $action HTTP " . $res->code . ": " . $res->decoded_content
        unless $res->is_success;
    return $res->decoded_content ? decode_json($res->decoded_content) : {};
}

1;
