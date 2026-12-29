#!/usr/local/bin/perl

package LJ;

use strict;
use lib "$ENV{'LJHOME'}/cgi-bin";

sub tweak_says {
    my $dbr = LJ::get_db_reader();
    my $result;

    my $saying = $dbr->selectrow_hashref("SELECT t.saying, ROUND(RAND() * x.m_id) 'rand_ind' FROM tweak_says t, ".
                                         "(SELECT MAX(t.saying_id) 'm_id' FROM tweak_says t) x WHERE active = 'yes' ".
                                         "ORDER BY rand_ind LIMIT 1");

    return undef unless $saying;
    $result .= "<a href=$LJ::SITEROOT/tweak_says.bml class=tweak>Tweak says, \"";
    $result .= $saying->{'saying'};
    $result .= "\"</a>";
    return $result;
}

sub tweak_list {
    my $mode = shift;
    my $dbr = LJ::get_db_reader();
    my $sth;

    my @list;
    if ($mode eq 'approved') {
        $sth = $dbr->prepare("SELECT saying_id, saying, active, submitter FROM tweak_says ".
                             "WHERE active = 'yes' ORDER BY active, submitter");
    } else {
        $sth = $dbr->prepare("SELECT saying_id, saying, active, submitter FROM tweak_says ".
                             "WHERE active = 'no' ORDER BY active, submitter");
    }

    $sth->execute;
    while (my $row = $sth->fetchrow_hashref) {
        push @list, $row;
    }

    return @list;
}

sub tweak_add {
    my ($saying) = @_;

    my $remote = LJ::get_remote();
    my $userid = $remote->{'userid'};
    my $dbh = LJ::get_db_writer($userid);

    $dbh->do("INSERT INTO tweak_says (saying, submitter) VALUES(?,$userid)",
             undef, $saying);   

    return $dbh->err if $dbh->err;
    return 1;
}

sub tweak_approve {
    my ($saying_id, $approve) = @_;
    my $approved;

    if ($approve == 0) {
        $approved = "no";
    } elsif ($approve == 1) {
        $approved = "yes";
    } else {
        return "Invalid approve value received";
    }

    my $dbh = LJ::get_db_reader();
    $dbh->do("UPDATE tweak_says SET active='$approved' WHERE saying_id = $saying_id");

    return $dbh->err if $dbh->err;
    return 1;
}

sub tweak_delete {
    my ($saying_id) = @_;

    return "You must provied a saying_id" unless $saying_id;

    my $dbh = LJ::get_db_reader();
    $dbh->do("DELETE FROM tweak_says WHERE saying_id = $saying_id");
    return $dbh->err if $dbh->err;
    return 1;
}
 
sub check_pm
{
    my $remote = LJ::get_remote();
    my $userid = $remote->{'userid'};

    my $dbr = LJ::get_db_reader($userid);
    my $num_pm = $dbr->selectrow_hashref("SELECT count(*) as num_pm FROM privatemessages ".
                                       "WHERE touserid=? AND notified=0 and isread=0",
                                       undef, $userid);
    return $num_pm->{'num_pm'};
}

sub notify_pm
{
    my $num_pm = LJ::check_pm();
    return undef if ($num_pm == 0);
    my $ret .="<script type='text/javascript'>\n";
    $ret .="<!--\n\n";
    if ($num_pm == 1) {
        $ret .="var answer = confirm ('You have a new private message.\\nDo you want to view it now?')\n";
    } else {
        $ret .="var answer = confirm ('You have $num_pm new private messages.\\nDo you want to view them now?')\n";
    }
    $ret .="if (answer)\n";
    $ret .="window.location.href = '$LJ::SITEROOT/privatemessages.bml'\n";
    $ret .="else\n";
    $ret .="alert ('Check $LJ::SITEROOT/privatemessages.bml later')\n\n";
    $ret .="// -->\n";
    $ret .="</script>\n";

    my $remote = LJ::get_remote();
    my $userid = $remote->{'userid'};
    my $dbh = LJ::get_db_writer($userid);
    my $sth;

    $dbh->do("UPDATE privatemessages SET notified = 1 WHERE touserid=?",
             undef, $userid);
    return $ret;
}

