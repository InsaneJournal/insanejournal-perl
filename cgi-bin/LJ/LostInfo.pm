package LJ::LostInfo;

# Address matching for the lost-password and lost-username forms.
#
# Many people give each journal its own +tag address (name+journal@gmail.com)
# and remember only the plain one. At providers that deliver name+anything to
# name's inbox, those addresses all reach the same person, so the forms treat
# them as one. Everywhere else a + is part of the mailbox name and
# name+x@example.org may belong to someone else, so the address has to match
# exactly.
#
# A few of those providers also ignore punctuation in the name, so
# first.last@gmail.com and firstlast@gmail.com are one inbox too.
#
# Mail never goes to an address the account does not have on file: a reset
# goes to the account's own address, and a username reminder goes to the
# address that was typed only when every listed account is in that inbox.

use strict;
use Digest::SHA ();

# Providers that deliver name+tag to name's inbox. Yahoo and AOL are left out
# on purpose: there a + is not a subaddress, and Yahoo's disposable addresses
# use a different scheme.
our @DEFAULT_PLUS_DOMAINS = qw(
    gmail.com googlemail.com
    outlook.com hotmail.com live.com msn.com
    icloud.com me.com mac.com
    fastmail.com fastmail.fm
    protonmail.com protonmail.ch proton.me pm.me
);

# googlemail.com is Gmail under another name.
my %GMAIL = map { $_ => 1 } qw(gmail.com googlemail.com);

# Characters each provider ignores in the name. Gmail documents this for dots
# and Proton for dots, hyphens and underscores, and both refuse to give a
# variant to anyone else. At Outlook, iCloud, Yahoo and custom domains hosted
# by Google a dot makes a different address, so they must not be added here.
my %IGNORED = (
    (map { $_ => '.' }   keys %GMAIL),
    (map { $_ => '.-_' } qw(protonmail.com protonmail.ch proton.me pm.me)),
);

sub ignored_chars { $IGNORED{ lc $_[1] } // '' }

sub _strip_ignored {
    my ($local, $domain) = @_;
    my $chars = $IGNORED{$domain} or return $local;
    $local =~ s/[\Q$chars\E]//g;
    return $local;
}

sub plus_domains {
    my $list = @LJ::PLUS_ADDRESS_DOMAINS ? \@LJ::PLUS_ADDRESS_DOMAINS
                                         : \@DEFAULT_PLUS_DOMAINS;
    return { map { lc($_) => 1 } @$list };
}

# Only a plain ASCII mailbox\@domain is ever folded. Anything else (spaces,
# commas, quotes, angle brackets, a second address, non-ASCII letters that
# lowercase into ASCII ones) is matched exactly or not at all, because the
# typed string is what the username reminder is addressed to and a mail
# header would read extra recipients out of it.
sub _split {
    my $email = shift;
    return () unless defined $email;
    $email =~ s/^\s+|\s+$//g;
    return () unless $email =~ /\A([A-Za-z0-9._%+-]+)\@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)\z/;
    return (lc $1, lc $2);
}

# A key equal for every spelling of one inbox. At providers without +tag
# delivery it is just the lowercased address.
sub inbox_key {
    my ($class, $email) = @_;
    my ($local, $domain) = _split($email) or return undef;
    return "$local\@$domain" unless $class->plus_domains->{$domain};

    $local =~ s/\+.*//;
    $local = _strip_ignored($local, $domain);
    return undef unless length $local;
    $domain = 'gmail.com' if $GMAIL{$domain};
    return "$local\@$domain";
}

sub same_inbox {
    my ($class, $a, $b) = @_;
    my $ka = $class->inbox_key($a);
    my $kb = $class->inbox_key($b);
    return defined $ka && defined $kb && $ka eq $kb ? 1 : 0;
}

