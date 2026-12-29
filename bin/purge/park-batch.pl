#!/usr/bin/perl
#
# Parks one batch of candidates from purge_candidate.
#
#   park-batch.pl --batch=N --tier=immediate     [--commit] [--rate=10] [--limit=N]
#   park-batch.pl --batch=N --tier=undeliverable [--commit]
#   park-batch.pl --batch=N --tier=notice        [--commit]   (noticed 31+ days ago)
#
# Without --commit it only re-checks each account and prints what it would
# do. With it, LJ::Purge->park renames the journal aside and leaves a purged
# placeholder on the old name. park() re-checks every condition live, so an
# account that became active, paid, or otherwise excluded since the export is
# skipped and marked 'kept'.
#
# Don't run this during a deploy or any database maintenance.

use strict;
use warnings;
use Getopt::Long;

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
require LJ::Purge;
require LJ::Purge::Batch;

my ($batch, $tier, $commit, $limit);
my $rate = 10;
# a day past the date in the notice, which is printed in UTC
my $notice_days = 31;
GetOptions(
    'batch=i'       => \$batch,
    'tier=s'        => \$tier,
    'commit'        => \$commit,
    'rate=f'        => \$rate,
    'limit=i'       => \$limit,
    'notice-days=i' => \$notice_days,
) or die "bad options\n";
die "usage: $0 --batch=N --tier=immediate|undeliverable|notice [--commit]\n"
    unless $batch && $tier && $tier =~ /^(immediate|undeliverable|notice)$/;

# Which purge_candidate rows this run acts on, and which live tiers park()
# may act on for them. A noticed account that has since become undeliverable,
# or crossed into the 10-year tier, is still parked once its 30 days are up.
my ($where, @bind, @allow);
if ($tier eq 'immediate') {
    $where = "tier='immediate' AND state='queued'";
    @allow = ('immediate');
} elsif ($tier eq 'undeliverable') {
    $where = "((tier='undeliverable' AND state='queued') OR state='bounced')";
    @allow = ('undeliverable', 'immediate');
} else {
    $where = "tier='notice' AND state='noticed' AND time_noticed < ?";
    @bind  = (time() - $notice_days * 86400);
    @allow = ('notice', 'undeliverable', 'immediate');
}

my $dbh = LJ::get_db_writer() or die "no db writer\n";
my $rows = $dbh->selectall_arrayref(
    "SELECT userid, user, parkname, state FROM purge_candidate WHERE batch=? AND $where ORDER BY userid" .
    ($limit ? " LIMIT " . int($limit) : ""),
    { Slice => {} }, $batch, @bind);
die "query failed: " . $dbh->errstr . "\n" if $dbh->err;

printf "%s batch %d, tier %s: %d candidates\n",
    ($commit ? "Parking" : "Dry run for"), $batch, $tier, scalar(@$rows);

my %count = LJ::Purge::Batch->park_rows(rows => $rows, allow => \@allow, batch => $batch,
                                        commit => $commit, rate => $rate);
print join(", ", map { "$_ $count{$_}" } sort keys %count), "\n";
