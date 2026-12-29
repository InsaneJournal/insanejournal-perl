#!/usr/local/bin/perl5.8.0

use strict;

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
my $dbh = LJ::get_dbh("master");
$dbh->{'RaiseError'} = 1;
$dbh->{'PrintError'} = 1;
my $sth;

my $sql = "SELECT DISTINCT b.email AS email FROM userusage a, user b " . 
          "WHERE timeupdate < (DATE_SUB(NOW(), INTERVAL 60 DAY)) " .
#          "AND a.userid = b.userid AND b.status='A'";
          "AND a.userid = b.userid AND b.status='A' " .
          "AND b.statusvis='V' AND b.allow_getljnews='Y'";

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

    # NOTE: does not select/email the password — credentials are stored as
    # bcrypt+AES in password2 and plaintext passwords no longer exist.
    my $sql2 = "SELECT a.user FROM user a, userusage b WHERE a.userid = b.userid AND b.timeupdate < (DATE_SUB(NOW(), INTERVAL 60 DAY)) AND a.email = \"$email->{'email'}\" AND  a.statusvis='V'";

    $sth2 = $dbh2->prepare($sql2);
    $sth2->execute;

    $body .= "This is a reminder from $LJ::SITENAME. \n\n";
    $body .= "The account or accounts listed below have been inactive\n";
    $body .= "for over 60 days. If you would like to delete this/these account(s),\n";
    $body .= "please visit $LJ::SITEROOT/accountstatus.bml and delete your account.\n\n"; 
    $body .= "If you no longer wish to receive these emails go to $LJ::SITEROOT/editinfo.bml\n";
    $body .= "and uncheck the \"Send me $LJ::SITENAME news\" option\n\n";
     
    my $count3 = 0;
    while (my $user = $sth2->fetchrow_hashref) {
        $count3++;
        $body .= "user:      $user->{'user'}\n\n";
    }
    print "-XX- Not Sending Email. No data to send\n" unless $count3 > 0;
    next unless $count3 > 0;

    $body .= "--\nRegards,\n$LJ::SITENAME Team\n\n$LJ::SITEROOT/\n";

    $count2++;
    print "-$count2- Sending mail to $email->{'email'}\n";
    LJ::send_mail({
        'to' => $email->{'email'},
        'from' => $LJ::ADMIN_EMAIL,
        'fromname' => $LJ::SITENAME,
        'charset' => 'utf-8',
        'subject' => "Your $LJ::SITENAME account is inactive",
        'body' => $body,
    }) or die "Error: could not send email";
}
