#!/usr/bin/perl

use strict;

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
my $dbh = LJ::get_dbh("master");
$dbh->{'RaiseError'} = 1;
$dbh->{'PrintError'} = 1;
my $sth;

my $sql = "SELECT DISTINCT b.email AS email FROM clustertrack2 a, user b " . 
          "WHERE timeactive < UNIX_TIMESTAMP()-62208000 " .
          "AND a.userid = b.userid " . 
          "AND b.statusvis = 'V' " .
	  "AND b.caps in (1, 4, 1025) ";

$sth = $dbh->prepare($sql);
$sth->execute;

my $count = 0;
my $count2 = 0;
while (my $email = $sth->fetchrow_hashref) {
    my $sth2;
    my $dbh2 = LJ::get_dbh("master");
    $count++;
    if ($count > 10) {
        print "Sleeping 10 seconds to rate limit emails\n";
        sleep(10);
        $count = 0;
    }

    my $body;

    my $sql2 = "SELECT b.user, b.password FROM clustertrack2 a, user b " .
               "WHERE timeactive < UNIX_TIMESTAMP()-62208000 " .
               "AND a.userid = b.userid " .
	       "AND b.email = \"$email->{'email'}\" " .
               "AND b.statusvis = 'V' " .
               "AND b.caps in (1, 4, 1025) ";


    $sth2 = $dbh2->prepare($sql2);
    $sth2->execute;

    $body .= "InsaneJournal experienced an error sending out the passwords earlier today.\n\n";
    $body .= "Your password may have been sent to approximatly 15 different email addresses.\n";
    $body .= "We sincerly apologize for this. If your password was reset, the orginal email\n";
    $body .= "address on the account can reset the password. This email only included inactive accounts.\n\n"; 
    $body .= "We are including the currnet password for this account. We suggest that you change\n";
    $body .= "the password to all listed accounts.\n\n";
    $body .= "If you take no action this account will be deleted in 14 days\n";
     
    my $count3 = 0;
    while (my $user = $sth2->fetchrow_hashref) {
        $count3++;
        $body .= "user:      $user->{'user'}\n";
        $body .= "password : $user->{'password'}\n\n";
    }
    print "-XX- Not sending email to $email->{'email'}. No data to send\n" unless $count3 > 0;
    next unless $count3 > 0;

    $body .= "--\nRegards,\n$LJ::SITENAME Team\n\n$LJ::SITEROOT/\n";

    $count2++;
    print "-$count2- Sending mail to $email->{'email'}\n";
    LJ::send_mail({
        'to' => $email->{'email'},
        'from' => $LJ::ACCOUNTS_EMAIL,
        'fromname' => $LJ::SITENAME,
        'charset' => 'utf-8',
        'subject' => "Your $LJ::SITENAME account is inactive and scheduled to be deleted",
        'body' => $body,
    }) or die "Error: could not send email";
}
