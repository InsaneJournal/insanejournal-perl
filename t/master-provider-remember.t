# -*-perl-*-
#
# A provider sign-in makes a remembered session. There is no "Remember me" box
# on the way through a provider, and a session that lasts only as long as the
# browser's dies within the hour on a phone, which ends browser sessions
# whenever it is put in the background. The choice has to survive the
# second-factor step too, which a provider or passkey sign-in reaches by a
# redirect, so the pending token carries it.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::TwoFactor;
require LJ::MasterAccount::Throttle;
require LJ::MasterAccount::Login;

sub slurp { my $f = shift; local $/; open my $fh, "<", "$repo/$f" or die "$f: $!"; return <$fh>; }

our ($MODE, $TRUSTED, $GOOD, %MC, @FINISHED) = ('N', 0, 1);
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled         = sub { 1 };
    *LJ::MasterAccount::memcache_prefix = sub { 'ma' };
    *LJ::MasterAccount::load            = sub { { masterid => 7, status => 'A', email_status => 'A',
                                                  email => 'k@example.com', twofa_mode => $MODE } };
    *LJ::rand_chars       = sub { 'h' x 32 };
    *LJ::MemCache::get    = sub { $MC{$_[0]} };
    *LJ::MemCache::set    = sub { $MC{$_[0]} = $_[1]; 1 };
    *LJ::MemCache::delete = sub { delete $MC{$_[0]}; 1 };
    *LJ::MasterAccount::Throttle::check          = sub { { locked => 0 } };
    *LJ::MasterAccount::Throttle::record_failure = sub { 1 };
    *LJ::MasterAccount::Login::log_event         = sub { 1 };
    *LJ::MasterAccount::TwoFactor::device_trusted = sub { $TRUSTED };
    *LJ::MasterAccount::TwoFactor::verify_totp    = sub { $GOOD };
    *LJ::MasterAccount::Login::_finish_login = sub {
        my (undef, $masterid, $acct, %args) = @_;
        push @FINISHED, $args{remember} ? 'long' : 'short';
        { ok => 1, session => {} };
    };
}
my $L = 'LJ::MasterAccount::Login';
my $KEY = 'ma:2fapending:' . ('h' x 32);

sub code { my %a = @_; $L->attempt_2fa(pending => 'h' x 32, code => '123456', ip => '1.2.3.4', %a) }

note("no second factor");
{
    local ($MODE, %MC, @FINISHED) = ('N');
    ok($L->establish_oidc(7, provider => 'google', remember => 1)->{ok}, "signed in");
    is_deeply(\@FINISHED, [ 'long' ], "remembered when asked");
    $L->establish_oidc(7, provider => 'google');
    is($FINISHED[-1], 'short', "and only when asked");
}

note("a second factor, reached by redirect");
{
    local ($MODE, %MC, @FINISHED) = ('T');
    my $r = $L->establish_oidc(7, provider => 'google', remember => 1);
    ok($r->{need_2fa}, "the code is asked for");
    is($MC{$KEY}, '7:0:1', "the pending token holds the choice");
    local $GOOD = 0;
    ok(!code()->{ok}, "a wrong code is refused");
    is($MC{$KEY}, '7:1:1', "and the choice survives it");
    local $GOOD = 1;
    ok(code()->{ok}, "the right code, from a form that never saw the choice");
    is_deeply(\@FINISHED, [ 'long' ], "still makes a remembered session");
}
{
    local ($MODE, %MC, @FINISHED) = ('T');
    $L->establish_oidc(7, provider => 'google');
    is($MC{$KEY}, '7:0:0', "not asked for: the token says so");
    code();
    is_deeply(\@FINISHED, [ 'short' ], "and the session is a short one");
    $L->establish_oidc(7, provider => 'google');
    code(remember => 1);
    is($FINISHED[-1], 'long', "ticking the box on the code form still counts");
}
{
    local ($MODE, %MC, @FINISHED) = ('T');
    $MC{$KEY} = '7:0';
    ok(code()->{ok}, "a token minted before the choice was stored still works");
    is_deeply(\@FINISHED, [ 'short' ], "as a short session");
}
{
    local ($MODE, $TRUSTED, %MC, @FINISHED) = ('T', 1);
    $L->establish_oidc(7, provider => 'google', remember => 1);
    is_deeply(\@FINISHED, [ 'long' ], "a trusted browser skips the code and keeps the choice");
}

note("the provider page asks for it");
{
    my $page = slurp("htdocs/keyring/oidc.bml");
    my ($call) = $page =~ /(establish_oidc\(\s*\$existing,.*?\);)/s;
    ok($call, "found the sign-in call");
    like($call // '', qr/remember => 1/, "a provider sign-in is a remembered one");
}
