# -*-perl-*-
#
# An unconfirmed link request expires.
#
# userid is unique, so a pending row blocks every other keyring from linking
# that journal. Without an expiry, one request that nobody answers or
# withdraws takes a journal out of circulation permanently, which is a denial
# of service anyone can trigger against any journal. The predicate is what
# releases it; the reaper only tidies up.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Link;

$LJ::MASTER_LINK_PENDING_TTL = 24*60*60;
# ljdefaults is not loaded here, and an undef limit makes `0 >= undef` true,
# which reads as a rate-limit refusal for reasons unrelated to this test.
$LJ::MASTER_LINK_MAX_PER_TARGET_DAY = 3;
$LJ::MASTER_LINK_EMAIL_GUARD        = 14*24*60*60;

package FakeU;
sub new { bless { userid=>$_[1] }, $_[0] }
sub userid { $_[0]{userid} }
sub user { "j" . $_[0]{userid} }
sub journaltype { 'P' }
sub is_visible { 1 }
package FakeDBH;
sub new { my ($c,$row)=@_; bless { row=>$row, deleted=>0 }, $c }
sub err { 0 }
sub selectrow_hashref { return $_[0]{row} }
sub selectrow_array { return 0 }
sub do { my ($s,$sql)=@_; if ($sql =~ /DELETE FROM master_link/) { $s->{deleted}++; $s->{row}=undef } 1 }
package main;

our $FAKE;
{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::get_dbh                = sub { $FAKE };
    *LJ::MasterAccount::load    = sub { { masterid=>$_[1], email_status=>'A' } };
    *LJ::MasterAccount::has_identity = sub { 1 };
    *LJ::MasterAccount::Link::last_email_change = sub { undef };
}

sub try_initiate {
    my ($row) = @_;
    $FAKE = FakeDBH->new($row);
    return LJ::MasterAccount::Link->may_initiate(5, FakeU->new(90));
}

note("a fresh pending request still holds the journal");
{
    my ($ok, $why) = try_initiate(
        { masterid => 6, status => 'P', timecreate => time() - 600 });
    ok(!$ok, "another keyring is refused");
    is($why, 'taken', "because it is spoken for");
    is($FAKE->{deleted}, 0, "the row was not removed");
}

note("an expired pending request releases the journal");
{
    my ($ok, $why) = try_initiate(
        { masterid => 6, status => 'P', timecreate => time() - (25*60*60) });
    ok($ok, "another keyring may now initiate") or diag("why=$why");
    is($FAKE->{deleted}, 1, "the stale row was cleared");
}

note("the keyring that abandoned its own request is not stuck either");
{
    my ($ok) = try_initiate(
        { masterid => 5, status => 'P', timecreate => time() - (25*60*60) });
    ok($ok, "it can start again rather than being told 'mine' forever");
}

note("this keyring's own live request is reported as pending, not as linked");
{
    my ($ok, $why) = try_initiate(
        { masterid => 5, status => 'P', timecreate => time() - 600 });
    ok(!$ok, "a second request is refused");
    is($why, 'minepending', "and says it is waiting, since it is not in the journal list yet");
}

note("this keyring's own active link is 'mine'");
{
    my ($ok, $why) = try_initiate(
        { masterid => 5, status => 'A', timecreate => time() - 600 });
    is($why, 'mine', "an active link on the same keyring");
}

note("an ACTIVE link never expires");
{
    my ($ok, $why) = try_initiate(
        { masterid => 6, status => 'A', timecreate => time() - (365*24*60*60) });
    ok(!$ok, "a year-old active link still holds");
    is($why, 'taken', "and is not confused with an abandoned request");
    is($FAKE->{deleted}, 0, "and is never deleted here");
}

note("confirming an aged-out request is refused");
{
    my $src = do { local $/; open my $fh,"<","$repo/cgi-bin/LJ/MasterAccount/Link.pm" or die $!; <$fh> };
    my ($fn) = $src =~ /\nsub confirm \{(.*?)\n\}/s;
    ok($fn, "found confirm");
    like($fn, qr/MASTER_LINK_PENDING_TTL/,
         "confirm applies the same expiry, so a stale mail cannot land late");
}
