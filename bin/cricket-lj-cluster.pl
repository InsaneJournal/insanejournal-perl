#!/usr/bin/perl
#

use strict;
use Getopt::Long;

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";

my $opt_active = 0;
my $opt_total = 0;
my $opt_cluster = 0;

exit 1 unless GetOptions('active' => \$opt_active,
			 'total' => \$opt_total,
			 'cluster=i' => \$opt_cluster,
			 );

die "No cluster" unless $opt_cluster;
die "No active or total" unless $opt_active or $opt_total;
die "Can only specify active or total " if $opt_active and $opt_total;
die "Unknown args" if @ARGV;

my $db = LJ::get_dbh("slow");


if ($opt_total) {
    $db ||= LJ::get_db_reader();
    my $ct = $db->selectrow_array("select count(*) from user where clusterid=?", undef,
                                  $opt_cluster);
    print "$ct\n";
    exit 0;
}

if ($opt_active) {
    $db = LJ::get_cluster_reader($opt_cluster);
    die "No database for cluster $opt_cluster!" unless $db;
    my $ct = $db->selectrow_array("select count(*) from clustertrack2 ".
                                  "where timeactive >= UNIX_TIMESTAMP() - 86400");
    print "$ct\n";
    exit 0;
}

