#!/usr/bin/perl
#
# migrate-mogilefs-userpics.pl — drain userpic blobs from MogileFS into
# the LJ::BlobStore-managed S3 bucket. Standalone forking dispatcher;
# runs on the bastion as user `lj`.
#
# Modeled on Dreamwidth's `bin/upgrading/migrate-mogilefs.pl` but
# reshaped for the IJ apache2 codebase: per-userid batching,
# cooperative sharding via `userid % $workers = $child_index`, and
# every state transition lives in `userpic2.location` so a crash mid-
# run is recoverable just by re-running the script.
#
# Per-pic flow (executed in each forked child):
#   1. SELECT a batch of unmigrated picids on the assigned cluster.
#   2. For each row:
#        a. Skip if location='s3' already (idempotent restart).
#        b. Skip if state='X' (expunged — let it die with MogileFS).
#        c. Read bytes from MogileFS via LJ::mogclient->get_file_data.
#        d. md5-check the bytes against userpic2.md5base64.
#        e. PutObject to S3 via LJ::BlobStore->store('userpic', $key, $b).
#        f. UPDATE userpic2 SET location='s3'.
#        g. LJ::Userpic->delete_cache($u) to invalidate per-user cache.
#   3. Loop until SELECT returns nothing.
#
# Failure handling: any per-pic exception is logged and the loop
# continues. The row's `location` stays 'mogile' so the next run
# picks it up. No retry table; the SQL filter IS the retry state.
#
# Sharding without locking: each child takes
#   WHERE userid % $WORKERS = $CHILD_INDEX
# Children never overlap, so we don't need SKIP-LOCKED or row-level
# locks. Userid hash is uniform enough that all children finish
# within a few minutes of each other.

use strict;
use warnings;
use lib "$ENV{LJHOME}/cgi-bin";
use Getopt::Long;
use POSIX qw(strftime :sys_wait_h);
use Digest::MD5 qw(md5_base64);
use Time::HiRes ();

# Filter Inline.pm's noisy END-block warning. Some IJ modules ship
# Inline::C blocks that the apache2 image precompiles at build time;
# any forked child that loads them and exits triggers
# "One or more DATA sections were not processed by Inline." even when
# nothing's actually wrong (the precompiled XS got loaded fine).
# It's pure noise here — every child of this dispatcher would print
# one on exit. Filter it out specifically; let every other warning
# through unchanged.
BEGIN {
    my $orig = $SIG{__WARN__};
    $SIG{__WARN__} = sub {
        return if $_[0] =~ /DATA sections were not processed by Inline/;
        return $orig->(@_) if $orig;
        warn @_;
    };
}

require "ljlib.pl";

# Eager-load so a missing module fails at startup instead of mid-run.
use LJ::BlobStore;
use LJ::BlobStore::S3;
use LJ::BlobStore::MogileFS;

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
my %opt = (
    workers       => 8,
    'batch-size'  => 100,
    'dry-run'     => 0,
    cluster       => 0,    # 0 = all clusters
    'start-userid' => 0,
    'end-userid'  => 0,    # 0 = no upper bound
    logfile       => '',
    verbose       => 0,
    help          => 0,
    # Single-process worker mode for ECS Fargate / external schedulers.
    # When --worker-index and --worker-count are both set we skip the
    # parent fork loop and run as one shard of an N-shard fleet. Each
    # external worker process is responsible for `userid % count = index`
    # across every cluster in @LJ::CLUSTERS.
    'worker-index' => -1,
    'worker-count' => 0,
    # When MogileFS returns no bytes, set state='X' (expunged) so
    # the final-pass count of `location='mogile' AND state<>'X'`
    # drains to 0. Default off — preserves "log and skip".
    'expunge-on-not-found' => 0,
);

GetOptions(
    \%opt,
    'workers=i',
    'batch-size=i',
    'dry-run!',
    'cluster=i',
    'start-userid=i',
    'end-userid=i',
    'logfile=s',
    'verbose!',
    'worker-index=i',
    'worker-count=i',
    'expunge-on-not-found!',
    'help|h',
) or die usage();
print usage() and exit 0 if $opt{help};