sub list_pm
{
    my ($box_id) = @_;
    my @message_list;
    my $remote = LJ::get_remote();
    my $userid = $remote->{'userid'};

    my $dbr = LJ::get_db_reader($userid);
    
    my $sth = $dbr->prepare("SELECT fromuserid, DATE_FORMAT(datesent,'%a, %b %d %Y  %r') as datesent, message_id, message_subject, isread FROM privatemessages WHERE touserid=$userid ORDER BY message_id");
    $sth->execute;
    while (my $row = $sth->fetchrow_hashref) {
        $row->{'message_subject'} =~ s/\</\&lt\;/g;
        $row->{'message_subject'} = 'NO SUBJECT' if ($row->{'message_subject'} eq '');
        push @message_list, $row;
    }
    return @message_list;
}

sub view_pm
{
    my ($msg_id) = @_;
    my $check_userid;
    my $remote = LJ::get_remote();
    my $userid = $remote->{'userid'};
    $msg_id = $msg_id / $userid;

    my $dbr = LJ::get_db_reader($userid);
    $check_userid = $dbr->selectrow_hashref("SELECT touserid FROM privatemessages WHERE message_id=?",
                                            undef, $msg_id);
    return undef if ($check_userid->{'touserid'} != $userid);

    my $message = $dbr->selectrow_hashref("SELECT fromuserid, DATE_FORMAT(datesent,'%a, %b %d %Y  %r')".
                                          " as datesent, message_subject, message FROM ".
                                          "privatemessages WHERE message_id=?",
                                          undef, $msg_id);
    my $dbh = LJ::get_db_writer($userid);
    $dbh->do("UPDATE privatemessages SET isread=1 WHERE message_id=?", undef, $msg_id);
    if ($dbh->err) {
       $message->{'message'} = $dbh->err;
    }

    LJ::CleanHTML::clean(\$message->{'subject'}, {
        'eat' => [qw[layer iframe script object embed head title style]],
        'mode' => 'allow',
        'remove' => [qw[marquee bgsound embed object caption link table tr th td]],
        'noearlyclose' => 1,
        'tablecheck' => 1,
        'keepcomments' => 1,
    });
    LJ::CleanHTML::clean(\$message->{'message'}, {
        'eat' => [qw[layer iframe script object embed head title style]],
        'mode' => 'allow',
        'remove' => [qw[marquee bgsound embed object caption link]],
        'noearlyclose' => 1,
        'tablecheck' => 1,
        'autoclose' => [qw[table tr th td]],
        'keepcomments' => 1,
    });

    return $message;
}

sub delete_pm
{
    my ($msg_id) = @_;

    my $check_userid;
    my $remote = LJ::get_remote();
    my $touser = $remote->{'userid'};

    $msg_id = $msg_id / $touser;
    my $dbh = LJ::get_db_writer($touser);
   
    $check_userid = $dbh->selectrow_hashref("SELECT touserid FROM privatemessages WHERE message_id=?",
                                            undef, $msg_id);
    return $dbh->err if $dbh->err;
    return undef if ($check_userid->{'touserid'} != $touser);

    $dbh->do("DELETE FROM privatemessages WHERE message_id=?", undef, $msg_id);
    return $dbh->err if $dbh->err;
    my $return = "Success\n";
    return $return;
}

sub send_pm
{
    my ($touser, $fromuser, $subject, $body) = @_;
    
    return "You are not allowed to send this message" if LJ::is_banned($fromuser, $touser);
    my $dbh = LJ::get_db_writer($touser);
    $dbh->do("INSERT INTO privatemessages (touserid, fromuserid, message_subject, message, datesent) ".
             "VALUES ($touser, $fromuser, ?, ?, NOW())", undef, $subject, $body);

    return $dbh->err if $dbh->err;
    return 1;
}

sub get_box_id
{
    my ($box, $userid) = @_;

    return 0 if $box eq 'trash';
    return 1 if $box eq 'inbox';

    my $dbr = LJ::get_db_reader($userid);

    my $box_id = $dbr->selectrow_hashref("SELECT box_id FROM pm_props where " . 
                                         "userid = $userid and box_name = $box"); 

    return $box_id->{'box_id'};
}
    
     
require "$ENV{'LJHOME'}/cgi-bin/ljcom.pl"
    if -e "$ENV{'LJHOME'}/cgi-bin/ljcom.pl";

sub get_box_list
{
    my ($userid) = @_;
    my @list;

    my $dbr = LJ::get_db_reader($userid);

    my $sth = $dbr->prepare("SELECT box_id, box_name FROM pm_props WHERE userid = $userid");
    $sth->execute;    

    while (my $row = $sth->fetchrow_hashref) {
        push (@list, $row);
    }

    return @list;
}
1;
