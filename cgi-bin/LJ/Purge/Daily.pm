package LJ::Purge::Daily;

# The daily pass that keeps parking inactive free journals without anyone
# running the bin/purge scripts. An account idle for notice_years gets one
# email, and is parked 30 days later unless it was used in the meantime. One
# with no working address on file can't be told, so it is parked the day
# after it is found. See LJ::Purge for what counts as activity and which
# accounts are never touched.
#
# Each run, in order:
#   1. parks accounts whose notice is 31+ days old
#   2. marks recent notices that hard-bounced
#   3. parks bounced and unreachable accounts
#   4. looks through a seventh of the user table for accounts newly idle
#   5. emails the notices that are queued
#
# Every account is re-checked live before it is emailed and again before it is
# parked. All progress is in purge_candidate, so a run that stops part-way or a
# missed day only delays things.
#
# $LJ::PURGE_DAILY in ljconfig.pl turns it on:
#   'on'    does the work
#   'dry'   reports what it would do and changes nothing
#   unset   does nothing
#
# The first clean-up parked accounts idle 10+ years without a word. That
# backlog is done, so there is one rule here: everyone with a working address
# gets a notice.
#
# Bounce and complaint rates aren't watched. The daily email limit keeps the
# notices to a sliver of the site's mail.

use strict;
use LJ::Purge;
use LJ::Purge::Batch;

# Emails a day at most. About a fifth of notices to years-old addresses
# bounce, so a big day would push up the bounce rate of all the site's mail, which
# SES reviews at 5%.
sub max_emails { defined $LJ::PURGE_DAILY_MAX_EMAILS ? $LJ::PURGE_DAILY_MAX_EMAILS : 250 }

# Accounts parked in one run without having been emailed, at most. Only a
# handful a day should qualify, so more than this means something upstream is
# wrong (addresses all reading as unvalidated, say) and they wait for a look.
sub max_unnotified { defined $LJ::PURGE_DAILY_MAX_UNNOTIFIED ? $LJ::PURGE_DAILY_MAX_UNNOTIFIED : 500 }

our $NOTICE_DAYS = 30;
# a day past the date in the notice, which is printed in UTC
our $PARK_DAYS   = 31;
our $SLICES      = 7;
our $CHUNK       = 500;
our $PARKS_PER_SECOND = 10;
# Leaves time for the run to finish before the next day's starts.
our $MAX_RUN_SECONDS = 20 * 3600;
# Bounces arrive within minutes, rarely after a day or two.
our $BOUNCE_WINDOW = 4 * 86400;

sub mode {
    my $m = lc($LJ::PURGE_DAILY || '');
    return $m eq 'on' || $m eq 'dry' ? $m : 'off';
}

# purge_candidate.batch is a SMALLINT; the hand-run exports used 1 to 42.
sub batch_for {
    my ($class, $now) = @_;
    return 1000 + int($now / 86400) - 20800;
}

# Runs one day's pass. Options: now, log (sub taking one line), and stop (sub
# returning a reason to stop early, such as the task being shut down). Dies
# if anything goes wrong, after emailing a report.
sub run {
    my ($class, %o) = @_;
    my $mode = $class->mode;
    my $log  = $o{log} || sub { print "$_[0]\n" };
    if ($mode eq 'off') {
        $log->("\$LJ::PURGE_DAILY is not set; nothing done.");
        return 1;
    }

    # Beta and test installs share the prod database but not its site name and
    # links, and their settings may differ.
    my $prod_root = $LJ::PURGE_NOTICE_SITEROOT || 'https://www.insanejournal.com';
    die "Refusing to run from $LJ::SITEROOT; this needs the prod config.\n"
        if $LJ::SITEROOT ne $prod_root || ($LJ::SITENAMESHORT || '') =~ /beta|test/i;

    my $now    = $o{now} || time();
    my $began  = time();
    my $stop   = sub {
        return $o{stop}->() if $o{stop} && $o{stop}->();
        return "out of time for today" if time() - $began > $MAX_RUN_SECONDS;
        return undef;
    };

    my $dbh = LJ::get_db_writer() or die "no db writer\n";
    unless ($dbh->selectrow_array("SELECT GET_LOCK('purge_daily', 0)")) {
        $log->("Another run is still going; nothing done.");
        return 1;
    }
    my %ctx = (dbh => $dbh, now => $now, commit => $mode eq 'on', log => $log, stop => $stop,
               batch => $class->batch_for($now), report => [], problems => []);
    $log->($ctx{commit} ? "Daily parking run" : "Daily parking dry run: nothing will be changed");

    my $ok = eval {
        $class->check_tracking(\%ctx);
        foreach my $step (qw(park_noticed mark_bounced park_unreachable find_idle send_notices)) {
            if (my $why = $stop->()) {
                $log->("Stopping before $step: $why.");
                last;
            }
            $class->$step(\%ctx);
        }
        1;
    };
    my $err = $@;
    push @{ $ctx{problems} }, "The run stopped: $err" unless $ok;
    eval { $dbh->selectrow_array("SELECT RELEASE_LOCK('purge_daily')") };

    $log->($_) foreach @{ $ctx{report} };
    $log->("PROBLEM: $_") foreach @{ $ctx{problems} };
    $class->send_report(\%ctx);
    die $err unless $ok;
    return 1;
}

