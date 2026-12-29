# -*-perl-*-
#
# Passkeys. The verifying library checks the signature, the challenge, the
# origin and the RP ID; what it does NOT tell us is whether the user was
# verified, and that bit is the whole difference between one factor and two.
# It is read here from authenticator data the library has just verified the
# signature over -- so the tests below drive that byte directly.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Passkey;
require LJ::MasterAccount::Login;
require LJ::MasterAccount::OIDC;
# loaded before any mock of its subs: stepup_method requires it lazily, and a
# require that runs after the mock reinstalls the real sub over it
require LJ::MasterAccount::TwoFactor;

$LJ::MASTER_DOMAIN   = 'auth.example.test';
$LJ::MASTER_SITEROOT = 'https://auth.example.test';
$LJ::MASTER_WEBAUTHN_TTL = 300;

# a fake memcached, so one-shot semantics can be observed
our %MC;
our %COOKIES;
our ($FAKE, %VERIFY, @LOGGED);
{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::MasterAccount::memcache_prefix = sub { 'ma' };
    *LJ::MemCache::set    = sub { $MC{$_[0]} = $_[1]; 1 };
    *LJ::MemCache::get    = sub { $MC{$_[0]} };
    *LJ::MemCache::delete = sub { delete $MC{$_[0]}; 1 };
    *LJ::Session::set_cookie = sub { my ($k, $v, %o) = @_; $COOKIES{$k} = $o{delete} ? undef : $v; 1 };
    my $ctr = 0;
    *LJ::rand_chars = sub { my $n = shift; $ctr++; substr(("h" x $n) . $ctr, 0, $n) };
    *LJ::get_dbh = sub { $FAKE };
    *LJ::MasterAccount::load = sub { { masterid => $_[1], email => 'k@example.test', status => 'A' } };
    *LJ::MasterAccount::Login::log_event = sub { my (undef, %a) = @_; push @LOGGED, $a{action}; 1 };
    # the library, stood in for: returns whatever the test says
    *LJ::MasterAccount::Passkey::_rp = sub {
        return bless {}, 'FakeRP';
    };
}
package FakeRP;
sub validate_registration { my ($s, %a) = @_; die "bad\n" if $main::VERIFY{fail}; return { credential_id => $main::VERIFY{credid_b64u}, credential_pubkey => 'PUBKEY', signature_count => 0 } }
sub validate_assertion    { my ($s, %a) = @_; die "bad\n" if $main::VERIFY{fail}; return { signature_count => $main::VERIFY{newcount} || 0 } }
package FakeDBH;
sub new { bless { rows => {}, sql => [] }, shift }
sub err { 0 }
# Rows carry the RP ID they were registered under, and every read is for the
# current one -- the fixture enforces that so a query that forgot rpid fails
# here rather than listing another origin's keys.
sub _here { my ($r, $rp) = @_; $r->{rpid} eq $rp }
sub do { my ($s,$sql,undef,@a)=@_; push @{$s->{sql}}, $sql;
    if ($sql =~ /INSERT INTO master_passkey/) { $s->{rows}{$a[0]} = { masterid=>$a[1], rpid=>$a[2], pubkey=>$a[3], signcount=>$a[4] }; }
    if ($sql =~ /DELETE FROM master_passkey WHERE masterid=\? AND credid=\? AND rpid=\?/) {
        my $r = $s->{rows}{$a[1]}; my $n = ($r && _here($r,$a[2])) ? 1 : 0; delete $s->{rows}{$a[1]} if $n; return $n; }
    return 1 }
sub selectrow_hashref { my ($s,$sql,undef,@a)=@_;
    if ($sql =~ /FROM master_passkey WHERE credid=\? AND rpid=\?/) { my $r = $s->{rows}{$a[0]}; return ($r && _here($r,$a[1])) ? $r : undef }
    undef }
sub selectrow_array { my ($s,$sql,undef,@a)=@_;
    return scalar(grep { $_->{masterid}==$a[0] && _here($_,$a[1]) } values %{$s->{rows}}) if $sql =~ /COUNT\(\*\) FROM master_passkey WHERE masterid=\? AND rpid=\?/; 0 }
sub selectall_arrayref { my ($s,$sql,undef,@a)=@_;
    return [] unless $sql =~ /WHERE masterid=\? AND rpid=\?/;
    return [ map { { credid=>$_, %{$s->{rows}{$_}} } } grep { $s->{rows}{$_}{masterid}==$a[0] && _here($s->{rows}{$_},$a[1]) } sort keys %{$s->{rows}} ] }
