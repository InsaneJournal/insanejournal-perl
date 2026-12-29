package LJ::Console::Command::RenameLink;

use strict;
use base qw(LJ::Console::Command);
use Carp qw(croak);

sub cmd { "rename_link" }

sub desc {
    "View or break rename-forwarding links. When an account is renamed " .
    "with forwarding enabled, the old username becomes a redirect to the " .
    "new one. 'list' shows every old username currently forwarding to an " .
    "account; 'break' severs one such link, marking the old username " .
    "deleted. Breaking a link is permanent and cannot be undone.";
}

sub args_desc { [
                 'action'    => "'list' to show usernames forwarding to an account, or 'break' to sever a forward.",
                 'username'  => "For 'list': the destination account. For 'break': the old (forwarding) username to delete.",
                 ] }

sub usage { '<action> <username>' }

sub requires_form_auth { 1 }

sub can_execute {
    my $remote = LJ::get_remote();
    return LJ::check_priv($remote, "siteadmin", "users");
}

sub execute {
    my ($self, $action, $username, @args) = @_;

    return $self->error("This command takes exactly two arguments. Consult the reference.")
        unless $action && $username && scalar(@args) == 0;

    return $self->error("First argument must be 'list' or 'break'.")
        unless $action eq 'list' || $action eq 'break';

    my $u = LJ::load_user($username)
        or return $self->error("Invalid username: '$username'.");

    if ($action eq 'list') {
        my @links = $u->rename_links_in;

        return $self->info("No usernames are forwarding to '" . $u->user . "'.")
            unless @links;

        $self->info("Usernames forwarding to '" . $u->user . "':");
        $self->info("  $_") foreach @links;
        return 1;
    }

    # action eq 'break' — $username is the OLD (forwarding) account
    my $err;
    return $self->error($err)
        unless $u->break_rename_link( errref => \$err );

    my $remote = LJ::get_remote();
    LJ::statushistory_add($u, $remote, "rename_link",
                          "Broke rename forward; '" . $u->user . "' marked deleted.");

    return $self->print("Broke rename link: '" . $u->user . "' no longer forwards and is now deleted.");
}

1;
