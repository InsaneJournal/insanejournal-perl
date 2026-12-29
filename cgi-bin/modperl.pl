#!/usr/bin/perl
#

package LJ::ModPerl;
use strict;
use lib "$ENV{'LJHOME'}/cgi-bin";
use Apache2::RequestUtil ();
use Apache2::ServerUtil ();

# pull in libraries and do per-start initialization once.
require "modperl_subs.pl";

# Under mod_perl, Perl's INIT phase has already passed by the time we load
# modules here, so Inline.pm's eval'd INIT block never fires. Inline.pm
# documents calling Inline::init() as the workaround — this processes any
# DATA sections that were queued during the require above (notably
# ljcom.pl's pre-compiled C functions like isLegalUTF8String).
if (Inline->can('init')) {
    Inline::init();
}

# do per-restart initialization
LJ::ModPerl::setup_restart();

# delete itself from %INC to make sure this file is run again
# when apache is restarted
delete $INC{"$ENV{'LJHOME'}/cgi-bin/modperl.pl"};

# remember modtime of all loaded libraries
%LJ::LIB_MOD_TIME = ();
while (my ($k, $file) = each %INC) {
    next if $LJ::LIB_MOD_TIME{$file};
    next unless $file =~ m!^\Q$LJ::HOME\E!;
    my $mod = (stat($file))[9];
    $LJ::LIB_MOD_TIME{$file} = $mod;
}

# compatibility with old location of LJ::email_check:
*BMLCodeBlock::check_email = \&LJ::check_email;

1;