package main;

# --- authenticator data with a chosen flags byte -----------------------------
sub authdata { my $flags = shift; return Crypt::Misc::encode_b64u(("\0" x 32) . chr($flags) . ("\0" x 4)); }
require Crypt::Misc;
sub cookie_hdr { my $h = $COOKIES{'__Host-ijwebauthn'}; defined $h ? "__Host-ijwebauthn=$h" : '' }

note("the UV bit is read from the signed authenticator data, and only from there");
{
    is(LJ::MasterAccount::Passkey::_uv_from_authdata(authdata(0x05)), 1, "UP|UV -> verified");
    is(LJ::MasterAccount::Passkey::_uv_from_authdata(authdata(0x01)), 0, "UP only -> presence only");
    is(LJ::MasterAccount::Passkey::_uv_from_authdata(authdata(0x00)), 0, "no flags -> not verified");
    is(LJ::MasterAccount::Passkey::_uv_from_authdata('garbage'), 0, "unparseable -> not verified, never assumed");
    is(LJ::MasterAccount::Passkey::_uv_from_authdata(Crypt::Misc::encode_b64u("short")), 0, "too short -> not verified");
}

note("a challenge is one-shot and bound to the browser that asked for it");
{
    %MC = (); %COOKIES = ();
    my $c = LJ::MasterAccount::Passkey->mint_challenge('auth', 0);
    ok($c, "minted");
    my $hdr = cookie_hdr();
    my $got = LJ::MasterAccount::Passkey->claim_challenge($hdr);
    is($got->{challenge}, $c, "claimed once");
    is($got->{purpose}, 'auth', "with its purpose");
    ok(!LJ::MasterAccount::Passkey->claim_challenge($hdr), "and not twice");
    ok(!LJ::MasterAccount::Passkey->claim_challenge(''), "no cookie: nothing to claim");
    ok(!LJ::MasterAccount::Passkey->claim_challenge("__Host-ijwebauthn=a; __Host-ijwebauthn=b"),
       "two cookies: refused rather than guessed");
}

note("registration stores the key against the keyring that minted the challenge");
{
    %MC = (); %COOKIES = (); $FAKE = FakeDBH->new; @LOGGED = ();
    %VERIFY = (credid_b64u => Crypt::Misc::encode_b64u("cred-1"));
    LJ::MasterAccount::Passkey->mint_challenge('register', 5);
    my ($ok, $res) = LJ::MasterAccount::Passkey->complete_registration(
        masterid => 5, cookie_header => cookie_hdr(), nickname => 'phone',
        response => { response => { clientDataJSON => 'x', attestationObject => 'y' } });
    ok($ok, "registered") or diag("why=$res");
    is(LJ::MasterAccount::Passkey->count(5), 1, "one key on keyring 5");
    is(LJ::MasterAccount::Passkey->count(6), 0, "none on keyring 6");
}

note("a challenge minted for one keyring cannot register a key on another");
{
    %MC = (); %COOKIES = (); $FAKE = FakeDBH->new;
    %VERIFY = (credid_b64u => Crypt::Misc::encode_b64u("cred-2"));
    LJ::MasterAccount::Passkey->mint_challenge('register', 5);
    my ($ok, $why) = LJ::MasterAccount::Passkey->complete_registration(
        masterid => 6, cookie_header => cookie_hdr(),
        response => { response => { clientDataJSON => 'x', attestationObject => 'y' } });
    ok(!$ok, "refused"); is($why, 'badchallenge', "the challenge names another keyring");
}

note("an auth challenge cannot be used to register, or the reverse");
{
    %MC = (); %COOKIES = (); $FAKE = FakeDBH->new;
    %VERIFY = (credid_b64u => Crypt::Misc::encode_b64u("cred-3"));
    LJ::MasterAccount::Passkey->mint_challenge('auth', 5);
    my ($ok, $why) = LJ::MasterAccount::Passkey->complete_registration(
        masterid => 5, cookie_header => cookie_hdr(),
        response => { response => { clientDataJSON => 'x', attestationObject => 'y' } });
    ok(!$ok, "refused"); is($why, 'badchallenge', "wrong purpose");
}