sub usage {
    return <<USAGE;
Usage: $0 [options]
  --workers=N         (default 8)  number of forked children
  --batch-size=N      (default 100) picids per SELECT batch
  --cluster=N         (default 0/all) only process this cluster
  --start-userid=N    only process userid >= N
  --end-userid=N      only process userid <= N (0 = no limit)
  --dry-run           don't write S3, don't update DB
  --logfile=PATH      append per-pic results here (also stderr)
  --verbose           also log skips and successes (default: only errors+summary)
  --expunge-on-not-found  when MogileFS returns no bytes for a row, set
                          state='X' instead of leaving location='mogile'.
                          Use only on a final mop-up pass; default off.
  --help              this message

Idempotent: re-runs skip rows already at location='s3'. Sharding by
userid % workers means children don't overlap; safe to vary the
worker count between runs (you'll just rebalance which child sees
which userids).
USAGE
}

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
my $LOG_FH;
if ($opt{logfile}) {
    open($LOG_FH, '>>', $opt{logfile})
        or die "open(>>$opt{logfile}) failed: $!";
    $LOG_FH->autoflush(1);
}

sub _ts { strftime('%Y-%m-%dT%H:%M:%SZ', gmtime) }

sub _log {
    my ($level, $msg) = @_;
    chomp $msg;
    my $line = sprintf("%s %5d [%s] %s\n", _ts(), $$, $level, $msg);
    print STDERR $line;
    print $LOG_FH $line if $LOG_FH;
}

sub log_info  { _log('INFO',  $_[0]) }
sub log_warn  { _log('WARN',  $_[0]) }
sub log_err   { _log('ERR',   $_[0]) }
sub log_debug { _log('DEBUG', $_[0]) if $opt{verbose} }

# ---------------------------------------------------------------------------
# Cluster targeting
# ---------------------------------------------------------------------------
# Userpics live on the user's cluster. We iterate clusters from
# %LJ::CLUSTER_PAIR_ACTIVE if set, else fall back to @LJ::CLUSTERS,
# else cluster id 1 if neither is configured (single-cluster
# deployment).
sub clusters_to_process {
    return ($opt{cluster}) if $opt{cluster};
    my @c;
    if (@LJ::CLUSTERS) {
        @c = @LJ::CLUSTERS;
    } elsif (%LJ::CLUSTER_PAIR_ACTIVE) {
        @c = sort { $a <=> $b } keys %LJ::CLUSTER_PAIR_ACTIVE;
    } else {
        @c = (1);
    }
    return @c;
}

# ---------------------------------------------------------------------------
# Per-child select+migrate loop
# ---------------------------------------------------------------------------
sub child_loop {
    my ($cluster, $workers, $child_index) = @_;

    my $migrated = 0;
    my $skipped  = 0;
    my $expunged = 0;
    my $errors   = 0;

    # Cursor pagination by (userid, picid). Required because:
    #   1. In --dry-run mode no UPDATE happens, so without a cursor the
    #      same `location IN ('mogile','M')` rows come back forever.
    #   2. In live mode an UPDATE that errors leaves the row in
    #      'mogile' state; without a cursor we'd retry it inside the
    #      same run and loop on the same failure.
    # The cursor advances regardless of migrate_one's return, so a
    # transient error becomes a row to revisit on the *next* dispatcher
    # invocation — not on the next batch of the current one.
    my ($cur_uid, $cur_pid) = (0, 0);

    while (1) {
        my $rows = fetch_batch(
            cluster      => $cluster,
            workers      => $workers,
            child_index  => $child_index,
            limit        => $opt{'batch-size'},
            start_userid => $opt{'start-userid'},
            end_userid   => $opt{'end-userid'},
            after_userid => $cur_uid,
            after_picid  => $cur_pid,
        );
        last unless $rows && @$rows;

        for my $row (@$rows) {
            my $rv = eval { migrate_one($cluster, $row) };
            if ($@) {
                log_err(sprintf("uid=%d pic=%d EXCEPTION %s",
                    $row->{userid}, $row->{picid}, $@));
                $errors++;
            } elsif ($rv eq 'migrated') {
                $migrated++;
            } elsif ($rv eq 'skipped') {
                $skipped++;
            } elsif ($rv eq 'expunged') {
                $expunged++;
            } else {
                $errors++;
            }
            # Advance cursor unconditionally so we don't loop on errors.
            ($cur_uid, $cur_pid) = ($row->{userid}, $row->{picid});
        }
    }

    log_info(sprintf("child %d/cluster=%d done: migrated=%d skipped=%d expunged=%d errors=%d",
        $child_index, $cluster, $migrated, $skipped, $expunged, $errors));

    return ($migrated, $skipped, $expunged, $errors);
}

