#!/usr/bin/perl
#

$maint{'stats_friends'} = sub 
{
    # these queries can block awhile.
    my $dbh = LJ::get_dbh("longqueries", "slave", "master");

    print "-I- dumping friends.txt\n";
    open (FR, ">$LJ::HTDOCS/stats/friends.txt") or die "-E- Can't open friends.txt.\n";

    my $sth = $dbh->prepare("SELECT userid, friend FROM friends");
    $sth->execute;
    if ($dbh->err) { die $dbh->errstr; }
    while (my ($user, $friend) = $sth->fetchrow_array) {
        print FR "$user $friend\n";	
    }
    close (FR);

    print "-I- dumping users.txt\n";
    open (FR, ">$LJ::HTDOCS/stats/users.txt") or die "-E- Can't open users.txt.\n";

    my $sth = $dbh->prepare("SELECT userid, user FROM user");
    $sth->execute;
    if ($dbh->err) { die $dbh->errstr; }
    while (my ($userid, $user) = $sth->fetchrow_array) {
        print FR "$userid $user\n";	
    }
    close (FR);

};


1;