sub _note {
    my ($ctx, $what, %count) = @_;
    push @{ $ctx->{report} }, "$what: " .
        (join(", ", map { "$_ $count{$_}" } sort keys %count) || "nothing to do");
}

# Idleness is judged on recorded logins, so if a shard stopped recording them
# everyone on it would look idle. Checked before anything else happens.
sub check_tracking {
    my ($class, $ctx) = @_;
    my @clusters = @LJ::CLUSTERS or die "no clusters configured\n";
    foreach my $c (@clusters) {
        my $dbcr = LJ::get_cluster_reader($c) or die "no reader for cluster $c\n";
        my $last = LJ::Purge::_sel($dbcr, "SELECT MAX(timeactive) FROM clustertrack2") || 0;
        die "no login recorded on cluster $c in the last day; activity tracking may be broken\n"
            if $last < $ctx->{now} - 86400;
    }
}

sub _rows {
    my ($ctx, $where, @bind) = @_;
    my $rows = $ctx->{dbh}->selectall_arrayref(
        "SELECT userid, user, parkname, state, batch, time_noticed FROM purge_candidate WHERE $where",
        { Slice => {} }, @bind);
    die "query failed: " . $ctx->{dbh}->errstr . "\n" if $ctx->{dbh}->err || !$rows;
    return $rows;
}

sub _park {
    my ($ctx, $rows, @allow) = @_;
    return LJ::Purge::Batch->park_rows(
        rows => $rows, allow => \@allow, no_immediate => 1, settle_renamed => 1,
        rate => $PARKS_PER_SECOND, map { $_ => $ctx->{$_} } qw(commit log stop));
}

# Everyone told 31+ days ago, whatever their address has done since.
sub park_noticed {
    my ($class, $ctx) = @_;
    my $rows = _rows($ctx, "state IN ('noticed','bounced') AND time_noticed < ? " .
                           "ORDER BY time_noticed, userid", $ctx->{now} - $PARK_DAYS * 86400);
    _note($ctx, "Notice period over (" . @$rows . ")", _park($ctx, $rows, 'notice', 'undeliverable'));
}

# Every one of the account's addresses bounced, so there's nobody to wait for.
sub mark_bounced {
    my ($class, $ctx) = @_;
    my $rows = _rows($ctx, "state='noticed' AND time_noticed >= ? ORDER BY userid",
                     $ctx->{now} - $BOUNCE_WINDOW);
    my @bounced;
    foreach my $r (@$rows) {
        LJ::start_request();
        my $u = LJ::load_userid($r->{userid}, "force") or next;
        push @bounced, $r if LJ::Purge->bounced_since($u, $r->{time_noticed});
    }
    if ($ctx->{commit}) {
        foreach my $r (@bounced) {
            $ctx->{dbh}->do("UPDATE purge_candidate SET state='bounced' WHERE userid=? AND state='noticed'",
                            undef, $r->{userid});
            die "update failed: " . $ctx->{dbh}->errstr . "\n" if $ctx->{dbh}->err;
        }
    }
    _note($ctx, "Recent notices", checked => scalar(@$rows), bounced => scalar(@bounced));
}

