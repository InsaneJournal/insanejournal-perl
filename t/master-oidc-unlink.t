# -*-perl-*-
#
# Unlinking an external sign-in. The load-bearing rule is that it must never
# remove the LAST way into a keyring: one created through a provider may have
# no password, so unlinking its only identity would lock the owner out with no
# recovery path.

use strict;
use Test::More 'no_plan';

require "$ENV{LJHOME}/cgi-bin/ljlib.pl";
require "$ENV{LJHOME}/cgi-bin/LJ/MasterAccount.pm";
require "$ENV{LJHOME}/cgi-bin/LJ/MasterAccount/OIDC.pm";
# By module name, not path: ways_in says `require LJ::MasterAccount::Passkey`,
# and only a matching %INC key stops that from reloading the real subs over
# the mock below.
require LJ::MasterAccount::Passkey;

package FakeDBH;
sub new { bless { rows => [] }, shift }
sub err { 0 }
sub selectall_arrayref { my $s = shift; return [ @{ $s->{rows} } ]; }
sub do {
    my ($s, $sql, undef, @a) = @_;
    if ($sql =~ /DELETE FROM master_identity/) {
        my (undef, $p) = @a;
        @{ $s->{rows} } = grep { $_->{provider} ne $p } @{ $s->{rows} };
    }
    return 1;
}
package main;

my $FAKE = FakeDBH->new;
my $HAS_PW = 0;
{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled      = sub { 1 };
    *LJ::MasterAccount::has_password = sub { $HAS_PW };
    # ways_in counts passkeys too; this file is about providers, and without
    # this the count reaches the fake handle for a method it does not have
    *LJ::MasterAccount::Passkey::count = sub { 0 };
    *LJ::get_dbh                     = sub { $FAKE };
    *LJ::MasterAccount::Login::log_event = sub { 1 };
}
my $MID = 7;
sub set_rows { @{ $FAKE->{rows} } = map { { provider => $_ } } @_; }
sub providers_now { return join ",", sort map { $_->{provider} } @{ $FAKE->{rows} }; }

note("the only sign-in method cannot be removed when there is no password");
{
    $HAS_PW = 0;
    set_rows('google');
    my ($ok, $why) = LJ::MasterAccount::OIDC->unlink_identity(
        masterid => $MID, provider => 'google');
    ok(!$ok, "refused");
    is($why, 'lastway', "and says why");
    is(providers_now(), 'google', "the link is still there -- no lockout");
}

note("with a password set, the last provider may be removed");
{
    $HAS_PW = 1;
    set_rows('google');
    my ($ok, $why) = LJ::MasterAccount::OIDC->unlink_identity(
        masterid => $MID, provider => 'google');
    ok($ok, "allowed");
    is($why, undef, "no reason needed");
    is(providers_now(), '', "the link is gone");
}

note("with another provider still linked, there is another way in");
{
    $HAS_PW = 0;
    set_rows('google', 'microsoft');
    my ($ok) = LJ::MasterAccount::OIDC->unlink_identity(
        masterid => $MID, provider => 'google');
    ok($ok, "allowed even with no password");
    is(providers_now(), 'microsoft', "only the named provider was removed");
}

note("unlinking something that is not linked");
{
    $HAS_PW = 1;
    set_rows('google');
    my ($ok, $why) = LJ::MasterAccount::OIDC->unlink_identity(
        masterid => $MID, provider => 'microsoft');
    ok(!$ok, "refused");
    is($why, 'notlinked', "and says why");
    is(providers_now(), 'google', "nothing else was touched");
}

note("bad input is refused, not guessed at");
{
    $HAS_PW = 1;
    set_rows('google');
    ok(!(LJ::MasterAccount::OIDC->unlink_identity(masterid => 0, provider => 'google'))[0],
       "no masterid");
    ok(!(LJ::MasterAccount::OIDC->unlink_identity(masterid => $MID, provider => ''))[0],
       "no provider");
    is(providers_now(), 'google', "still linked");
}

note("off means off");
{
    no warnings 'once','redefine';
    local *LJ::MasterAccount::enabled = sub { 0 };
    $HAS_PW = 1;
    set_rows('google');
    my ($ok, $why) = LJ::MasterAccount::OIDC->unlink_identity(
        masterid => $MID, provider => 'google');
    ok(!$ok, "refused with the feature off");
    is($why, 'disabled', "and says why");
    is(providers_now(), 'google', "nothing deleted");
}
