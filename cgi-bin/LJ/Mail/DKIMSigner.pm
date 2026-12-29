package LJ::Mail::DKIMSigner;

# Worker-side DKIM signing for the SMTP backend (SES signs server-side).
# Prepends a DKIM-Signature: header to the raw RFC-822 bytes.
# relaxed/relaxed canonicalization survives forwarding-path whitespace
# rewrites better than simple/simple.
#
# Configuration ($LJ::ljconfig.pl):
#   $LJ::DKIM_DOMAIN     default $LJ::DOMAIN
#   $LJ::DKIM_SELECTOR   default 'ij1'
#   $LJ::DKIM_KEY_PATH   path to PEM private key on disk

use strict;
use warnings;

use Mail::DKIM::Signer;
use Mail::DKIM::TextWrap;
use Carp qw(croak);

# sign($raw_message_bytes) -> $signed_bytes
#
# Returns the message with a DKIM-Signature: header prepended.
# Throws if the key isn't readable or signing fails — the worker
# dispatcher catches the exception and falls through to sending
# unsigned (we'd rather deliver mail than drop it on a key
# misconfiguration).
sub sign {
    my ($raw) = @_;
    croak "no message body" unless defined $raw && length $raw;

    my $key = $LJ::DKIM_KEY_PATH or croak "DKIM_KEY_PATH unset";
    croak "DKIM key not readable: $key" unless -r $key;

    my $signer = Mail::DKIM::Signer->new(
        Algorithm => 'rsa-sha256',
        Method    => 'relaxed/relaxed',
        Domain    => $LJ::DKIM_DOMAIN || $LJ::DOMAIN,
        Selector  => $LJ::DKIM_SELECTOR || 'ij1',
        KeyFile   => $key,
    ) or croak "Mail::DKIM::Signer->new failed";

    # Mail::DKIM expects CRLF line endings. The MIME::Lite output
    # we get from LJ::send_mail uses LF only — normalize before
    # feeding the signer so the body hash matches what the receiver
    # will see on the wire (the SMTP transport will dot-stuff and
    # CRLF for us, but that's after signing).
    my $crlf = $raw;
    $crlf =~ s/\r?\n/\r\n/g;

    foreach my $line (split /(?<=\r\n)/, $crlf) {
        $signer->PRINT($line);
    }
    $signer->CLOSE;

    my $sig = $signer->signature
        or croak "Mail::DKIM::Signer produced no signature";

    # ->as_string returns "DKIM-Signature: v=1;\n a=rsa-sha256;\n ..."
    # i.e., the full header line with the field name. Prepend it
    # directly to the message.
    my $header = $sig->as_string;
    $header .= "\r\n" unless $header =~ /\r?\n\z/;

    return $header . $crlf;
}

1;
