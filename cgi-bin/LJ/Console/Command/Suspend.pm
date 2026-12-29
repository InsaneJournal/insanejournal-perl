package LJ::Console::Command::Suspend;

use strict;
use base qw(LJ::Console::Command);
use Carp qw(croak);
use LJ::SuspendExpire;

sub cmd { "suspend" }

sub desc { "Suspend an account, optionally for a fixed time (auto-unsuspends)." }

sub args_desc { [
                 'username or email address' => "The username of the account to suspend, or an email address to suspend all accounts at that address.",
                 'reason' => "Why you're suspending the account.",
                 'for <duration> | until <when>' => "Optional. Make it a timed suspension that auto-unsuspends. Use 'for' with a duration ('7d', '36 hours', '2 weeks', '3 months') or 'until' with a date ('2026-06-18', '2026-06-18 09:00', 'June 18 2026', 'tomorrow').",
                 ] }

sub usage { '<username or email address> <reason> [for <duration> | until <when>]' }

sub requires_form_auth { 1 }

sub can_execute {
    my $remote = LJ::get_remote();
    return LJ::check_priv($remote, "suspend");
}

sub execute {
    my ($self, $user, $reason, @args) = @_;

    return $self->error("This command needs at least a username/email and a reason. Consult the reference.")
        unless $user && $reason;

    # Trailing 'confirm' token (only meaningful for the email fan-out form).
    my $confirmed = '';
    if (@args && lc($args[-1]) eq 'confirm') {
        $confirmed = 'confirm';
        pop @args;
    }

    # Optional timed-suspension clause: "for <duration>" or "until <when>".
    my ($expire_time, $expire_human, $time_clause);
    if (@args && $args[0] =~ /^(?:for|until)$/i) {
        my $kw   = lc shift @args;
        my $spec = join(' ', @args);   # the rest of the line is the time spec
        @args = ();
        return $self->error("Give a time after '$kw', e.g. \"$kw 7d\" or \"$kw 2026-06-18\".")
            unless length $spec;

        my ($epoch, $err) = LJ::parse_duration_or_date($spec, $kw);
        return $self->error($err) if $err;
        return $self->error("That time is in the past (" . LJ::mysql_time($epoch) . "). Pick a future time.")
            if $epoch <= time();
        return $self->error("Refusing to schedule an auto-unsuspend more than 5 years out.")
            if $epoch > time() + 5 * 365 * 86400;

        $expire_time = $epoch;
        my $d = $epoch - time();
        my $rel = $d >= 86400 ? sprintf("~%.0f days", $d / 86400)
                : $d >= 3600  ? sprintf("~%.0f hours", $d / 3600)
                :               sprintf("~%.0f minutes", $d / 60);
        $expire_human = LJ::mysql_time($epoch) . " ($rel from now)";
        $time_clause  = "$kw $spec";
    }

    return $self->error("Unrecognized extra arguments: @args. Consult the reference.")
        if @args;

    my $remote = LJ::get_remote();

    my @users;
    if ($user !~ /@/) {
        push @users, $user;

    } else {
        $self->info("Acting on users matching email $user");

        my $dbr = LJ::get_db_reader();
        my $userids = $dbr->selectcol_arrayref('SELECT userid FROM email WHERE email = ?', undef, $user);
        return $self->error("Database error: " . $dbr->errstr)
            if $dbr->err;

        return $self->error("No users found matching the email address $user.")
            unless $userids && @$userids;

        my $us = LJ::load_userids(@$userids);
        foreach my $u (values %$us) {
            push @users, $u->user;
        }

        unless ($confirmed eq "confirm") {
            $self->info("   $_") foreach @users;
            $self->info("Will auto-unsuspend at $expire_human.") if $expire_time;
            $self->info("To actually confirm this action, please do this again:");
            my $clause = $time_clause ? " $time_clause" : "";
            $self->info("   suspend $user \"$reason\"$clause confirm");
            return 1;
        }
    }

    foreach my $username (@users) {
        my $u = LJ::load_user($username);

        unless ($u) {
            $self->error("Unable to load '$username'");
            next;
        }

        if ($u->statusvis eq 'X') {
            $self->error("$username is purged; skipping.");
            next;
        }

        if ($u->statusvis eq 'S') {
            # Already suspended -- still allow (re)scheduling the auto-unsuspend.
            if ($expire_time) {
                LJ::SuspendExpire::set($u, $expire_time, ($remote ? $remote->{userid} : 0), $reason);
                $self->info("'$username' is already suspended; auto-unsuspend set to $expire_human.");
            } else {
                $self->error("$username is already suspended.");
            }
            next;
        }

        LJ::update_user($u, { statusvis => 'S', raw => 'statusvisdate=NOW()' });
        $u->{statusvis} = 'S';

        LJ::statushistory_add($u, $remote, "suspend",
                              $expire_time ? "$reason (timed: until $expire_human)" : $reason);

        if ($expire_time) {
            LJ::SuspendExpire::set($u, $expire_time, ($remote ? $remote->{userid} : 0), $reason);
        } else {
            # An indefinite suspension supersedes any earlier timer.
            LJ::SuspendExpire::clear($u);
        }

        eval { $u->fb_push };
        warn "Error running fb_push: $@\n" if $@ && $LJ::IS_DEV_SERVER;

        LJ::run_hooks("account_cancel", $u);

        if ($expire_time) {
            $self->info("User '$username' suspended; will auto-unsuspend at $expire_human.");
        } else {
            $self->info("User '$username' suspended.");
        }
    }

    return 1;
}

1;
