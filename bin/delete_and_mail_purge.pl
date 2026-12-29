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
my %invalid_emails;
my $sth;
my $body;
my $subject;
my $expire = time() + 3600*12;

# Get a list of all inactive users
my $sql = "SELECT userid FROM clustertrack2 " . 
          "WHERE timeactive < UNIX_TIMESTAMP('2015-01-01') AND timeactive > UNIX_TIMESTAMP('2013-01-01') ORDER BY timeactive";

$sth = $dbh_cluster->prepare($sql);
$sth->execute;

my $totalcount=0;
my $totalusers = $sth->rows;
my $count = 0;
# Sort the list of inactive users and put the user names in a hash of arrays keyed on the email
while (my $userid = $sth->fetchrow_hashref) {
	my $u = LJ::load_userid($userid->{'userid'});
	next unless $u;

        my $dbcr = LJ::get_cluster_reader($u);
	next unless $dbcr;

        $totalcount++;
        $count++;
        next unless ($u->caps == 1 && $u->journaltype eq "P" && $u->statusvis eq "V"); 

	my $memkey_post = [$userid->{'userid'}, "talkleftct:$userid"];
        my $comments_posted = LJ::MemCache::get($memkey_post);
        unless ($comments_posted) {
		my $comments_posted = $dbcr->selectrow_array("SELECT COUNT(*) FROM talkleft WHERE userid=?", undef, $u->userid);
		LJ::MemCache::set($memkey_post, $comments_posted, $expire) if defined $comments_posted;
	}

	my $memkey_recv = [$userid->{'userid'}, "talk2ct:$userid"];
        my $comments_received = LJ::MemCache::get($memkey_recv);
        unless ($comments_received) {
		my $comments_received = $dbcr->selectrow_array("SELECT COUNT(*) FROM talk2 WHERE journalid=?", undef, $u->userid);
		LJ::MemCache::set($memkey_recv, $comments_received, $expire) if defined $comments_received;  
	}
       
        if ($u->number_of_posts < 50 && $comments_posted < 150 && $comments_received < 50 and $u->{status} ne "N") {
            push(@{$emails{$u->email_raw}}, $u->user);
        } elsif ($u->number_of_posts < 50 && $comments_posted < 150 && $comments_received < 50 and $u->{status} eq "N") {
	    push(@{$invalid_emails{$u->email_raw}}, $u->user);
        }

        if ($count > 10000) {
            print "$totalcount of $totalusers completed\n";
            $count = 0;
        }
}

my $total = scalar keys %emails;
my $total_invalid = scalar keys %invalid_emails;
print "$total total emails to send\n";
print "$total_invalid total invalid emails not getting sent\n";
$count = 0;
our $count_users = 0;
our $count_emails = 0;
foreach my $email (keys %invalid_emails) {

    foreach my $user (@{$invalid_emails{$email}}) {
      my $u = LJ::load_user($user);
      $u->set_deleted;
      my $res = LJ::update_user($u, {raw => 'statusvisdate=DATE_SUB(NOW(), INTERVAL 4 DAY)'});
      $count_users++;
    }
    $count++;
    $count_emails++;
    if ($count == 500) {
        $count = 0;
        print "$count_emails out of $total invalid email users with $count_users users set deleted\n";
    }
}
print "$count_users set to deleted\n";

$count = 0;
my $sent = 0;
foreach my $email (keys %emails) {

    foreach my $user (@{$emails{$email}}) {
      my $u = LJ::load_user($user);
      $u->set_deleted;
      my $res = LJ::update_user($u, {raw => 'statusvisdate=DATE_SUB(NOW(), INTERVAL 4 DAY)'});
    }

    my $numemails = scalar @{$emails{$email}};
    $body = "";
    $body .= "This is a reminder from $LJ::SITENAME. \n";
    $body .= "We apologize for the duplicate email, we had to restart this process due to a hardware issue with the site. \n\n";
    if ($numemails == 1) {
        $body .= "The account listed below has been inactive ";
        $body .= "for over 2 years. If you would like to save this account(s),\n";
    } else {
        $body .= "The accounts listed below have been inactive ";
        $body .= "for over 2 years. If you would like to save these account(s),\n";
    }
    $body .= "please visit $LJ::SITEROOT and login to your account, and change the staus from deleted to active.\n\n";
     
    foreach (@{$emails{$email}}) {
        $body .= "username: $_\n";
    }

    if ($numemails == 1) {
        $subject = "Your $LJ::SITENAME account is inactive and scheduled to be purged";
    } else {
        $subject = "Your $LJ::SITENAME accounts are inactive and scheduled to be purged";
    }

    LJ::send_mail({
        'to' => $email,
        'from' => $LJ::ACCOUNTS_EMAIL,
        'fromname' => $LJ::SITENAME,
        'charset' => 'utf-8',
        'subject' => $subject,
        'body' => $body,
    }) or die "Error: could not send email";
    $count++;
    $sent++;
    if ($count == 500) {
        $count = 0;
        print "$sent emails out of $total sent\n";
    }
}
print "$sent emails out of $total sent\n";
print "Complete\n";
exit;
