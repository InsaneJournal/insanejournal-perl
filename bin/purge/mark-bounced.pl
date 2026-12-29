#!/usr/bin/perl
#
# Marks noticed candidates whose notice bounced.
#
#   mark-bounced.pl --batch=N [--commit] [--force]
#
# A permanent bounce recorded (by the ses-feedback worker, in
# email_suppression) for the account's inbox, under any spelling of it, after its notice went out
# means the owner can't be reached, so the 30-day wait is moot: the row
# becomes 'bounced' and `park-batch.pl --tier=undeliverable` parks it, after
# its own live re-check. Complaints are left alone; the mail was delivered.
#
# A bounce only counts when every address the notice went to hard-bounced
# (an asylum's maintainers each got one). If more than a fifth of a batch
# would be marked, something other than dead mailboxes is likely going on (an
# SES or provider outage), so it refuses unless --force.
#
# Without --commit it only prints what it would mark.

use strict;
use warnings;
use Getopt::Long;

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
require LJ::Purge;

my ($batch, $commit, $force);
GetOptions('batch=i' => \$batch, 'commit' => \$commit, 'force' => \$force)
    or die "bad options\n";
die "usage: $0 --batch=N [--commit]\n" unless $batch;

my $dbh = LJ::get_db_writer() or die "no db writer\n";
my $rows = $dbh->selectall_arrayref(
    "SELECT userid, user, time_noticed FROM purge_candidate " .
    "WHERE batch=? AND state='noticed' ORDER BY userid",
    { Slice => {} }, $batch);
die "query failed: " . $dbh->errstr . "\n" if $dbh->err;

my @bounced;
foreach my $r (@$rows) {
    LJ::start_request();
    my $u = LJ::load_userid($r->{userid}, "force") or next;
    push @bounced, $r if LJ::Purge->bounced_since($u, $r->{time_noticed});
}
my $marked = @bounced;
if ($commit && !$force && $marked >= 20 && $marked > 0.2 * @$rows) {
    die "$marked of " . scalar(@$rows) . " noticed accounts bounced; that looks like an outage, " .
        "not dead mailboxes. Check SES, then rerun with --force if it's real.\n";
}
foreach my $r (@bounced) {
    print(($commit ? "bounced" : "would mark bounced"), " $r->{user}\n");
    $dbh->do("UPDATE purge_candidate SET state='bounced' WHERE userid=? AND state='noticed'",
             undef, $r->{userid}) if $commit;
}
printf "%d of %d noticed accounts %s\n", $marked, scalar(@$rows),
    ($commit ? "marked bounced" : "would be marked bounced");
