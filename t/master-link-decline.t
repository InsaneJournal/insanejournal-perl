# -*-perl-*-
#
# Refusing a link request from the mail.
#
# Expiry alone is not an answer: until a pending request lapses, the userid
# is held and the journal cannot be added to ANY keyring -- including one its
# own owner wants. So the person the journal's mail reaches can say no, which
# is the same standard confirming is held to.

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
my $UID = 90;

package FakeU;
sub new { bless { userid=>$_[1] }, $_[0] }
sub userid { $_[0]{userid} }
sub user { "j" . $_[0]{userid} }
package FakeDBH;
sub new { my ($c,$rows)=@_; bless { rows=>$rows, deleted=>0, sql=>'' }, $c }
sub err { 0 }
sub selectrow_hashref { undef }
sub selectrow_array { undef }
sub do {
    my ($s,$sql)=@_;
    if ($sql =~ /DELETE FROM master_link/) { $s->{sql}=$sql; $s->{deleted}++; return $s->{rows}; }
    return 1;
}
package main;

our ($FAKE, %AA, @USED);
{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::get_dbh                = sub { $FAKE };
    *LJ::load_userid            = sub { FakeU->new($_[0]) };
    *LJ::is_valid_authaction    = sub { my ($id,$c)=@_; my $a=$AA{"$id:$c"}; $a ? {%$a} : undef };
    *LJ::mark_authaction_used   = sub { push @USED, $_[0]; 1 };
    *LJ::MasterAccount::clear_links_cache    = sub { 1 };
    *LJ::MasterAccount::clear_recovery_cache = sub { 1 };
    *LJ::MasterAccount::Login::log_event     = sub { 1 };
}
sub tok { %AA = ("7:abc" => { aaid=>7, userid=>$UID, action=>'keyringdeny',
                              arg1=>$MID, used=>'N' }); }
sub decline { my %o=@_; $FAKE = FakeDBH->new($o{rows} // 1); @USED=();
    return LJ::MasterAccount::Link->decline(
        aaid => ($o{aaid} // 7), authcode => ($o{code} // 'abc')); }

note("a valid token frees the journal");
{
    tok();
    my ($ok, $why) = decline();
    ok($ok, "declined") or diag("why=$why");
    is($FAKE->{deleted}, 1, "the pending row was deleted");
    is(scalar @USED, 1, "the token was spent");
}

note("only a PENDING row is removed -- a confirmed link is the undo link's job");
{
    tok(); decline();
    like($FAKE->{sql}, qr/status='P'/, "the delete is constrained to pending");
    like($FAKE->{sql}, qr/masterid=\?/, "and to the keyring that asked");
}

note("nothing pending is a success, not an error");
{
    tok();
    my ($ok, $why) = decline(rows => 0);
    ok($ok, "still reported as success");
    is($why, 'nothing', "with a reason the page can word differently");
}

note("a confirmation token cannot be used to decline, or the reverse");
{
    tok();
    $AA{"7:abc"}{action} = 'keyringlink';
    my ($ok, $why) = decline();
    ok(!$ok, "the confirm token is refused here");
    is($why, 'badtoken', "and says why");
    is($FAKE->{deleted}, 0, "nothing deleted");
}

note("a spent token cannot be replayed");
{
    tok();
    $AA{"7:abc"}{used} = 'Y';
    my ($ok, $why) = decline();
    ok(!$ok, "refused");
    is($why, 'used', "reported as used");
}

note("garbage is refused");
{
    tok();
    ok(!(decline(code => 'nope'))[0], "wrong authcode");
    ok(!(decline(aaid => 999))[0], "unknown aaid");
}

note("off means off");
{
    no warnings 'once','redefine';
    local *LJ::MasterAccount::enabled = sub { 0 };
    tok();
    my ($ok, $why) = decline();
    ok(!$ok, "refused with the feature off");
    is($why, 'disabled', "and says why");
}

note("the keyring may withdraw its own unanswered request");
{
    # The other half of the same problem: the journal's owner can refuse, and
    # the keyring that asked can take it back. Either way the journal stops
    # being held by a request nobody wants.
    package CancelDBH;
    sub new { my ($c,$rows)=@_; bless { rows=>$rows, sql=>'' }, $c }
    sub err { 0 }
    sub do { my ($s,$sql)=@_; $s->{sql}=$sql; return $s->{rows} }
    sub selectall_arrayref { return [ { userid=>11, timecreate=>1 } ] }
    package main;

    local $FAKE = CancelDBH->new(1);
    my ($ok) = LJ::MasterAccount->cancel_pending_link(5, 11);
    ok($ok, "withdrawn");
    like($FAKE->{sql}, qr/status='P'/,
         "only a pending row -- a confirmed link is unlinking, which holds recovery");
    like($FAKE->{sql}, qr/masterid=\?/, "and only this keyring's own request");

    local $FAKE = CancelDBH->new(0);
    my ($ok2, $why) = LJ::MasterAccount->cancel_pending_link(5, 11);
    ok(!$ok2, "nothing pending is refused rather than reported as done");
    is($why, 'notpending', "and says why");

    local $FAKE = CancelDBH->new(1);
    ok(!(LJ::MasterAccount->cancel_pending_link(5, 0))[0], "no journal: refused");
    ok(!(LJ::MasterAccount->cancel_pending_link(0, 11))[0], "no keyring: refused");
}

note("pending_links reads only this keyring's unanswered requests");
{
    package ListDBH;
    sub new { bless { sql=>'' }, shift }
    sub err { 0 }
    sub selectall_arrayref { my ($s,$sql)=@_; $s->{sql}=$sql; return [] }
    package main;
    local $FAKE = ListDBH->new;
    LJ::MasterAccount->pending_links(5);
    like($FAKE->{sql}, qr/status='P'/, "pending only");
    like($FAKE->{sql}, qr/masterid=\?/, "this keyring only");
}

