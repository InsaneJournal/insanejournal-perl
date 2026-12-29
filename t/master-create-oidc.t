# -*-perl-*-
#
# Creating a keyring from a provider, with no password.
#
# The rule that makes this safe is narrow: a keyring may skip the password ONLY
# when an external identity is attached in the same act. Either one is a way
# in; neither is an account nobody can open.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::OIDC;

package FakeDBH;
sub new { bless { rows => 0, pw => 0 }, shift }
sub err { 0 }
sub do { my ($s,$sql)=@_; $s->{rows}++ if $sql =~ /INSERT INTO master_account/; 1 }
sub selectrow_array { return undef }
sub selectrow_hashref { return undef }
package main;

our $FAKE;
our @CREATED;
{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::get_dbh                = sub { $FAKE };
    *LJ::MasterAccount::set_password = sub { push @CREATED, 'pw'; 1 };
    *LJ::MasterAccount::load    = sub { { masterid => 42 } };
}
sub mk {
    my %o = @_;
    $FAKE = FakeDBH->new; @CREATED = ();
    $FAKE->{mysql_insertid} = 42;
    return LJ::MasterAccount->create(%o);
}

note("a password alone is still enough");
{
    my $a = mk(email => 'a@example.com', password => 'longenough');
    ok($a, "created");
    is(scalar @CREATED, 1, "and a password was set");
}

note("a provider identity alone is enough");
{
    my $a = mk(email => 'b@example.com', with_identity => 1);
    ok($a, "created with no password");
    is(scalar @CREATED, 0, "and no password was set");
}

note("neither is refused -- that keyring could never be opened");
{
    my $a = mk(email => 'c@example.com');
    ok(!$a, "refused");
    is($FAKE->{rows}, 0, "and nothing was written");
}

note("an empty password is not a password");
{
    my $a = mk(email => 'd@example.com', password => '');
    ok(!$a, "refused");
}

note("the email is still required either way");
{
    ok(!mk(with_identity => 1), "no email, identity only: refused");
    ok(!mk(email => 'nope', with_identity => 1), "not an address: refused");
}

note("whose email claim is worth anything");
{
    # Google and Apple verify the addresses they assert. Microsoft's common
    # endpoint is multi-tenant: anyone can stand up a tenant and assert any
    # address, so a claim from there is not evidence of ownership and must not
    # be used to tell a stranger that an address has a keyring here.
    ok(LJ::MasterAccount::OIDC->email_claim_trusted('google', 1), "google, verified");
    ok(!LJ::MasterAccount::OIDC->email_claim_trusted('google', 0), "google, unverified");
    ok(LJ::MasterAccount::OIDC->email_claim_trusted('apple', 1), "apple, verified");
    ok(!LJ::MasterAccount::OIDC->email_claim_trusted('microsoft', 1),
       "microsoft is refused even when it says verified");
    ok(!LJ::MasterAccount::OIDC->email_claim_trusted('', 1), "no provider");
    ok(!LJ::MasterAccount::OIDC->email_claim_trusted('somethingelse', 1),
       "an unknown provider is not trusted by default");
}

note("step-up on a keyring with no password is a fresh provider sign-in");
{
    no warnings 'once','redefine';
    local *LJ::MasterAccount::TwoFactor::has_any_factor = sub { 0 };
    local *LJ::MasterAccount::has_password = sub { 0 };
    local *LJ::MasterAccount::has_identity = sub { 1 };
    is(LJ::MasterAccount->stepup_method(42), 'oidc',
       "no password, no 2FA, but a provider: re-sign-in");

    local *LJ::MasterAccount::has_identity = sub { 0 };
    is(LJ::MasterAccount->stepup_method(42), 'none',
       "nothing at all: still none");

    local *LJ::MasterAccount::has_password = sub { 1 };
    is(LJ::MasterAccount->stepup_method(42), 'password',
       "a password outranks a provider round-trip");

    local *LJ::MasterAccount::TwoFactor::has_any_factor = sub { 1 };
    is(LJ::MasterAccount->stepup_method(42), 'code',
       "a second factor outranks both");
}
