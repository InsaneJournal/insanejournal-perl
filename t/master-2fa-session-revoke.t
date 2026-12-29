# -*-perl-*-
#
# Changing a second factor evicts every OTHER signed-in browser on the keyring.
#
# The case this exists for is the one that motivates enrolling in the first
# place: the owner thinks someone else is in the account and turns 2FA on. If
# the intruder's session survives that, enrolling has protected the next login
# and done nothing about the person already inside. The acting session must
# survive, or the owner signs themselves out by making the change.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::TwoFactor;
require LJ::MasterAccount::Session;

package FakeDBH;
sub new { bless {}, shift }
sub err { 0 }
sub do { 1 }
sub selectrow_array { return undef }
sub selectrow_hashref { return undef }
package main;

our @REVOKED;   # [masterid, except] per destroy_all call
my $MID = 11;
my $ACTING = 4242;

{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::get_dbh                = sub { FakeDBH->new };
    *LJ::MemCache::delete       = sub { 1 };
    *LJ::MasterAccount::TwoFactor::_set_factor        = sub { 1 };
    *LJ::MasterAccount::TwoFactor::revoke_all_devices = sub { 1 };
    *LJ::MasterAccount::Login::log_event              = sub { 1 };
    *LJ::MasterAccount::Session::destroy_all = sub {
        my (undef, $masterid, %o) = @_;
        push @REVOKED, [ $masterid, $o{except} ];
        return 1;
    };
}

note("turning TOTP off evicts the other browsers");
{
    @REVOKED = ();
    LJ::MasterAccount::TwoFactor->disable($MID, except => $ACTING);
    is(scalar @REVOKED, 1, "sessions were revoked");
    is($REVOKED[0][0], $MID, "for this keyring");
    is($REVOKED[0][1], $ACTING, "sparing the session doing the disabling");
}

note("turning emailed codes on evicts the other browsers");
{
    @REVOKED = ();
    LJ::MasterAccount::TwoFactor->enable_email($MID, except => $ACTING);
    is(scalar @REVOKED, 1, "sessions were revoked");
    is($REVOKED[0][1], $ACTING, "acting session spared");
}

note("turning emailed codes off evicts the other browsers");
{
    @REVOKED = ();
    LJ::MasterAccount::TwoFactor->disable_email($MID, except => $ACTING);
    is(scalar @REVOKED, 1, "sessions were revoked");
    is($REVOKED[0][1], $ACTING, "acting session spared");
}

note("no acting session given: everything goes, nothing is silently spared");
{
    @REVOKED = ();
    LJ::MasterAccount::TwoFactor->disable($MID);
    is(scalar @REVOKED, 1, "still revokes");
    is($REVOKED[0][1], undef, "with no exception, so every session is destroyed");
}

note("the four mutators all carry the rule, so none can be missed later");
{
    my $src = do {
        local $/;
        open my $fh, "<", "$repo/cgi-bin/LJ/MasterAccount/TwoFactor.pm" or die $!;
        <$fh>;
    };
    foreach my $sub (qw(complete_enrol disable enable_email disable_email)) {
        my ($body) = $src =~ /\nsub \Q$sub\E\b(.*?)\n\}/s;
        ok($body && $body =~ /_revoke_other_sessions/,
           "$sub revokes other sessions");
    }
}
