#!/usr/bin/perl
#
# Prunes the keyring (master account) tables of rows that have expired.
#
# Nothing here is a control. Every row this deletes is already refused by the
# predicate that reads it -- sessions, proofs and recovery holds all compare
# against their own expiry column in the same statement that loads them -- so a
# month when this job does not run costs disk space and never correctness. That
# is deliberate: a control that depends on a cron job having run is not a
# control.
#
# Run monthly from ljmaint (see terraform/ecs-ljmaint.tf in the ops repo).

use strict;
use vars qw(%maint);

# Deletes go in chunks. These tables live on the same server as production
# journal data, and the first run after the feature has been accumulating
# sessions for a while would otherwise hold one long lock on the primary.
my $CHUNK       = 1000;
my $CHUNK_PAUSE = 1;

# Lexical rather than named subs: maint files are require'd into main, so a
# helper named for what it does here is a name every other maint file then has
# to avoid.
my $positive = sub {
    my $v = shift;
    return defined($v) && $v =~ /^\d+$/ && $v > 0 ? 1 : 0;
};

my $reap = sub {
    my ($dbh, $table, $where, @bind) = @_;

    my $total = 0;
    while (1) {
        my $ct = $dbh->do("DELETE FROM $table WHERE $where LIMIT $CHUNK",
                          undef, @bind);
        die $dbh->errstr . "\n" if $dbh->err;

        $total += $ct;
        last if $ct < $CHUNK;
        sleep $CHUNK_PAUSE;
    }
    return $total;
};

$maint{'master_reap'} = sub
{
    # Not LJ::MasterAccount's own handle, which refuses while the feature is
    # switched off. Turning the feature off is exactly when nothing is left to
    # consume these rows, so that is the one time the cleanup must still run.
    my $dbh = LJ::get_dbh("masteracct");
    unless ($dbh) {
        print "-I- No masteracct handle; nothing to reap.\n";
        return;
    }

    # Distinguishes "the feature has never been provisioned here" from "the
    # schema is half there". The first is a clean no-op; the second is a real
    # problem, and the per-table failure below is how it gets noticed rather
    # than absorbed.
    my $present = $dbh->selectcol_arrayref(q{SHOW TABLES LIKE 'master\_%'});
    unless ($present && @$present) {
        print "-I- No keyring tables in this database; nothing to reap.\n";
        return;
    }

    my (@jobs, @failed);

    # A retention constant that failed to load would subtract undef and delete
    # the whole table, so a bad one skips the tables it governs and fails the
    # run. Losing a month of cleanup is recoverable; losing the audit trail is
    # not.
    my $window = sub {
        my ($name, $value) = @_;
        return $value if $positive->($value);
        print STDERR "-E- \$LJ::$name is not a positive number; " .
                     "skipping the tables it governs.\n";
        push @failed, $name;
        return undef;
    };

    # This job runs from the production image only and reaps for both sites:
    # beta and production share these tables outright.
    push @jobs,
        [ 'master_session',       'timeexpire < UNIX_TIMESTAMP()' ],
        [ 'master_proof',         'timeexpire < UNIX_TIMESTAMP()' ],
        # a kept credential past its undo window: refused by the predicate
        # already, and not worth keeping a minute longer than that
        [ 'master_pw_undo',       'timeexpire < UNIX_TIMESTAMP()' ],
        # a recovery request nobody completed; the predicate refuses it
        # already, this only stops the rows accumulating
        [ 'master_recovery',      'timeexpire < UNIX_TIMESTAMP()' ],
        [ 'master_recovery_hold', 'holduntil < UNIX_TIMESTAMP()' ];

    # Abandoned sign-in flows. The row is claimed by an atomic DELETE on the
    # callback, so anything still here was never completed.
    if (my $ttl = $window->('MASTER_OIDC_FLOW_TTL', $LJ::MASTER_OIDC_FLOW_TTL)) {
        push @jobs, [ 'master_oidc_flow', 'timecreate < UNIX_TIMESTAMP() - ?',
                      $ttl ];
    }

    # Abandoned link requests. The predicate in may_initiate and confirm is
    # what actually releases the journal -- a control that waits for cron is
    # not a control -- so this only stops the rows accumulating. status='P' is
    # the load-bearing half: an active link has no expiry and must never be
    # touched here.
    if (my $ttl = $window->('MASTER_LINK_PENDING_TTL',
                            $LJ::MASTER_LINK_PENDING_TTL)) {
        push @jobs, [ 'master_link',
                      "status='P' AND timecreate < UNIX_TIMESTAMP() - ?",
                      $ttl ];
    }

    # Trusted browsers whose 30 days have run out. device_trusted checks the
    # expiry itself, so these are inert -- but one row per browser per keyring
    # accumulates forever without this.
    push @jobs, [ 'master_trusted_device', 'timeexpire < UNIX_TIMESTAMP()' ];

    # Throttle counters. The lockuntil guard is the load-bearing half: a row
    # whose lock has not yet lifted is still doing its job, and deleting it
    # would hand the lock back to whoever earned it. Lock durations are far
    # shorter than this horizon, so the guard should never fire -- which is
    # why it is asserted rather than assumed.
    if (my $keep = $window->('MASTER_LOGIN_FAIL_RETENTION',
                             $LJ::MASTER_LOGIN_FAIL_RETENTION)) {
        push @jobs, [ 'master_login_fail',
                      'lastfail < UNIX_TIMESTAMP() - ? AND ' .
                      '(lockuntil IS NULL OR lockuntil < UNIX_TIMESTAMP())',
                      $keep ];
    }

    # The two audit tables are pruned on one cutoff, computed once. They are
    # read as a pair when a support action is adjudicated, so pruning them on
    # two clocks -- or pruning one and not the other -- leaves a trail with a
    # hole in exactly the window someone is asking about.
    if (my $keep = $window->('MASTER_LOG_RETENTION', $LJ::MASTER_LOG_RETENTION)) {
        my $cutoff = time() - $keep;
        push @jobs,
            [ 'master_log',        'timecreate < ?', $cutoff ],
            [ 'master_notify_log', 'timesent < ?', $cutoff ];
    }

    foreach my $job (@jobs) {
        my ($table, $where, @bind) = @$job;

        my $ct = eval { $reap->($dbh, $table, $where, @bind) };
        if ($@) {
            # One table's failure does not stop the rest: they are independent
            # cleanups, and a partial run is strictly better than none.
            print STDERR "-E- $table: $@";
            push @failed, $table;
            next;
        }

        print "-I- $table: reaped $ct rows.\n";
    }

    # Non-zero exit, so a run that skipped or failed a table is visible rather
    # than leaving that table quietly growing.
    die "master_reap: failed on " . join(", ", @failed) . "\n" if @failed;
};

1;
