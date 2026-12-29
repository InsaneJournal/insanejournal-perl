#!/usr/bin/perl
#

use strict;

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
my $dbh = LJ::get_dbh("master");
$dbh->{'RaiseError'} = 1;
$dbh->{'PrintError'} = 1;
my $sth;

$sth = $dbh->prepare("select user from user where statusvis='R' and journaltype='R' order by userid");
$sth->execute;

while (my $du = $sth->fetchrow_array) {
    my $u = LJ::load_user($du);
    LJ::load_user_props($u, 'renamedto');
    my $ru = LJ::load_user($u->{'renamedto'});
    if ($ru) {
        if ($ru->is_expunged) {
            print "\nDeleting and expunging $u->{'user'} as it redirects to $ru->{'user'} which is expunged\n";
            LJ::update_user($u->{'userid'}, { statusvis => "D", raw => 'statusvisdate=DATE_SUB(NOW(), INTERVAL 3 WEEK)' });
        }
    }
    else {
        print "\n$du redirects to non-existent user $u->{'renamedto'}\n"
    }
}
