# -*-perl-*-
#
# id_token verification is the load-bearing security of external sign-in: a
# token that verifies becomes a keyring session. So this signs real tokens with
# fixture keys and checks that every standard attack on one is refused --
# alg:none, wrong audience, wrong issuer, expired, replayed nonce, a tampered
# signature -- for each provider. All three sign ID tokens RS256; Apple's ES256
# is only how we sign our own client secret, so an ES256 token is refused everywhere.

use strict;
use Test::More 'no_plan';
use Crypt::JWT ();
use Crypt::PK::RSA ();
use Crypt::PK::ECC ();

require "$ENV{LJHOME}/cgi-bin/ljlib.pl";
require "$ENV{LJHOME}/cgi-bin/LJ/MasterAccount.pm";
require "$ENV{LJHOME}/cgi-bin/LJ/MasterAccount/OIDC.pm";

# --- fixtures ----------------------------------------------------------------
my $rsa = Crypt::PK::RSA->new; $rsa->generate_key(256, 65537);   # 2048-bit
my $rsa_jwk_pub  = $rsa->export_key_jwk('public', 1);
$rsa_jwk_pub->{kid} = 'rsa-test'; $rsa_jwk_pub->{alg} = 'RS256'; $rsa_jwk_pub->{use} = 'sig';
my $rsa_priv = $rsa->export_key_pem('private');

my $ecc = Crypt::PK::ECC->new; $ecc->generate_key('nistp256');   # for the alg-confusion cases
my $ecc_jwk_pub = $ecc->export_key_jwk('public', 1);
$ecc_jwk_pub->{kid} = 'ecc-test'; $ecc_jwk_pub->{alg} = 'ES256'; $ecc_jwk_pub->{use} = 'sig';
my $ecc_priv = $ecc->export_key_pem('private');

my $JWKS = { keys => [ $rsa_jwk_pub, $ecc_jwk_pub ] };

my %GCONF = ( issuer => 'https://accounts.google.com', client_id => 'ij.apps.example' );
# Microsoft's multi-tenant authority declares a TEMPLATED issuer; the authority
# we configure is not the issuer its tokens carry.
my %MCONF = ( issuer => 'https://login.microsoftonline.com/common/v2.0',
              client_id => 'ms-client-id' );
my $MS_TENANT = '9188040d-6c67-4c5b-b112-36a304b66dad';   # the consumers tenant
my %DISCO_ISS = (
    google    => 'https://accounts.google.com',
    apple     => 'https://appleid.apple.com',
    microsoft => 'https://login.microsoftonline.com/{tenantid}/v2.0',
);
my %ACONF = ( issuer => 'https://appleid.apple.com',    client_id => 'com.ij.svc' );

{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled          = sub { 1 };
    *LJ::MasterAccount::memcache_prefix  = sub { 'ma' };
    *LJ::MasterAccount::OIDC::jwks       = sub { $JWKS };   # skip the network
    # iss is validated against what DISCOVERY declares, so mock that too
    *LJ::MasterAccount::OIDC::discovery  = sub {
        my (undef, $p) = @_;
        return { issuer => $DISCO_ISS{$p}, authorization_endpoint => 'x',
                 token_endpoint => 'x', jwks_uri => 'x' };
    };
}

my $NONCE = 'nonce-abc';
my $now = time();

sub mk_rs256 {
    my %c = @_;
    return Crypt::JWT::encode_jwt(
        payload => { iss => $GCONF{issuer}, aud => $GCONF{client_id},
                     sub => 'google-user-1', nonce => $NONCE,
                     exp => $now + 300, iat => $now, email => 'x@example.com', %c },
        key => \$rsa_priv, alg => 'RS256', extra_headers => { kid => 'rsa-test' });
}

note("a well-formed RS256 token verifies and yields its claims");
{
    my $c = LJ::MasterAccount::OIDC->verify_id_token('google', mk_rs256(), $NONCE, \%GCONF);
    ok($c, "verifies");
    is($c->{sub}, 'google-user-1', "subject is returned");
    is($c->{email}, 'x@example.com', "email claim is present (but never trusted to select an account)");
}

note("alg:none is refused");
{
    # Crypt::JWT will not *encode* alg:none (good), so hand-build the classic
    # unsigned token -- header.payload with an empty signature -- and confirm
    # the verifier refuses it via the per-provider allow-list.
    require Crypt::Misc; require JSON;
    my $hdr = Crypt::Misc::encode_b64u(JSON->new->encode({alg=>'none', typ=>'JWT'}));
    my $pl  = Crypt::Misc::encode_b64u(JSON->new->encode(
        { iss=>$GCONF{issuer}, aud=>$GCONF{client_id}, sub=>'u', nonce=>$NONCE, exp=>$now+300 }));
    $_ =~ s/=+$// for ($hdr, $pl);
    my $tok = "$hdr.$pl.";
    ok(!LJ::MasterAccount::OIDC->verify_id_token('google', $tok, $NONCE, \%GCONF),
       "an unsigned (alg:none) token never verifies");
}

note("a token signed by the wrong key is refused");
{
    my $other = Crypt::PK::RSA->new; $other->generate_key(256, 65537);
    my $tok = Crypt::JWT::encode_jwt(
        payload => { iss=>$GCONF{issuer}, aud=>$GCONF{client_id}, sub=>'u', nonce=>$NONCE, exp=>$now+300 },
        key => \($other->export_key_pem('private')), alg=>'RS256', extra_headers=>{kid=>'rsa-test'});
    ok(!LJ::MasterAccount::OIDC->verify_id_token('google', $tok, $NONCE, \%GCONF),
       "a valid signature from a key not in the JWKS is rejected");
}