# The address to mail a reset link to when someone typed $typed for $u, or
# undef if $typed is not one of the account's addresses. An exact match on
# the current or a past validated address keeps its old meaning; otherwise
# another spelling of the current address's inbox gets the link at the
# current address.
sub reset_address {
    my ($class, $u, $typed) = @_;
    my $current = $u->email_raw;
    return $current unless defined $typed && length $typed;
    return $typed if $u->can_receive_password($typed);
    return $current
        if defined $current && length $current && $class->same_inbox($typed, $current);
    return undef;
}

# Username reminders are limited per inbox, not per journal. Charging every
# journal's lost-password counter meant one double-tapped request from an
# address with hundreds of journals blocked every one of their password resets
# for the whole period, silently.
sub username_limit {
    my $allowed = $LJ::LOSTUSER_RATE_ALLOWED || 3;
    my $period  = $LJ::LOSTUSER_RATE_PERIOD  || 12 * 3600;
    return ($allowed, int($period / 3600) || 1, $period);
}

# Counts this request and says whether it is within the limit. With no
# memcache to count in, the request is allowed: the reminder only ever goes to
# the address that was typed.
sub username_rate_ok {
    my ($class, $typed) = @_;
    my ($allowed, undef, $period) = $class->username_limit;
    my $inbox = $class->inbox_key($typed) // lc($typed // '');
    my $key = "lostuser:" . Digest::SHA::sha1_hex($inbox);
    LJ::MemCache::add($key, 0, $period);
    my $n = LJ::MemCache::incr($key);
    return 1 unless defined $n;
    return $n <= $allowed ? 1 : 0;
}

sub _like_escape {
    my $s = shift;
    $s =~ s/([\\%_])/\\$1/g;
    return $s;
}

# Every way the start of $name could be written with the ignored characters
# $chars dropped in. The rest of the name is left to the caller to check, so
# the list stays short while each prefix still reads a small part of an index.
sub _spelled_prefixes {
    my ($name, $chars) = @_;
    my @chars = split //, $chars;
    my $max = @chars > 1 ? 4 : 7;
    my ($first, @rest) = split //, substr($name, 0, $max);
    my @out = ($first);
    foreach my $c (@rest) {
        @out = map { my $p = $_; map { "$p$_$c" } ('', @chars) } @out;
    }
    return @out;
}

# Rows of `email` whose address is in the same inbox as $typed, as
# [userid, email] pairs. Found through the email index: the address as typed,
# its plain form, and +tag forms of the plain one (on both Gmail domains for
# Gmail). Where the provider ignores punctuation in the name, by every
# spelling of the start of the name instead.
sub find_inbox_rows {
    my ($class, $dbr, $typed) = @_;
    return [] unless defined $typed && length $typed;
    my ($local, $domain) = _split($typed);

    my (@exact, @like);
    push @exact, $typed;
    if (defined $domain && $class->plus_domains->{$domain}) {
        (my $base = $local) =~ s/\+.*//;
        $base = _strip_ignored($base, $domain);
        if (length $base) {
            my $plus = $class->plus_domains;
            my @domains = $GMAIL{$domain} ? (grep { $plus->{$_} } sort keys %GMAIL) : ($domain);
            my $ignored = $class->ignored_chars($domain);
            for my $d (@domains) {
                if (length $ignored) {
                    push @like, map { _like_escape($_) . '%@' . _like_escape($d) }
                                _spelled_prefixes($base, $ignored);
                    next;
                }
                push @exact, "$base\@$d";
                push @like, _like_escape($base) . '+%@' . _like_escape($d);
            }
        }
    }

    my %seen;
    @exact = grep { !$seen{lc $_}++ } @exact;
    my $sql = "SELECT userid, email FROM email WHERE email IN (" .
              join(',', ('?') x @exact) . ")";
    $sql .= " OR email LIKE ?" for @like;

    my $rows = $dbr->selectall_arrayref($sql, undef, @exact, @like) || [];
    my $key = $class->inbox_key($typed);
    my $ascii = $typed !~ /[^\x00-\x7f]/;
    return [ grep { ($ascii && lc($_->[1]) eq lc($typed))
                    || (defined $key && ($class->inbox_key($_->[1]) // '') eq $key) }
             @$rows ];
}

1;
