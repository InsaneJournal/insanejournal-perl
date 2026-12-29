# -*-perl-*-
#
# Adding a way into a keyring -- a passkey, an authenticator, a provider --
# needs a step-up, because whatever is added from a walked-away session then
# satisfies every step-up after it. The step-up happens a page before the write
# (the write waits on a browser prompt or a provider round trip), so it leaves a
# session-bound marker that the write spends. This pins the marker and checks
# that each of the three writes is behind it.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::TwoFactor;

sub slurp { my $f = shift; local $/; open my $fh, "<", "$repo/$f" or die "$f: $!"; return <$fh>; }

our ($ENABLED, %MC) = (1);
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled         = sub { $ENABLED };
    *LJ::MasterAccount::memcache_prefix = sub { $ENABLED ? 'ma' : undef };
    *LJ::MemCache::get    = sub { $MC{$_[0]} };
    *LJ::MemCache::set    = sub { $MC{$_[0]} = $_[1]; 1 };
    *LJ::MemCache::delete = sub { delete $MC{$_[0]}; 1 };
    # the wrapping is AES + HMAC and has its own tests; here only the binding matters
    *LJ::MasterAccount::TwoFactor::_wrap_secret   = sub { "w:$_[0]" };
    *LJ::MasterAccount::TwoFactor::_unwrap_secret = sub { my $v = shift; defined $v && $v =~ /^w:(.*)$/ ? $1 : undef };
}

note("the marker");
{
    local %MC;
    ok(!LJ::MasterAccount->recent_credential_add(7, 11), "nothing unlocked to begin with");
    ok(LJ::MasterAccount->mark_credential_add(7, 11), "a step-up unlocks");
    ok(LJ::MasterAccount->recent_credential_add(7, 11), "for that session");
    ok(!LJ::MasterAccount->recent_credential_add(7, 12), "not for another session on the same keyring");
    ok(!LJ::MasterAccount->recent_credential_add(8, 11), "nor another keyring");
    ok(LJ::MasterAccount->consume_credential_add(7, 11), "the write spends it");
    ok(!LJ::MasterAccount->consume_credential_add(7, 11), "once");
    local $ENABLED = 0;
    ok(!LJ::MasterAccount->mark_credential_add(7, 11), "switched off: nothing is marked");
}

note("the authenticator secret is held server-side, per session");
{
    local %MC;
    ok(LJ::MasterAccount::TwoFactor->stash_enrol(7, 11, 'JBSWY3DPEHPK3PXP'), "stashed at begin");
    is(LJ::MasterAccount::TwoFactor->stashed_enrol(7, 11), 'JBSWY3DPEHPK3PXP', "read back at complete");
    is(LJ::MasterAccount::TwoFactor->stashed_enrol(7, 12), undef, "another session has none");
    LJ::MasterAccount::TwoFactor->clear_enrol(7, 11);
    is(LJ::MasterAccount::TwoFactor->stashed_enrol(7, 11), undef, "cleared once enrolled");
}

note("the authenticator page never takes the secret from the form");
{
    my $src = slurp("htdocs/keyring/twofactor.bml");
    unlike($src, qr/\$POST\{\s*'?secret'?\s*\}/, "no \$POST{secret} anywhere");
    unlike($src, qr/html_hidden\([^)]*\bsecret\s*=>/, "and no hidden secret field");
    like($src, qr/stash_enrol\(\$mid, \$sess->\{sessid\}/, "begin stashes it for this session");
    like($src, qr/stashed_enrol\(\$mid, \$sess->\{sessid\}\)/, "complete reads it back");
}

note("passkey registration is behind the marker");
{
    my $src = slurp("htdocs/keyring/passkey.bml");
    my ($reg) = $src =~ /if \(\$action eq 'register'\) \{(.*?)\n    \}\n/s;
    ok($reg, "found the register branch");
    my $check = index($reg // '', 'recent_credential_add');
    my $write = index($reg // '', 'complete_registration');
    my $spend = index($reg // '', 'consume_credential_add');
    ok($check >= 0 && $check < $write, "the marker is checked before the key is stored");
    ok($spend > $write, "and spent after");
    my ($opt) = $src =~ /if \(\$mode eq 'register'\) \{(.*?)\n        \}\n/s;
    like($opt // '', qr/recent_credential_add/, "the challenge is not even issued without it");

    my $page = slurp("htdocs/keyring/passkeys.bml");
    my ($add) = $page =~ /(if \(LJ::did_post\(\) && \(\$POST\{action\} \|\| ''\) eq 'add'.*?\n    \})\n/s;
    ok($add, "found the page's add step-up");
    my $verify = index($add // '', 'step_up_ok->()');
    my $mark   = index($add // '', 'mark_credential_add(');
    my $redir  = index($add // '', 'BML::redirect(');
    ok($verify >= 0 && $mark > $verify, "the page marks only after its step-up passed");
    # The add button's script reloads the page once the key is stored. If that
    # page were the response to the step-up POST, the reload would resubmit a
    # spent step-up and show "That was not correct" over a key that was added.
    ok($redir > $mark, "and then redirects, so the page with the button is a GET");
    like($add // '', qr{BML::redirect\("\$LJ::MASTER_SITEROOT/keyring/passkeys\.bml"\)\s*\n\s*unless \@add_errors},
         "back to this page, only on success");
}

note("linking a provider is behind the marker");
{
    my $src = slurp("htdocs/keyring/oidc.bml");
    my $spend = index($src, 'consume_credential_add(');
    my $link  = index($src, 'OIDC->link_identity(');
    ok($spend >= 0 && $link > $spend, "the callback spends the marker before linking a new provider");
    like($src, qr/mark_credential_add\(\$mid, \$lsess->\{sessid\}\)/, "the link page marks after its step-up");
    like(slurp("htdocs/keyring/security.bml"), qr/oidc\.bml\?mode=link&provider=/,
         "and the security page sends people through it");
}
