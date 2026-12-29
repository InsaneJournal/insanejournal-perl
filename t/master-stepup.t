# -*-perl-*-
#
# The step-up a sensitive action demands depends on how the keyring can prove
# itself: a passkey if one is registered, else a second-factor code if one is
# enrolled, else the password, else a fresh provider sign-in, else nothing.
# Getting the selection wrong is a real failure in both directions -- too weak
# lets a walked-away session act, too strong locks a legitimate holder out --
# so it is pinned here.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
# Everything that gets mocked below is loaded first: a require that runs
# later, from inside the verifier, would reinstall the real subs over the mocks.
require LJ::MasterAccount;
require LJ::MasterAccount::TwoFactor;
require LJ::MasterAccount::Passkey;
require LJ::MasterAccount::Throttle;
require LJ::MasterAccount::Login;
require LJ::MasterAccount::OIDC;

our ($ENROLLED, $HAS_PW, $HAS_ID, $PASSKEYS, $PK_MARK, %PW_OK, %TOTP_OK, %REC_OK);
our $MODE = 'T';
{
    # ehtml lives in ljlib, which this test does not load
    no warnings 'once','redefine';
    *LJ::ehtml = sub { my $s = shift; return '' unless defined $s;
        $s =~ s/&/&amp;/g; $s =~ s/</&lt;/g; $s =~ s/>/&gt;/g; $s =~ s/'/&#39;/g; $s };
}
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled          = sub { 1 };
    *LJ::MasterAccount::load             = sub { { twofa_mode => $MODE } };
    # step-up asks for ANY factor; is_enrolled is the authenticator alone
    *LJ::MasterAccount::TwoFactor::has_any_factor = sub { $ENROLLED };
    *LJ::MasterAccount::TwoFactor::is_enrolled    = sub { $ENROLLED };
    *LJ::MasterAccount::has_password     = sub { $HAS_PW };
    # this file is about the code/password/none ladder; the passkey rung is
    # master-passkey.t's, and without this the count reaches for a database
    *LJ::MasterAccount::Passkey::count   = sub { $PASSKEYS };
    *LJ::MasterAccount::recent_passkey_auth  = sub { $PK_MARK };
    *LJ::MasterAccount::consume_passkey_auth = sub { $PK_MARK = 0; 1 };
    *LJ::MasterAccount::has_identity     = sub { $HAS_ID };
    *LJ::MasterAccount::check_password   = sub { $PW_OK{$_[2] // ''} ? 1 : 0 };
    *LJ::MasterAccount::TwoFactor::verify_totp     = sub { $TOTP_OK{$_[2] // ''} ? 1 : 0 };
    # the verifier also tries an emailed code between TOTP and recovery;
    # without this mock that call reaches for a database
    *LJ::MasterAccount::TwoFactor::verify_email_code = sub { 0 };
    *LJ::MasterAccount::TwoFactor::verify_recovery = sub { $REC_OK{$_[2] // ''} ? 1 : 0 };
    # the throttle the verifier runs, and the log it writes on a miss
    *LJ::MasterAccount::Throttle::check          = sub { { locked => 0 } };
    *LJ::MasterAccount::Throttle::record_failure = sub { 1 };
    *LJ::MasterAccount::Login::log_event         = sub { 1 };
}

my $M = 7;

note("method selection follows what the keyring has");
{
    local ($ENROLLED,$HAS_PW) = (1,1);
    is(LJ::MasterAccount->stepup_method($M), 'code',
       "a second factor takes precedence over the password");
    local ($ENROLLED,$HAS_PW) = (0,1);
    is(LJ::MasterAccount->stepup_method($M), 'password', "password when no second factor");
    local ($ENROLLED,$HAS_PW,$HAS_ID) = (0,0,1);
    is(LJ::MasterAccount->stepup_method($M), 'oidc', "the provider when that is all there is");
    local ($ENROLLED,$HAS_PW,$HAS_ID) = (0,0,0);
    is(LJ::MasterAccount->stepup_method($M), 'none', "nothing when there is nothing");
}

note("with 2FA enrolled, a code is required and a password is not accepted");
{
    local ($ENROLLED,$HAS_PW) = (1,1);
    local %TOTP_OK = ('123456' => 1);
    local %PW_OK   = ('hunter2' => 1);

    ok( LJ::MasterAccount->stepup_verify($M, code => '123456'), "the current TOTP code passes");
    ok(!LJ::MasterAccount->stepup_verify($M, code => '000000'), "a wrong code fails");
    ok(!LJ::MasterAccount->stepup_verify($M, password => 'hunter2'),
       "the password does NOT satisfy a code step-up, even though it is correct");
    ok(!LJ::MasterAccount->stepup_verify($M), "nothing supplied fails");
}

note("a recovery code is the lost-authenticator escape hatch");
{
    local ($ENROLLED,$HAS_PW) = (1,1);
    local %TOTP_OK = ();
    local %REC_OK  = ('abcde-fghij' => 1);
    ok(LJ::MasterAccount->stepup_verify($M, code => 'abcde-fghij'),
       "a recovery code passes a code step-up (so you can still turn 2FA off)");
}

note("without 2FA, the password is the step-up");
{
    local ($ENROLLED,$HAS_PW) = (0,1);
    local %PW_OK = ('hunter2' => 1);
    ok( LJ::MasterAccount->stepup_verify($M, password => 'hunter2'), "right password passes");
    ok(!LJ::MasterAccount->stepup_verify($M, password => 'nope'),    "wrong password fails");
    ok(!LJ::MasterAccount->stepup_verify($M, code => '123456'),      "a code is not consulted here");
}

note("provider-only keyring: the live session is the authorization");
{
    local ($ENROLLED,$HAS_PW) = (0,0);
    ok(LJ::MasterAccount->stepup_verify($M), "nothing to ask for, so it passes");
}

note("under a passkey, a fresh assertion is the proof, a code is the fallback, the password is not");
{
    local ($PASSKEYS, $ENROLLED, $HAS_PW) = (1, 1, 1);
    local %TOTP_OK = ('123456' => 1);
    local %PW_OK   = ('hunter2' => 1);
    is(LJ::MasterAccount->stepup_method($M), 'passkey', "a passkey outranks everything");

    local $PK_MARK = 1;
    ok( LJ::MasterAccount->stepup_verify($M, sessid => 1), "a recorded assertion passes");
    is($PK_MARK, 0, "and is spent on use");

    $PK_MARK = 0;
    ok( LJ::MasterAccount->stepup_verify($M, sessid => 1, code => '123456'),
        "with no assertion, a fresh code from an enrolled factor passes -- the browser may not do passkeys");
    ok(!LJ::MasterAccount->stepup_verify($M, sessid => 1, code => '000000'), "a wrong code fails");
    ok(!LJ::MasterAccount->stepup_verify($M, sessid => 1, password => 'hunter2'),
       "the password does NOT stand in for a passkey, even though it is correct");
    ok(!LJ::MasterAccount->stepup_verify($M, sessid => 1), "nothing supplied fails");

    local $ENROLLED = 0;
    ok(!LJ::MasterAccount->stepup_verify($M, sessid => 1, code => '123456'),
       "with no factor enrolled there is no code rung to fall back to");
}

note("the feature switch still wins");
{
    local ($ENROLLED,$HAS_PW) = (1,1);
    no warnings 'once','redefine';
    local *LJ::MasterAccount::enabled = sub { 0 };
    is(LJ::MasterAccount->stepup_method($M), 'none', "off -> method none");
    ok(LJ::MasterAccount->stepup_verify($M), "and verify is a no-op pass, never a crash");
}

note("an emailed-codes-only keyring is asked for a code, not its password");
{
    # is_enrolled tests the authenticator secret alone. A keyring on emailed
    # codes only must not fall through to 'password' -- the weaker credential,
    # and the one a set second factor is supposed to replace.
    no warnings 'once','redefine';
    local *LJ::MasterAccount::TwoFactor::is_enrolled  = sub { 0 };   # no TOTP
    local *LJ::MasterAccount::TwoFactor::has_any_factor = sub { 1 }; # but email
    local *LJ::MasterAccount::has_password = sub { 1 };
    is(LJ::MasterAccount->stepup_method(1), 'code',
       "email-only: a code, even though a password exists");
}

note("an emailed code satisfies the step-up");
{
    no warnings 'once','redefine';
    local $MODE = 'E';
    local *LJ::MasterAccount::TwoFactor::has_any_factor   = sub { 1 };
    local *LJ::MasterAccount::TwoFactor::verify_totp      = sub { 0 };
    local *LJ::MasterAccount::TwoFactor::verify_email_code = sub { $_[2] eq '424242' ? 1 : 0 };
    local *LJ::MasterAccount::TwoFactor::verify_recovery  = sub { 0 };
    local *LJ::MasterAccount::Throttle::check             = sub { { locked => 0 } };
    local *LJ::MasterAccount::Throttle::record_failure    = sub { 1 };
    local *LJ::MasterAccount::Login::log_event            = sub { 1 };
    ok(LJ::MasterAccount->stepup_verify(1, code => '424242', ip => '1.2.3.4'),
       "the emailed code is accepted");
    ok(!LJ::MasterAccount->stepup_verify(1, code => '000000', ip => '1.2.3.4'),
       "a wrong one is not");
}

note("a recovery code is tried LAST, so a real code never burns one");
{
    # recovery codes are spent on use; an authenticator or emailed code that
    # happens to match one must not consume it
    no warnings 'once','redefine';
    my $rec_calls = 0;
    local $MODE = 'B';
    local *LJ::MasterAccount::TwoFactor::has_any_factor   = sub { 1 };
    local *LJ::MasterAccount::TwoFactor::verify_totp      = sub { 0 };
    local *LJ::MasterAccount::TwoFactor::verify_email_code = sub { 1 };
    local *LJ::MasterAccount::TwoFactor::verify_recovery  = sub { $rec_calls++; 1 };
    local *LJ::MasterAccount::Throttle::check             = sub { { locked => 0 } };
    local *LJ::MasterAccount::Login::log_event            = sub { 1 };
    ok(LJ::MasterAccount->stepup_verify(1, code => 'x', ip => '1.2.3.4'), "accepted");
    is($rec_calls, 0, "recovery was never consulted once the emailed code matched");
}

note("an emailed code does not open a keyring that has not turned email on");
{
    # Sending and checking a code are also how email is switched on, so a code
    # can exist for a keyring whose only factor is its authenticator. It must
    # not count: that would let the mailbox stand in for the authenticator.
    no warnings 'once','redefine';
    local $MODE = 'T';
    local *LJ::MasterAccount::TwoFactor::has_any_factor   = sub { 1 };
    local *LJ::MasterAccount::TwoFactor::verify_totp      = sub { 0 };
    local *LJ::MasterAccount::TwoFactor::verify_email_code = sub { 1 };
    local *LJ::MasterAccount::TwoFactor::verify_recovery  = sub { 0 };
    local *LJ::MasterAccount::Throttle::check             = sub { { locked => 0 } };
    local *LJ::MasterAccount::Throttle::record_failure    = sub { 1 };
    local *LJ::MasterAccount::Login::log_event            = sub { 1 };
    ok(!LJ::MasterAccount->stepup_verify(1, code => '424242', ip => '1.2.3.4'),
       "authenticator only: a valid emailed code is refused");
    local $PASSKEYS = 1;
    local $PK_MARK  = 0;
    ok(!LJ::MasterAccount->stepup_verify(1, code => '424242', ip => '1.2.3.4', sessid => 9),
       "nor on the passkey keyring's code fallback");
}

note("the email control is offered only where email is a factor");
{
    no warnings 'once','redefine';
    local *LJ::MasterAccount::load = sub { { twofa_mode => 'E' } };
    like(LJ::MasterAccount->stepup_email_control_html(1, {}, 0), qr/stepup_send/,
         "email-only: the send button is there");
    local *LJ::MasterAccount::load = sub { { twofa_mode => 'B' } };
    like(LJ::MasterAccount->stepup_email_control_html(1, {}, 0), qr/stepup_send/,
         "both factors: also there, as the fallback");
    local *LJ::MasterAccount::load = sub { { twofa_mode => 'T' } };
    is(LJ::MasterAccount->stepup_email_control_html(1, {}, 0), '',
       "authenticator only: no button for a factor that is not set");
    local *LJ::MasterAccount::load = sub { { twofa_mode => 'E' } };
    like(LJ::MasterAccount->stepup_email_control_html(1, {}, 'sent'), qr/emailed/,
         "and after sending, it says so");
}

note("pressing the button sends and does not perform the action");
{
    no warnings 'once','redefine';
    my $sent = 0;
    local *LJ::MasterAccount::load = sub { { twofa_mode => 'E' } };
    local *LJ::MasterAccount::TwoFactor::send_email_code = sub { $sent++; (1) };
    is(LJ::MasterAccount->stepup_send_requested(1, { stepup_send => 1 }), 'sent',
       "reports sent");
    is($sent, 1, "and one code went out");
    is(LJ::MasterAccount->stepup_send_requested(1, {}), 0,
       "nothing pressed: nothing sent, the page proceeds normally");
    local *LJ::MasterAccount::load = sub { { twofa_mode => 'T' } };
    is(LJ::MasterAccount->stepup_send_requested(1, { stepup_send => 1 }), 0,
       "a forged press on an authenticator-only keyring sends nothing");
}