sub park_unreachable {
    my ($class, $ctx) = @_;
    my $rows = _rows($ctx, "state='bounced' ORDER BY userid");
    _note($ctx, "Bounced (" . @$rows . ")", _park($ctx, $rows, 'undeliverable'));

    $rows = _rows($ctx, "state='queued' AND tier='undeliverable' ORDER BY userid");
    if (@$rows > $class->max_unnotified) {
        push @{ $ctx->{problems} }, @$rows . " accounts have no working email address, over the " .
            "limit of " . $class->max_unnotified . " a day. None of them were parked. If the " .
            "number is right, raise \$LJ::PURGE_DAILY_MAX_UNNOTIFIED for a day.";
        return;
    }
    _note($ctx, "No working address (" . @$rows . ")", _park($ctx, $rows, 'undeliverable'));
}

# Queues accounts that have gone idle since they were last looked at. Each
# account comes up once a week: a daily look at every one would read hundreds
# of thousands of accounts to find a few dozen.
sub find_idle {
    my ($class, $ctx) = @_;
    my $now = $ctx->{now};
    my $dbr = LJ::get_db_reader() or die "no db reader\n";
    my $cut = $now - LJ::Purge->notice_years * $LJ::Purge::SECONDS_PER_YEAR;
    my @t = gmtime($cut);
    my $cut_dt = sprintf("%04d-%02d-%02d %02d:%02d:%02d", $t[5] + 1900, $t[4] + 1, @t[3, 2, 1, 0]);
    my $in = join(',', map { int } @LJ::CLUSTERS);

    my (%count, %allocated);
    my $taken = sub {
        my $name = shift;
        return 1 if $allocated{$name};
        # promised to another account, possibly already in its notice
        return 1 if LJ::Purge::_sel($ctx->{dbh},
            "SELECT 1 FROM purge_candidate WHERE parkname=? LIMIT 1", $name);
        return LJ::Purge->_username_taken($name);
    };

    my $lastid = 0;
    while (!$ctx->{stop}->()) {
        my $ids = $dbr->selectcol_arrayref(
            "SELECT STRAIGHT_JOIN u.userid FROM user u JOIN userusage uu ON uu.userid=u.userid " .
            "WHERE u.userid > ? AND MOD(u.userid, $SLICES) = ? AND u.clusterid IN ($in) " .
            "AND u.statusvis='V' AND u.journaltype IN ('P','C') AND (u.caps & ?)=0 " .
            "AND u.user NOT LIKE 'ex\\_%' " .
            "AND GREATEST(uu.timecreate, IFNULL(uu.timeupdate, uu.timecreate)) < ? " .
            "ORDER BY u.userid LIMIT $CHUNK",
            undef, $lastid, int($now / 86400) % $SLICES, $LJ::Purge::PROTECTED_CAPS, $cut_dt);
        die "query failed: " . $dbr->errstr . "\n" if $dbr->err || !$ids;
        last unless @$ids;
        $lastid = $ids->[-1];

        my $known = $ctx->{dbh}->selectall_hashref(
            "SELECT userid, state, tier, time_resolved FROM purge_candidate WHERE userid IN (" .
            join(',', map { int } @$ids) . ")", 'userid');
        die "query failed: " . $ctx->{dbh}->errstr . "\n" if $ctx->{dbh}->err || !$known;
        my @look = grep { $class->wants_look($known->{$_}, $cut) } @$ids;
        next unless @look;

        LJ::start_request();
        my $us = LJ::load_userids(@look);
        foreach my $id (@look) {
            my $u = $us->{$id} or next;
            $count{'looked at'}++;
            next if LJ::Purge->exclusion_reason($u);
            my $s = LJ::Purge->signals($u, now => $now);
            my ($to) = LJ::Purge->notice_addresses($u);
            my $tier = LJ::Purge->classify(%$s, mailable => $to ? 1 : 0, now => $now, no_immediate => 1);
            next if $tier eq 'active';
            # A complaint or a run of soft bounces isn't a dead address: the
            # mailer starts those 30 days without an email.
            $tier = 'notice' if $tier eq 'undeliverable' && LJ::Purge->complaint_hold($u);

            my $park = LJ::Purge->pick_parking_name($u->{user}, taken => $taken);
            $count{'no parking name'}++, next unless $park;
            $allocated{$park} = 1;
            $count{$tier eq 'notice' ? 'to notify' : 'no working address'}++;
            $ctx->{log}->("idle: $u->{user} ($tier)");
            $class->_queue($ctx, $u, $tier, $park, $to ? $to->{mailbox} : '', $s->{newest})
                if $ctx->{commit};
        }
    }
    _note($ctx, "Newly idle", %count);
}

