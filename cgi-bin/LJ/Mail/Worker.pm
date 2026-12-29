package LJ::Mail::Worker;

# TheSchwartz dispatcher for outbound mail: backend select via
# $LJ::MAIL_BACKEND, suppression check, optional DKIM, retry
# classification from the backend's structured response.
#
# Job arg: { env_from, rcpts => [...], data => "<raw RFC-822>" }.

use strict;
use warnings;

use Carp qw(croak);

require "$ENV{LJHOME}/cgi-bin/ljlib.pl";
use LJ::Mail::Backend;
use LJ::Mail::Suppression;

# Compose a failure message that carries the envelope (From, first
# recipient, recipient count) — it becomes both the worker log line
# and the sch_error row, and without it an SES 403 can't be tied to
# a sender once the 3-day log retention lapses. sch_error's message
# column is 255 chars: trim the backend reason to fit, never the
# envelope.
sub _failure_msg {
    my ($reason, $env_from, $rcpts) = @_;
    $reason = 'unknown failure' unless defined $reason && length $reason;
    my $n = $rcpts ? scalar @$rcpts : 0;
    my $env = sprintf('[from=%s rcpt=%s/%d]',
                      $env_from // '?',
                      $n ? $rcpts->[0] : '?',
                      $n);
    my $max = 255 - length($env) - 1;
    if ($max < 8) {
        # Degenerate: absurdly long addresses. Keep whatever fits.
        return substr($env, 0, 255);
    }
    $reason = substr($reason, 0, $max - 3) . '...' if length($reason) > $max;
    return "$reason $env";
}

# Reschedule a job without burning its retry budget — an address-level
# hold is not a failure of this job, and the max_retries budget must
# stay available for real transport errors. did_something(1) is
# required or TheSchwartz::Worker::work_safely fails the job for not
# finishing.
sub _postpone {
    my ($job, $until) = @_;
    $job->run_after($until);
    $job->grabbed_until(0);
    $job->driver->update($job);
    $job->did_something(1);
}

sub handle_job {
    my ($job) = @_;
    my $arg = $job->arg or do {
        $job->permanent_failure("no arg on job");
        return;
    };

    my $env_from = $arg->{env_from};
    my $rcpts    = $arg->{rcpts} || [];
    my $data     = $arg->{data};

    unless ($env_from && @$rcpts && defined $data && length $data) {
        $job->permanent_failure(_failure_msg("missing env_from / rcpts / data", $env_from, $rcpts));
        return;
    }

    # ---- Suppression filter ----
    # LJ::send_mail already short-circuits on the address layer at
    # enqueue time, but the queue can outlive a fresh suppression
    # entry — re-check here so a permanent bounce that arrives
    # between enqueue and worker pickup doesn't cause a re-send.
    # Deferred addresses hold the job instead of dropping it: the
    # release is the probe that decides whether the address recovered.
    my @kept;
    my $hold_until = 0;
    foreach my $r (@$rcpts) {
        my ($state, $until) = LJ::Mail::Suppression::suppression_state($r);
        if ($state eq 'drop') {
            warn "send-email: skipping suppressed recipient $r";
            next;
        }
        if ($state eq 'defer' && $until && $until > time()) {
            # Rare multi-recipient jobs hold whole on the longest
            # backoff rather than splitting per recipient.
            $hold_until = $until if $until > $hold_until;
        }
        push @kept, $r;
    }
    if (!@kept) {
        # All recipients were suppressed — treat as success so the
        # job clears the queue. Nothing actionable left.
        $job->completed;
        return;
    }

    if ($hold_until) {
        my $max_hold = $LJ::TRANSIENT_MAX_HOLD || 72 * 3600;
        if ($job->insert_time && time() - $job->insert_time > $max_hold) {
            warn "send-email: dropping mail to @kept held since "
               . scalar(gmtime($job->insert_time)) . " UTC — deferred"
               . " past the maximum hold";
            $job->completed;
            return;
        }
        # Jitter so a burst enqueued during one hold doesn't release
        # as a thundering herd against a struggling MX.
        _postpone($job, $hold_until + int(rand(60)));
        return;
    }

    # ---- DKIM signing (SMTP backend only) ----
    # SES handles DKIM with AWS-managed keys; signing client-side
    # there would result in a duplicate (and possibly conflicting)
    # signature. Only sign when we're about to talk SMTP.
    if (lc($LJ::MAIL_BACKEND // 'smtp') ne 'ses' && $LJ::DKIM_SIGN) {
        require LJ::Mail::DKIMSigner;
        my $signed = eval { LJ::Mail::DKIMSigner::sign($data) };
        if ($signed) {
            $data = $signed;
        } else {
            my $why = $@ ? "die: $@" : "(returned undef)";
            warn "send-email: DKIM signing failed: $why; sending unsigned";
        }
    }

    # ---- Hand off to the backend ----
    my $backend = LJ::Mail::Backend->create;
    my $result = eval {
        $backend->send(
            env_from => $env_from,
            rcpts    => \@kept,
            data     => $data,
        );
    };
    if ($@) {
        # Code-level explosion (uncaught die in the backend). Treat
        # as transient so we retry — the alternative is silently
        # dropping mail on a backend bug.
        warn "send-email: backend exception: $@";
        $job->failed(_failure_msg("backend exception: $@", $env_from, \@kept));
        return;
    }

    if ($result->{ok}) {
        # Partial-failure path: backend reports ok=1 (at least one
        # recipient accepted), but bad_rcpts lists addresses that the
        # remote side 5xx'd. Without this branch those rcpts would
        # never reach the suppression table, and the next send would
        # repeat the bounce — same risk class as the all-permanent-fail
        # path, just via a different backend return shape. SMTP backend
        # is the live one only on manual SES->SMTP failover, but on
        # that failover the bounce-rate signal becomes critical.
        if ($result->{bad_rcpts} && ref $result->{bad_rcpts} eq 'ARRAY'
                && @{ $result->{bad_rcpts} } && !$result->{no_suppress}) {
            foreach my $rcpt (@{ $result->{bad_rcpts} }) {
                LJ::Mail::Suppression::add_suppression(
                    $rcpt,
                    reason      => 'bounce_permanent',
                    bounce_type => $result->{bounce_subtype} || 'SMTP-5xx',
                    source      => $result->{source} || 'smtp',
                    evidence    => $result->{partial_reason} || $result->{reason},
                );
            }
        }
        $job->completed;
        return;
    }

    if ($result->{permanent}) {
        # Backend says don't retry: 5xx SMTP, MessageRejected, etc.
        # If we have addresses identified as the cause, write them
        # to the suppression table so the next send to the same
        # rcpt is dropped before we even reach the network.
        # no_suppress means the failure was an operator/config error
        # (e.g. IAM 403), not a bad address — don't penalise recipients.
        unless ($result->{no_suppress}) {
            my $bad = $result->{bad_rcpts} || \@kept;
            foreach my $rcpt (@$bad) {
                LJ::Mail::Suppression::add_suppression(
                    $rcpt,
                    reason      => 'bounce_permanent',
                    bounce_type => $result->{bounce_subtype} || 'SMTP-5xx',
                    source      => $result->{source} || 'smtp',
                    evidence    => $result->{reason},
                );
            }
        }
        $job->permanent_failure(_failure_msg($result->{reason}, $env_from, \@kept));
        return;
    }

    # Default: transient failure — let TheSchwartz retry per the
    # tunables in TheSchwartz::Worker::SendEmail (max_retries=5,
    # retry_delay=30s linear).
    $job->failed(_failure_msg($result->{reason} || 'transient backend failure', $env_from, \@kept));
}

1;
