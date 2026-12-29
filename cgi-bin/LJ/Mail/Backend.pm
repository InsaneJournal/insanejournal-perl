package LJ::Mail::Backend;

# Abstract base + factory. Selects between LJ::Mail::Backend::SMTP
# (Net::SMTP) and LJ::Mail::Backend::SES (HTTP+SigV4) via
# $LJ::MAIL_BACKEND. Per-worker cache keeps the chosen instance
# warm across jobs.

use strict;
use warnings;

use Carp qw(croak);

# Returns the configured backend instance. Cached per-process and
# keyed by $LJ::MAIL_BACKEND name so a config flip (e.g. manual
# SES→SMTP fallback) takes effect on the next create() instead of
# requiring every worker restart.
my %_backends;
sub create {
    my $class = shift;
    my $name = lc($LJ::MAIL_BACKEND // 'smtp');
    return $_backends{$name} if $_backends{$name};

    if ($name eq 'ses') {
        require LJ::Mail::Backend::SES;
        $_backends{$name} = LJ::Mail::Backend::SES->new;
    } elsif ($name eq 'smtp') {
        require LJ::Mail::Backend::SMTP;
        $_backends{$name} = LJ::Mail::Backend::SMTP->new;
    } else {
        croak "Unknown \$LJ::MAIL_BACKEND='$name' (valid: smtp, ses)";
    }
    return $_backends{$name};
}

# ---- Abstract interface -----------------------------------------
# Every concrete backend must implement send(%args) returning a
# hashref with EXACTLY one of these keys set:
#
#   { ok => 1 }                         # delivered successfully
#
#   { permanent => 1,                   # don't retry; address is dead
#     reason     => "550 user unknown",
#     bounce_subtype => "SMTP-550",     # optional, surfaces on
#                                        #   admin/email/suppression
#     bad_rcpts  => [ ... ],            # optional subset; default
#                                        #   is "all rcpts in this job"
#     source     => 'smtp',             # 'smtp' or 'ses'
#   }
#
#   { retryable => 1,                   # transient — TheSchwartz retries
#     reason    => "421 try later",
#   }
#
# %args:
#   env_from => string (envelope sender, used in MAIL FROM / Source)
#   rcpts    => arrayref of recipient addresses
#   data     => raw RFC-822 message bytes (headers + body)

sub send {
    my $self = shift;
    croak ref($self) . " must implement send()";
}

sub new {
    my $class = shift;
    return bless { @_ }, $class;
}

1;
