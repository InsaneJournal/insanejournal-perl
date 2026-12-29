# -*-perl-*-
#
# The TOTP storage layer. Two properties carry the security of the feature and
# neither is visible by reading the code: a tampered secret must fail closed
# (it is key material, so a silent bad-decrypt would be an attacker-chosen HMAC
# key, not a clean miss), and a recovery code must be spendable exactly once.
# The crypto here is real -- the pepper from ljconfig -- but the database is a
# fake, so no real keyring is touched.

use strict;
use Test::More 'no_plan';
use File::Basename ();
use lib (($ENV{LJHOME} || File::Basename::dirname(__FILE__) . '/..') . '/cgi-bin');

require "ljlib.pl";
require "LJ/Auth/TOTP.pm";
require "LJ/MasterAccount.pm";
require "LJ/MasterAccount/TwoFactor.pm";
require "LJ/MasterAccount/Login.pm";

# --- fakes -------------------------------------------------------------------
package FakeDBH;
# destroy_all reads session ids through this; no sessions in these fixtures
sub selectcol_arrayref { return [] }
sub new { bless { rows => [], pw => {} }, shift }   # rows: recovery codes; pw: totp_secret by masterid
sub err { 0 }
sub do {
    my ($self, $sql, undef, @a) = @_;
    if ($sql =~ /INSERT INTO master_password \(masterid, version, password, totp_secret\)/) {
        $self->{pw}{$a[0]} = $a[1]; return 1;
    }
    if ($sql =~ /UPDATE master_password SET totp_secret=NULL/) { delete $self->{pw}{$a[0]}; return 1; }
    if ($sql =~ /DELETE FROM master_totp_recovery_codes/) {
        @{$self->{rows}} = grep { $_->{masterid} != $a[0] } @{$self->{rows}}; return 1;
    }
    if ($sql =~ /INSERT INTO master_totp_recovery_codes/) {
        push @{$self->{rows}}, { masterid=>$a[0], codeid=>$a[1], codehash=>$a[2], status=>'A' }; return 1;
    }
    if ($sql =~ /UPDATE master_totp_recovery_codes SET status='U'/) {
        my ($time,$mid,$cid) = @a;
        my $n=0;
        for my $r (@{$self->{rows}}) {
            next unless $r->{masterid}==$mid && $r->{codeid}==$cid && $r->{status} eq 'A';
            $r->{status}='U'; $n++;
        }
        return $n;
    }
    if ($sql =~ /UPDATE master_account SET twofa_mode/) { return 1; }
    return 1;
}
sub selectrow_array {
    my ($self, $sql, undef, @a) = @_;
    if ($sql =~ /SELECT totp_secret/) { return $self->{pw}{$a[0]}; }
    if ($sql =~ /COUNT\(\*\) FROM master_totp_recovery_codes/) {
        return scalar grep { $_->{masterid}==$a[0] && $_->{status} eq 'A' } @{$self->{rows}};
    }
    return undef;
}
sub selectall_arrayref {
    my ($self, $sql, undef, @a) = @_;
    return [ map { [ $_->{codeid}, $_->{codehash} ] }
             grep { $_->{masterid}==$a[0] && $_->{status} eq 'A' } @{$self->{rows}} ];
}
package main;

my $FAKE = FakeDBH->new;
my %MEMC;
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled       = sub { 1 };
    *LJ::MasterAccount::memcache_prefix = sub { 'ma' };
    *LJ::MasterAccount::clear_acct_cache = sub { };
    *LJ::get_dbh                      = sub { $FAKE };
    *LJ::MemCache::get                = sub { $MEMC{$_[0]} };
    *LJ::MemCache::set                = sub { $MEMC{$_[0]} = $_[1]; 1 };
    *LJ::MasterAccount::Login::log_event = sub { 1 };
    # mode composition is tested in master-2fa-email.t; keep _set_factor
    # off the fake DB's unimplemented load path here.
    *LJ::MasterAccount::TwoFactor::_set_factor = sub { 1 };
}

my $MID = 999999;   # not a real account; the fake DB is all that answers

note("a secret survives a wrap/unwrap round-trip");
{
    my $secret = LJ::Auth::TOTP->new_secret;
    my $wrapped = LJ::MasterAccount::TwoFactor::_wrap_secret($secret);
    is(LJ::MasterAccount::TwoFactor::_unwrap_secret($wrapped), $secret,
       "unwrap returns exactly what was wrapped");
    like($wrapped, qr/\A[0-9a-f]{64}:/, "and it carries a SHA-256 tag up front");
}

