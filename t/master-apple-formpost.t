# -*-perl-*-
#
# Apple returns the browser by cross-site POST.
#
# Apple requires response_mode=form_post once an email scope is asked for, and
# a SameSite=Lax cookie is not sent on a cross-site POST. The keyring session
# cookie is Lax, so the callback cannot see who started the journey, and
# "link Apple to my keyring" and "re-authenticate with Apple" would both
# silently become "sign in", for Apple alone. The flow row remembers instead.
# That is not a new trust: handle_callback has already matched the single-use
# binding cookie, which is SameSite=None precisely so it survives the POST.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Session;

my $slurp = sub { open my $fh, "<", "$repo/$_[0]" or die "$_[0]: $!"; local $/; <$fh> };
my $oidc_pm  = $slurp->("cgi-bin/LJ/MasterAccount/OIDC.pm");
my $oidc_bml = $slurp->("htdocs/keyring/oidc.bml");
my $sess_pm  = $slurp->("cgi-bin/LJ/MasterAccount/Session.pm");
my $trans    = $slurp->("cgi-bin/Apache/LiveJournal.pm");

note("the cookies are set for what each one has to survive");
{
    my ($bind) = $oidc_pm =~ /(\$COOKIE_NAME\s*=>\s*\$bindval.*?\);)/s;
    like($bind, qr/samesite\s*=>\s*'None'/, "the binding cookie survives a cross-site POST");
    my ($sess) = $sess_pm =~ /(sub set_cookie \{.*?\n\})/s;
    like($sess, qr/samesite\s*=>\s*'Lax'/, "the session cookie is still Lax -- it is not loosened for this");
}

note("Apple asks for form_post, and the callback reads a POST");
{
    like($oidc_pm, qr/\$q\{response_mode\} = 'form_post' if \$p eq 'apple'/, "form_post for Apple");
    like($oidc_bml, qr/my \$state\s*= \$POST\{state\} \|\| \$GET\{state\}/, "state is read from either");
    like($oidc_bml, qr/my \$code\s*= \$POST\{code\}\s*\|\| \$GET\{code\}/, "and so is the code");
}

note("the flow records who started it, and the callback falls back to that");
{
    like($oidc_bml, qr/my \(\$startsess\) = LJ::MasterAccount::Session->current\(\);/,
         "the start branch reads the session");
    like($oidc_bml, qr/begin_flow\(\s*provider => \$provider, returnurl => \$GET\{ret\}, session => \$startsess[,)]/s,
         "and hands it to begin_flow");
    like($oidc_pm, qr/INSERT INTO master_oidc_flow \(state, provider, nonce, verifier, " \.\s*"bindhash, returnurl, masterid, sessid, [^)]*timecreate\)/s,
         "which stores it on the row");
    like($oidc_pm, qr/masterid=>\$flow->\{masterid\}, sessid=>\$flow->\{sessid\}/,
         "the callback result carries it back");
    like($oidc_bml, qr/\$sess \|\|= LJ::MasterAccount::Session->from_flow\(\$res->\{masterid\}, \$res->\{sessid\}\)/,
         "and the page falls back to it only when the cookie gave nothing");
}

note("the fallback is ordered after the binding check, never before it");
{
    my $bind_at = index($oidc_bml, 'bindval_from_header');
    my $call_at = index($oidc_bml, 'handle_callback');
    my $fall_at = index($oidc_bml, 'from_flow');
    cmp_ok($bind_at, '>', 0, "the binding cookie is read");
    cmp_ok($call_at, '>', $bind_at, "the callback is handled after it");
    cmp_ok($fall_at, '>', $call_at, "and the fallback only after that has passed");
    like($oidc_pm, qr/Digest::SHA::sha256_hex\(\$bindval\) eq \$flow->\{bindhash\}/,
         "and the binding is what proves this is the same browser");
}

