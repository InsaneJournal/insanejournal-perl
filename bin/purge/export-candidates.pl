#!/usr/bin/perl
#
# Finds parking candidates on one cluster and writes them to batch files.
#
#   export-candidates.pl --cluster=3 --out=/tmp/purge --batch-start=1 [--commit] [--limit=N]
#
# Reads every free, visible journal and asylum on the cluster whose last
# entry or creation is older than the notice cut-off, gathers every activity
# signal for it (LJ::Purge->signals), and classifies it. Accounts still active
# by any signal are dropped. The rest go to CSV files of 10,000 rows each plus
# a summary with tier counts, mailbox collapses and samples to eyeball.
#
# Without --commit nothing is written to the database. With it, each row is
# also inserted into purge_candidate (state 'queued'), which every later step
# works from. Accounts are never renamed or changed here.
#
# The CSVs carry email addresses: write them somewhere private, never into a
# repository.

use strict;
use warnings;
use Getopt::Long;
use List::Util qw(shuffle);

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
require LJ::Purge;
# LJ::Purge is loaded at run time, so its package variables look unused to
# the compiler.
no warnings 'once';

my ($cluster, $out, $commit, $limit);
my $batch      = 1;
my $batch_size = 10_000;
my $chunk      = 1_000;
GetOptions(
    'cluster=i'     => \$cluster,
    'out=s'         => \$out,
    'batch-start=i' => \$batch,
    'batch-size=i'  => \$batch_size,
    'commit'        => \$commit,
    'limit=i'       => \$limit,
) or die "bad options\n";
die "usage: $0 --cluster=N --out=DIR [--batch-start=N] [--commit] [--limit=N]\n"
    unless $cluster && $out;
-d $out or mkdir $out or die "can't create $out: $!\n";

my $now = time();
my $notice_cut = $now - LJ::Purge->notice_years * $LJ::Purge::SECONDS_PER_YEAR;
my $immediate_cut = $now - LJ::Purge->immediate_years * $LJ::Purge::SECONDS_PER_YEAR;
my @t = gmtime($notice_cut);
my $notice_cut_dt = sprintf("%04d-%02d-%02d %02d:%02d:%02d",
                            $t[5] + 1900, $t[4] + 1, @t[3, 2, 1, 0]);

my @COLS = qw(batch userid user journaltype cluster tier parkname email mailbox
              created last_entry last_active last_comment_received live_session
              keyring maintainers newest login_from);

my $dbr = LJ::get_db_reader() or die "no db reader\n";
my $dbh = $commit ? (LJ::get_db_writer() or die "no db writer\n") : undef;

my (%count, %sample, %allocated, %mailboxes, $addresses, $partial_history);
my ($fh, $rows_in_file, $seen) = (undef, 0, 0);

