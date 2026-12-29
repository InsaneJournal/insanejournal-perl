#!/usr/bin/perl
#

use strict;

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
my $dbh = LJ::get_dbh("master");
$dbh->{'RaiseError'} = 1;
$dbh->{'PrintError'} = 1;
my $sth;

$sth = $dbh->prepare("SELECT a.userid, a.clusterid, a.user, a.statusvisdate from user a, clustertrack2 b where b.timeactive < UNIX_TIMESTAMP()-60998400 AND a.userid = b.userid AND a.statusvis='V' and a.caps in (1, 4, 1025) AND a.journaltype not in ('C', 'I')");
#$sth = $dbh->prepare("SELECT a.userid, a.clusterid, a.user, a.statusvisdate from user a, clustertrack2 b where b.timeactive < UNIX_TIMESTAMP()-62208000 AND a.userid = b.userid AND a.status != 'A' AND a.statusvis='V' and a.caps in (1, 4, 1025) AND a.journaltype not in ('C', 'I')");
$sth->execute;
my @delusers;
my $czero = 0;
while (my $du = $sth->fetchrow_hashref) {
    if ($du->{'clusterid'}) {            
        push @delusers, $du;
    } else {                
        $czero++;
    }            
}
print "Users to delete: ", scalar(@delusers), "\n";
print "Cluster 0: $czero (can't delete)\n" if $czero;

LJ::load_props($dbh, "talk");
my $p_delposter = LJ::get_prop("talk", "deleted_poster");
die "No 'deleted_poster' talkprop?" unless $p_delposter;
my $ids;

my $lastbreak = time();
my $pause = sub {
    if (time() - $lastbreak > 3) { print "pause.\n"; sleep(1); $lastbreak = time(); }
};

my $runsql = sub {
    my $db = $dbh;
    if (ref $_[0]) { $db = shift; }
    my $user = shift;
    my $sql = shift;
    print "  ($user) $sql\n";
    $db->do($sql);
};

foreach my $du (@delusers)
{
    my $uid = $du->{'userid'};
    my $user = $du->{'user'}; 
    print "$du->{'user'} ($du->{'userid'}) @ $du->{'statusvisdate'} (cluster $du->{'clusterid'})...\n";
    $pause->();
               
    # get a db handle for the cluster master.
    LJ::start_request(); # might've been awhile working with last handle, we don't want to be given an espired one.
    my $dbcm = LJ::get_cluster_master($du);
    $dbcm->{'RaiseError'} = 1;             
    $dbcm->{'PrintError'} = 1;
    
    # Just gonna set the users statusvis to D and the statusvisdate to now so they have a 
    # chance to atone for their non-validation sins. And in 35 days we'll take care of
    # purging them.

    $runsql->($user, "UPDATE user SET statusvis='D', statusvisdate=NOW() WHERE userid=$uid");
}
