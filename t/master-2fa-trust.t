# -*-perl-*-
#
# Remember-this-device. A trusted browser skips the SECOND factor only, only for
# the keyring it was trusted on, only until it expires, and only until 2FA is
# turned off. Each of those bounds is a check here -- a trust that leaked across
# keyrings or outlived a 2FA-off would be a silent bypass.

use strict;
use Test::More 'no_plan';

require "$ENV{LJHOME}/cgi-bin/ljlib.pl";
require "$ENV{LJHOME}/cgi-bin/LJ/MasterAccount.pm";
require "$ENV{LJHOME}/cgi-bin/LJ/MasterAccount/TwoFactor.pm";
require "$ENV{LJHOME}/cgi-bin/LJ/MasterAccount/Login.pm";

package FakeDBH;
# destroy_all reads session ids through this; no sessions in these fixtures
sub selectcol_arrayref { return [] }
sub new { bless { d=>{} }, shift }     # d: tokenhash -> row
sub err { 0 }
sub do {
    my ($self,$sql,undef,@a)=@_;
    if ($sql =~ /INSERT INTO master_trusted_device/) {
        my ($mid,$hash,$tc,$te)=@a; $self->{d}{$hash}={masterid=>$mid,timeexpire=>$te}; return 1;
    }
    if ($sql =~ /UPDATE master_trusted_device SET lastseen/) { return 1; }
    if ($sql =~ /DELETE FROM master_trusted_device/) {
        my ($mid)=@a; my $n=0;
        for my $h (keys %{$self->{d}}) { if ($self->{d}{$h}{masterid}==$mid){delete $self->{d}{$h};$n++;} }
        return $n;
    }
    return 1;
}
sub selectrow_hashref {
    my ($self,$sql,undef,@a)=@_;
    return $self->{d}{$a[0]} if $sql =~ /SELECT masterid, timeexpire FROM master_trusted_device/;
    return undef;
}
sub selectrow_array {
    my ($self,$sql,undef,@a)=@_;
    if ($sql =~ /COUNT\(\*\) FROM master_trusted_device/) {
        my ($mid,$now)=@a;
        return scalar grep { $self->{d}{$_}{masterid}==$mid && $self->{d}{$_}{timeexpire}>$now } keys %{$self->{d}};
    }
    return undef;
}
package FakeR;
sub new { bless { h=>$_[1] }, $_[0] }
sub headers_in { $_[0]->{h} }
package main;

my $FAKE = FakeDBH->new;
my %HDR = ('User-Agent' => 'test');   # Cookie set per-case
my $FIXED = 'a' x 40;
{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled         = sub { 1 };
    *LJ::get_dbh                        = sub { $FAKE };
    *LJ::rand_chars                     = sub { $FIXED };
    *LJ::Session::set_cookie            = sub { 1 };   # no-op; we drive the header directly
    *Apache2::RequestUtil::request      = sub { FakeR->new(\%HDR) };
}

my $MID = 5;

note("an untrusted browser is not trusted");
{
    delete $HDR{'Cookie'};
    ok(!LJ::MasterAccount::TwoFactor->device_trusted($MID), "no cookie -> not trusted");
}

note("a trusted browser round-trips");
{
    ok(LJ::MasterAccount::TwoFactor->trust_device($MID), "trust_device stores a row");
    $HDR{'Cookie'} = "__Host-ijtrust=$FIXED";   # the token the browser now holds
    ok(LJ::MasterAccount::TwoFactor->device_trusted($MID), "the same browser is now trusted");
    is(LJ::MasterAccount::TwoFactor->trusted_device_count($MID), 1, "counted as one device");
}

note("a trust for one keyring never skips another's 2FA");
{
    ok(!LJ::MasterAccount::TwoFactor->device_trusted(999),
       "the same cookie is not trusted for a different keyring");
}

note("an expired trust is refused");
{
    $_->{timeexpire} = time() - 1 for values %{$FAKE->{d}};
    ok(!LJ::MasterAccount::TwoFactor->device_trusted($MID), "expired -> not trusted");
    # restore
    $_->{timeexpire} = time() + 1000 for values %{$FAKE->{d}};
    ok(LJ::MasterAccount::TwoFactor->device_trusted($MID), "live again");
}

note("forgetting devices revokes them");
{
    ok(LJ::MasterAccount::TwoFactor->revoke_all_devices($MID), "revoke_all_devices runs");
    ok(!LJ::MasterAccount::TwoFactor->device_trusted($MID), "the browser is no longer trusted");
    is(LJ::MasterAccount::TwoFactor->trusted_device_count($MID), 0, "none remain");
}

note("turning 2FA off forgets trusted devices");
{
    # re-trust, then disable TOTP -> devices gone (a stale trust must not skip a
    # re-enabled second factor)
    LJ::MasterAccount::TwoFactor->trust_device($MID);
    is(LJ::MasterAccount::TwoFactor->trusted_device_count($MID), 1, "trusted again");
    no warnings 'once','redefine';
    local *LJ::MasterAccount::TwoFactor::_set_factor = sub { 1 };
    local *LJ::MasterAccount::Login::log_event = sub { 1 };
    # disable() also clears totp_secret/recovery via do() -- harmless on the fake
    LJ::MasterAccount::TwoFactor->disable($MID);
    is(LJ::MasterAccount::TwoFactor->trusted_device_count($MID), 0,
       "disabling 2FA revoked the trusted device");
}

note("off means off");
{
    no warnings 'once','redefine';
    local *LJ::MasterAccount::enabled = sub { 0 };
    ok(!LJ::MasterAccount::TwoFactor->device_trusted($MID), "device_trusted refuses");
    ok(!LJ::MasterAccount::TwoFactor->trust_device($MID), "trust_device refuses");
}
