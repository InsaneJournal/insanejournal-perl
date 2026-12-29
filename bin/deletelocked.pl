#!/usr/bin/perl
#

use strict;

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
my $dbh = LJ::get_dbh("master");
$dbh->{'RaiseError'} = 1;
$dbh->{'PrintError'} = 1;
my $sth;

$sth = $dbh->prepare("SELECT userid, clusterid, user, statusvisdate FROM user WHERE statusvis='S' AND statusvisdate < (DATE_SUB(NOW(), INTERVAL 6 MONTH))");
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

foreach my $du (@delusers)
{
    my $u = LJ::load_user($du->{'user'});

    print "$u->{'user'} ($u->{'userid'}) @ $u->{'statusvisdate'} (cluster $u->{'clusterid'})...\n";
    $pause->();
               
    # Just gonna set the users statusvis to D and the statusvisdate to now so they have a 
    # chance to atone for their non-validation sins. And in 30 days we'll take care of
    # purging them.

    LJ::statushistory_add($u->{userid}, 1, "journal_status", "Changed status to D from L.");
    LJ::update_user($u->{'userid'}, { statusvis => 'D', raw => 'statusvisdate=DATE_SUB(NOW(), INTERVAL 6 MONTH)' });
}
