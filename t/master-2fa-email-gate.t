# -*-perl-*-
#
# At sign-in, an emailed code is a second factor only for a keyring that has
# turned email on. The page shows the "email me a code" control only then, but
# the handlers take whatever is POSTed, so the refusal has to be in the code:
# otherwise a keyring that chose an authenticator can be opened by anyone with
# its password and its mailbox, which is what the authenticator is there to stop.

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

our $MODE = 'T';
our (%MC, $SENT, $FINISHED);
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled         = sub { 1 };
    *LJ::MasterAccount::memcache_prefix = sub { 'ma' };
    *LJ::MasterAccount::load            = sub { { masterid => 7, email_status => 'A',
                                                  email => 'k@example.com', twofa_mode => $MODE } };
    *LJ::MemCache::get    = sub { $MC{$_[0]} };
    *LJ::MemCache::set    = sub { $MC{$_[0]} = $_[1]; 1 };
    *LJ::MemCache::delete = sub { delete $MC{$_[0]}; 1 };
    *LJ::MasterAccount::Throttle::check          = sub { { locked => 0 } };
    *LJ::MasterAccount::Throttle::record_failure = sub { 1 };
    *LJ::MasterAccount::Login::log_event         = sub { 1 };
    *LJ::MasterAccount::Login::_finish_login     = sub { $FINISHED++; { ok => 1, session => {} } };
    # a code that would verify, so only the factor check can refuse it
    *LJ::MasterAccount::TwoFactor::verify_email_code = sub { 1 };
    *LJ::MasterAccount::TwoFactor::verify_totp       = sub { 0 };
    *LJ::MasterAccount::TwoFactor::send_email_code   = sub { $SENT++; (1) };
}

sub pending { $MC{'ma:2fapending:h1'} = '7:0'; return 'h1' }

note("authenticator only");
{
    local $MODE = 'T';
    local ($SENT, $FINISHED) = (0, 0);
    my $r = LJ::MasterAccount::Login->send_2fa_email(pending());
    ok(!$r->{ok}, "a forged 'email me a code' is refused");
    is($SENT, 0, "and nothing is sent");
    $r = LJ::MasterAccount::Login->attempt_2fa(pending => pending(), code => '123456',
                                               method => 'email', ip => '1.2.3.4');
    ok(!$r->{ok}, "an emailed code does not complete the sign-in");
    is($FINISHED, 0, "no session is minted");
    is($r->{error}, 'bad2fa', "it counts as a wrong code");
}

note("email on");
foreach my $mode (qw(E B)) {
    local $MODE = $mode;
    local ($SENT, $FINISHED) = (0, 0);
    ok(LJ::MasterAccount::Login->send_2fa_email(pending())->{ok}, "$mode: a code is sent");
    is($SENT, 1, "$mode: one code");
    my $r = LJ::MasterAccount::Login->attempt_2fa(pending => pending(), code => '123456',
                                                  method => 'email', ip => '1.2.3.4');
    ok($r->{ok}, "$mode: the emailed code completes the sign-in");
    is($FINISHED, 1, "$mode: a session is minted");
}
