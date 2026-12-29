package LJ::Mail::Backend::SES;

# SES v2 backend for LJ::Mail. POSTs the raw MIME message to
# email.<region>.amazonaws.com/v2/email/outbound-emails so custom
# headers (Reply-To, Message-ID, References, X-LJ-*) survive intact.
# DKIM is signed by SES via the verified domain identity.
#
# Config: $LJ::SES_REGION (default us-east-2),
#         $LJ::SES_CONFIGURATION_SET (optional, for SNS event publishing).

use strict;
use warnings;
use base qw(LJ::Mail::Backend);

use LWP::UserAgent ();
use HTTP::Request ();
use JSON::PP qw(encode_json decode_json);
use MIME::Base64 qw(encode_base64);
use Mail::Address ();

use LJ::AWS::SigV4 ();

# Reuse UA across sends to keep TLS sessions + connection pool warm.
my $_ua;
sub _ua {
    return $_ua ||= LWP::UserAgent->new(timeout => 30);
}

sub send {
    my ($self, %args) = @_;

    my $region = $LJ::SES_REGION || $LJ::AWS_REGION || 'us-east-2';
    my $url    = "https://email.$region.amazonaws.com/v2/email/outbound-emails";

    # SES v2's FromEmailAddress overrides the raw From: header.
    # Pull the full "Display Name <email>" out of the raw bytes
    # so the display name survives; fall back to env_from on parse miss.
    my $from = $args{env_from};
    if (defined $args{data} && $args{data} =~ /\A([^\r\n]*\r?\n)*?From:\s*([^\r\n]+(?:\r?\n[ \t][^\r\n]+)*)\r?\n/m) {
        my $hdr = $2;
        $hdr =~ s/\r?\n[ \t]+/ /g;  # unfold continuation lines
        $hdr =~ s/^\s+|\s+$//g;
        $from = $hdr if length $hdr;
    }

    # Split the envelope recipient list (rcpts) into To / Cc / Bcc
    # buckets so SES event metadata reflects the original disposition.
    # Without this, every recipient — including Bcc'd ones — was tagged
    # as "To" in bounce/complaint events, losing the categorization that
    # downstream tools (admin UI, suppression worker) rely on. Mail
    # delivery itself isn't affected — SES still delivers raw bytes to
    # every address in Destination — but the metadata is correct.
    my ($to_hdr, $cc_hdr) = ('', '');
    if (defined $args{data}) {
        if ($args{data} =~ /\A([^\r\n]*\r?\n)*?To:\s*([^\r\n]+(?:\r?\n[ \t][^\r\n]+)*)\r?\n/m) {
            $to_hdr = $2; $to_hdr =~ s/\r?\n[ \t]+/ /g;
        }
        if ($args{data} =~ /\A([^\r\n]*\r?\n)*?Cc:\s*([^\r\n]+(?:\r?\n[ \t][^\r\n]+)*)\r?\n/m) {
            $cc_hdr = $2; $cc_hdr =~ s/\r?\n[ \t]+/ /g;
        }
    }
    my %to_set = map { lc($_) => 1 } _extract_addrs($to_hdr);
    my %cc_set = map { lc($_) => 1 } _extract_addrs($cc_hdr);
    my (@to, @cc, @bcc);
    foreach my $rcpt (@{$args{rcpts} || []}) {
        my $lc = lc($rcpt);
        if    ($to_set{$lc}) { push @to,  $rcpt }
        elsif ($cc_set{$lc}) { push @cc,  $rcpt }
        else                 { push @bcc, $rcpt }
    }
    # If raw-header parse came up empty for some malformed input,
    # fall back to the legacy behaviour so we still send.
    @to = @{$args{rcpts} || []} unless @to || @cc || @bcc;

    # base64 with no line folding — AWS rejects folded base64 as MalformedInput.
    my %dest;
    $dest{ToAddresses}  = \@to  if @to;
    $dest{CcAddresses}  = \@cc  if @cc;
    $dest{BccAddresses} = \@bcc if @bcc;
    my %body = (
        FromEmailAddress => $from,
        Destination      => \%dest,
        Content          => {
            Raw => { Data => encode_base64($args{data}, '') },
        },
    );
    if (length($LJ::SES_CONFIGURATION_SET // '')) {
        $body{ConfigurationSetName} = $LJ::SES_CONFIGURATION_SET;
    }

    my $req = HTTP::Request->new('POST', $url);
    $req->header('Content-Type' => 'application/json');
    $req->content(encode_json(\%body));

    my $ua    = $self->_ua;
    my $creds = LJ::AWS::SigV4->credentials($ua);
    return { retryable => 1, reason => "no AWS credentials available" }
        unless $creds;
    LJ::AWS::SigV4->sign($req, $creds, 'ses', $region);

    my $res = eval { $ua->request($req) };
    if ($@ || !$res) {
        return { retryable => 1, reason => "transport: " . ($@ || 'no response') };
    }

    if ($res->is_success) {
        my $message_id = '';
        my $body = eval { decode_json($res->decoded_content) };
        $message_id = $body->{MessageId} // '' if ref $body;
        return { ok => 1, message_id => $message_id };
    }

    # SES v2 errors: { "message": "...", "type": "<ExceptionName>" }.
    my $code = $res->code;
    my $err_body = $res->decoded_content // '';
    my $err_obj  = eval { decode_json($err_body) };
    my $err_type = ref $err_obj ? ($err_obj->{type} // '') : '';
    my $err_msg  = ref $err_obj ? ($err_obj->{message} // $err_body) : $err_body;

    # Permanent SES errors — needs operator fix, no retry.
    if ($err_type =~ /^(?:
          MessageRejected
        | MailFromDomainNotVerifiedException
        | InvalidParameterValue
        | BadRequestException
        | ConfigurationSetDoesNotExist
        )$/x) {
        return {
            permanent      => 1,
            source         => 'ses',
            bounce_subtype => "SES-$err_type",
            reason         => "$err_type: $err_msg",
        };
    }

    # Operator must reactivate; queue transiently fails so mail holds.
    if ($err_type eq 'AccountSendingPausedException') {
        return { retryable => 1, reason => "AccountSendingPaused: $err_msg" };
    }

    # Unknown 4xx (AccessDenied, schema drift, etc.) — operator error, not a
    # bad recipient address. Fail the job permanently so it doesn't loop, but
    # do NOT suppress recipients (the address itself is fine).
    if ($code >= 400 && $code < 500) {
        return {
            permanent      => 1,
            no_suppress    => 1,
            source         => 'ses',
            bounce_subtype => "SES-HTTP-$code",
            reason         => "HTTP $code ($err_type): $err_msg",
        };
    }

    # 5xx / throttling / transport — retry.
    return { retryable => 1, reason => "HTTP $code ($err_type): $err_msg" };
}

# Extract bare addresses from a header value containing
# "Alice <alice@foo>, bob@foo, \"Eve\" <eve@foo>" patterns.
sub _extract_addrs {
    my ($hdr) = @_;
    return () unless defined $hdr && length $hdr;
    my @out;
    # Greedy <bracketed> first, then bare token@host.
    while ($hdr =~ /<([^<>]+@[^<>]+)>/g) {
        push @out, $1;
    }
    # Strip out the already-matched bracketed bits, then any remaining
    # bare addresses.
    my $rest = $hdr;
    $rest =~ s/<[^<>]+@[^<>]+>//g;
    while ($rest =~ /(\b[\w.+-]+@[\w.-]+\.[A-Za-z]{2,})/g) {
        push @out, $1;
    }
    return @out;
}

1;
