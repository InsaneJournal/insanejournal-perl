# these are the email gateway functions needed from web land.  they're
# also available from ljemailgateway.pl (which contains the full
# libraries)

package LJ::Emailpost;
use strict;

# Reduce an address to the form we compare on: lower-cased, and with
# any "+tag" subaddress removed from the local part. Mail providers
# deliver user+anything@ to user@'s mailbox, and clients send From the
# bare address, so a user whose account email carries a tag would
# otherwise fail every sender check when they reply or post by email.
sub canonical_address {
    my $addr = shift;
    return '' unless defined $addr;
    $addr =~ s/^\s+|\s+$//g;
    $addr = lc $addr;
    $addr =~ s/\+[^@]*(?=@)//;
    return $addr;
}

# True if $from is one of @allowed, comparing canonical forms.
sub sender_matches {
    my ($from, @allowed) = @_;
    my $want = canonical_address($from);
    return 0 unless length $want;
    return scalar grep { canonical_address($_) eq $want } @allowed;
}

# Retreives an allowed email addr list for a given user object.
# Returns a hashref with addresses / flags.
# Used for ljemailgateway and manage/emailpost.bml
sub get_allowed_senders {
    my $u = shift;
    my (%addr, @address);

    LJ::load_user_props($u, 'emailpost_allowfrom');
    @address = split(/\s*,\s*/, $u->{emailpost_allowfrom});
    return undef unless scalar(@address) > 0;

    my %flag_english = ( 'E' => 'get_errors' );

    foreach my $add (@address) {
        my $flags;
        $flags = $1 if $add =~ s/\((.+)\)$//;
        $addr{$add} = {};
        if ($flags) {
            $addr{$add}->{$flag_english{$_}} = 1 foreach split(//, $flags);
        }
    }

    return \%addr;
}

# Inserts email addresses into the database.
# Adds flags if needed.
# Used in manage/emailpost.bml
#  $addr is hashref of { $email_address -> {$flag -> 1} } where possible values of $flag
#  currently include only 'get_errors', to receive errors at that email address
sub set_allowed_senders {
    my ($u, $addr) = @_;
    my %flag_letters = ( 'get_errors' => 'E' );

    my @addresses;
    foreach (keys %$addr) {
        my $email = $_;
        my $flags = $addr->{$_};
        if (%$flags) {
            $email .= '(';
            foreach my $flag (keys %$flags) {
                $email .= $flag_letters{$flag};
            }
            $email .= ')';
        }
        push(@addresses, $email);
    }
    $u->set_prop("emailpost_allowfrom", join(", ", @addresses));
}

1;

