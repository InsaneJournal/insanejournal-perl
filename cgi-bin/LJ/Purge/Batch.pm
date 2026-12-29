package LJ::Purge::Batch;

# The loops that act on purge_candidate rows: parking them, and emailing
# their 30-day notices. Shared by the scripts in bin/purge, which take one
# batch by hand, and by LJ::Purge::Daily, which does the same work every day.
#
# Common options:
#   rows     purge_candidate rows to work through, in order
#   commit   without it, only report what would be done
#   log      sub taking one line; prints by default
#   stop     sub returning a reason to stop, asked before each account or email
#   settle_renamed  mark rows 'kept' when the account no longer has the name
#                   it was listed under, instead of leaving them for a look
#   no_immediate    see LJ::Purge::classify

use strict;
use Carp qw(croak);
use POSIX ();
use Time::HiRes ();
use LJ::Purge;

sub _logger { my $o = shift; return $o->{log} || sub { print "$_[0]\n" } }

sub _settle_kept {
    my ($dbh, $userid, $state) = @_;
    $dbh->do("UPDATE purge_candidate SET state='kept', time_resolved=UNIX_TIMESTAMP() " .
             "WHERE userid=? AND state=?", undef, $userid, $state);
    die "update failed: " . $dbh->errstr . "\n" if $dbh->err;
}

# Parks each row. Extra options: allow (live tiers park() may act on), batch
# (audit label; a row's own batch if not given), rate (parks per second).
# Rows need userid, user, parkname, state. Dies on database trouble, which
# says nothing about the account. Returns a hash of counts.
sub park_rows {
    my ($class, %o) = @_;
    my $log = _logger(\%o);
    my $dbh = LJ::get_db_writer() or die "no db writer\n";
    my %count;
    foreach my $r (@{ $o{rows} }) {
        if (my $why = $o{stop} && $o{stop}->()) {
            $log->("Stopping: $why.");
            $count{'stopped early'} = 1;
            last;
        }
        LJ::start_request();
        my $u = LJ::load_userid($r->{userid}, "force");
        unless ($u && $u->{user} eq $r->{user}) {
            # renamed or gone since the export; it's no longer the account listed
            $log->("skip $r->{user} ($r->{userid}): username changed since export");
            $count{skipped}++;
            _settle_kept($dbh, $r->{userid}, $r->{state}) if $o{commit} && $o{settle_renamed};
            next;
        }

        my $err;
        my $park = LJ::Purge->park($u, allow => $o{allow}, no_immediate => $o{no_immediate},
                                   batch => defined $o{batch} ? $o{batch} : $r->{batch},
                                   preferred => $r->{parkname}, dry_run => !$o{commit},
                                   errref => \$err);
        $err = '' unless defined $err;
        if ($park) {
            $log->(($o{commit} ? "parked" : "would park") . " $r->{user} -> $park");
            $count{ $o{commit} ? 'parked' : 'would park' }++;
        } elsif ($err =~ /^MANUAL FIX/) {
            die "$r->{user}: $err\nStopped. Fix this account by hand before running again.\n";
        } elsif ($err !~ /^not parked:/) {
            # database trouble, not a decision about the account
            die "$r->{user}: $err\nStopped; nothing marked for this account.\n";
        } elsif ($r->{state} eq 'bounced' && $err =~ /tier is 'notice'/) {
            # a soft bounce: the address still counts as working, so the account
            # stays in the notice flow rather than being kept for good
            $log->("left $r->{user}: $err");
            $count{left}++;
        } else {
            $log->("kept $r->{user}: $err");
            $count{kept}++;
            _settle_kept($dbh, $r->{userid}, $r->{state}) if $o{commit};
        }
        Time::HiRes::sleep(1 / $o{rate}) if $o{commit} && $o{rate} && $o{rate} > 0;
    }
    return %count;
}

