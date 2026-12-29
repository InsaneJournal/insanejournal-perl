package LJ::Console::Command::Park;

use strict;
use base qw(LJ::Console::Command);
require LJ::Purge;

sub cmd { "park" }

sub desc {
    "Inspect or undo the parking of an inactive journal. 'status' shows whether " .
    "an account is parked and under which name, or whether a username is held " .
    "by a parking placeholder. 'undo' renames a parked journal back to its old " .
    "username, which only works while no rename token has claimed that name. " .
    "The owner of a parked journal, or a maintainer of a parked asylum, can run " .
    "it on that journal, by its ex_ name or its old name; leave out the username " .
    "to act on your own account.";
}

sub args_desc { [
                 'action'   => "'status' or 'undo'.",
                 'username' => "Optional. The parked journal's current (ex_) name or its old name. " .
                               "Defaults to the account you are logged in as.",
                 ] }

sub usage { '<action> [ <username> ]' }

# Owners unpark their own journals, so the command is open to everyone and
# execute() decides per target: site admins may act on any account, everyone
# else only on journals they can manage.
sub can_execute { 1 }

sub execute {
    my ($self, $action, $username, @args) = @_;
    my $remote = LJ::get_remote();

    return $self->error("This command takes an action and at most one username. Consult the reference.")
        unless $action && scalar(@args) == 0;
    return $self->error("First argument must be 'status' or 'undo'.")
        unless $action eq 'status' || $action eq 'undo';

    my $u = defined $username && length $username ? LJ::load_user($username) : $remote;
    return $self->error("Invalid username: '$username'.") unless $u;

    # An old name is held by a placeholder; act on the journal parked from it,
    # so owners and maintainers who only remember the old name can find it.
    my $placeholder = $u->is_expunged && ($u->{name} || '') eq $LJ::Purge::PLACEHOLDER_NAME;
    my $journal = $placeholder ? LJ::Purge->parked_journal($u) : $u;

    my $admin = $self->web_priv($remote, "siteadmin", "users");
    return $self->error("You can only use this command on your own journal or an asylum you maintain.")
        unless $admin || ($journal && LJ::can_manage($remote, $journal));

    # Undo renames an account, so on the web it always needs the page's
    # form token, even on the self-service path.
    return $self->error("This action requires a form submission from the console page.")
        if $action eq 'undo'
        && !(exists $self->{form_auth_ok} ? $self->{form_auth_ok} : 1);

    if ($action eq 'status') {
        if ($placeholder) {
            return $self->print("'" . $u->user . "' is an unclaimed parked name" .
                                ($journal ? "; the journal is now '" . $journal->user . "'." : "."));
        }
        if (my $old = LJ::Purge->parked_from($u)) {
            return $self->print("'" . $u->user . "' is parked; its old name was '$old'.");
        }
        return $self->print("'" . $u->user . "' is not parked.");
    }

    return $self->error("'" . $u->user . "' is an unclaimed parked name, but no parked journal " .
                        "can be restored to it.")
        unless $journal;
    my $parkname = $journal->user;
    my $err;
    my $old = LJ::Purge->unpark($journal, remote => $remote, errref => \$err)
        or return $self->error($err);
    return $self->print("Restored: '$parkname' is '$old' again.");
}

1;
