package LJ::Console::Command::EmailSuppression;

# /admin/console manager for the email_suppression list.
#
# Usage:
#   email_suppression check  <address>
#   email_suppression add    <address> [reason] [notes...]
#   email_suppression remove <address>

use strict;
use base qw(LJ::Console::Command);
use Carp qw(croak);

require "$ENV{LJHOME}/cgi-bin/ljlib.pl";
use LJ::Mail::Suppression;

sub cmd { "email_suppression" }

sub desc { "Inspect or modify the email suppression list (bounce/complaint/manual)." }

sub args_desc { [
    'action'  => 'One of: check, add, remove.',
    'address' => 'Email address.',
    'reason'  => 'For add: bounce_permanent | bounce_transient | complaint | manual (default: manual).',
    'notes'   => 'For add: optional free-text reason staff are recording.',
] }

sub usage { '<action> <address> [reason] [notes...]' }

sub requires_form_auth { 1 }

sub can_execute {
    my $remote = LJ::get_remote();
    return LJ::check_priv($remote, "siteadmin");
}

sub execute {
    my ($self, $action, $address, $reason, @notes) = @_;

    return $self->error("Need at least an action and an address.")
        unless $action && $address;

    # Bare-bones address-shape validation. Console input is staff-
    # only and the suppression table itself doesn't enforce a
    # syntactically valid address (manual entries are fine), but
    # this catches the easy fat-finger mistakes.
    return $self->error("That doesn't look like an email address.")
        unless $address =~ /\@/;

    if ($action eq 'check') {
        my $row = LJ::Mail::Suppression::effective_suppression($address);
        if (!$row) {
            return $self->info("$address is NOT suppressed.");
        }
        my ($state, $until) = LJ::Mail::Suppression::state_from_row($row);
        my $headline = $state eq 'defer' ? 'DEFERRED (mail held, not dropped)'
                     : $state eq 'drop'  ? 'suppressed'
                     :                     'EXPIRED (entry inactive)';
        my $expires = $row->{expires_at}
                       ? scalar(localtime($row->{expires_at}))
                       : 'never';
        my $added = scalar(localtime($row->{added_at}));
        my $msg = "$address is $headline.\n"
                . "    reason:      $row->{reason}\n"
                . "    bounce_type: " . ($row->{bounce_type} || '-') . "\n"
                . "    source:      $row->{source}\n"
                . "    added:       $added\n"
                . "    expires:     $expires";
        $msg .= "\n    entry is on: $row->{address} (same inbox)"
            if $row->{address} ne lc $address;
        $msg .= "\n    bounces:     " . ($row->{hits} || 1)
             . " of " . ($LJ::TRANSIENT_ESCALATE_HITS || 5)
             . " before hard suppression"
            if $row->{reason} eq 'bounce_transient';
        $msg .= "\n    next probe:  " . scalar(localtime($until))
            if $state eq 'defer' && $until;
        $msg .= "\n    notes:       $row->{notes}" if $row->{notes};
        return $self->info($msg);
    }
    elsif ($action eq 'add') {
        $reason ||= 'manual';
        return $self->error(
            "reason must be one of: bounce_permanent, bounce_transient, complaint, manual."
        ) unless $reason =~ /^(?:bounce_permanent|bounce_transient|complaint|manual)$/;

        my $note_text = @notes ? join(' ', @notes) : undef;

        my $remote = LJ::get_remote();
        my $by = $remote ? $remote->user : '?';
        my $merged_notes = $note_text
            ? "[$by via console] $note_text"
            : "[$by via console]";

        my $ok = LJ::Mail::Suppression::add_suppression(
            $address,
            reason => $reason,
            source => 'manual',
            notes  => $merged_notes,
        );
        return $self->error("Failed to add suppression for $address.") unless $ok;
        return $self->info("Added suppression: $address ($reason)" . (
            $reason eq 'bounce_permanent'
                ? '; matching user.status flipped to N (will hit "update your email" UX next login)'
                : ''));
    }
    elsif ($action eq 'remove') {
        my $remote = LJ::get_remote();
        my $ses_status;
        my $ok = LJ::Mail::Suppression::remove_suppression(
            $address, \$ses_status, $remote ? $remote->id : 0);
        return $self->error("$address was not on the suppression list.") unless $ok;
        $self->info("SES: $ses_status") if $ses_status;
        return $self->info("Removed suppression: $address"
            . ($ok > 1 ? " ($ok entries for the same inbox)" : ""));
    }

    return $self->error("Unknown action '$action'. Must be one of: check, add, remove.");
}

1;
