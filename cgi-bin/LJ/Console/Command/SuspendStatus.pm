package LJ::Console::Command::SuspendStatus;

use strict;
use base qw(LJ::Console::Command);
use LJ::SuspendExpire;

sub cmd { "suspend_status" }

sub desc { "Show an account's suspension state and any scheduled auto-unsuspend. Read-only; admin-only." }

sub args_desc { [
                 'username' => "The account to check.",
                 ] }

sub usage { '<username>' }

# can_execute gates on a site privilege, so declare form_auth even though this
# command is read-only (keeps t/console-csrf.t's invariant intact).
sub requires_form_auth { 1 }

sub can_execute {
    my $remote = LJ::get_remote();
    return LJ::check_priv($remote, "suspend");
}

sub execute {
    my ($self, $user, @args) = @_;

    return $self->error("This command takes one argument. Consult the reference.")
        unless $user && scalar(@args) == 0;

    my $u = LJ::load_user($user)
        or return $self->error("Unknown account '$user'.");

    my %vis = (V => 'visible', S => 'suspended', D => 'deleted',
               X => 'purged',  L => 'locked',    M => 'memorial',
               O => 'read-only', N => 'not validated');
    my $sv = $u->statusvis;
    $self->info("Account '" . $u->user . "' (userid " . $u->{userid} . ") is "
                . ($vis{$sv} || $sv) . " [statusvis=$sv].");

    my $expire = LJ::SuspendExpire::get($u);
    if ($expire) {
        my $when = LJ::mysql_time($expire);
        my $d = $expire - time();
        if ($d > 0) {
            my $rel = $d >= 86400 ? sprintf("~%.0f days", $d / 86400)
                    : $d >= 3600  ? sprintf("~%.0f hours", $d / 3600)
                    :               sprintf("~%.0f minutes", $d / 60);
            $self->info("Scheduled to auto-unsuspend at $when ($rel from now).");
        } else {
            $self->info("Auto-unsuspend was due at $when; the suspendexpire job "
                        . "will lift it on its next run.");
        }
    } elsif ($sv eq 'S') {
        $self->info("Indefinite suspension -- no auto-unsuspend scheduled.");
    }

    return 1;
}

1;