sub seed_key {   # keyring 5 holds cred-1, registered on this origin
    $FAKE = FakeDBH->new;
    $FAKE->{rows}{"cred-1"} = { masterid => 5, rpid => $LJ::MASTER_DOMAIN, pubkey => 'PUBKEY', signcount => 10 };
}
sub assert_resp { my ($flags) = @_; return { rawId => Crypt::Misc::encode_b64u("cred-1"),
    response => { clientDataJSON => 'x', authenticatorData => authdata($flags), signature => 's' } } }

note("an assertion yields the keyring the key belongs to, and its UV bit");
{
    %MC = (); %COOKIES = (); seed_key(); %VERIFY = (newcount => 11); @LOGGED = ();
    LJ::MasterAccount::Passkey->mint_challenge('auth', 0);
    my ($ok, $res) = LJ::MasterAccount::Passkey->complete_authentication(
        response => assert_resp(0x05), cookie_header => cookie_hdr());
    ok($ok, "verified") or diag("why=$res");
    is($res->{masterid}, 5, "resolved to the owning keyring");
    is($res->{uv}, 1, "UV read from the flags");

    %MC = (); %COOKIES = (); seed_key(); LJ::MasterAccount::Passkey->mint_challenge('auth', 0);
    (undef, $res) = LJ::MasterAccount::Passkey->complete_authentication(
        response => assert_resp(0x01), cookie_header => cookie_hdr());
    is($res->{uv}, 0, "presence-only key: UV 0");
}

note("a key registered on another keyring origin does not exist here");
{
    # Beta and production share the table but not an RP ID. The authenticator
    # will never offer such a key here, so listing or counting it would
    # promise a way in that cannot be used -- and the lockout guard would
    # let the last real credential be removed on the strength of it.
    %MC = (); %COOKIES = (); seed_key(); %VERIFY = (newcount => 11);
    $FAKE->{rows}{"cred-elsewhere"} = { masterid => 5, rpid => 'auth.other.test', pubkey => 'PUBKEY', signcount => 0 };
    is(LJ::MasterAccount::Passkey->count(5), 1, "counted for this origin only");
    is_deeply([ map { $_->{credid} } @{ LJ::MasterAccount::Passkey->list(5) } ], ['cred-1'],
              "listed for this origin only");
    LJ::MasterAccount::Passkey->mint_challenge('auth', 0);
    my $resp = assert_resp(0x05); $resp->{rawId} = Crypt::Misc::encode_b64u("cred-elsewhere");
    my ($ok, $why) = LJ::MasterAccount::Passkey->complete_authentication(
        response => $resp, cookie_header => cookie_hdr());
    ok(!$ok, "refused"); is($why, 'unknownkey', "and not found for assertion");
    local *LJ::MasterAccount::has_password = sub { 1 };      # so the lockout guard is not what refuses
    local *LJ::MasterAccount::OIDC::identities_for = sub { [] };
    ($ok, $why) = LJ::MasterAccount::Passkey->remove(5, "cred-elsewhere");
    ok(!$ok, "cannot be removed from here either"); is($why, 'notfound', "it is simply not here");
    ok(exists $FAKE->{rows}{"cred-elsewhere"}, "and the other origin's row is untouched");
}

note("a step-up must come from a key on THIS keyring");
{
    %MC = (); %COOKIES = (); seed_key(); %VERIFY = (newcount => 11);
    LJ::MasterAccount::Passkey->mint_challenge('auth', 6);   # session is keyring 6
    my ($ok, $why) = LJ::MasterAccount::Passkey->complete_authentication(
        response => assert_resp(0x05), cookie_header => cookie_hdr(), expect_masterid => 6);
    ok(!$ok, "refused"); is($why, 'wrongkeyring', "someone else's key does not authorise this keyring");
}

note("a counter going backwards is logged, not refused");
{
    # many platform authenticators always report 0; a hard failure locks
    # people out over firmware quirks far more often than it catches a clone
    %MC = (); %COOKIES = (); seed_key(); %VERIFY = (newcount => 3); @LOGGED = ();
    LJ::MasterAccount::Passkey->mint_challenge('auth', 0);
    my ($ok) = LJ::MasterAccount::Passkey->complete_authentication(
        response => assert_resp(0x05), cookie_header => cookie_hdr());
    ok($ok, "still accepted");
    ok((grep { $_ eq 'passkey_counter_regress' } @LOGGED), "but the regression is on record");
}

