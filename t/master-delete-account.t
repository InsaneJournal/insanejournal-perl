# -*-perl-*-
#
# Deleting a keyring.
#
# The journals on it are NOT deleted -- that is the property everything else
# rests on. What must happen is that their links are RELEASED, or an abandoned
# keyring holds the userid for each of them permanently, and that each
# released journal gets the ordinary unlink recovery hold, or deletion becomes
# a way to hand back email password recovery for journals you just linked.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
# Loaded BEFORE the mocks below, not after: delete_account requires these
# inside the function, and a require that runs later reinstalls the real subs
# over the mocks -- which reads as "the code never called them".
require LJ::MasterAccount::TwoFactor;
require LJ::MasterAccount::Session;
require LJ::MasterAccount::Link;
require LJ::MasterAccount::Login;
require LJ::MasterAccount::Passkey;

$LJ::MASTER_UNLINK_HOLD = 7200;

package FakeDBH;
sub new { my ($c,%o)=@_; bless { active=>$o{active}||[], pending=>$o{pending}||[],
                                 sql=>[], holds=>[] }, $c }
sub err { 0 }
sub selectcol_arrayref {
    my ($s,$sql)=@_;
    return [ @{$s->{active}} ]  if $sql =~ /status='A'/;
    return [ @{$s->{pending}} ] if $sql =~ /status='P'/;
    return [];
}
sub selectrow_array { undef }
sub selectrow_hashref { undef }
sub do {
    my ($s,$sql,undef,@a)=@_;
    push @{$s->{sql}}, $sql;
    push @{$s->{holds}}, $a[0] if $sql =~ /INSERT INTO master_recovery_hold/;
    return 1;
}
package main;

our ($FAKE, $ACCT, @REVOKED, @DESTROYED, @CLEARED);
{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::get_dbh                = sub { $FAKE };
    *LJ::MasterAccount::load    = sub { $ACCT };
    *LJ::MasterAccount::clear_acct_cache     = sub { 1 };
    *LJ::MasterAccount::clear_links_cache    = sub { 1 };
    *LJ::MasterAccount::clear_hotlist_cache  = sub { push @CLEARED, 'hotlist'; 1 };
    *LJ::MasterAccount::clear_recovery_cache = sub { 1 };
    *LJ::MasterAccount::TwoFactor::revoke_all_devices = sub { push @REVOKED, $_[1]; 1 };
    *LJ::MasterAccount::Session::destroy_all = sub { push @DESTROYED, $_[1]; 1 };
    *LJ::MasterAccount::Login::log_event = sub { 1 };
}
sub del {
    my %o = @_;
    $FAKE = FakeDBH->new(active => ($o{active} || [11,12]), pending => ($o{pending} || [13]));
    $ACCT = { masterid => 5, status => ($o{status} || 'A'), email => 'k@example.com' };
    @REVOKED = (); @DESTROYED = (); @CLEARED = ();
    return LJ::MasterAccount->delete_account(5);
}
sub ran { my $re = shift; return scalar grep { /$re/ } @{$FAKE->{sql}}; }

note("links are released, so the journals are free to be linked again");
{
    my ($ok, $res) = del();
    ok($ok, "deleted") or diag("why=$res");
    is($res->{released}, 2, "both active links released");
    is($res->{pending}, 1, "and the pending request too");
    ok(ran(qr/DELETE FROM master_link/), "link rows deleted");
}

note("each released journal gets the unlink recovery hold");
{
    # Without this, deletion is 'link the journals, delete the keyring, recover
    # them all by email straight away' -- the pivot the hold exists to close.
    my ($ok) = del();
    is(scalar @{$FAKE->{holds}}, 2, "one hold per released journal");
    is_deeply([sort { $a <=> $b } @{$FAKE->{holds}}], [11,12],
              "for exactly the journals that were released");
}

note("everything that opens the keyring is destroyed");
{
    my ($ok) = del();
    ok(ran(qr/DELETE FROM master_identity/), "provider identities gone");
    ok(ran(qr/DELETE FROM master_passkey/), "passkeys gone -- a key that survived would still open a deleted keyring");
    ok(ran(qr/DELETE FROM master_totp_recovery_codes/), "recovery codes gone");
    ok(ran(qr/DELETE FROM master_2fa_email/), "email 2FA gone");
    ok(ran(qr/totp_secret=NULL/), "authenticator secret cleared");
    ok(ran(qr/DELETE FROM master_hotlist/), "pins gone");
    is(scalar @REVOKED, 1, "trusted browsers revoked");
    is(scalar @DESTROYED, 1, "sessions destroyed");
}

note("the row survives for the audit trail, and frees its address");
{
    my ($ok) = del();
    ok(!ran(qr/DELETE FROM master_account/), "the account row is NOT deleted");
    ok(ran(qr/UPDATE master_account SET status='D'/), "it is marked deleted");
    ok(ran(qr/email=\?/), "and its address is moved aside so it can be reused");
}

note("a keyring with nothing on it still deletes");
{
    my ($ok, $res) = del(active => [], pending => []);
    ok($ok, "deleted");
    is($res->{released}, 0, "nothing to release");
    is(scalar @{$FAKE->{holds}}, 0, "and no holds placed");
}

note("deleting twice is refused rather than repeated");
{
    my ($ok, $why) = del(status => 'D');
    ok(!$ok, "refused");
    is($why, 'alreadygone', "and says why");
}

note("off means off");
{
    no warnings 'once','redefine';
    local *LJ::MasterAccount::enabled = sub { 0 };
    my ($ok, $why) = del();
    ok(!$ok, "refused with the feature off");
    is($why, 'disabled', "and says why");
}

note("caches for things that were deleted are cleared with them");
{
    # The rows go, but a cache that outlives them reads a deleted keyring's
    # state back for the whole TTL -- pins included.
    my ($ok) = del();
    ok((grep { $_ eq 'hotlist' } @CLEARED), "the pin cache is cleared, not left to expire");
}

