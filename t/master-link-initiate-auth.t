# -*-perl-*-
#
# The journal's password is proven BEFORE anything is written or sent.
#
# Checked only at confirmation, typing a username would be enough to write a
# row that holds that journal for a day and to put mail in its mailbox -- by
# anyone, with no credential. The two proofs are the same either way
# (password, then mailbox); checking the password first is what limits what a
# stranger can set in motion.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Link;
require LJ::MasterAccount::Login;

package FakeU;
sub new { bless { userid=>$_[1] }, $_[0] }
sub userid { $_[0]{userid} }
sub user { "j" . $_[0]{userid} }
sub email_raw { 'current@example.com' }
package FakeDBH;
sub new { bless { wrote=>0, hist=>[ 'old1@example.com', 'old2@example.com' ] }, shift }
sub err { 0 }
sub do { my ($s,$sql)=@_; $s->{wrote}++ if $sql =~ /INSERT INTO master_link/; 1 }
sub selectrow_hashref { undef }
sub selectrow_array { 0 }
sub selectcol_arrayref { my $s=shift; return [ @{$s->{hist}} ] }
package main;

our ($FAKE, $AUTH_OK, @SENT);
{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::get_dbh                = sub { $FAKE };
    *LJ::get_db_reader          = sub { $FAKE };
    *LJ::auth_okay              = sub { $AUTH_OK };
    *LJ::register_authaction    = sub { { aaid=>1, authcode=>'c' } };
    *LJ::MasterAccount::Link::may_initiate = sub { (1) };
    *LJ::MasterAccount::load    = sub { { masterid=>5, email=>'k@example.com' } };
    *LJ::MasterAccount::Login::log_event = sub { 1 };
    *LJ::MasterAccount::Link::send_notice = sub {
        my (undef, $mid, $u, $event, $vars, %opts) = @_;
        push @SENT, { event => $event, current_only => ($opts{current_only} ? 1 : 0) };
        return 1;
    };
}
sub go { my $pw = shift; $FAKE = FakeDBH->new; @SENT = ();
         return LJ::MasterAccount::Link->initiate(5, FakeU->new(90), $pw); }

note("a wrong password writes nothing and sends nothing");
{
    $AUTH_OK = 0;
    my ($ok, $why) = go('wrong');
    ok(!$ok, "refused");
    is($why, 'badpassword', "and says why");
    is($FAKE->{wrote}, 0, "no row was written -- the journal is not locked");
    is(scalar @SENT, 0, "and no mail was sent to anyone");
}

note("the journal's state is consulted only after the password proves ownership");
{
    # Before the password, every existing journal answers the same way, so
    # whether one is on a keyring or has refused requests cannot be read off
    # this form by typing its name.
    no warnings 'redefine';
    local *LJ::MasterAccount::Link::may_initiate = sub { (0, 'taken') };
    $AUTH_OK = 0;
    my ($ok, $why) = go('wrong');
    ok(!$ok, "refused");
    is($why, 'badpassword', "with the wrong password the state stays hidden");
    $AUTH_OK = 1;
    ($ok, $why) = go('right');
    ok(!$ok, "still refused");
    is($why, 'taken', "with the right password the owner is told what is in the way");
    is($FAKE->{wrote}, 0, "and nothing was written either way");
}

note("the right password proceeds");
{
    $AUTH_OK = 1;
    my ($ok) = go('right');
    ok($ok, "accepted");
    is($FAKE->{wrote}, 1, "the pending row exists");
    is(scalar @SENT, 1, "and one notice was sent");
}

note("the first notice goes to the current address only");
{
    # Mailing every address a journal ever validated hands a stranger a way to
    # reach a mailbox the owner deliberately left -- and gives that holder the
    # confirm, decline and undo tokens, which is a veto over the owner's own
    # journal.
    $AUTH_OK = 1;
    go('right');
    is($SENT[0]{event}, 'link_start', "it is the request notice");
    is($SENT[0]{current_only}, 1, "and it is narrowed to the current address");
}

note("the wide fan-out survives where it is the theft defence");
{
    # confirm and unlink both required the password, and warning every address
    # is the point there -- so they must NOT be narrowed.
    my $src = do { local $/; open my $fh,"<","$repo/cgi-bin/LJ/MasterAccount/Link.pm" or die $!; <$fh> };
    for my $ev (qw(link_confirm link_instant)) {
        my ($call) = $src =~ /(send_notice\(\s*\$masterid, \$u, '\Q$ev\E'[^;]*;)/s;
        ok($call, "found the $ev notice");
        unlike($call, qr/current_only/, "$ev still reaches every recoverable address");
    }
    # unlink fans out too, except by support, whose notices are deliberately
    # quiet
    my ($call) = $src =~ /(send_notice\(\s*\$masterid, \$u, 'unlink'[^;]*;)/s;
    ok($call, "found the unlink notice");
    like($call, qr/current_only => \(\$route eq 'support' \? 1 : 0\)/, "unlink narrows only on the support route");
}

note("notify_addresses narrows only when asked");
{
    $FAKE = FakeDBH->new;
    my $all = LJ::MasterAccount::Link->notify_addresses(FakeU->new(90));
    is(scalar @$all, 3, "by default: current plus both historical");
    my $one = LJ::MasterAccount::Link->notify_addresses(FakeU->new(90), current_only => 1);
    is(scalar @$one, 1, "narrowed: just the current address");
    is($one->[0]{source}, 'C', "and it is the current one");
}

note("a journal with no address is refused AFTER the password proves ownership");
{
    # nowhere to send the confirmation, so the request would sit pending until
    # it lapsed with nothing to click; said specifically because the password
    # has just been proven, which makes it help rather than an oracle
    package NoMailU; our @ISA = ('FakeU'); sub email_raw { undef }
    package main;
    $AUTH_OK = 1; $FAKE = FakeDBH->new; @SENT = ();
    my ($ok, $why) = LJ::MasterAccount::Link->initiate(5, NoMailU->new(91), 'right');
    ok(!$ok, "refused");
    is($why, 'noemail', "with the specific reason");
    is($FAKE->{wrote}, 0, "no row was written to sit pending");
    is(scalar @SENT, 0, "and nothing was sent to nobody");

    $AUTH_OK = 0; $FAKE = FakeDBH->new;
    ($ok, $why) = LJ::MasterAccount::Link->initiate(5, NoMailU->new(91), 'wrong');
    is($why, 'badpassword', "a wrong password never learns the journal has no address");
}

