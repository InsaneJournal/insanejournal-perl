# -*-perl-*-
#
# Email second-factor codes. The properties that matter and are not visible by
# reading: a code is single-use and time-bound, the send rate is capped, and
# the four-valued twofa_mode composes correctly as two independent factors so
# turning one on or off never silently clears the other. Real bcrypt (so the
# hash-at-rest is exercised), fake database, and a pinned CSPRNG so the code is
# known to the test.

use strict;
use Test::More 'no_plan';

require "$ENV{LJHOME}/cgi-bin/ljlib.pl";
require "$ENV{LJHOME}/cgi-bin/ljlang.pl";  # load before mocking ml, or send_email_code's own require reinstalls the real one
require "$ENV{LJHOME}/cgi-bin/LJ/MasterAccount.pm";
require "$ENV{LJHOME}/cgi-bin/LJ/MasterAccount/TwoFactor.pm";
require "$ENV{LJHOME}/cgi-bin/LJ/MasterAccount/Login.pm";
require "$ENV{LJHOME}/cgi-bin/LJ/Auth/Password.pm";

package FakeDBH;
# destroy_all reads session ids through this; no sessions in these fixtures
sub selectcol_arrayref { return [] }
sub new { bless { e => {} }, shift }
sub err { 0 }
sub do {
    my ($self,$sql,undef,@a)=@_;
    if ($sql =~ /INSERT INTO master_2fa_email/) {
        $self->{e}{$a[0]} = { codehash=>$a[1], codeexp=>$a[2], sendcount=>$a[3], windowstart=>$a[4] };
    } elsif ($sql =~ /UPDATE master_2fa_email SET codehash=NULL/) {
        if (my $r=$self->{e}{$a[0]}) { $r->{codehash}=undef; $r->{codeexp}=undef; }
    } elsif ($sql =~ /DELETE FROM master_2fa_email/) {
        delete $self->{e}{$a[0]};
    }
    return 1;
}
sub selectrow_hashref {
    my ($self,$sql,undef,@a)=@_;
    my $r = $self->{e}{$a[0]} or return undef;
    return { sendcount=>$r->{sendcount}, windowstart=>$r->{windowstart} } if $sql =~ /SELECT sendcount/;
    return { codehash=>$r->{codehash}, codeexp=>$r->{codeexp} } if $sql =~ /SELECT codehash/;
    return undef;
}
package main;

my $FAKE = FakeDBH->new;
my %MEMC;
my $MODE = 'N';
my @SENT;
{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled         = sub { 1 };
    *LJ::MasterAccount::memcache_prefix = sub { 'ma' };
    *LJ::MasterAccount::load            = sub { { masterid=>5, email=>'me@example.com',
                                                  email_status=>'A', twofa_mode=>$MODE } };
    *LJ::MasterAccount::TwoFactor::set_mode = sub { $MODE = $_[2]; 1 };
    *LJ::get_dbh      = sub { $FAKE };
    *LJ::MemCache::get    = sub { $MEMC{$_[0]} };
    *LJ::MemCache::set    = sub { $MEMC{$_[0]}=$_[1]; 1 };
    *LJ::MemCache::delete = sub { delete $MEMC{$_[0]}; 1 };
    *LJ::send_mail    = sub { push @SENT, $_[0]; 1 };
    *LJ::Lang::ml     = sub { "nonempty" };
    *Math::Random::Secure::irand = sub { 123 };   # => code "000123"
    *LJ::MasterAccount::Login::log_event = sub { 1 };
}

my $MID = 5;
my $CODE = '000123';

note("the factor flags compose the four modes");
{
    is(LJ::MasterAccount::TwoFactor::_flags_mode(0,0),'N','neither');
    is(LJ::MasterAccount::TwoFactor::_flags_mode(1,0),'T','totp only');
    is(LJ::MasterAccount::TwoFactor::_flags_mode(0,1),'E','email only');
    is(LJ::MasterAccount::TwoFactor::_flags_mode(1,1),'B','both');
    is_deeply([LJ::MasterAccount::TwoFactor::_factor_flags('B')],[1,1],'B is both on');
    is_deeply([LJ::MasterAccount::TwoFactor::_factor_flags('E')],[0,1],'E is email only');
}

note("enabling email composes with TOTP rather than replacing it");
{
    $MODE='N'; LJ::MasterAccount::TwoFactor->enable_email($MID);  is($MODE,'E','N -> E');
    $MODE='T'; LJ::MasterAccount::TwoFactor->enable_email($MID);  is($MODE,'B','T -> B (TOTP kept)');
    $MODE='B'; LJ::MasterAccount::TwoFactor->disable_email($MID); is($MODE,'T','B -> T (TOTP kept)');
    $MODE='E'; LJ::MasterAccount::TwoFactor->disable_email($MID); is($MODE,'N','E -> N');
}

note("a sent code verifies once, then never again");
{
    %MEMC=(); $FAKE->{e}={}; @SENT=();
    my ($ok) = LJ::MasterAccount::TwoFactor->send_email_code($MID);
    ok($ok, "a code is sent");
    is(scalar(@SENT), 1, "one mail went out");
    ok(!LJ::MasterAccount::TwoFactor->verify_email_code($MID,'999999'), "a wrong code fails");
    ok( LJ::MasterAccount::TwoFactor->verify_email_code($MID,$CODE), "the right code verifies");
    ok(!LJ::MasterAccount::TwoFactor->verify_email_code($MID,$CODE), "and cannot be reused");
}

note("a code past its expiry is refused");
{
    %MEMC=(); $FAKE->{e}={}; @SENT=();
    LJ::MasterAccount::TwoFactor->send_email_code($MID);
    # expire it in both stores
    $FAKE->{e}{$MID}{codeexp} = time() - 1;
    $MEMC{"ma:2faemail:$MID"} = (time()-1) . ":" . $FAKE->{e}{$MID}{codehash};
    ok(!LJ::MasterAccount::TwoFactor->verify_email_code($MID,$CODE), "expired code is refused");
}

note("verify falls back to the database when memcached is empty");
{
    %MEMC=(); $FAKE->{e}={}; @SENT=();
    LJ::MasterAccount::TwoFactor->send_email_code($MID);
    %MEMC=();   # simulate a flush
    ok(LJ::MasterAccount::TwoFactor->verify_email_code($MID,$CODE),
       "a valid code still verifies from the durable row after a flush");
}

note("the send rate is capped per window");
{
    %MEMC=(); $FAKE->{e}={}; @SENT=();
    my $n = 0;
    for (1..10) { my ($ok,$why) = LJ::MasterAccount::TwoFactor->send_email_code($MID); $n++ if $ok; }
    is($n, $LJ::MASTER_2FA_EMAIL_SEND_MAX, "no more than the per-window maximum are sent");
    my ($ok,$why) = LJ::MasterAccount::TwoFactor->send_email_code($MID);
    is($why, 'ratelimited', "further sends are refused as rate-limited");
}

note("no confirmed address, no code");
{
    no warnings 'once','redefine';
    local *LJ::MasterAccount::load = sub { { masterid=>5, email=>'me@example.com',
                                             email_status=>'N', twofa_mode=>'N' } };
    $FAKE->{e}={};
    my ($ok,$why) = LJ::MasterAccount::TwoFactor->send_email_code($MID);
    ok(!$ok, "an unconfirmed keyring address cannot be sent to");
    is($why, 'noemail', "and says why");
}