# Whether find_idle should judge an account, given its purge_candidate row.
sub wants_look {
    my ($class, $row, $cut) = @_;
    return 1 unless $row;
    my $state = $row->{state};
    return 0 if $state eq 'noticed' || $state eq 'bounced' || $state eq 'queued';
    # Someone asked for this one back. Restoring it isn't recorded as activity
    # on the journal, so count it here.
    return ($row->{time_resolved} || 0) < $cut ? 1 : 0 if $state eq 'undone';
    # 'kept' once, or parked and since renamed with a token: judged afresh
    return 1;
}

# A row from an earlier round starts over. Anything already in its notice
# period is left alone, in case another process got there first.
sub _queue {
    my ($class, $ctx, $u, $tier, $park, $mailbox, $newest) = @_;
    my $dbh = $ctx->{dbh};
    my $fresh = "state NOT IN ('noticed','bounced')";
    # MySQL assigns left to right, so state, which the others test, goes last
    $dbh->do("INSERT INTO purge_candidate (userid, batch, user, tier, parkname, mailbox, " .
             "newest_signal, time_exported) VALUES (?,?,?,?,?,?,?,?) ON DUPLICATE KEY UPDATE " .
             join(", ", (map { "$_=IF($fresh, VALUES($_), $_)" }
                         qw(batch user tier parkname mailbox newest_signal time_exported)),
                  "time_noticed=IF($fresh, NULL, time_noticed)",
                  "time_resolved=IF($fresh, NULL, time_resolved)",
                  "state=IF($fresh, 'queued', state)"),
             undef, $u->{userid}, $ctx->{batch}, $u->{user}, $tier, $park, $mailbox,
             $newest || 0, $ctx->{now});
    die "insert failed: " . $dbh->errstr . "\n" if $dbh->err;
}

sub send_notices {
    my ($class, $ctx) = @_;
    my $rows = _rows($ctx, "tier='notice' AND state='queued' ORDER BY time_exported, userid");
    my %count = LJ::Purge::Batch->send_notices(
        rows => $rows, batch => $ctx->{batch}, max => $class->max_emails, rate => 2,
        notice_days => $NOTICE_DAYS, no_immediate => 1, settle_renamed => 1,
        map { $_ => $ctx->{$_} } qw(commit log stop));
    _note($ctx, "Notices (" . @$rows . " accounts queued)", %count);
}

# Emails the counts when something needs a look, and once a week otherwise.
# No usernames or addresses go in it.
sub send_report {
    my ($class, $ctx) = @_;
    my $to = $LJ::PURGE_REPORT_EMAIL || $LJ::ADMIN_EMAIL or return;
    my $monday = (gmtime($ctx->{now}))[6] == 1;
    return unless @{ $ctx->{problems} } || $monday;

    my $site = $LJ::SITENAMESHORT || 'InsaneJournal';
    my $body = '';
    $body .= "Needs a look:\n\n" . join("\n", map { my $p = $_; $p =~ s/\s+$//; "  $p" } @{ $ctx->{problems} }) .
             "\n\n" if @{ $ctx->{problems} };
    $body .= ($ctx->{commit} ? "Today's run:\n\n" : "Today's dry run (nothing was changed):\n\n") .
             (join("\n", map { "  $_" } @{ $ctx->{report} }) || "  nothing finished") . "\n";
    my $week = eval {
        my $since = $ctx->{now} - 7 * 86400;
        my ($noticed) = LJ::Purge::_sel($ctx->{dbh},
            "SELECT COUNT(*) FROM purge_candidate WHERE time_noticed >= ?", $since);
        my %c = map { $_ => LJ::Purge::_sel($ctx->{dbh},
            "SELECT COUNT(*) FROM purge_candidate WHERE state=? AND time_resolved >= ?", $_, $since) }
            qw(parked kept undone);
        "\nLast 7 days: $noticed accounts notified, $c{parked} parked, $c{kept} kept, " .
            "$c{undone} restored by their owners.\n";
    };
    $body .= $week if $week;
    $body .= "\nTo pause it, set \$LJ::PURGE_DAILY to 'dry' in ljconfig.pl.\n";

    my $sent = eval {
        LJ::send_mail({
            to       => $to,
            from     => $LJ::BOGUS_EMAIL,
            fromname => $site,
            subject  => @{ $ctx->{problems} } ? "$site parking: needs a look" : "$site parking: weekly summary",
            body     => $body,
        });
    };
    $ctx->{log}->("Report not sent: " . ($@ || "refused")) unless $sent;
}

1;
