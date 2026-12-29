#!/usr/bin/perl
#
# Daily jobs for inactive journals, run from ljmaint (see
# terraform/ecs-ljmaint.tf in the ops repo). Each run works from what the
# database says, so a missed day only delays things.
#
# purge_free_redirects frees old usernames still held by rename redirects whose
# journal is gone or has been parked long enough (see
# LJ::Purge::dead_redirect_reason).
#
# purge_daily notifies and parks accounts as they go idle. It does nothing
# until $LJ::PURGE_DAILY is set (see LJ::Purge::Daily).

use strict;
use vars qw(%maint);

$maint{'purge_free_redirects'} = sub
{
    require "$ENV{'LJHOME'}/cgi-bin/LJ/Purge.pm";
    my %count = LJ::Purge->free_dead_redirects(commit => 1, rate => 20);
    print "  " . join(", ", map { "$_ $count{$_}" } sort keys %count) . "\n";
};

$maint{'purge_daily'} = sub
{
    require LJ::Purge::Daily;
    # A shutdown (a spot reclaim, or someone stopping the task) lets the
    # account in hand finish, so no journal is left between names.
    my $signal;
    local $SIG{TERM} = local $SIG{INT} = sub { $signal = "asked to shut down" };
    $| = 1;
    LJ::Purge::Daily->run(log => sub { print "  $_[0]\n" }, stop => sub { $signal });
};

1;
