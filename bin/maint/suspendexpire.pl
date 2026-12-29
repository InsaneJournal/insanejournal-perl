#!/usr/bin/perl
#
# Auto-unsuspends accounts whose timed suspension has expired.
# Driven by the `suspend ... for/until` console command, which records a
# row in the suspend_expire table (see LJ::SuspendExpire). Run periodically
# from ljmaint (see terraform/ecs-ljmaint.tf). Safe to run as often as you
# like; it only acts on rows whose expire_time has passed, and is a no-op
# for accounts that were already unsuspended (or re-suspended) by hand.

use strict;
use vars qw(%maint);

$maint{'suspendexpire'} = sub
{
    require "$ENV{'LJHOME'}/cgi-bin/LJ/SuspendExpire.pm";

    my $now = time();
    my $due = LJ::SuspendExpire::due($now);
    unless (@$due) {
        print "  no timed suspensions due\n" if $main::VERBOSE >= 1;
        return;
    }

    my $dbh = LJ::get_db_writer();
    unless ($dbh) {
        print "  suspendexpire: no db writer available; skipping this run\n";
        return;
    }

    my ($unsuspended, $cleaned) = (0, 0);
    foreach my $row (@$due) {
        my $u = LJ::load_userid($row->{userid});

        unless ($u) {
            # account no longer exists; drop the stale row
            $dbh->do("DELETE FROM suspend_expire WHERE userid = ?", undef, $row->{userid});
            $cleaned++;
            next;
        }

        if ($u->statusvis eq 'S') {
            LJ::update_user($u->{userid}, { statusvis => 'V', raw => 'statusvisdate=NOW()' });
            $u->{statusvis} = 'V';

            my $note = "automatic: timed suspension expired";
            $note .= " ($row->{reason})" if defined $row->{reason} && length $row->{reason};

            # actor undef => adminid 0 in statushistory, i.e. system/automated
            LJ::statushistory_add($u, undef, "unsuspend", $note);

            eval { $u->fb_push };
            warn "fb_push failed for " . $u->user . ": $@\n" if $@ && $LJ::IS_DEV_SERVER;

            $unsuspended++;
            print "  unsuspended ", $u->user, " (userid $row->{userid})\n"
                if $main::VERBOSE >= 1;
        } else {
            # already unsuspended or re-suspended indefinitely elsewhere;
            # nothing to do but clear the now-moot timer
            $cleaned++;
            print "  ", $u->user, " is statusvis '", $u->statusvis,
                  "' (not 'S'); clearing timer only\n"
                if $main::VERBOSE >= 1;
        }

        $dbh->do("DELETE FROM suspend_expire WHERE userid = ?", undef, $row->{userid});
    }

    print "  suspendexpire: $unsuspended unsuspended, $cleaned cleaned\n"
        if $main::VERBOSE >= 1;
};

1;
