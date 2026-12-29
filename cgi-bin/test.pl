#!/usr/local/bin/perl

do "/home/lj/cgi-bin/ljconfig.pl";

print "VHOSTS - " . $LJ::USER_VHOSTS . "\n";
print "DOMAIN - " . $LJ::USER_DOMAIN . "\n";
