#!/usr/local/bin/perl5.8.0
#

use strict;

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
my $dbh = LJ::get_dbh("master");
$dbh->{'RaiseError'} = 1;
$dbh->{'PrintError'} = 1;
my $sth;

$sth = $dbh->prepare("SELECT userid, clusterid, user, statusvisdate FROM user WHERE statusvis='X' AND statusvisdate < DATE_SUB(NOW(), INTERVAL 3 DAY) AND user IS NOT NULL ORDER BY statusvisdate");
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
    LJ::start_request(); # might've been awhile working with last handle, we don't want to be given an expired one.
    my $dbcm = LJ::get_cluster_master($du);
    $dbcm->{'RaiseError'} = 1;
    $dbcm->{'PrintError'} = 1;

    $runsql->($user, "UPDATE user SET user=NULL, email=NULL WHERE userid=$uid");

}
