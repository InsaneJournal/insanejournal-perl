package LJ::Mail::Backend::SMTP;

# SMTP backend using Net::SMTP. Supports plain / STARTTLS / SMTPS.
#
# Configuration ($LJ::ljconfig.pl, defaults in ljdefaults.pl):
#   $LJ::SMTP_SERVER    'localhost' or any reachable relay
#   $LJ::SMTP_PORT      25 / 587 / 465
#   $LJ::SMTP_TLS       'none' / 'starttls' / 'smtps'
#   $LJ::SMTP_TLS_VERIFY 1 (verify cert/hostname; off only for testing)
#   $LJ::SMTP_USERNAME  '' to skip AUTH; otherwise SASL LOGIN
#   $LJ::SMTP_PASSWORD  ''
#   $LJ::SMTP_TIMEOUT   30
#   $LJ::SMTP_HELO      EHLO/HELO domain
#
# Connections are short-lived per send rather than persistent.
# A persistent connection saves TCP+TLS handshake but adds quirky
# state-on-error handling — at our 15K/day volume the cost of
# re-handshaking is in the noise. Easy upgrade later if needed.

use strict;
use warnings;
use base qw(LJ::Mail::Backend);

use Net::SMTP;
use IO::Socket::SSL ();

sub send {
    my ($self, %args) = @_;

    my $host    = $LJ::SMTP_SERVER || 'localhost';
    my $port    = $LJ::SMTP_PORT   || 25;
    my $tls     = lc($LJ::SMTP_TLS || 'none');
    my $verify  = $LJ::SMTP_TLS_VERIFY ? 1 : 0;
    my $timeout = $LJ::SMTP_TIMEOUT || 30;
    my $helo    = $LJ::SMTP_HELO || $LJ::DOMAIN || 'localhost';

    my %connect = (
        Host    => $host,
        Port    => $port,
        Timeout => $timeout,
        Hello   => $helo,
        # Net::SMTP debug to STDERR if requested via env
        ($ENV{LJ_SMTP_DEBUG} ? (Debug => 1) : ()),
    );

    if ($tls eq 'smtps') {
        # Implicit TLS from byte 0.
        $connect{SSL} = 1;
        $connect{SSL_verify_mode} = $verify
            ? IO::Socket::SSL::SSL_VERIFY_PEER()
            : IO::Socket::SSL::SSL_VERIFY_NONE();
    }

    my $smtp = Net::SMTP->new(%connect);
    return _transient("connect to $host:$port failed: $!") unless $smtp;

    # STARTTLS handshake AFTER the EHLO. Net::SMTP exposes this
    # via starttls() in libnet 3.10+.
    if ($tls eq 'starttls') {
        my $ok = $smtp->starttls(
            SSL_verify_mode => $verify
                ? IO::Socket::SSL::SSL_VERIFY_PEER()
                : IO::Socket::SSL::SSL_VERIFY_NONE(),
        );
        unless ($ok) {
            my $msg = "STARTTLS failed: " . ($smtp->message || 'unknown');
            $smtp->quit;
            return _transient($msg);
        }
    }

    # Optional SASL AUTH. Net::SMTP::auth() handles LOGIN / PLAIN /
    # CRAM-MD5 — picks the strongest the server advertises.
    if (length $LJ::SMTP_USERNAME && length $LJ::SMTP_PASSWORD) {
        unless ($smtp->auth($LJ::SMTP_USERNAME, $LJ::SMTP_PASSWORD)) {
            my $code = $smtp->code;
            my $msg  = $smtp->message || 'AUTH failed';
            $smtp->quit;
            # 535 = bad creds (permanent in the sense that retrying
            # won't help until config is fixed). Treat as transient
            # anyway — the queue should keep trying so an admin
            # can fix creds without losing the in-flight mail.
            return _transient("AUTH ($code): $msg");
        }
    }

    # MAIL FROM
    unless ($smtp->mail($args{env_from})) {
        my ($code, $msg) = ($smtp->code, $smtp->message);
        $smtp->quit;
        return _classify_response($code, $msg);
    }

    # RCPT TO. Track per-recipient acceptances so a single bad
    # address doesn't kill the whole job.
    my @bad;
    my $any_good = 0;
    foreach my $r (@{ $args{rcpts} || [] }) {
        if ($smtp->to($r)) {
            $any_good = 1;
        } else {
            push @bad, [ $r, $smtp->code, ($smtp->message || '') ];
        }
    }

    unless ($any_good) {
        # Every recipient was rejected. Permanent for the bad ones;
        # the dispatcher will write them to email_suppression.
        $smtp->quit;
        my @reasons = map { "$_->[0]: $_->[1] $_->[2]" } @bad;
        return {
            permanent      => 1,
            source         => 'smtp',
            bounce_subtype => "SMTP-" . ($bad[0][1] || '5xx'),
            bad_rcpts      => [ map { $_->[0] } @bad ],
            reason         => join("\n", @reasons),
        };
    }

    # DATA
    unless ($smtp->data and $smtp->datasend($args{data}) and $smtp->dataend) {
        my ($code, $msg) = ($smtp->code, $smtp->message);
        $smtp->quit;
        return _classify_response($code, $msg);
    }

    $smtp->quit;

    # If some recipients were rejected but at least one succeeded:
    # mark the rejected ones for suppression but still return ok
    # (the message did get delivered to the survivors). The
    # dispatcher checks bad_rcpts even on ok=1.
    if (@bad) {
        return {
            ok        => 1,
            bad_rcpts => [ map { $_->[0] } @bad ],
            partial_reason => join("\n",
                map { "$_->[0]: $_->[1] $_->[2]" } @bad),
        };
    }

    return { ok => 1 };
}

# 5xx → permanent (RFC 5321 syntactic + policy errors that won't
# fix themselves on retry); 4xx → transient (greylisting, mailbox
# full, server busy); anything else → transient by default.
sub _classify_response {
    my ($code, $msg) = @_;
    $code //= 0;
    if ($code >= 500 && $code < 600) {
        return {
            permanent      => 1,
            source         => 'smtp',
            bounce_subtype => "SMTP-$code",
            reason         => "$code $msg",
        };
    }
    return _transient("$code $msg");
}

sub _transient {
    my $reason = shift;
    return { retryable => 1, reason => $reason };
}

1;