sub csv_field {
    my $v = shift;
    $v = '' unless defined $v;
    # a leading = + - @ would run as a formula when the file is opened in a
    # spreadsheet
    $v = "'$v" if $v =~ /^[=+\-\@]/;
    return $v unless $v =~ /[",\n\r]/;
    $v =~ s/"/""/g;
    return qq{"$v"};
}

sub open_batch_file {
    close $fh if $fh;
    my $path = sprintf("%s/cluster%d-batch%04d.csv", $out, $cluster, $batch);
    open $fh, '>', $path or die "can't write $path: $!\n";
    print $fh join(',', @COLS), "\n";
    $rows_in_file = 0;
}

my $taken = sub {
    my $name = shift;
    return 1 if $allocated{$name};
    # a name promised to another candidate by an earlier export, possibly
    # already printed in its notice
    return 1 if $dbr->selectrow_array(
        "SELECT 1 FROM purge_candidate WHERE parkname=? LIMIT 1", undef, $name);
    return LJ::Purge->_username_taken($name);
};

my $lastid = 0;
ROW: while (1) {
    my $ids = $dbr->selectcol_arrayref(
        "SELECT u.userid FROM user u JOIN userusage uu ON uu.userid=u.userid " .
        "WHERE u.clusterid=? AND u.statusvis='V' AND u.journaltype IN ('P','C') " .
        "AND (u.caps & ?)=0 AND u.userid > ? " .
        "AND GREATEST(uu.timecreate, IFNULL(uu.timeupdate, uu.timecreate)) < ? " .
        "ORDER BY u.userid LIMIT $chunk",
        undef, $cluster, $LJ::Purge::PROTECTED_CAPS, $lastid, $notice_cut_dt);
    die "query failed: " . $dbr->errstr . "\n" if $dbr->err;
    last unless $ids && @$ids;
    $lastid = $ids->[-1];

    # drop the previous chunk's cached users, so memory stays flat and
    # nothing read here is older than this chunk
    LJ::start_request();
    my $us = LJ::load_userids(@$ids);
    foreach my $id (@$ids) {
        my $u = $us->{$id} or next;
        $seen++;
        if (my $why = LJ::Purge->exclusion_reason($u)) {
            $count{"excluded: $why"}++;
            next;
        }

        my $s = LJ::Purge->signals($u, now => $now);
        my @addrs = LJ::Purge->notice_addresses($u);
        my $tier = LJ::Purge->classify(%$s, mailable => scalar(@addrs), now => $now);
        $count{$tier}++;
        next if $tier eq 'active';

        $partial_history++ if $tier ne 'immediate' && $s->{newest} < $immediate_cut && $s->{login_from};

        # The address recorded here groups the account by mailbox. For an
        # asylum it is the first validated maintainer; the mailer also
        # finds the asylum under that address only, and reaches its other
        # maintainers when the asylum's own row comes up.
        my ($to) = @addrs;
        if ($to && $tier eq 'notice') {
            $addresses++;
            $mailboxes{ $to->{mailbox} }++;
        }

        my $park = LJ::Purge->pick_parking_name($u->{user}, taken => $taken);
        $count{'no parking name'}++, next unless $park;
        $allocated{$park} = 1;

        open_batch_file() if !$fh || $rows_in_file >= $batch_size;
        my %row = (%$s, batch => $batch, userid => $u->{userid}, user => $u->{user},
                   journaltype => $u->{journaltype}, cluster => $cluster, tier => $tier,
                   parkname => $park, email => $to ? $to->{email} : '',
                   mailbox => $to ? $to->{mailbox} : '');
        print $fh join(',', map { csv_field($row{$_}) } @COLS), "\n";
        $rows_in_file++;

        push @{ $sample{$tier} }, $u->{user};

        if ($dbh) {
            # A re-export refreshes rows nothing has acted on yet, so the
            # table matches the new CSVs; rows already noticed or resolved
            # keep their history.
            $dbh->do("INSERT INTO purge_candidate (userid, batch, user, tier, parkname, " .
                     "mailbox, newest_signal, time_exported) VALUES (?,?,?,?,?,?,?,?) " .
                     "ON DUPLICATE KEY UPDATE " .
                     join(", ", map { "$_=IF(state='queued', VALUES($_), $_)" }
                          qw(batch user tier parkname mailbox newest_signal time_exported)),
                     undef,
                     $u->{userid}, $batch, $u->{user}, $tier, $park, $row{mailbox},
                     $s->{newest}, $now);
            die "insert failed: " . $dbh->errstr . "\n" if $dbh->err;
        }

        $batch++, close($fh), undef($fh) if $rows_in_file >= $batch_size;
        last ROW if $limit && $seen >= $limit;
    }
    printf STDERR "cluster %d: %d read, last userid %d\n", $cluster, $seen, $lastid;
}
close $fh if $fh;
my $last_batch = $rows_in_file ? $batch : $batch - 1;

my $summary = "$out/cluster$cluster-summary.txt";
open my $sfh, '>', $summary or die "can't write $summary: $!\n";
print $sfh "Cluster $cluster export, " . scalar(gmtime($now)) . " UTC" .
    ($commit ? "" : " (dry run: purge_candidate not written)") . "\n\n";
print $sfh "Accounts read: $seen\n";
printf $sfh "  %-40s %d\n", $_, $count{$_} for sort keys %count;
printf $sfh "\nNotice-tier addresses: %d, distinct mailboxes: %d\n",
    $addresses || 0, scalar(keys %mailboxes);
printf $sfh "10+ years idle but sent to notice for missing login history: %d\n",
    $partial_history || 0;
foreach my $tier (sort keys %sample) {
    my @pick = (shuffle @{ $sample{$tier} })[0 .. 49];
    print $sfh "\nSample ($tier):\n", join("\n", map { "  $_" } grep { defined } @pick), "\n";
}
close $sfh;
print "Wrote batches through $last_batch and $summary\n";
