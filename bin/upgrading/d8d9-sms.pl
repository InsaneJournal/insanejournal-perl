#!/usr/bin/perl
#
# Bumps every user from dversion=8 to dversion=9.
#
# dversion 9 = "SMS subsystem dropped." No per-user data migration;
# global SMS tables and user.txtmsg_status are dropped by
# update-db-general.pl. This is just the dversion bump so callers
# gating on `$u->dversion >= 9` know the feature is gone.

use strict;
use lib "$ENV{'LJHOME'}/cgi-bin/";
require "ljlib.pl";
use Term::ReadLine;

my $BLOCK_SIZE = 50_000; # bigger than other dXdY scripts; this one
                         # is just an UPDATE, no per-user work.

my $dbh = LJ::get_db_writer()
    or die "Could not connect to global master";

my $term = new Term::ReadLine 'd8-d9 migrator';
my $line = $term->readline("Do you want to update to dversion 9 (SMS subsystem dropped)? [N/y] ");
unless ($line =~ /^y/i) {
    print "Not upgrading to dversion 9\n\n";
    exit;
}

print "\n--- Upgrading users to dversion 9 (SMS subsystem dropped) ---\n\n";

my $total = $dbh->selectrow_array("SELECT COUNT(*) FROM user WHERE dversion = 8");
print "\tTotal users at dversion 8: $total\n\n";

my $migrated = 0;
while (1) {
    my $rows = $dbh->do("UPDATE user SET dversion = 9 WHERE dversion = 8 LIMIT $BLOCK_SIZE");
    die $dbh->errstr if $dbh->err;
    last if !$rows || $rows eq '0E0';
    $migrated += $rows;
    print "\t - Migrated $migrated of $total users so far\n";
}

print "--- Done bumping $migrated users to dversion 9 ---\n";
