# -*-perl-*-
#
# The email-match instant link skips the round-trip that normally proves a
# keyring controls a journal's recovery mailbox. That skip is only safe under a
# precise set of conditions, and every one of them is a refusal here: the
# keyring's address must be validated and must be the journal's, and it must be
# the journal's SOLE recovery address. Anything short of that must fall back to
# the round-trip, because a wrong answer here hands a journal to whoever holds
# the keyring.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }
use lib "$repo/cgi-bin";

# What the world looks like this run; each case sets these before calling.
our %ACCT;          # the keyring
our $JOURNAL_VALID; # is_validated
our $JOURNAL_EMAIL;
our @NOTIFY;        # notify_addresses result
our $MAY;           # may_initiate verdict (1, or [0,reason])

require "$repo/cgi-bin/LJ/MasterAccount.pm";
require "$repo/cgi-bin/LJ/MasterAccount/Link.pm";
# After the requires, or the modules' real subs replace these.
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::MasterAccount::load    = sub { return { %ACCT } };
    *LJ::MasterAccount::Link::notify_addresses = sub { [@NOTIFY] };
    *LJ::MasterAccount::Link::may_initiate = sub {
        return @$MAY if ref $MAY;
        return $MAY;
    };
}

# a fake journal
package FakeU;
sub new { my (undef,%a)=@_; bless {%a}, 'FakeU' }
sub is_validated { $_[0]->{valid} }
sub email_raw    { $_[0]->{email} }
sub user         { 'testjournal' }
sub userid       { 4242 }
package main;

my $reset = sub {
    %ACCT = (masterid => 1, email => 'me@example.com', email_status => 'A');
    $JOURNAL_VALID = 1;
    $JOURNAL_EMAIL = 'me@example.com';
    @NOTIFY = ({ address => 'me@example.com', source => 'C' });
    $MAY = 1;
};

my $u = sub { FakeU->new(valid => $JOURNAL_VALID, email => $JOURNAL_EMAIL) };
my $eligible = sub {
    my ($ok, $why) = LJ::MasterAccount::Link->instant_eligible(1, $u->());
    return wantarray ? ($ok, $why) : $ok;
};

note("the one case that qualifies");
{
    $reset->();
    my ($ok) = $eligible->();
    ok($ok, "validated, matching, sole-recovery, linkable -> instant");
}

note("the keyring must hold a proven mailbox of its own");
{
    $reset->(); $ACCT{email_status} = 'N';
    my ($ok, $why) = $eligible->();
    ok(!$ok, "an unvalidated keyring address cannot instant-link");
    is($why, 'novalidemail', "and says why");

    $reset->(); $ACCT{email} = '';
    ok(!$eligible->(), "nor an empty one");
}

note("the journal's address must be validated and must match");
{
    $reset->(); $JOURNAL_VALID = 0;
    my ($ok, $why) = $eligible->();
    ok(!$ok, "an unvalidated journal address does not qualify");
    is($why, 'notvalidated', "named");

    $reset->(); $JOURNAL_EMAIL = 'someone.else@example.com';
    ($ok, $why) = $eligible->();
    ok(!$ok, "a different address does not qualify");
    is($why, 'nomatch', "named");

    $reset->(); $JOURNAL_EMAIL = 'ME@Example.com';
    ok($eligible->(), "the match is case-insensitive");
}

note("it must be the journal's SOLE recovery address");
{
    # A surviving historical address is both a party owed the warning and the
    # fingerprint of a journal whose email was changed. Either way: round-trip.
    $reset->();
    push @NOTIFY, { address => 'old@example.com', source => 'H' };
    my ($ok, $why) = $eligible->();
    ok(!$ok, "a second recovery address forces the round-trip");
    is($why, 'otherrecovery', "named");
}

note("the shared gate still applies");
{
    $reset->(); $MAY = [0, 'recentemail'];
    my ($ok, $why) = $eligible->();
    ok(!$ok, "a recent email change still blocks it");
    is($why, 'recentemail', "the round-trip's own reason is passed through");

    $reset->(); $MAY = [0, 'taken'];
    my (undef, $why2) = $eligible->();
    is($why2, 'taken', "as is an existing link elsewhere");
}

note("the feature switch still wins");
{
    $reset->();
    no warnings 'once', 'redefine';
    local *LJ::MasterAccount::enabled = sub { 0 };
    my ($ok, $why) = $eligible->();
    ok(!$ok, "off means off");
    is($why, 'disabled', "named");
}
