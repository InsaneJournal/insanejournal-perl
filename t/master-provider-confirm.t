# -*-perl-*-
#
# Keyrings made through Google, Microsoft or Apple, and the password their
# owners did not know they had.
#
# The sign-up form used to offer an optional password, and browsers fill a
# generated one into exactly that kind of field. The owner never knew it
# existed, and every confirm-it's-you prompt then asked for it. Three things
# answer that: the form no longer offers a password on a provider sign-up;
# the prompt accepts a fresh login at the keyring's provider instead; and a
# forgotten keyring password can be reset by email.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::OIDC;
require LJ::MasterAccount::Login;
require LJ::MasterAccount::Session;
require LJ::MasterAccount::Throttle;
require LJ::MasterAccount::TwoFactor;
require LJ::MasterAccount::Passkey;
$INC{"$repo/cgi-bin/ljlang.pl"} = 1;   # the mail templates are stubbed below

sub slurp { my $f = shift; local $/; open my $fh, "<", "$repo/$f" or die "$f: $!"; return <$fh>; }

our (%MC, @MAIL, @LOG, @DID, %AA, @USED, @PWSET, @DESTROYED, $HAS_PW, @IDS, $ACCT, %COUNT);
{
    package FakeDBH;
    sub new { bless {}, shift }
    sub selectrow_array { my ($s, $sql, undef, @a) = @_;
        return $main::COUNT{ip}  if $sql =~ /WHERE ip=\?/;
        return $main::COUNT{own} if $sql =~ /WHERE masterid=\?/;
        return undef }
    sub do { shift; push @main::DID, [@_]; 1 }
    sub err { 0 }
}
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled         = sub { 1 };
    *LJ::MasterAccount::memcache_prefix = sub { 'ma' };
    *LJ::MemCache::get    = sub { $MC{$_[0]} };
    *LJ::MemCache::set    = sub { $MC{$_[0]} = $_[1]; 1 };
    *LJ::MemCache::delete = sub { delete $MC{$_[0]}; 1 };
    *LJ::get_dbh          = sub { FakeDBH->new };
    *LJ::MasterAccount::_db = sub { FakeDBH->new };
    *LJ::MasterAccount::OIDC::_db = sub { FakeDBH->new };
    *LJ::MasterAccount::load          = sub { $ACCT };
    *LJ::MasterAccount::load_by_email = sub { $ACCT };
    *LJ::MasterAccount::has_password  = sub { $HAS_PW };
    *LJ::MasterAccount::OIDC::identities_for = sub { [ map { { provider => $_ } } @IDS ] };
    *LJ::MasterAccount::has_identity  = sub { scalar(@IDS) ? 1 : 0 };
    *LJ::MasterAccount::set_password  = sub { push @PWSET, [ @_[1, 2] ]; 1 };
    *LJ::MasterAccount::Session::destroy_all = sub { push @DESTROYED, $_[1]; 1 };
    *LJ::MasterAccount::Login::log_event = sub { shift; push @LOG, { @_ }; 1 };
    *LJ::MasterAccount::Throttle::check          = sub { { locked => 0 } };
    *LJ::MasterAccount::Throttle::record_failure = sub { 1 };
    *LJ::MasterAccount::Passkey::count = sub { 0 };
    *LJ::MasterAccount::TwoFactor::has_any_factor = sub { 0 };
    *LJ::send_mail = sub { push @MAIL, $_[0]; 1 };
    *LJ::Lang::ml  = sub { my ($k, $v) = @_; "[$k]" . join(",", map { "$_=$v->{$_}" } sort keys %{ $v || {} }) };
    *LJ::register_authaction = sub { my ($u, $act, $arg) = @_; my $id = 100 + keys %AA;
                                     $AA{$id} = { aaid => $id, authcode => "code$id", action => $act,
                                                  arg1 => $arg, used => 'N' }; return { %{ $AA{$id} } } };
    *LJ::is_valid_authaction = sub { my ($id, $c) = @_; my $a = $AA{$id} or return undef;
                                     return $a->{authcode} eq ($c // '') ? { %$a } : undef };
    *LJ::mark_authaction_used = sub { my $id = shift; $AA{$id}{used} = 'Y'; push @USED, $id; 1 };
    *LJ::rand_chars = sub { 'r' x ($_[0] || 8) };
    *LJ::eurl = sub { my $s = shift; $s =~ s/([^\w\-.])/sprintf("%%%02X", ord($1))/ge; $s };
    *LJ::ehtml = sub { my $s = shift; $s =~ s/&/&amp;/g; $s =~ s/</&lt;/g; $s =~ s/>/&gt;/g;
                       $s =~ s/'/&#39;/g; $s };
}
local $LJ::MASTER_SITEROOT = "https://auth.insanejournal.com";

note("1. a provider sign-up is offered no password");
{
    my $page = slurp("htdocs/keyring/create.bml");
    like($page, qr/delete \@POST\{qw\(password password2\)\} if \$stash;/,
         "a password sent with a provider sign-up is thrown away");
    my ($form) = $page =~ /(if \(\$stash\) \{\s*\$body \.= "<tr><td><\/td><td><small>".*?\n    \} else \{.*?\n    \})/s;
    ok($form, "found the form's two shapes");
    my ($with) = ($form // '') =~ /^(.*?)\n    \} else \{/s;
    unlike($with // 'x', qr/type='password'/, "the provider shape has no password field for a browser to fill");
    like($form // '', qr/\} else \{.*type='password' name='password'/s, "the plain shape still asks for one");
    like(slurp("htdocs/keyring/create.bml.text"), qr/^\.nopassword\.provider=.*no password/m,
         "and the form says there is none, and where to add one");
}

note("2a. a confirm-it's-you login has to be fresh to count");
{
    my $O = 'LJ::MasterAccount::OIDC';
    my $flow = { reauth => 1, timecreate => 1000 };
    is($O->fresh_reauth('google', $flow, { auth_time => 1000 }), 1, "logged in as the flow began: fresh");
    is($O->fresh_reauth('google', $flow, { auth_time => 950 }),  1, "a minute of clock skew is allowed");
    is($O->fresh_reauth('google', $flow, { auth_time => 900 }),  0, "an earlier login is not fresh");
    is($O->fresh_reauth('google', $flow, {}), 0,
       "Google without auth_time: no telling whether it asked, so not fresh");
    is($O->fresh_reauth('google', $flow, { auth_time => 'soon' }), 0, "a malformed auth_time counts as none");
    is($O->fresh_reauth('microsoft', $flow, {}), 1, "Microsoft's prompt=login cannot be passed silently");
    is($O->fresh_reauth('apple', $flow, {}), 1, "nor can Apple's web sign-in");
    is($O->fresh_reauth('microsoft', $flow, { auth_time => 900 }), 0,
       "but an auth_time that says otherwise wins");
    is($O->fresh_reauth('microsoft', { reauth => 0, timecreate => 1000 }, { auth_time => 1000 }), 0,
       "an ordinary sign-in flow is never a confirmation");

    is_deeply($LJ::MasterAccount::OIDC::FRESH_LOGIN{google},    { max_age => 0 },     "Google is asked for max_age=0");
    is_deeply($LJ::MasterAccount::OIDC::FRESH_LOGIN{microsoft}, { prompt => 'login' }, "Microsoft for prompt=login");
    my $src = slurp("cgi-bin/LJ/MasterAccount/OIDC.pm");
    like($src, qr/my \$reauth = \(\$args\{reauth\} && \$sess\) \? 1 : 0;/, "only a signed-in keyring can start one");
    like($src, qr/%q = \(%q, %\{ \$FRESH_LOGIN\{\$p\} \|\| \{\} \}\) if \$reauth;/, "and only then is the provider asked");
    like($src, qr/masterid, sessid, reauth, timecreate/, "the flag rides on the flow row");
}

note("2b. the password prompt accepts a fresh provider login");
{
    local %MC; local @IDS = ('google'); local $HAS_PW = 1;
    no warnings 'redefine';
    local *LJ::MasterAccount::check_password = sub { 0 };
    local *LJ::MasterAccount::Session::current = sub { ({ masterid => 7, sessid => 11 }) };
    my $M = 'LJ::MasterAccount';
    is($M->stepup_method(7), 'password', "a keyring with a password and a provider is asked for the password");
    ok(!$M->stepup_verify(7, password => 'wrong', sessid => 11, ip => '1.2.3.4'), "a wrong password fails");
    $M->mark_provider_auth(7, 11);
    ok(!$M->stepup_verify(7, password => '', sessid => 11, ip => '1.2.3.4'),
       "a provider login that was not fresh does not stand in");
    $M->mark_provider_auth(7, 11, fresh => 1);
    like($M->stepup_field_html(7, {}), qr/Confirmed with Google/, "a fresh one shows as confirmed");
    ok($M->stepup_verify(7, password => '', sessid => 11, ip => '1.2.3.4'), "and stands in for the password");
    ok(!$M->recent_provider_auth(7, 11), "once");
    $M->mark_provider_auth(7, 12, fresh => 1);
    ok(!$M->stepup_verify(7, password => '', sessid => 11, ip => '1.2.3.4'), "and only for the session that did it");

    my $html = $M->stepup_field_html(7, {}, undef, return_url => "$LJ::MASTER_SITEROOT/keyring/unlink.bml?user=x");
    like($html, qr/name='kpw'/, "the password field is still there");
    like($html, qr{oidc\.bml\?provider=google&amp;reauth=1&amp;ret=}, "with the provider beside it, asking for a fresh login");
    local @IDS = ();
    unlike($M->stepup_field_html(7, {}), qr/oidc\.bml/, "a keyring with no provider is offered none");
}
{
    local %MC; local @IDS = ('google'); local $HAS_PW = 0;
    no warnings 'redefine';
    local *LJ::MasterAccount::Session::current = sub { ({ masterid => 7, sessid => 11 }) };
    my $M = 'LJ::MasterAccount';
    is($M->stepup_method(7), 'oidc', "a provider-only keyring confirms with the provider, as before");
    $M->mark_provider_auth(7, 11);
    ok($M->stepup_verify(7, sessid => 11, ip => '1.2.3.4'),
       "and is not locked out when the provider gives no proof of a fresh login");
    like($M->stepup_field_html(7, {}), qr/reauth=1/, "though it now asks for one");
}
{
    my $page = slurp("htdocs/keyring/oidc.bml");
    like($page, qr/reauth => \(\$GET\{reauth\} \? 1 : 0\)/, "the start page passes the flag on");
    like($page, qr/my \$stale = \$res->\{reauth\} && !\$res->\{fresh\}\s*&& LJ::MasterAccount->stepup_method\(\$sess->\{masterid\}\) eq 'password';/,
         "a login that was not fresh, on a keyring with a password, is caught");
    like($page, qr/return \$err->\('notfresh'\) if \$stale;/,
         "and explained, not sent back to a form that will refuse it");
    my $log = index($page, "action => (\$stale ? 'oidc_reauth_stale' : 'oidc_reauth')");
    ok($log >= 0 && $log < index($page, "return \$err->('notfresh') if \$stale;"),
       "logged either way, before the refusal, so a provider that never proves a fresh login shows up");
    like($page, qr/auth_time=" \. \(defined \$res->\{auth_time\} \? 'yes' : 'no'\)/,
         "with whether the provider said when the person logged in");
    like($page, qr/mark_provider_auth\(\$sess->\{masterid\}, \$sess->\{sessid\},\s*fresh => \$res->\{fresh\}\)/,
         "and the mark records whether it was fresh");
    like(slurp("htdocs/keyring/oidc.bml.text"), qr/^\.error\.notfresh=.*reset it/m, "pointing at the reset");
}

note("3. a forgotten keyring password");
my $L = 'LJ::MasterAccount::Login';
sub reset_world { %MC = (); @MAIL = @LOG = @DID = @USED = @PWSET = @DESTROYED = (); %AA = ();
                  %COUNT = (own => 0, ip => 0); @IDS = ();
                  $ACCT = { masterid => 7, email => 'k@example.com', status => 'A', email_status => 'A' }; }
{
    reset_world(); local $HAS_PW = 1;
    my ($ok, $what) = $L->request_password_reset('k@example.com', ip => '1.2.3.4');
    is_deeply([ $ok, $what ], [ 1, 'sent' ], "a keyring with a password is sent a link");
    is(scalar @MAIL, 1, "one mail");
    is($MAIL[0]{to}, 'k@example.com', "to the keyring's own confirmed address");
    my ($aaid) = keys %AA;
    like($MAIL[0]{body}, qr{reset=https://auth\.insanejournal\.com/keyring/reset\.bml\?a=$aaid&c=code$aaid},
         "carrying the link");
    like($AA{$aaid}{arg1}, qr/^7:\d+$/, "which knows its keyring and its deadline");
    is($LOG[0]{action}, 'pwreset_sent', "and it is logged, which is what the limits count");
}
{
    reset_world(); local $HAS_PW = 0; local @IDS = ('google', 'google');
    my ($ok, $what) = $L->request_password_reset('k@example.com');
    is($what, 'nopassword', "a provider-only keyring is not handed a password");
    like($MAIL[0]{body}, qr/forgot\.bml\.mail\.nopw\.body.*providers=Google(?:,|$)/,
         "it is told how it does sign in, each provider once");
    is(scalar keys %AA, 0, "and no link is minted");
}
{
    reset_world(); local $HAS_PW = 1; local $ACCT = undef;
    is(($L->request_password_reset('nobody@example.com'))[0], 0, "no keyring: nothing");
    is(scalar @MAIL, 0, "nothing sent");
    local $ACCT = { masterid => 7, email => 'k@example.com', status => 'A', email_status => 'N' };
    is(($L->request_password_reset('k@example.com'))[1], 'unverified', "an unconfirmed address is not mailed");
    local $ACCT = { masterid => 7, email => 'k@example.com', status => 'A', email_status => 'A' };
    local $COUNT{own} = 3;
    is(($L->request_password_reset('k@example.com'))[1], 'ratelimit', "three a day per keyring");
    local $COUNT{own} = 0; local $COUNT{ip} = 10;
    is(($L->request_password_reset('k@example.com', ip => '1.2.3.4'))[1], 'ratelimit', "ten a day from one address");
    is(scalar @MAIL, 0, "and none of those sent anything");
}
{
    reset_world(); local $HAS_PW = 1;
    $L->request_password_reset('k@example.com');
    my ($aaid) = keys %AA; my $code = $AA{$aaid}{authcode};
    is($L->peek_password_reset($aaid, $code)->{masterid}, 7, "the link opens its keyring");
    ok(!$L->peek_password_reset($aaid, 'wrong'), "not with the wrong code");
    is_deeply([ $L->complete_password_reset($aaid, $code, 'short') ], [ 0, 'short' ], "a short password is refused");
    is(scalar @PWSET, 0, "and changes nothing");
    is_deeply([ $L->complete_password_reset($aaid, $code, 'a good long one') ], [ 1, 7 ], "a good one is set");
    is_deeply(\@PWSET, [ [ 7, 'a good long one' ] ], "on the keyring");
    is_deeply(\@USED, [ $aaid ], "the link is spent");
    is_deeply(\@DESTROYED, [ 7 ], "every browser signed in to the keyring is signed out");
    is($LOG[-1]{action}, 'password_reset', "and it is logged");
    is(($L->complete_password_reset($aaid, $code, 'another long one'))[1], 'badtoken', "the link works once");

    my $id2 = 900; $AA{$id2} = { aaid => $id2, authcode => 'c', action => 'keyringpwreset',
                                 arg1 => '7:' . (time() - 1), used => 'N' };
    ok(!$L->peek_password_reset($id2, 'c'), "nor after its hour");
    $AA{901} = { aaid => 901, authcode => 'c', action => 'keyringverify', arg1 => '7:' . (time() + 99), used => 'N' };
    ok(!$L->peek_password_reset(901, 'c'), "and another kind of link is not one");
}
{
    my $forgot = slurp("htdocs/keyring/forgot.bml");
    my ($post) = $forgot =~ /(unless \(\@errors\) \{.*?return;\s*\})/s;
    like($post // '', qr/request_password_reset\(/, "the form asks for a reset");
    unlike($post // '', qr/if .*request_password_reset|my \(\$ok/, "and answers the same whatever happened");
    my $reset = slurp("htdocs/keyring/reset.bml");
    my $act = index($reset, 'complete_password_reset(');
    my $post_at = index($reset, 'if (LJ::did_post())');
    ok($post_at >= 0 && $act > $post_at, "the reset page changes nothing on GET, so a mail scanner opening the link is harmless");
    like($reset, qr/check_form_auth\(\)/, "and its form carries a token");
    like(slurp("htdocs/keyring/login.bml"), qr{keyring/forgot\.bml}, "the sign-in page links to it");
    my $text = slurp("htdocs/keyring/forgot.bml.text");
    like($text, qr/^\.mail\.body<<\n.*\[\[reset\]\].*\n\.\n/ms, "the reset mail has the link");
    like($text, qr/^\.mail\.nopw\.body<<\n.*\[\[providers\]\].*\n\.\n/ms, "the no-password mail names the providers");
}
