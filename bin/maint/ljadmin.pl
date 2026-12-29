#!/usr/bin/perl
#
# Slim diagnostic / admin tasks. The original ljadmin.pl had a pile of
# operations that no longer make sense on the current stack:
#
#   apgrace / appgrace / aprestart / appss      — apache 1.3 + apache-perl
#                                                 control via SOAP::Lite to
#                                                 a BIG-IP load balancer
#                                                 we no longer use. ECS
#                                                 manages Fargate task
#                                                 lifecycle; in-task apache
#                                                 control is the wrong
#                                                 abstraction.
#   sshkick                                     — restart sshd via init.d
#                                                 (no init.d on Ubuntu 24.04)
#   statscaster_restart                         — daemon we don't run
#   hupcaches / restartapps                     — fastcgi we don't run
#   exposeconf                                  — FreeBSD kernel config etc.
#
# Anything that touched SOAP::Lite, /usr/sbin/apache-perl-ctl,
# /etc/init.d/ssh, or /usr/src/sys/i386 has been removed. Echo / debug /
# load / date are kept because they're useful for ljmaint shell debugging.

use strict;
use vars qw(%maint);

$maint{'echo'} = sub
{
    my (@args) = @_;
    print "echo: @args\n";
};

$maint{'echosleep'} = sub
{
    my ($sleep, @args) = @_;
    print "echosleep: @args\n";
    sleep $sleep;
};

$maint{'debug'} = sub
{
    my (@args) = @_;
    print "debug: @args\n";
    print "\$LJ::HOME = $LJ::HOME\n";
    print "whoami? ", `whoami`;
    print "\$< = $<, \$> = $>\n";
    print "ENV:\n";
    foreach (sort keys %ENV) {
        print "  $_ = $ENV{$_}\n";
    }
};

$maint{'load'} = sub
{
    print `w`;
};

$maint{'date'} = sub
{
    print `date`;
};

1;