sub fetch_batch {
    my %a = @_;
    my $dbcm = LJ::get_cluster_master($a{cluster})
        or do { log_err("cluster=$a{cluster}: no cluster master"); return [] };

    # We pull just the columns the migration cares about. md5base64 is
    # the verification primitive (matched against locally-computed md5
    # after the mogile read). fmt picks Content-Type for S3.
    #
    # Cursor: (userid, picid) > (after_userid, after_picid). Bind values
    # default to (0, 0) on the first call, so we start at the smallest
    # row in the shard. Lexicographic comparison on the (userid, picid)
    # pair matches our ORDER BY.
    my $sql =
        "SELECT userid, picid, md5base64, fmt, state, location " .
        "FROM userpic2 " .
        "WHERE location IN ('mogile', 'M') " .
        "  AND state <> 'X' " .
        "  AND MOD(userid, ?) = ? " .
        "  AND (userid > ? OR (userid = ? AND picid > ?))";
    my @bind = (
        $a{workers}, $a{child_index},
        $a{after_userid} // 0, $a{after_userid} // 0, $a{after_picid} // 0,
    );

    if ($a{start_userid}) { $sql .= " AND userid >= ?"; push @bind, $a{start_userid} }
    if ($a{end_userid})   { $sql .= " AND userid <= ?"; push @bind, $a{end_userid}   }

    $sql .= " ORDER BY userid, picid LIMIT ?";
    push @bind, $a{limit};

    my $sth = $dbcm->prepare($sql);
    $sth->execute(@bind);
    return $sth->fetchall_arrayref({});
}

