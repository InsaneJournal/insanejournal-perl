#!/usr/bin/perl
#
# alter-userpic2-add-s3-location.pl — ALTERs the userpic2.location
# enum to include 's3' on every user cluster. Idempotent: skips
# clusters where the enum already contains 's3'. Surgical alternative
# to a full `update-db.pl --runsql --cluster=user`.
#
# Usage:
#   LJHOME=/home/lj perl bin/upgrading/alter-userpic2-add-s3-location.pl --dry-run
#   LJHOME=/home/lj perl bin/upgrading/alter-userpic2-add-s3-location.pl --runsql

use strict;
use warnings;
use lib "$ENV{LJHOME}/cgi-bin";
use Getopt::Long;

require "ljlib.pl";

my %opt = ( 'dry-run' => 1, runsql => 0 );
GetOptions(\%opt, 'dry-run!', 'runsql!') or die usage();

# --runsql is the affirmative; --dry-run is the default.
my $apply = $opt{runsql} && !$opt{'dry-run'};

sub usage {
    return "Usage: $0 [--dry-run | --runsql]\n";
}

my @clusters = @LJ::CLUSTERS or die "FATAL: \@LJ::CLUSTERS is empty\n";

print "Mode: ", ($apply ? "APPLY (--runsql)" : "DRY-RUN (no changes)"), "\n";
print "User clusters: @clusters\n\n";

my $changed = 0;
for my $cl (@clusters) {
    my $dbh = LJ::get_cluster_master($cl);
    unless ($dbh) {
        warn "cluster=$cl: no master DB handle, skipping\n";
        next;
    }

    my $type = column_type($dbh, "userpic2", "location");
    print "cluster=$cl: current location enum = $type\n";

    if ($type !~ /^enum/i) {
        warn "cluster=$cl: location is not an enum column; SKIPPING\n";
        next;
    }
    if ($type =~ /'s3'/) {
        print "cluster=$cl: already has 's3', skipping\n";
        next;
    }

    my $sql = "ALTER TABLE userpic2 MODIFY COLUMN location ENUM('blob','disk','mogile','s3') DEFAULT NULL";
    print "cluster=$cl: would run: $sql\n";

    if ($apply) {
        my $rv = $dbh->do($sql);
        if ($dbh->err) {
            warn "cluster=$cl: ALTER failed: " . $dbh->errstr . "\n";
            next;
        }
        my $after = column_type($dbh, "userpic2", "location");
        print "cluster=$cl: APPLIED — new enum = $after\n";
        $changed++;
    }
}

print "\n", ($apply ? "$changed cluster(s) altered." : "Re-run with --runsql to apply."), "\n";
exit 0;

# ---------------------------------------------------------------------------
sub column_type {
    my ($dbh, $table, $col) = @_;
    my $sth = $dbh->prepare("SHOW COLUMNS FROM $table LIKE ?");
    $sth->execute($col);
    my $row = $sth->fetchrow_hashref;
    return $row ? $row->{Type} : '';
}
