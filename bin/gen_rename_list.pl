#!/usr/bin/perl

use strict;

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
my $dbh_master = LJ::get_dbh("master");
my $dbh_cluster = LJ::get_dbh("cluster2");
$dbh_master->{'RaiseError'} = 1;
$dbh_master->{'PrintError'} = 1;
$dbh_cluster->{'RaiseError'} = 1;
$dbh_cluster->{'PrintError'} = 1;
my %emails;
my $sth;
my $body;
my $subject;

# Get a list of all inactive users
my $sql = "SELECT userid FROM clustertrack2 " . 
          "WHERE timeactive < UNIX_TIMESTAMP('2018-01-01') ORDER BY timeactive DESC";

$sth = $dbh_cluster->prepare($sql);
$sth->execute;

my $count2 = 0;
my $total2 = 0;
my $rows = $sth->rows;
# Sort the list of inactive users and put the user names in a hash of arrays keyed on the email
while (my $userid = $sth->fetchrow_hashref) {
	my $sql_caps = "SELECT u.caps as caps, u.statusvis as statusvis, u.journaltype as journaltype, u.user as user, e.email as email from user u, email e where u.userid=e.userid AND u.userid=" . $userid->{'userid'};
        my $sth_caps = $dbh_master->prepare($sql_caps);
        $sth_caps->execute;
        my $result = $sth_caps->fetchrow_hashref;
        if ($result->{'caps'} == 1 && $result->{'statusvis'} eq "V" && $result->{'journaltype'} eq "P") {
            push(@{$emails{$result->{'email'}}}, $result->{'user'});
        }
   $count2++;
   $total2++;
   if ($count2 == 500) {
       $count2 = 0;
       print "Worked on $total2 out of $rows rows\n";
   }

}

my $total = scalar keys %emails;
my $count = 0;
my $sent = 0;
print "$total total emails to send\n";

my $outfile = "/home/lj/bin/soon_renames.txt";
open (FH, '>', $outfile) or die $!;

foreach my $email (keys %emails) {

    foreach (@{$emails{$email}}) {
        print FH "$email,$_\n"
    }
  
   if ($count == 500) {
       $count = 0;
       print "$sent emails out of $total addressed\n";
   }

}

close(FH);
print "Complete\n";
exit;
