package LJ::Event::UserExpunged;
use strict;
use base 'LJ::Event';
use Carp qw(croak);

# $holder is set when the name was freed by parking rather than purging:
# the account itself lives on under a new name, so subscriptions (which
# follow the userid) still reach this event, but the name to announce is the
# one it had. $holder is the userid of the purged row now holding that name.
sub new {
    my ($class, $u, $holder) = @_;
    croak "No $u" unless $u;

    return $class->SUPER::new($u, $holder || 0);
}

# The username that became available.
sub freed_username {
    my $self = shift;
    my $u = $self->event_journal;
    return $u->user unless $self->arg1;
    return $self->{_freed} if defined $self->{_freed};
    my $dbr = LJ::get_db_reader();
    my ($name) = $dbr ? $dbr->selectrow_array(
        "SELECT fromuser FROM renames WHERE token='[parked]' AND userid=? AND payid=? " .
        "ORDER BY renid DESC LIMIT 1", undef, $u->userid, $self->arg1) : ();
    return $self->{_freed} = $name || $u->user;
}

sub _freed_display {
    my ($self, $html) = @_;
    my $name = $self->freed_username;
    return $self->event_journal->display_username unless $self->arg1;
    return $html ? "<b>" . LJ::ehtml($name) . "</b>" : $name;
}

sub as_string {
    my $self = shift;
    return $self->event_journal->display_username . " has been purged." unless $self->arg1;
    return "The username " . $self->_freed_display . " is now available.";
}

sub as_html {
    my $self = shift;
    return $self->event_journal->ljuser_display . " has been purged." unless $self->arg1;
    return "The username " . $self->_freed_display(1) . " is now available.";
}

sub as_html_actions {
    my $self = shift;

    my $ret .= "<div class='actions'>";
    $ret .= " <a href='$LJ::SITEROOT/rename/'>Rename my account</a>";
    $ret .= "</div>";

    return $ret;
}

sub as_email_string {
    my ($self, $u) = @_;

    my $username = $u->display_username;
    my $purgedname = $self->_freed_display;
    my $why = $self->arg1
        ? "The inactive journal that used the username \"$purgedname\" has been moved to a new name, and \"$purgedname\" is now available."
        : "Another set of deleted accounts have just been purged, and the username \"$purgedname\" is now available.";

    my $email = qq {Hi $username,

$why

You can:

  - Rename your account
    $LJ::SITEROOT/rename/};

    return $email;
}

sub as_email_html {
    my ($self, $u) = @_;

    my $username = $u->ljuser_display;
    my $purgedname = $self->arg1 ? $self->_freed_display(1) : $self->event_journal->ljuser_display;
    my $why = $self->arg1
        ? "The inactive journal that used the username \"$purgedname\" has been moved to a new name, and \"$purgedname\" is now available."
        : "Another set of deleted accounts have just been purged, and the username \"$purgedname\" is now available.";

    my $email = qq {Hi $username,

$why

You can:<ul>};

    $email .= "<li><a href='$LJ::SITEROOT/rename/'>Rename your account</a></li>";
    $email .= "</ul>";

    return $email;
}

sub as_email_subject {
    my $self = shift;
    my $username = $self->freed_username;

    return "The username '$username' is now available!";
}

sub subscription_as_html {
    my ($class, $subscr) = @_;

    my $journal = $subscr->journal;

    my $ljuser = $subscr->journal->ljuser_display;
    return "$ljuser has been purged";
}

sub content {
    my ($self, $target) = @_;

    return $self->as_html_actions;
}

1;
