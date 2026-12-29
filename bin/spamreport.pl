#!/usr/local/bin/perl

use strict;
require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";

my @report = `/home/lj/bin/spamreport.sh`;
my %spammer_ips;
my @ips;

foreach my $line (@report) {
    chomp($line);
    $line =~ s/^\ *//g;
    $line =~ s/\ *$//g;
    my @var = split(/ /, $line);
    $spammer_ips{$var[1]} = $var[0];
}

foreach my $key (keys %spammer_ips) {
    my $total_journals = `/home/lj/bin/spamjournals.sh $key`;
    chomp($total_journals);
    $total_journals =~ s/^\ *//g;
    $total_journals =~ s/\ *$//g;
    my $string = "$key commented in $total_journals journals a combined $spammer_ips{$key} times";
    push(@ips, $string) if $total_journals > 20;
}

if (@ips) {
    # Recipient + From: derive from ljconfig so a fresh install or
    # ownership change doesn't keep mailing squeaky's personal inbox.
    my $to   = $LJ::ADMIN_EMAIL    || "webmaster\@$LJ::DOMAIN";
    my $from = $LJ::ACCOUNTS_EMAIL || "accounts\@$LJ::DOMAIN";
    my $date = `date`;
    open(my $mail, "|/usr/sbin/sendmail $to") || die "Can't open sendmail";
    print $mail "From: Spam Reports <$from>\n";
    print $mail "To: $to\n";
    print $mail "Subject: $date Spam Report\n\n";
    foreach (@ips) {
        print $mail "$_\n";
    }
    close($mail);
}