sub migrate_one {
    my ($cluster, $row) = @_;
    my ($uid, $picid) = ($row->{userid}, $row->{picid});

    # Idempotency / safety.
    return 'skipped' if ($row->{location} // '') eq 's3';
    return 'skipped' if ($row->{state}    // '') eq 'X';

    # We DELIBERATELY don't require LJ::load_userid here. Many surviving
    # userpic2 rows belong to users whose `user` row has been purged
    # but whose pics were left behind — load_userid returns undef for
    # them and we'd skip every one of their pics if we treated that as
    # fatal. The migration only needs three things, all of which are
    # in the row itself or computable from $uid:
    #   1. The mogile/S3 key — `"up:<uid>:<picid>"` per
    #      LJ/User.pm:mogfs_userpic_key (just a string).
    #   2. The cluster id — passed in by child_loop from the SELECT.
    #   3. The md5 to verify against — $row->{md5base64}.
    # Per-user cache invalidation needs $u; load it best-effort and
    # skip the cache step if it's gone.
    my $u  = LJ::load_userid($uid);  # may be undef; that's fine here
    my $key = "up:$uid:$picid";

    # Read from MogileFS. Bypass LJ::BlobStore on purpose — we want
    # to MIGRATE, not warm via cascade. Reading direct keeps the
    # control flow obvious.
    my $bytes_ref = eval { LJ::mogclient()->get_file_data($key) };
    my $no_bytes  = $@ || !$bytes_ref || !defined $$bytes_ref;
    my $zero_size = (!$no_bytes && length($$bytes_ref) == 0);

    if ($no_bytes || $zero_size) {
        my $reason = $no_bytes ? ($@ || 'no data') : '0 bytes';
        if ($opt{'expunge-on-not-found'} && !$opt{'dry-run'}) {
            # Mark orphan rows expunged; read paths already skip state='X'.
            my $dbcm = LJ::get_cluster_master($cluster);
            if ($dbcm) {
                my $rv = $dbcm->do(
                    "UPDATE userpic2 SET state='X' WHERE userid=? AND picid=?",
                    undef, $uid, $picid,
                );
                if ($rv && !$dbcm->err) {
                    log_warn(sprintf("uid=%d pic=%d: mogile %s — expunged",
                        $uid, $picid, $reason));
                    return 'expunged';
                }
                log_err(sprintf("uid=%d pic=%d: mogile %s but expunge UPDATE failed: %s",
                    $uid, $picid, $reason, $dbcm->errstr // 'rv=undef'));
                return 'error';
            }
        }
        log_err("uid=$uid pic=$picid: mogile read failed: $reason");
        return 'error';
    }

    my $size = length $$bytes_ref;

    # md5 verification against the row's stored md5base64. If the
    # hash doesn't match the bytes mogile gave us, something is
    # wrong upstream; skip and let an operator look.
    if ($row->{md5base64}) {
        my $got = md5_base64($$bytes_ref);
        if ($got ne $row->{md5base64}) {
            log_err(sprintf("uid=%d pic=%d: md5 mismatch (db=%s mog=%s, %d bytes)",
                $uid, $picid, $row->{md5base64}, $got, $size));
            return 'error';
        }
    }

    if ($opt{'dry-run'}) {
        log_debug(sprintf("uid=%d pic=%d: DRY-RUN ok (%d bytes, fmt=%s)",
            $uid, $picid, $size, $row->{fmt} // '?'));
        return 'migrated';
    }

    # Write to S3 via the registry. LJ::BlobStore::S3->store sets
    # Content-Type and Cache-Control automatically for the 'userpic'
    # namespace. A 2xx response from S3 PutObject implicitly verifies
    # the bytes (S3 computes its own md5 on the way in and rejects on
    # mismatch). Non-2xx → return undef → we log + bail without the
    # DB update, so the row's location stays 'mogile' and the next
    # run retries.
    my $rv = eval { LJ::BlobStore->store('userpic', $key, $bytes_ref) };
    if ($@ || !$rv) {
        log_err(sprintf("uid=%d pic=%d: S3 store failed: %s",
            $uid, $picid, ($@ || 'rv=undef')));
        return 'error';
    }

    # Mark migrated. Only after a confirmed S3 write.
    #
    # Use the cluster id from the SELECT (which definitionally has a
    # working master, since we just read from it) rather than
    # re-resolving via $u. Some legacy `user` rows have clusterid=0
    # even though their userpic2 rows still live on a real cluster
    # (purged/moved users with surviving content); going through $u
    # made `LJ::get_cluster_master($u)` return undef and we'd skip
    # the UPDATE while leaving the bytes in S3 — every future run
    # re-migrates the same row, wasting MogileFS reads.
    my $dbcm = LJ::get_cluster_master($cluster);
    unless ($dbcm) {
        log_err("uid=$uid pic=$picid: get_cluster_master(cluster=$cluster) returned undef post-S3-write");
        return 'error';
    }
    my $updated = $dbcm->do(
        "UPDATE userpic2 SET location='s3' WHERE userid=? AND picid=?",
        undef, $uid, $picid,
    );
    if (!$updated || $dbcm->err) {
        log_err(sprintf("uid=%d pic=%d: UPDATE failed (rv=%s err=%s)",
            $uid, $picid, $updated // 'undef', $dbcm->errstr // ''));
        return 'error';
    }

    # Invalidate per-user userpic cache so next imagedata/userpic_content
    # request reads the new `location` value. Skip silently if $u is
    # undef (purged user with surviving pics); nothing's going to look
    # them up via the cache anyway.
    eval { LJ::Userpic->delete_cache($u) } if $u;

    log_debug(sprintf("uid=%d pic=%d: migrated (%d bytes)", $uid, $picid, $size));
    return 'migrated';
}

# ---------------------------------------------------------------------------
# Sanity-check that S3 is wired into @LJ::BLOBSTORES in ljconfig.pl.
# Without it every store() returns undef silently — fail loudly here.
# ---------------------------------------------------------------------------
sub assert_s3_configured {
    # Run in both dry-run and live so dry-run still catches config bugs.
    my @cfg = @LJ::BLOBSTORES;
    my $has_s3 = 0;
    while (my ($type, undef) = splice @cfg, 0, 2) {
        $has_s3 = 1, last if $type eq 's3';
    }
    die "FATAL: \@LJ::BLOBSTORES has no 's3' entry — wire S3 in "
      . "ljconfig.pl before running.\n"
        unless $has_s3;

    # Force the registry to actually instantiate its backends so a
    # failure loading LJ::BlobStore::S3 (or its CPAN deps) shows up
    # here, not on the first PutObject.
    LJ::BlobStore->reload;
    my @stores = LJ::BlobStore::_stores();
    die "FATAL: LJ::BlobStore registry produced 0 instantiated "
      . "backends — check the carp warnings above.\n"
        unless @stores;
    log_info("BlobStore registry instantiated " . scalar(@stores)
           . " backend(s): " . join(', ', map { ref } @stores));
}

# ---------------------------------------------------------------------------
# main: fork children, wait, summarize
# ---------------------------------------------------------------------------
sub main {
    assert_s3_configured();

    my @clusters = clusters_to_process();

    # ECS-Fargate / external-shard mode: --worker-index + --worker-count
    # cause us to skip the parent fork loop and run as one shard of an
    # N-shard fleet. Used by the launch-userpic-migrate-fleet.sh runner
    # in conjunction with N Fargate Spot tasks. Every task processes
    # `userid % count = index` across all clusters.
    if ($opt{'worker-count'} > 0) {
        my $idx = $opt{'worker-index'};
        my $cnt = $opt{'worker-count'};
        die "--worker-index ($idx) must be in [0, --worker-count=$cnt)\n"
            if $idx < 0 || $idx >= $cnt;
        $0 = "migrate-userpics shard $idx/$cnt";
        log_info(sprintf("starting in single-shard mode: shard=%d/%d clusters=[%s] batch=%d",
            $idx, $cnt, join(',', @clusters), $opt{'batch-size'}));
        for my $cluster (@clusters) {
            log_info("cluster=$cluster: shard $idx/$cnt processing");
            my @rv = child_loop($cluster, $cnt, $idx);
        }
        log_info("shard $idx/$cnt complete");
        return 0;
    }

    log_info(sprintf("starting: clusters=[%s] workers=%d batch=%d dry_run=%s start=%d end=%d",
        join(',', @clusters), $opt{workers}, $opt{'batch-size'},
        $opt{'dry-run'} ? 'yes' : 'no',
        $opt{'start-userid'}, $opt{'end-userid'}));

    my $total_migrated = 0;
    my $total_skipped  = 0;
    my $total_errors   = 0;

    for my $cluster (@clusters) {
        log_info("cluster=$cluster: forking $opt{workers} children");

        my %children;
        for my $i (0 .. $opt{workers} - 1) {
            my $pid = fork;
            die "fork failed: $!" unless defined $pid;
            if ($pid == 0) {
                # child
                $0 = "migrate-userpics child $i/cluster=$cluster";
                # Re-seed Time::HiRes / DBI in the child (forked
                # connection handles aren't safe to share with the
                # parent).
                LJ::disconnect_dbs();
                my @rv = child_loop($cluster, $opt{workers}, $i);
                exit 0; # counts are logged; we don't need to pipe back
            }
            $children{$pid} = $i;
        }

        while (%children) {
            my $pid = waitpid(-1, 0);
            last if $pid <= 0;
            my $exit = $? >> 8;
            my $idx  = delete $children{$pid};
            log_info("child idx=$idx pid=$pid exit=$exit") if defined $idx;
        }

        log_info("cluster=$cluster: all children done");
    }

    log_info("dispatcher complete");
    return 0;
}

exit main();