note("a tampered secret fails closed -- never a wrong key, never a crash");
{
    my $w = LJ::MasterAccount::TwoFactor::_wrap_secret(LJ::Auth::TOTP->new_secret);
    my ($tag, $enc) = split /:/, $w, 2;

    my $bad_tag = $tag; substr($bad_tag,0,1) = ($tag =~ /^a/ ? 'b' : 'a');
    is(LJ::MasterAccount::TwoFactor::_unwrap_secret("$bad_tag:$enc"), undef,
       "a flipped tag byte is refused before the cipher runs");

    my $bad_enc = $enc; substr($bad_enc,10,1) = ($enc =~ /^.{10}A/ ? 'B' : 'A');
    is(LJ::MasterAccount::TwoFactor::_unwrap_secret("$tag:$bad_enc"), undef,
       "a flipped ciphertext byte fails the tag");

    is(LJ::MasterAccount::TwoFactor::_unwrap_secret("garbage"), undef, "no separator");
    is(LJ::MasterAccount::TwoFactor::_unwrap_secret(""), undef, "empty");
    is(LJ::MasterAccount::TwoFactor::_unwrap_secret(undef), undef, "undef");
}

note("enrolment stores nothing until a real code proves the app has the secret");
{
    my $secret = LJ::Auth::TOTP->new_secret;
    $FAKE->{pw}{$MID} = 'placeholder';   # a password row exists to receive it

    my ($ok, $why) = LJ::MasterAccount::TwoFactor->complete_enrol(
        masterid => $MID, secret => $secret, code => '000000');
    ok(!$ok, "a wrong confirmation code does not enrol");

    my $good = LJ::Auth::TOTP->code_at($secret, time());
    my ($ok2, $codes) = LJ::MasterAccount::TwoFactor->complete_enrol(
        masterid => $MID, secret => $secret, code => $good);
    ok($ok2, "the right code completes enrolment");
    is(scalar(@$codes), 10, "and yields ten recovery codes");
    ok(LJ::MasterAccount::TwoFactor->is_enrolled($MID), "the account now has a secret");
    is(LJ::MasterAccount::TwoFactor::_unwrap_secret($FAKE->{pw}{$MID}), $secret,
       "the stored secret is the enrolled one, wrapped");
}

note("a TOTP code works once per step, then is refused");
{
    %MEMC = ();
    my $secret = LJ::MasterAccount::TwoFactor::_unwrap_secret($FAKE->{pw}{$MID});
    my $now = time();
    my $code = LJ::Auth::TOTP->code_at($secret, $now);

    ok(LJ::MasterAccount::TwoFactor->verify_totp($MID, $code), "a fresh code verifies");
    ok(!LJ::MasterAccount::TwoFactor->verify_totp($MID, $code),
       "the same code, same step, is refused the second time (replay guard)");
    ok(!LJ::MasterAccount::TwoFactor->verify_totp($MID, '000000'), "a wrong code fails");
    ok(!LJ::MasterAccount::TwoFactor->verify_totp($MID, 'abcdef'), "a non-numeric code fails");
}

note("a recovery code is spendable exactly once");
{
    my $codes = LJ::MasterAccount::TwoFactor->regenerate_recovery_codes($MID);
    is(scalar(@$codes), 10, "regenerate yields a fresh ten");
    is(LJ::MasterAccount::TwoFactor->recovery_codes_remaining($MID), 10, "all active");

    my $one = $codes->[3];
    ok(LJ::MasterAccount::TwoFactor->verify_recovery($MID, $one), "a recovery code verifies");
    is(LJ::MasterAccount::TwoFactor->recovery_codes_remaining($MID), 9, "one is now spent");
    ok(!LJ::MasterAccount::TwoFactor->verify_recovery($MID, $one), "the same code cannot be reused");

    # tolerate the display hyphen and spacing
    my $two = $codes->[4];
    (my $messy = $two) =~ s/-//; $messy = uc " $messy ";
    ok(LJ::MasterAccount::TwoFactor->verify_recovery($MID, $messy),
       "hyphen, case and spacing are tolerated");

    ok(!LJ::MasterAccount::TwoFactor->verify_recovery($MID, 'abcde-fghij'), "an invented code fails");
}

note("disable clears everything");
{
    ok(LJ::MasterAccount::TwoFactor->disable($MID), "disable returns true");
    ok(!LJ::MasterAccount::TwoFactor->is_enrolled($MID), "no secret remains");
    is(LJ::MasterAccount::TwoFactor->recovery_codes_remaining($MID), 0, "no recovery codes remain");
}
