# Base class for LJ::Console commands

package LJ::Console::Command;

use strict;
use Carp qw(croak);
use LJ::Console::Response;

sub new {
    my $class = shift;
    my %opts = @_;

    my $self = {
        command => delete $opts{command},
        args    => delete $opts{args} || [],
        output  => [ ],
    };

    # args can be arrayref, or just one arg
    if ($self->{args} && ! ref $self->{args}) {
        $self->{args} = [ $self->{args} ];
    }
    croak "invalid argument: args"
        if $self->{args} && ! ref $self->{args} eq 'ARRAY';

    croak "invalid parameters: ", join(",", keys %opts)
        if %opts;

    return bless $self, $class;
}

sub args {
    my $self = shift;
    return @{$self->{args} || []};
}

sub command { $_[0]->cmd }

sub cmd {
    my $self = shift;
    die "cmd not implemented in $self";
}

sub desc {
    my $self = shift;
    return "";
}

sub usage {
    my $self = shift;
    return "";
}

sub args_desc {
    my $self = shift;

    # [ arg1 => 'desc', arg2 => 'desc' ]
    return [];
}

sub can_execute {
    my $self = shift;
    return 0;
}

sub requires_remote {
    my $self = shift;
    return 1;
}

# web CSRF policy. Commands whose can_execute() gates on a site
# privilege (i.e. they cannot run on the caller's own account alone)
# override this to 1, so that when invoked from a browser session they
# require a valid form_auth token. Self-scoped commands (can_execute => 1,
# e.g. ban/set/friend on your OWN journal) stay at 0 so the long-standing
# external-form / scripted console workflow keeps working without a token.
# Enforced in execute_safely() on the web path only (form_auth_ok defaults
# to trusted for the protocol / CLI callers). Fail-open by design; a unit
# test (t/console-csrf.t) asserts every priv-gated command overrides this.
sub requires_form_auth {
    my $self = shift;
    return 0;
}

# dual-mode commands: CSRF gate for an in-execute privileged
# escalation. "Dual-mode" commands declare can_execute => 1 (so they run
# self-scoped with no token) but authorize a cross-account/site-wide action
# INSIDE execute() via either ownership (LJ::can_manage / self) OR a site
# privilege (LJ::check_priv). Route ONLY the priv branch through here:
#
#     ... unless LJ::can_manage($remote, $j) || $self->web_priv($remote, @priv);
#
# Returns true iff $remote holds the priv AND — on the web path — a valid
# form_auth token accompanied the request. The ownership branch never calls
# this, so the self-service workflow is unaffected. Non-web callers
# (protocol consolecommand / CLI) default to trusted, exactly like
# requires_form_auth, because form_auth_ok defaults to 1 there.
sub web_priv {
    my ($self, $remote, @priv) = @_;
    return 0 unless LJ::check_priv($remote, @priv);
    return (exists $self->{form_auth_ok} ? $self->{form_auth_ok} : 1) ? 1 : 0;
}

# hide from console documentation?
sub is_hidden {
    my $self = shift;
    return 0;
}

sub as_string {
    my $self = shift;
    my $ret = join(" ", $self->cmd, $self->args);
    return LJ::ehtml($ret);
}

sub as_html {
    my $self = shift;

    my $out = "<table border='1' cellpadding='5'><tr>";
    $out .= "<td><strong>" . LJ::ehtml($self->cmd) . "</strong></td>";
    $out .= "<td>" . LJ::ehtml($_) . "</td>" foreach $self->args;
    $out .= "</tr></table>";

    return $out;
}


# return 1 on success.  on failure, return 0 or die.  (will be caught)
sub execute {
    my $self = shift;
    die "execute not implemented in $self";
}

sub execute_safely {
    my ($cmd, %opts) = @_;
    my $remote = LJ::get_remote();

    # a valid form_auth token is required only for privileged
    # commands invoked from the web. form_auth_ok defaults to trusted (1)
    # so the protocol consolecommand path and CLI callers — which don't
    # ride a browser session cookie — are unaffected; only the web console
    # passes the real LJ::check_form_auth() result down.
    my $form_auth_ok = exists $opts{form_auth_ok} ? $opts{form_auth_ok} : 1;
    # dual-mode: expose it to the command so web_priv() can gate the
    # in-execute privileged escalation of commands whose can_execute is { 1 }.
    $cmd->{form_auth_ok} = $form_auth_ok;

    eval {
        return $cmd->error("You must be logged in to run this command.")
            if $cmd->requires_remote && !$remote;

        return $cmd->error("Your account status prevents you from using the console.")
            if $cmd->requires_remote && !$remote->is_visible;

        return $cmd->error("Underage users are not permitted to use the console.")
            if $cmd->requires_remote && $remote->underage;

        return $cmd->error("You are not authorized to run this command.")
            unless $cmd->can_execute;

        return $cmd->error("This command changes privileged state and requires a valid form token. Reload the console form and run it again.")
            if $cmd->requires_form_auth && !$form_auth_ok;

        my $rv = $cmd->execute($cmd->args);
        return $cmd->error("Command " . $cmd->command . "' didn't execute successfully.")
            unless $rv;
    };

    if ($@) {
        return $cmd->error("Died executing '" . $cmd->command . "': $@");
    }

    return 1;
}

sub responses {
    my $self = shift;
    return @{$self->{output} || []};
}

sub add_responses {
    my $self = shift;
    my @responses = @_;

    push @{$self->{output}}, @responses;
}

sub print {
    my $self = shift;
    my $text = shift;

    push @{$self->{output}}, LJ::Console::Response->new( status => 'success', text => $text );

    return 1;
}

sub error {
    my $self = shift;
    my $text = shift;

    push @{$self->{output}}, LJ::Console::Response->new( status => 'error', text => $text );

    return 1;
}

sub info {
    my $self = shift;
    my $text = shift;

    push @{$self->{output}}, LJ::Console::Response->new( status => 'info', text => $text );

    return 1;
}

1;
