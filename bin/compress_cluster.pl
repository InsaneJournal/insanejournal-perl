#!/usr/bin/perl

use strict;

my $clusterid = shift;
die "Usage: compress_cluster <clusterid>\n"
    unless $clusterid;

# load libraries now
require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";

my $dbh = LJ::get_cluster_master($clusterid);
die "Invalid cluster: $clusterid\n"
    unless $dbh;

# table, column, [ prikey1, prikey2 ]
foreach my $t (['logtext2', 'event', ['journalid', 'jitemid']],
               ['talktext2', 'body', ['journalid', 'jtalkid']]) {

    my ($table, $col, $key) = @$t;
    my ($pk1, $pk2) = @$key; # 2 sections of primary key

    my $total = $dbh->selectrow_array("SELECT COUNT(*) FROM $table");

    print "Processing table: $table [$total total rows]\n";

    $dbh->do("HANDLER $table OPEN");
    my $ct = 0;
    my $modct = 0;
    while (my $row = $dbh->selectrow_hashref("HANDLER $table READ `PRIMARY` NEXT")) {

        # print status
        printf("%6.2f%% done\n", ($ct / $total) * 100)
            if ++$ct % 1000 == 0;

        # try to compress the text
        my $orig_len = length($row->{$col});
        LJ::text_compress(\$row->{$col});

        # do nothing if the "compressed" and uncompressed sizes are the same
        next if $orig_len == length($row->{$col});

        # update this row since it compressed
        $dbh->do("UPDATE $table SET $col=? WHERE $pk1=? AND $pk2=?",
                 undef, $row->{$col}, $row->{$pk1}, $row->{$pk2});

        $modct++;
    }

    $dbh->do("HANDLER $table CLOSE");

    print "$ct rows processed, $modct modified\n\n";
}