note("the claims that bind the token to us and this flow");
{
    ok(!LJ::MasterAccount::OIDC->verify_id_token('google', mk_rs256(aud=>'someone.else'), $NONCE, \%GCONF),
       "wrong audience refused");
    ok(!LJ::MasterAccount::OIDC->verify_id_token('google', mk_rs256(iss=>'https://evil.test'), $NONCE, \%GCONF),
       "wrong issuer refused");
    ok(!LJ::MasterAccount::OIDC->verify_id_token('google', mk_rs256(exp=>$now-300), $NONCE, \%GCONF),
       "expired token refused");
    ok(!LJ::MasterAccount::OIDC->verify_id_token('google', mk_rs256(), 'different-nonce', \%GCONF),
       "a replayed token with the wrong nonce refused");
    ok(!LJ::MasterAccount::OIDC->verify_id_token('google', mk_rs256(nonce=>undef), $NONCE, \%GCONF),
       "a token with no nonce refused");
    ok(!LJ::MasterAccount::OIDC->verify_id_token('google', mk_rs256(sub=>undef), $NONCE, \%GCONF),
       "a token with no subject refused");
}

note("an audience array containing our client_id is accepted");
{
    ok(LJ::MasterAccount::OIDC->verify_id_token('google',
         mk_rs256(aud=>['ij.apps.example','other']), $NONCE, \%GCONF),
       "aud as an array is fine when we are in it");
}

note("the algorithm allow-list is per provider");
{
    # an ES256 token offered to a provider that only accepts RS256 must fail,
    # even though the signature is valid -- alg confusion defence.
    my $es = Crypt::JWT::encode_jwt(
        payload => { iss=>$GCONF{issuer}, aud=>$GCONF{client_id}, sub=>'u', nonce=>$NONCE, exp=>$now+300 },
        key => \$ecc_priv, alg=>'ES256', extra_headers=>{kid=>'ecc-test'});
    ok(!LJ::MasterAccount::OIDC->verify_id_token('google', $es, $NONCE, \%GCONF),
       "an ES256 token is refused by an RS256-only provider");
}

note("Apple: RS256 verifies, ES256 does not");
{
    my %claims = ( iss=>$ACONF{issuer}, aud=>$ACONF{client_id}, sub=>'apple-1',
                   nonce=>$NONCE, exp=>$now+300, iat=>$now );
    my $rs = Crypt::JWT::encode_jwt(payload => { %claims },
        key => \$rsa_priv, alg=>'RS256', extra_headers=>{kid=>'rsa-test'});
    my $c = LJ::MasterAccount::OIDC->verify_id_token('apple', $rs, $NONCE, \%ACONF);
    ok($c, "a valid RS256 Apple token verifies");
    is($c && $c->{sub}, 'apple-1', "subject returned");

    my $es = Crypt::JWT::encode_jwt(payload => { %claims },
        key => \$ecc_priv, alg=>'ES256', extra_headers=>{kid=>'ecc-test'});
    ok(!LJ::MasterAccount::OIDC->verify_id_token('apple', $es, $NONCE, \%ACONF),
       "an ES256 Apple token is refused, signature valid or not");
}

note("Microsoft's templated issuer: iss is pinned via the token's own tid");
{
    # Signing with the configured authority string ("/common/v2.0") is what a
    # naive equality check would have accepted; real Microsoft tokens never
    # look like that, and the template must be resolved through tid instead.
    my $mk_ms = sub {
        my %c = @_;
        return Crypt::JWT::encode_jwt(
            payload => { iss => "https://login.microsoftonline.com/$MS_TENANT/v2.0",
                         aud => $MCONF{client_id}, sub => 'ms-user-1',
                         tid => $MS_TENANT, nonce => $NONCE,
                         exp => $now + 300, iat => $now, %c },
            key => \$rsa_priv, alg => 'RS256', extra_headers => { kid => 'rsa-test' });
    };

    my $claims = LJ::MasterAccount::OIDC->verify_id_token(
        'microsoft', $mk_ms->(), $NONCE, \%MCONF);
    ok($claims, "a real tenant-specific Microsoft token verifies");
    is($claims->{sub}, 'ms-user-1', "and yields its subject");

    ok(!LJ::MasterAccount::OIDC->verify_id_token('microsoft',
         $mk_ms->(tid => '00000000-0000-0000-0000-000000000001'), $NONCE, \%MCONF),
       "a tid that disagrees with iss is refused");

    ok(!LJ::MasterAccount::OIDC->verify_id_token('microsoft',
         $mk_ms->(tid => undef), $NONCE, \%MCONF),
       "no tid at all is refused, not treated as a wildcard");

    ok(!LJ::MasterAccount::OIDC->verify_id_token('microsoft',
         $mk_ms->(tid => "../../evil"), $NONCE, \%MCONF),
       "a tid that is not a bare GUID cannot reshape the issuer URL");

    ok(!LJ::MasterAccount::OIDC->verify_id_token('microsoft',
         $mk_ms->(iss => 'https://login.microsoftonline.com/{tenantid}/v2.0',
                  tid => $MS_TENANT), $NONCE, \%MCONF),
       "the unresolved template is not itself an acceptable issuer");

    ok(!LJ::MasterAccount::OIDC->verify_id_token('microsoft',
         $mk_ms->(iss => 'https://login.microsoftonline.com/common/v2.0'), $NONCE, \%MCONF),
       "the configured authority string is not an acceptable issuer");

    ok(!LJ::MasterAccount::OIDC->verify_id_token('microsoft',
         $mk_ms->(iss => 'https://evil.test/' . $MS_TENANT . '/v2.0'), $NONCE, \%MCONF),
       "another host carrying a valid tenant GUID is refused");
}
