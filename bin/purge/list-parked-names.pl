#!/usr/bin/perl
#
# Puts the old names of journals parked before the purged usernames list
# learned about parking onto that list.
#
#   list-parked-names.pl [--commit] [--chunk=2000]
#
# Parking now adds each freed name to expunged_users as it happens. Names
# parked earlier, and dead redirects freed earlier, are only on the list once
# this has run. Each name is listed with the time it was freed, so the
# "most recently freed" order stays true. Only names still held by their own
# purged placeholder (or, for a freed redirect, still purged under that name)
# are added; claimed and restored names are skipped.
#
# Without --commit it only counts what it would add. Safe to run again.

use strict;
use warnings;
use Getopt::Long;

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
require LJ::Purge;

my $commit;
my $chunk = 2000;
GetOptions('commit' => \$commit, 'chunk=i' => \$chunk) or die "bad options\n";

my $dbh = LJ::get_db_writer() or die "no db writer\n";

my %select = (
    parked => "SELECT u.userid, u.user, UNIX_TIMESTAMP(r.rendate) FROM renames r " .
              "JOIN user u ON u.userid=r.payid AND u.user=r.fromuser AND u.statusvis='X' " .
              "AND u.clusterid=0 AND u.name=? " .
              "WHERE r.token=? AND r.renid > ? AND r.renid <= ?",
    deadfwd => "SELECT u.userid, u.user, UNIX_TIMESTAMP(r.rendate) FROM renames r " .
               "JOIN user u ON u.userid=r.userid AND u.user=r.fromuser AND u.statusvis='X' " .
               "WHERE r.token=? AND r.renid > ? AND r.renid <= ?",
);

my ($maxrenid) = $dbh->selectrow_array("SELECT MAX(renid) FROM renames");
die "query failed: " . $dbh->errstr . "\n" if $dbh->err;

my %count;
for (my $lo = 0; $lo < ($maxrenid || 0); $lo += $chunk) {
    my $hi = $lo + $chunk;
    my @rows;
    my $p = $dbh->selectall_arrayref($select{parked}, undef,
                                     $LJ::Purge::PLACEHOLDER_NAME, $LJ::Purge::TOKEN_PARK, $lo, $hi);
    die "query failed: " . $dbh->errstr . "\n" if $dbh->err;
    my $d = $dbh->selectall_arrayref($select{deadfwd}, undef, $LJ::Purge::TOKEN_DEADFWD, $lo, $hi);
    die "query failed: " . $dbh->errstr . "\n" if $dbh->err;
    $count{parked} += @$p;
    $count{deadfwd} += @$d;
    next unless $commit;

    foreach my $r (@$p, @$d) {
        $dbh->do("INSERT INTO expunged_users (userid, user, expunge_time) VALUES (?,?,?) " .
                 "ON DUPLICATE KEY UPDATE userid=VALUES(userid), expunge_time=VALUES(expunge_time)",
                 undef, @$r);
        die "insert failed for '$r->[1]': " . $dbh->errstr . "\n" if $dbh->err;
        $count{written}++;
    }
}

printf "%s: %d parked names, %d freed redirects%s\n",
    ($commit ? "Listed" : "Dry run"), $count{parked} || 0, $count{deadfwd} || 0,
    ($commit ? sprintf(" (%d rows written)", $count{written} || 0) : "");
