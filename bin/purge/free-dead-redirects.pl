#!/usr/bin/perl
#
# Frees usernames held by rename redirects that lead nowhere.
#
#   free-dead-redirects.pl [--commit] [--limit=N] [--rate=20]
#
# A redirect (statusvis R) is left behind when a journal is renamed with
# forwarding on. If the journal it forwards to was later purged, no longer
# exists, or has been parked for LJ::Purge->parked_redirect_days, the old
# username is turned into a purged one, claimable with a rename token like a
# parked name. Redirects to deleted-but-not-purged journals are left alone,
# since their owners can still undelete them; a later run catches them once
# they're purged. The same sweep runs daily as the ljmaint task
# purge_free_redirects.
#
# Without --commit it only lists what it would free.

use strict;
use warnings;
use Getopt::Long;

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
require LJ::Purge;

my ($commit, $limit);
my $rate = 20;
GetOptions('commit' => \$commit, 'limit=i' => \$limit, 'rate=f' => \$rate)
    or die "bad options\n";

print $commit ? "Checking redirects\n" : "Dry run over redirects\n";
my %count = LJ::Purge->free_dead_redirects(commit => $commit, limit => $limit, rate => $rate);
print join(", ", map { "$_ $count{$_}" } sort keys %count), "\n";