note("from_flow proves nothing on its own, and says so");
{
    my ($fn) = $sess_pm =~ /(sub from_flow \{.*?\n\})/s;
    ok($fn, "found it");
    like($fn, qr/return undef unless \$sess->\{masterid\} == \$masterid/, "the pair must agree");
    like($fn, qr/return undef if \$sess->\{timeexpire\} <= time\(\)/, "an expired session is no session");
    like($fn, qr/return undef unless \$masterid && \$sessid/, "and nothing is looked up for a null pair");
    unlike($fn, qr/_ct_eq/, "it never compares an auth token, because it was never given one");
    my ($doc) = $sess_pm =~ /((?:^#.*\n)+)sub from_flow/m;
    like($doc, qr/binding cookie/, "the comment names what the caller must have proved");
}

note("a signed-out callback is still a signed-out callback");
{
    # nothing recorded on the flow -> from_flow is asked for nothing and the
    # ordinary sign-in path runs
    no warnings 'once', 'redefine';
    local *LJ::MasterAccount::enabled = sub { 1 };
    is(LJ::MasterAccount::Session->from_flow(undef, undef), undef, "no pair, no session");
    is(LJ::MasterAccount::Session->from_flow(5, 0), undef, "no sessid, no session");
}

note("the domain-association file is carved out, and only that one path");
{
    my ($block) = $trans =~ /(if \(LJ::MasterAccount->is_master_host\(\$host\)\) \{.*?\n    \})/s;
    ok($block, "found the master-host branch");
    like($block, qr{\Qeq "/.well-known/apple-developer-domain-association.txt"\E},
         "the exact path Apple fetches is handed to the filesystem");
    like($block, qr/DECLINED\s*\n?\s*if \$uri eq "\/\.well-known/, "as DECLINED, like the favicon");
    like($block, qr/return Apache2::Const::NOT_FOUND\s*\n\s*unless LJ::MasterAccount->enabled && \$master_file/,
         "and everything else on this origin is still a 404");
    unlike($block, qr{\.well-known/"|\.well-known/\*|\Q=~\E.*well-known}, "no prefix or pattern -- one path");
}

note("the ID-token algorithm is the provider's, not ours");
{
    require LJ::MasterAccount::OIDC;
    # All three publish RSA/RS256 at their jwks_uri. Apple's ES256 is the
    # client secret we sign for it, in the opposite direction -- listing it
    # here would reject every Apple token before anything else is checked.
    is_deeply($LJ::MasterAccount::OIDC::ALLOWED_ALG{apple}, ['RS256'],
              "Apple ID tokens are verified as RS256");
    is_deeply($LJ::MasterAccount::OIDC::ALLOWED_ALG{google}, ['RS256'], "Google too");
    is_deeply($LJ::MasterAccount::OIDC::ALLOWED_ALG{microsoft}, ['RS256'], "and Microsoft");
    for my $p (keys %LJ::MasterAccount::OIDC::ALLOWED_ALG) {
        unlike(join(",", @{ $LJ::MasterAccount::OIDC::ALLOWED_ALG{$p} }), qr/none/i,
               "$p can never accept an unsigned token");
    }
    # and the other direction is still ES256, for Apple alone
    my ($sec) = $oidc_pm =~ /(sub _client_secret \{.*?\n\})/s;
    like($sec, qr/alg\s*=>\s*'ES256'/, "the client secret we sign for Apple is ES256");
    like($sec, qr/return \$c->\{client_secret\} unless \$p eq 'apple'/, "and only Apple's is signed at all");
}

note("a claim that is the string 'false' is not true");
{
    require LJ::MasterAccount::OIDC;
    # Apple sends email_verified as a string; a plain truth test makes
    # "false" verified, which decides whether a stranger can be told an
    # address already holds a keyring.
    is(LJ::MasterAccount::OIDC::_claim_true("true"), 1, "\"true\" is true");
    is(LJ::MasterAccount::OIDC::_claim_true("false"), 0, "\"false\" is NOT");
    is(LJ::MasterAccount::OIDC::_claim_true(1), 1, "a real 1 is true");
    is(LJ::MasterAccount::OIDC::_claim_true(0), 0, "a real 0 is not");
    is(LJ::MasterAccount::OIDC::_claim_true(undef), 0, "and a missing claim is not");
    like($oidc_pm, qr/email_verified=>_claim_true\(\$claims->\{email_verified\}\)/,
         "the callback normalises it rather than testing it raw");
}

note("every provider has its mark");
{
    for my $p (qw(google microsoft apple)) {
        ok(-s "$repo/htdocs/img/keyring/$p.svg", "$p.svg exists and is not empty");
    }
    my $svg = $slurp->("htdocs/img/keyring/apple.svg");
    like($svg, qr/<svg[^>]*viewBox=/, "apple.svg is an svg with a viewBox");
    like($svg, qr/fill="#000000"/, "drawn in black, as Apple's guidelines require on a light button");
    unlike($svg, qr/<script|onload=/i, "and carries no script");
}

1;
