#!/usr/bin/perl
#

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
require DateTime;
my $dbh = LJ::get_dbh("master");
$dbh->{'RaiseError'} = 1;
$dbh->{'PrintError'} = 1;
my $sth;

$sth = $dbh->prepare("SELECT userid, paiduntil FROM paiduser WHERE paiduntil > 1");
$sth->execute;

while ((my $userid, $paiduntil) = $sth->fetchrow_array) {
        my $u = LJ::load_userid($userid);
	die "$userid not valid\n" unless $u;
	print "$u->{'user'} - $paiduntil\n";
}

