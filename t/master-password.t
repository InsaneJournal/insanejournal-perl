# -*-perl-*-
#
# Giving a keyring's password up.
#
# The rule is the one every credential removal shares: never remove the last
# way in. Beyond that, what matters is what stays: the master_password row is
# emptied rather than deleted, because the TOTP secret rides on it and an
# authenticator is still worth having for a provider sign-in or a
# presence-only passkey, both of which go through the second-factor gate. And
# every other browser is signed out, since "someone else may know it" is a
# common reason to go passwordless.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/..";
}) }
use lib "$repo/cgi-bin";
# All loaded before anything is mocked: a require that runs later, from
# inside the code under test, would reinstall the real subs over the mocks.
require LJ::MasterAccount;
require LJ::MasterAccount::Session;
require LJ::MasterAccount::Login;
require LJ::MasterAccount::OIDC;
require LJ::MasterAccount::Passkey;
require LJ::MasterAccount::TwoFactor;

package FakeDBH;
sub new { bless { pw => $_[1], sql => [] }, $_[0] }   # pw: the stored password, '' or undef for no row
sub err { 0 }
sub selectrow_array {
    my ($s, $sql, undef, @a) = @_;
    push @{ $s->{sql} }, $sql;
    if ($sql =~ /SELECT 1 FROM master_password/) {
        return undef unless defined $s->{pw};
        # the query must exclude an emptied row on its own; the fixture only
        # answers what a real row would
        return ($sql =~ /password <> ''/) ? (length $s->{pw} ? 1 : undef) : 1;
    }
    return undef;
}
sub do {
    my ($s, $sql, undef, @a) = @_;
    push @{ $s->{sql} }, $sql;
    if ($sql =~ /UPDATE master_password SET password=''/) { $s->{pw} = '' if defined $s->{pw}; return 1 }
    return 1;
}
package main;

our ($FAKE, $IDENTITIES, $PASSKEYS, @DESTROYED, @LOGGED);
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled        = sub { 1 };
    *LJ::get_dbh                       = sub { $FAKE };
    *LJ::MasterAccount::OIDC::identities_for = sub { [ (1) x $IDENTITIES ] };
    *LJ::MasterAccount::Passkey::count = sub { $PASSKEYS };
    *LJ::MasterAccount::Session::destroy_all = sub { my (undef, $mid, %o) = @_; push @DESTROYED, [ $mid, $o{except} ]; 1 };
    *LJ::MasterAccount::Login::log_event = sub { my (undef, %e) = @_; push @LOGGED, $e{action}; 1 };
}
my $M = 9;

note("has_password tells an emptied row from a set one");
{
    $FAKE = FakeDBH->new('hash');  ok( LJ::MasterAccount->has_password($M), "a stored hash is a password");
    $FAKE = FakeDBH->new('');      ok(!LJ::MasterAccount->has_password($M), "an emptied row is not");
    $FAKE = FakeDBH->new(undef);   ok(!LJ::MasterAccount->has_password($M), "no row is not");
    like($FAKE->{sql}[0], qr/password <> ''/, "and the exclusion is in the query, not the caller");
}

note("the password cannot be removed while it is the only way in");
{
    $FAKE = FakeDBH->new('hash'); ($IDENTITIES, $PASSKEYS) = (0, 0); @DESTROYED = ();
    my ($ok, $why) = LJ::MasterAccount->remove_password($M, except => 5);
    ok(!$ok, "refused"); is($why, 'lastway', "as the last way in");
    is($FAKE->{pw}, 'hash', "and nothing changed");
    is(scalar @DESTROYED, 0, "no session was touched");
}

note("with a passkey or a provider it can, and the row is emptied, not deleted");
{
    for my $case ([1, 0, "a provider"], [0, 1, "a passkey"], [2, 3, "several"]) {
        ($IDENTITIES, $PASSKEYS) = @$case[0, 1];
        $FAKE = FakeDBH->new('hash'); @DESTROYED = (); @LOGGED = ();
        my ($ok, $why) = LJ::MasterAccount->remove_password($M, except => 5);
        ok($ok, "removed with $case->[2]") or diag($why);
        is($FAKE->{pw}, '', "the row is emptied");
        ok(!(grep { /DELETE FROM master_password/ } @{ $FAKE->{sql} }), "and never deleted -- the TOTP secret lives on it");
        ok(!LJ::MasterAccount->has_password($M), "so there is no password now");
        is_deeply(\@DESTROYED, [[ $M, 5 ]], "every other session is signed out, this one kept");
        is_deeply(\@LOGGED, ['password_remove'], "and it is logged");
    }
}

note("a keyring with no password has nothing to remove");
{
    $FAKE = FakeDBH->new(''); ($IDENTITIES, $PASSKEYS) = (1, 1);
    my ($ok, $why) = LJ::MasterAccount->remove_password($M);
    ok(!$ok, "refused"); is($why, 'nopassword', "there is none");
}

note("ways_in counts an emptied password as no way in");
{
    $FAKE = FakeDBH->new(''); ($IDENTITIES, $PASSKEYS) = (1, 0);
    is(LJ::MasterAccount->ways_in($M), 1, "the provider alone");
    $FAKE = FakeDBH->new('hash');
    is(LJ::MasterAccount->ways_in($M), 2, "the provider and the password");
}

note("TOTP enrolment creates the row for a keyring that never had a password");
{
    # the enrolment write must not depend on a master_password row existing
    my $src = do { local $/; open my $fh, "<", "$repo/cgi-bin/LJ/MasterAccount/TwoFactor.pm" or die $!; <$fh> };
    my ($fn) = $src =~ /\nsub complete_enrol \{(.*?)\n\}/s;
    like($fn, qr/INSERT INTO master_password \(masterid, version, password, totp_secret\)/,
         "the secret is written by an INSERT that creates the row if needed");
    like($fn, qr/ON DUPLICATE KEY UPDATE totp_secret=VALUES\(totp_secret\)/,
         "and updates only the secret when the row exists");
    unlike($fn, qr/return \(0, 'nopassword'\)/, "a passwordless keyring is not refused an authenticator");
}

1;
