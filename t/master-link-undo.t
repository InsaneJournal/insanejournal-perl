# -*-perl-*-
#
# The undo link in the link-confirmation mail.
#
# That mail also reaches every address the journal ever validated, so holding
# the link proves nothing about who owns the journal now; it needs the journal's
# password as well as the token. No keyring session is needed. The bindings are
# what keep it from being a general unlink button: the token is for one
# journal, one keyring, and one use.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Link;

my $MID = 5;
my $OTHER_MID = 6;
my $UID = 90;

package FakeU;
sub new { my ($c,$id)=@_; bless { userid=>$id }, $c }
sub userid { $_[0]{userid} }
sub user { "j" . $_[0]{userid} }
package FakeDBH;
sub new { bless { link => { masterid => 5, status => 'A' }, deleted => 0 }, shift }
sub err { 0 }
sub selectrow_hashref { return $_[0]{link} }
sub selectrow_array { return 0 }
sub do {
    my ($s,$sql)=@_;
    $s->{deleted}++ if $sql =~ /DELETE FROM master_link/;
    return 1;
}
package main;

our ($FAKE, %AA, @USED);
{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::get_dbh                = sub { $FAKE };
    *LJ::auth_okay              = sub { defined $_[1] && $_[1] eq 'hunter2' };
    *LJ::is_valid_authaction    = sub { my ($id,$code)=@_;
        my $a = $AA{"$id:$code"}; return $a ? { %$a } : undef; };
    *LJ::mark_authaction_used   = sub { push @USED, $_[0]; 1 };
    *LJ::MasterAccount::clear_links_cache    = sub { 1 };
    *LJ::MasterAccount::clear_recovery_cache = sub { 1 };
    *LJ::MasterAccount::clear_hotlist_cache  = sub { 1 };
    *LJ::MasterAccount::Login::log_event     = sub { 1 };
    *LJ::MasterAccount::Link::send_notice    = sub { 1 };
    *LJ::MasterAccount::Link::place_hold     = sub { 1 };
}

sub good_token {
    %AA = ("77:abc" => { aaid=>77, userid=>$UID, action=>'keyringunlink',
                         arg1=>$MID, used=>'N' });
}
sub undo {
    my %o = @_;
    $FAKE = FakeDBH->new; @USED = ();
    return LJ::MasterAccount::Link->unlink_journal(
        u => FakeU->new($UID), route => 'undo',
        aaid => ($o{aaid} // 77), authcode => ($o{code} // 'abc'),
        password => (exists $o{password} ? $o{password} : 'hunter2'));
}

note("a valid token removes the link and is spent");
{
    good_token();
    my ($ok, $why) = undo();
    ok($ok, "unlinked") or diag("why=$why");
    is($FAKE->{deleted}, 1, "the link row was deleted");
    is(scalar @USED, 1, "the token was marked used");
}

note("a valid token without the journal's password does nothing");
{
    # An old mailbox receives the same mail as the current one.
    good_token();
    my ($ok, $why) = undo(password => undef);
    ok(!$ok, "refused with no password");
    is($why, 'badpassword', "and says why");
    is($FAKE->{deleted}, 0, "nothing deleted");
    is(scalar @USED, 0, "the token is not spent by a refused attempt");

    good_token();
    ($ok, $why) = undo(password => 'wrong');
    ok(!$ok, "refused with a wrong password");
    is($why, 'badpassword', "and says why");
    is($FAKE->{deleted}, 0, "nothing deleted");
    is(scalar @USED, 0, "token still unspent, so the owner can retry");
}

note("a token is bound to one journal and one keyring");
{
    good_token();
    $AA{"77:abc"}{userid} = 91;          # token for a different journal
    my ($ok, $why) = undo();
    ok(!$ok, "refused when the token names another journal");
    is($why, 'badtoken', "and says why");
    is($FAKE->{deleted}, 0, "nothing deleted");

    good_token();
    $AA{"77:abc"}{arg1} = $OTHER_MID;    # token for a different keyring
    my ($ok2, $why2) = undo();
    ok(!$ok2, "refused when the token names another keyring");
    is($FAKE->{deleted}, 0, "nothing deleted");
}

note("a spent token cannot be replayed");
{
    good_token();
    $AA{"77:abc"}{used} = 'Y';
    my ($ok, $why) = undo();
    ok(!$ok, "refused");
    is($why, 'used', "reported as already used, not as invalid");
    is($FAKE->{deleted}, 0, "nothing deleted");
}

note("the wrong kind of token is not accepted");
{
    good_token();
    $AA{"77:abc"}{action} = 'keyringlink';   # the CONFIRM token
    my ($ok, $why) = undo();
    ok(!$ok, "a confirmation token cannot be used to undo");
    is($why, 'badtoken', "and says why");
}

note("garbage is refused");
{
    good_token();
    my ($ok, $why) = undo(code => 'wrong');
    ok(!$ok, "bad authcode");
    ($ok, $why) = undo(aaid => 999);
    ok(!$ok, "unknown aaid");
}

note("the undo link stops working when the cooling-off window closes");
{
    # Nothing enforced this: authactions carry no expiry, is_valid_authaction
    # checks no date, and nothing reaps the table -- so the token was good
    # forever while the mail told its recipient it was not. Anyone holding an
    # address the journal used years ago could sit on one and unlink at will.
    good_token();
    $FAKE = FakeDBH->new; @USED = ();
    $FAKE->{link} = { masterid => $MID, status => 'A',
                      timelockout => time() - 1 };     # window closed
    my ($ok, $why) = LJ::MasterAccount::Link->unlink_journal(
        u => FakeU->new($UID), route => 'undo', aaid => 77, authcode => 'abc',
        password => 'hunter2');
    ok(!$ok, "refused once the window has closed");
    is($why, 'expired', "and says so rather than failing as a bad token");
    is($FAKE->{deleted}, 0, "the link is untouched");

    good_token();
    $FAKE = FakeDBH->new; @USED = ();
    $FAKE->{link} = { masterid => $MID, status => 'A',
                      timelockout => time() + 3600 };  # still open
    my ($ok2) = LJ::MasterAccount::Link->unlink_journal(
        u => FakeU->new($UID), route => 'undo', aaid => 77, authcode => 'abc',
        password => 'hunter2');
    ok($ok2, "and still works while the window is open");
}


note("the keyring owner may remove a journal, but only from their own keyring");
{
    # The dashboard's own route: no token, no journal password -- the keyring
    # session is the standing, and the page behind it adds the step-up. What
    # the module must hold is that the link belongs to the keyring asking.
    $FAKE = FakeDBH->new;
    $FAKE->{link} = { masterid => $MID, status => 'A', timelockout => time() + 3600 };
    my ($ok, $why) = LJ::MasterAccount::Link->unlink_journal(
        u => FakeU->new($UID), route => 'keyring', masterid => $MID);
    ok($ok, "the owning keyring removes it") or diag($why);
    is($FAKE->{deleted}, 1, "and the link row is gone");

    $FAKE = FakeDBH->new;
    $FAKE->{link} = { masterid => $MID, status => 'A' };
    ($ok, $why) = LJ::MasterAccount::Link->unlink_journal(
        u => FakeU->new($UID), route => 'keyring', masterid => $MID + 1);
    ok(!$ok, "another keyring cannot"); is($why, 'notyours', "it is not theirs");
    is($FAKE->{deleted}, 0, "and nothing is removed");

    ($ok, $why) = LJ::MasterAccount::Link->unlink_journal(
        u => FakeU->new($UID), route => 'keyring');
    ok(!$ok, "no keyring named: refused"); is($why, 'notyours', "rather than assumed");
}