note("a failed verification is refused and logged");
{
    %MC = (); %COOKIES = (); seed_key(); %VERIFY = (fail => 1); @LOGGED = ();
    LJ::MasterAccount::Passkey->mint_challenge('auth', 0);
    my ($ok, $why) = LJ::MasterAccount::Passkey->complete_authentication(
        response => assert_resp(0x05), cookie_header => cookie_hdr());
    ok(!$ok, "refused"); is($why, 'verifyfail', "as a verification failure");
    ok((grep { $_ eq 'passkey_auth_fail' } @LOGGED), "logged");
}

note("the last way in cannot be removed");
{
    no warnings 'once','redefine';
    seed_key();
    local *LJ::MasterAccount::has_password = sub { 0 };
    local *LJ::MasterAccount::OIDC::identities_for = sub { [] };
    is(LJ::MasterAccount->ways_in(5), 1, "one passkey, no password, no provider: one way in");
    my ($ok, $why) = LJ::MasterAccount::Passkey->remove(5, "cred-1");
    ok(!$ok, "refused"); is($why, 'lastway', "and says why");
    is(LJ::MasterAccount::Passkey->count(5), 1, "the key is still there");

    local *LJ::MasterAccount::has_password = sub { 1 };
    is(LJ::MasterAccount->ways_in(5), 2, "with a password: two ways in");
    ($ok) = LJ::MasterAccount::Passkey->remove(5, "cred-1");
    ok($ok, "now it may go");
    is(LJ::MasterAccount::Passkey->count(5), 0, "and it is gone");
}

note("ways_in counts every kind of credential, so unlinking a provider sees passkeys too");
{
    no warnings 'once','redefine';
    seed_key();
    local *LJ::MasterAccount::has_password = sub { 0 };
    local *LJ::MasterAccount::OIDC::identities_for = sub { [ { provider => 'google' } ] };
    is(LJ::MasterAccount->ways_in(5), 2, "a provider plus a passkey: two, so either may be removed");
}

note("UV decides whether a passkey sign-in needs the second factor");
{
    no warnings 'once','redefine';
    my ($finished, $gated) = (0, 0);
    local *LJ::MasterAccount::Login::_finish_login = sub { $finished++; { ok => 1 } };
    local *LJ::MasterAccount::Login::_establish    = sub { $gated++;    { ok => 0, need_2fa => 1 } };
    LJ::MasterAccount::Login->establish_passkey(5, uv => 1);
    is($finished, 1, "UV=1: session established outright");
    is($gated, 0, "and the gate was not consulted");
    LJ::MasterAccount::Login->establish_passkey(5, uv => 0);
    is($gated, 1, "UV=0: a first factor only, through the ordinary gate");
}

note("a passkey outranks everything on the step-up ladder");
{
    no warnings 'once','redefine';
    seed_key();
    local *LJ::MasterAccount::TwoFactor::has_any_factor = sub { 1 };
    local *LJ::MasterAccount::has_password = sub { 1 };
    is(LJ::MasterAccount->stepup_method(5), 'passkey', "passkey first, even with 2FA and a password");
    is(LJ::MasterAccount->stepup_method(6), 'code', "no passkey: the next rung");
}

note("off means off");
{
    no warnings 'once','redefine';
    local *LJ::MasterAccount::enabled = sub { 0 };
    ok(!LJ::MasterAccount::Passkey->mint_challenge('auth', 5), "mints nothing");
    is(LJ::MasterAccount::Passkey->count(5), 0, "counts nothing");
    ok(!(LJ::MasterAccount::Passkey->remove(5, 'x'))[0], "removes nothing");
}

note("the JSON endpoint is a JSON endpoint, not a page");
{
    # A JSON endpoint that sets $body inside a <?page?> template gets its JSON
    # wrapped in the entire site chrome -- ads, navbar, the lot -- and the
    # browser's r.json() fails on the very first click. Only a deployed
    # request would show it, which is why this guard reads the source.
    foreach my $f (qw(passkey switcher_data)) {
        my $src = do { local $/; open my $fh, "<", "$repo/htdocs/keyring/$f.bml" or die $!; <$fh> };
        # structural, not lexical: the comments explaining WHY there is no page
        # wrapper and no callback mention both, so a word search would fail on
        # its own explanation
        unlike($src, qr/^<\?page\b/m, "$f.bml carries no page directive");
        like($src, qr/set_content_type\('application\/json/, "$f.bml declares JSON");
        like($src, qr/X-Content-Type-Options/, "$f.bml sends nosniff");
        unlike($src, qr/\$(?:GET|POST)\{\s*callback\s*\}/, "$f.bml reads no callback parameter");
    }
}

