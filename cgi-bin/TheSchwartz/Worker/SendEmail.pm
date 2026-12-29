package TheSchwartz::Worker::SendEmail;

# Thin TheSchwartz worker shim. Actual send logic lives in
# LJ::Mail::Worker + LJ::Mail::Backend::*. Funcname is kept identical
# to the upstream worker so existing job rows survive deploy.

use strict;
use warnings;
use base qw(TheSchwartz::Worker);

our $VERSION = '2.00';

# Load the dispatcher lazily — keeps `perl -c` fast.
sub work {
    my ($class, $job) = @_;
    require LJ::Mail::Worker;
    LJ::Mail::Worker::handle_job($job);
}

# ---- TheSchwartz worker tunables --------------------------------
# Visibility timeout: 10 minutes. Even a slow SES API call or a
# stubborn MX returning 421s + retries shouldn't push past this.
sub grab_for { 600 }

# Up to 5 transient retries per job before TheSchwartz gives up.
# Permanent failures (5xx, MessageRejected) call permanent_failure
# immediately via the dispatcher.
sub max_retries { 5 }

# Linear retry interval (seconds). At 15K/day with rare bouncebacks,
# linear is plenty — exponential pushes transient failures out
# further than the user UX tolerates.
sub retry_delay { 30 }

sub keep_exit_status_for { 0 }

# ---- Stubs for backwards-compat with the legacy CPAN API --------
# Older drivers called these on package load to set HELO etc.
# The modern worker reads $LJ::SMTP_HELO from config instead, so
# these are no-ops kept only to avoid method-missing crashes for
# anyone still wired to the old API.
sub set_HELO              { 1 }
sub set_keep_exit_status  { 1 }
sub set_on_5xx            { 1 }
sub set_on_idle           { 1 }
sub set_resolver          { 1 }

1;