# Emails the notice for each row's inbox, one email per inbox, listing every
# queued notice-tier account of that inbox. See bin/purge/send-notices.pl for
# the rules. Extra options:
#   batch            label for the X-IJ-Purge-Batch header
#   max              emails to send at most
#   rate             emails per second
#   notice_days      days until the parking date in the email
#   max_bounce       stop when inboxes noticed in the last 7 days bounce,
#   max_complaint      or complain, over these shares
#   max_run_bounces  stop when this run alone collects this many bounces
# With none of the limits given, bounces and complaints aren't looked at.
# Rows need userid, user, parkname. Returns a hash of counts; 'held' in it is
# the reason nothing (more) was sent.
sub send_notices {
    my ($class, %o) = @_;
    my $log = _logger(\%o);
    my $commit = $o{commit};
    my $max    = $o{max};
    my $dbh = LJ::get_db_writer() or die "no db writer\n";
    my $run_start = time();
    my $notice_days = $o{notice_days} || 30;
    # parking waits a day longer than this date, so the date shown is never
    # early in any time zone
    my $park_date = POSIX::strftime("%B %d, %Y", gmtime($run_start + $notice_days * 86400));
    $park_date =~ s/ 0(\d),/ $1,/;

    my (%count, %checked, %inbox_done, %claimed);
    my $limited = grep { defined $o{$_} } qw(max_bounce max_complaint max_run_bounces);
    my ($line, $held) = $limited ? $class->notice_limits($run_start, %o) : ();
    $log->($line) if $limited;
    if ($held) {
        $log->("Not sending: $held.");
        return (held => $held, 'emails sent' => 0);
    }

    # Live re-check of one candidate row, once per run. Returns the account
    # and its notice addresses if it still gets a notice; otherwise settles
    # the row and returns nothing.
    my $check = sub {
        my ($r) = @_;
        return @{ $checked{ $r->{userid} } } if $checked{ $r->{userid} };
        my @res;
        LJ::start_request();
        my $u = LJ::load_userid($r->{userid}, "force");
        if (!$u || $u->{user} ne $r->{user}) {
            $count{'skipped: username changed'}++;
            _settle_kept($dbh, $r->{userid}, 'queued') if $commit && $o{settle_renamed};
        } else {
            my ($tier, $why) = LJ::Purge->recheck($u, allow => ['notice'],
                                                  no_immediate => $o{no_immediate});
            if ($tier) {
                @res = ($u, [ LJ::Purge->notice_addresses($u) ]);
            } elsif ($why eq "tier is 'undeliverable'" && LJ::Purge->complaint_hold($u)) {
                $count{'complained or blocked: 30 days started without email'}++;
                $dbh->do("UPDATE purge_candidate SET state='noticed', time_noticed=? " .
                         "WHERE userid=? AND state='queued'", undef, time(), $u->{userid}) if $commit;
            } elsif ($why =~ /^tier is '(immediate|undeliverable)'$/) {
                $count{"moved to $1"}++;
                $dbh->do("UPDATE purge_candidate SET tier=? WHERE userid=? AND state='queued'",
                         undef, $1, $u->{userid}) if $commit;
            } else {
                $count{"kept: $why"}++;
                _settle_kept($dbh, $u->{userid}, 'queued') if $commit;
            }
        }
        $checked{ $r->{userid} } = \@res;
        return @res;
    };

    my $sent = 0;
    ROW: foreach my $r (@{ $o{rows} }) {
        last if $sent >= $max;
        if (my $why = $o{stop} && $o{stop}->()) {
            $log->("Stopping: $why.");
            $count{'stopped early'} = 1;
            last;
        }
        my ($u, $addrs) = $check->($r) or next;

        foreach my $to (@$addrs) {
            last ROW if $sent >= $max;
            next if $inbox_done{ $to->{mailbox} }++;
            if (my $why = $o{stop} && $o{stop}->()) {
                $log->("Stopping: $why.");
                $count{'stopped early'} = 1;
                last ROW;
            }

            # every other queued notice-tier account of this inbox, any batch
            my $sib = $dbh->selectall_arrayref(
                "SELECT userid, user, parkname FROM purge_candidate WHERE mailbox=? " .
                "AND tier='notice' AND state='queued' AND userid<>?",
                { Slice => {} }, $to->{mailbox}, $u->{userid});
            die "query failed: " . $dbh->errstr . "\n" if $dbh->err;
            my @journals = ({ userid => $u->{userid}, user => $u->{user},
                              journaltype => $u->{journaltype}, parkname => $r->{parkname} });
            foreach my $s (@$sib) {
                my ($su, $saddrs) = $check->($s) or next;
                next unless grep { $_->{mailbox} eq $to->{mailbox} } @$saddrs;
                push @journals, { userid => $su->{userid}, user => $su->{user},
                                  journaltype => $su->{journaltype}, parkname => $s->{parkname} };
            }

            my ($domain) = $to->{email} =~ /\@(.+)$/;
            my $names = join(", ", map { $_->{user} } @journals);
            unless ($commit) {
                $log->("would notice \@$domain: $names");
                $count{'accounts that would be noticed'} += grep { !$claimed{ $_->{userid} }++ } @journals;
                $sent++;
                next;
            }

            # Claim first, so a crash after the send can't lead to a second
            # email. An asylum already claimed for another maintainer's inbox
            # in this run is listed again but not claimed again.
            my $now = time();
            my @claim;
            foreach my $j (@journals) {
                next if $claimed{ $j->{userid} };
                my $n = $dbh->do("UPDATE purge_candidate SET state='noticed', time_noticed=? " .
                                 "WHERE userid=? AND state='queued'", undef, $now, $j->{userid});
                die "claim failed for \@$domain ($names): " . $dbh->errstr . "\n" if $dbh->err;
                push @claim, $j->{userid} if $n > 0;
            }

            my ($subject, $body) = LJ::Purge->notice_email(journals => \@journals, date => $park_date);
            my $ok = LJ::send_mail({
                to       => $to->{email},
                from     => $LJ::BOGUS_EMAIL,
                fromname => $LJ::SITENAMESHORT || $LJ::SITENAME,
                subject  => $subject,
                body     => $body,
                headers  => { 'X-IJ-Purge-Batch' => $o{batch} },
            });
            unless ($ok) {
                # suppressed since the re-check, or the queue refused it: put
                # back what this email claimed for the next run to re-check
                $dbh->do("UPDATE purge_candidate SET state='queued', time_noticed=NULL " .
                         "WHERE userid=? AND state='noticed'", undef, $_) foreach @claim;
                $log->("not sent \@$domain: $names");
                $count{'send refused'}++;
                next;
            }

            $claimed{$_} = 1 foreach @claim;
            $log->("noticed \@$domain: $names");
            $count{'accounts noticed'} += @claim;
            $sent++;

            if ($limited && $sent % 100 == 0) {
                my ($l, $s) = $class->notice_limits($run_start, %o);
                $log->($l);
                if ($s) {
                    $log->("Stopping: $s.");
                    $count{held} = $s;
                    last ROW;
                }
            }
            Time::HiRes::sleep(1 / $o{rate}) if $o{rate} && $o{rate} > 0;
        }
    }

    $count{ $commit ? 'emails sent' : 'emails that would be sent' } = $sent;
    $log->("Parking date in these emails: $park_date");
    return %count;
}

# Rates are judged once enough mail has gone out to mean anything, and only
# on mail whose bounces have had time to come back. Returns a line saying
# where they stand, and the reason to stop if there is one.
our $MIN_FOR_RATE = 200;
sub notice_limits {
    my ($class, $run_start, %o) = @_;
    my ($n, $bn, $c) = LJ::Purge->notice_rates(time() - 7 * 86400, time() - 15 * 60);
    my (undef, $rb) = LJ::Purge->notice_rates($run_start);
    my $line = sprintf("last 7 days: %d inboxes, %d bounced (%.2f%%), %d complained (%.3f%%); this run: %d bounced",
                       $n, $bn, $n ? 100 * $bn / $n : 0, $c, $n ? 100 * $c / $n : 0, $rb);
    return ($line, "$rb hard bounces in this run")
        if $o{max_run_bounces} && $rb >= $o{max_run_bounces};
    return ($line, undef) if $n < $MIN_FOR_RATE;
    return ($line, "bounce rate over " . (100 * $o{max_bounce}) . "%") if $bn / $n > $o{max_bounce};
    return ($line, "complaint rate over " . (100 * $o{max_complaint}) . "%")
        if $c / $n > $o{max_complaint};
    return ($line, undef);
}

1;
