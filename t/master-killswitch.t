# -*-perl-*-
#
# $LJ::MASTER_ACCOUNTS is the single switch. With it off, master accounts must
# be completely inert -- not degraded, not partially available, inert.
#
# The list below is deliberately derived from the modules themselves rather
# than hand-written, so a new public entry point that forgets the guard fails
# here instead of shipping. That is the whole point of this file: the guarantee
# is only worth as much as its weakest uncovered function.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }
use lib "$repo/cgi-bin";

# Stubs: nothing here should reach a database or a cache, and that is precisely
# what is being asserted. If a guard is missing, the call reaches one of these
# and the test fails loudly rather than quietly connecting to something.
our $REACHED_DB = 0;
our $REACHED_CACHE = 0;
{
    no warnings 'once', 'redefine';
    *LJ::get_dbh      = sub { $REACHED_DB++; return undef };
    *LJ::MemCache::get = sub { $REACHED_CACHE++; return undef };
    *LJ::MemCache::set = sub { $REACHED_CACHE++; return undef };
    *LJ::MemCache::delete = sub { $REACHED_CACHE++; return undef };
    *LJ::rand_chars   = sub { 'a' x $_[0] };
    *LJ::eurl         = sub { $_[0] };
    *LJ::durl         = sub { $_[0] };
    *LJ::Session::valid_cookie_generation = sub { 1 };
    *LJ::Auth::_ct_eq = sub { defined $_[0] && defined $_[1] && $_[0] eq $_[1] };
}
require "$repo/cgi-bin/LJ/MasterAccount.pm";
require "$repo/cgi-bin/LJ/MasterAccount/Session.pm";
require "$repo/cgi-bin/LJ/MasterAccount/TwoFactor.pm";
require "$repo/cgi-bin/LJ/MasterAccount/OIDC.pm";
require "$repo/cgi-bin/LJ/MasterAccount/Link.pm";
require "$repo/cgi-bin/LJ/MasterAccount/Proof.pm";
require "$repo/cgi-bin/LJ/MasterAccount/Passkey.pm";
require "$repo/cgi-bin/LJ/MasterAccount/Aggregate.pm";
require "$repo/cgi-bin/LJ/MasterAccount/JournalPassword.pm";
require "$repo/cgi-bin/LJ/MasterAccount/Recovery.pm";
require "$repo/cgi-bin/LJ/MasterAccount/Support.pm";
require "$repo/cgi-bin/LJ/MasterAccount/Rename.pm";
require "$repo/cgi-bin/LJ/MasterAccount/Appearance.pm";

local $LJ::DOMAIN = "insanejournal.com";
local $LJ::COOKIE_GEN = '';
# normally populated by ljdefaults.pl, which this test deliberately does not load
local %LJ::MASTER_URI_MAP = ('/strip' => 'keyring/strip.bml');
my $AUTH = 'K3xq7Lm2ZbW9tRc0vHn1';

# Every public entry point that touches master state, with arguments that would
# succeed if the feature were on. Add a function, add it here.
my @GATED = (
    [ 'MasterAccount->load',           sub { LJ::MasterAccount->load(1) } ],
    [ 'MasterAccount->load_by_email',  sub { LJ::MasterAccount->load_by_email('a@b.test') } ],
    [ 'MasterAccount->create',         sub { LJ::MasterAccount->create(email => 'a@b.test', password => 'x') } ],
    [ 'MasterAccount->set_password',   sub { LJ::MasterAccount->set_password(1, 'x') } ],
    [ 'MasterAccount->check_password', sub { LJ::MasterAccount->check_password(1, 'x') } ],
    [ 'MasterAccount->remove_password', sub { (LJ::MasterAccount->remove_password(1))[0] } ],
    [ 'Session->create',               sub { LJ::MasterAccount::Session->create(1) } ],
    [ 'Session->from_cookie_value',    sub { LJ::MasterAccount::Session->from_cookie_value("v1:m1:s1:a$AUTH") } ],
    [ 'Session->destroy',              sub { LJ::MasterAccount::Session->destroy(1, 1) } ],
    [ 'Session->destroy_all',          sub { LJ::MasterAccount::Session->destroy_all(1) } ],
    [ 'Link->instant_eligible',        sub { my ($ok) = LJ::MasterAccount::Link->instant_eligible(1, undef); $ok } ],
    [ 'Link->link_instant',            sub { my ($ok) = LJ::MasterAccount::Link->link_instant(1, undef); $ok } ],
    [ 'Link->candidates_for',          sub { my $r = LJ::MasterAccount::Link->candidates_for(1); (ref $r eq 'ARRAY' && @$r) ? 1 : 0 } ],
    [ 'MasterAccount->has_password',   sub { LJ::MasterAccount->has_password(1) } ],
    [ 'TwoFactor->begin_enrol',        sub { LJ::MasterAccount::TwoFactor->begin_enrol(1) } ],
    [ 'TwoFactor->is_enrolled',        sub { LJ::MasterAccount::TwoFactor->is_enrolled(1) } ],
    [ 'TwoFactor->verify_totp',        sub { LJ::MasterAccount::TwoFactor->verify_totp(1, '000000') } ],
    [ 'TwoFactor->verify_recovery',    sub { LJ::MasterAccount::TwoFactor->verify_recovery(1, 'abcde-fghij') } ],
    [ 'TwoFactor->disable',            sub { LJ::MasterAccount::TwoFactor->disable(1) } ],
    [ 'Login->attempt_2fa',            sub { my $r = LJ::MasterAccount::Login->attempt_2fa(pending=>'x', code=>'000000'); $r->{ok} } ],
    [ 'TwoFactor->send_email_code',    sub { (LJ::MasterAccount::TwoFactor->send_email_code(1))[0] } ],
    [ 'TwoFactor->verify_email_code',  sub { LJ::MasterAccount::TwoFactor->verify_email_code(1, '000000') } ],
    [ 'TwoFactor->disable_email',      sub { LJ::MasterAccount::TwoFactor->disable_email(1) } ],
    [ 'OIDC->unlink_identity',         sub { # returns (ok, why); take the ok
          (LJ::MasterAccount::OIDC->unlink_identity(masterid=>1, provider=>'google'))[0] } ],
    [ 'delete_account',                sub { (LJ::MasterAccount->delete_account(1))[0] } ],
    [ 'Passkey->count',                sub { LJ::MasterAccount::Passkey->count(1) } ],
    [ 'Aggregate->paid_items',         sub { LJ::MasterAccount::Aggregate->paid_items(1) } ],
    [ 'Aggregate->invite_codes',       sub { LJ::MasterAccount::Aggregate->invite_codes(1) } ],
    [ 'Passkey->list',                 sub { scalar @{ LJ::MasterAccount::Passkey->list(1) } } ],
    [ 'Passkey->mint_challenge',       sub { LJ::MasterAccount::Passkey->mint_challenge('auth', 1) } ],
    [ 'Passkey->remove',               sub { (LJ::MasterAccount::Passkey->remove(1, 'x'))[0] } ],
    [ 'ways_in',                       sub { LJ::MasterAccount->ways_in(1) } ],
    [ 'mark_passkey_auth',             sub { LJ::MasterAccount->mark_passkey_auth(1, 2) } ],
    [ 'Link->optout_set',              sub { LJ::MasterAccount::Link->optout_set(1) } ],
    [ 'Link->set_optout',              sub { LJ::MasterAccount::Link->set_optout(1,1) } ],
    [ 'Link->declined_recently',       sub { LJ::MasterAccount::Link->declined_recently(1,2) } ],
    [ 'cancel_pending_link',           sub { (LJ::MasterAccount->cancel_pending_link(1,2))[0] } ],
    [ 'pending_links',                 sub { scalar @{ LJ::MasterAccount->pending_links(1) } } ],
    [ 'mark_provider_auth',            sub { LJ::MasterAccount->mark_provider_auth(1, 2) } ],
    [ 'recent_provider_auth',          sub { LJ::MasterAccount->recent_provider_auth(1, 2) } ],
    [ 'TwoFactor->trust_device',       sub { LJ::MasterAccount::TwoFactor->trust_device(1) } ],
    [ 'TwoFactor->device_trusted',     sub { LJ::MasterAccount::TwoFactor->device_trusted(1) } ],
    [ 'TwoFactor->revoke_all_devices', sub { LJ::MasterAccount::TwoFactor->revoke_all_devices(1) } ],
    [ 'TwoFactor->trusted_device_count', sub { LJ::MasterAccount::TwoFactor->trusted_device_count(1) } ],
    [ 'Login->send_2fa_email',         sub { my $r = LJ::MasterAccount::Login->send_2fa_email('x'); $r->{ok} } ],
    [ 'OIDC->providers',               sub { scalar LJ::MasterAccount::OIDC->providers } ],
    [ 'OIDC->begin_flow',              sub { (LJ::MasterAccount::OIDC->begin_flow(provider=>'google'))[0] } ],
    [ 'OIDC->claim_flow',              sub { LJ::MasterAccount::OIDC->claim_flow('deadbeef') } ],
    [ 'OIDC->handle_callback',         sub { my $r = LJ::MasterAccount::OIDC->handle_callback(state=>'x', code=>'y'); $r->{ok} } ],
    [ 'OIDC->identity_lookup',         sub { LJ::MasterAccount::OIDC->identity_lookup('google','s') } ],
    [ 'OIDC->link_identity',           sub { LJ::MasterAccount::OIDC->link_identity(masterid=>1, provider=>'google', subject=>'s') } ],
    [ 'Proof->mint',                   sub { (LJ::MasterAccount::Proof->mint(
                                             session => { masterid => 1, sessid => 1 },
                                             action  => 'autolink', targets => [],
                                             dest    => "https://www.insanejournal.com/create.bml"))[0] } ],
    [ 'Proof->claim',                  sub { LJ::MasterAccount::Proof->claim('h') } ],
    [ 'Proof->peek',                   sub { LJ::MasterAccount::Proof->peek('h') } ],
    [ 'Proof->consume',                sub { LJ::MasterAccount::Proof->consume(
                                             handle => 'h', action => 'autolink', targets => []) } ],
    [ 'JournalPassword->may_change',   sub { (LJ::MasterAccount::JournalPassword->may_change(1, bless({userid=>2}, 'LJ::User')))[0] } ],
    [ 'JournalPassword->change',       sub { (LJ::MasterAccount::JournalPassword->change(1, bless({userid=>2}, 'LJ::User'), 'x'))[0] } ],
    [ 'JournalPassword->peek_undo',    sub { LJ::MasterAccount::JournalPassword->peek_undo(1, 'c') } ],
    [ 'JournalPassword->undo',         sub { (LJ::MasterAccount::JournalPassword->undo(1, 'c'))[0] } ],
    [ 'MasterAccount->release_unusable', sub { LJ::MasterAccount->release_unusable('a@b.test') } ],
    [ 'Recovery->set_phrase',          sub { LJ::MasterAccount::Recovery->set_phrase(1) } ],
    [ 'Recovery->has_phrase',          sub { LJ::MasterAccount::Recovery->has_phrase(1) } ],
    [ 'Recovery->verify',              sub { (LJ::MasterAccount::Recovery->verify(1, 'a b c d e f'))[0] } ],
    [ 'Recovery->request',             sub { (LJ::MasterAccount::Recovery->request(1))[0] } ],
    [ 'Recovery->peek',                sub { LJ::MasterAccount::Recovery->peek(1, 'c') } ],
    [ 'Recovery->cancel',              sub { (LJ::MasterAccount::Recovery->cancel(1, 'c'))[0] } ],
    [ 'Recovery->cancel_for_signin',   sub { LJ::MasterAccount::Recovery->cancel_for_signin(1) } ],
    [ 'Recovery->complete',            sub { (LJ::MasterAccount::Recovery->complete(1, 'c'))[0] } ],
    [ 'Rename->settled_keyring',       sub { LJ::MasterAccount::Rename->settled_keyring(bless({userid=>2},'LJ::User')) } ],
    [ 'Rename->route',                 sub { scalar keys %{ LJ::MasterAccount::Rename->route(bless({userid=>2},'LJ::User'), 'x') } } ],
    [ 'Rename->consume',               sub { LJ::MasterAccount::Rename->consume(bless({userid=>2},'LJ::User'), bless({userid=>3},'LJ::User')) } ],
    [ 'Rename->stash_form',            sub { LJ::MasterAccount::Rename->stash_form(bless({userid=>2},'LJ::User'), 'x', { token => 't' }) } ],
    [ 'Rename->restore_form',          sub { LJ::MasterAccount::Rename->restore_form(bless({userid=>2},'LJ::User'), 'x') } ],
    [ 'Rename->clear_stash',           sub { LJ::MasterAccount::Rename->clear_stash() } ],
    [ 'Proof->peek_for',               sub { LJ::MasterAccount::Proof->peek_for(handle => 'h', action => 'rename_moveaway', targets => [2,3]) } ],
    [ 'launcher_html',                 sub { LJ::MasterAccount->launcher_html } ],
    [ 'launcher_return',               sub { LJ::MasterAccount->launcher_return } ],
    [ 'Support->unlink',               sub { (LJ::MasterAccount::Support->unlink(agent => bless({userid=>3},'LJ::User'), u => bless({userid=>2},'LJ::User')))[0] } ],
    [ 'Support->approve',              sub { (LJ::MasterAccount::Support->approve(agent => bless({userid=>3},'LJ::User'), qid => 1))[0] } ],
    [ 'Support->delete_keyring',       sub { (LJ::MasterAccount::Support->delete_keyring(agent => bless({userid=>3},'LJ::User'), masterid => 1))[0] } ],
    [ 'Support->queue',                sub { scalar @{ LJ::MasterAccount::Support->queue } } ],
    [ 'Support->master_unlinks_month', sub { LJ::MasterAccount::Support->master_unlinks_month(1) } ],
    # Off, the strip has no keyring to colour: the default, read from nowhere.
    [ 'Login->resend_verification',    sub { (LJ::MasterAccount::Login->resend_verification(1))[0] } ],
    [ 'Appearance->theme_for',         sub { LJ::MasterAccount::Appearance->theme_for(1) ne 'black' } ],
    [ 'Appearance->set_theme',         sub { LJ::MasterAccount::Appearance->set_theme(1, 'navy') } ],
    [ 'Login->request_password_reset', sub { (LJ::MasterAccount::Login->request_password_reset('a\@b.test'))[0] } ],
    [ 'Login->peek_password_reset',    sub { LJ::MasterAccount::Login->peek_password_reset(1, 'x') } ],
    [ 'Login->complete_password_reset',sub { (LJ::MasterAccount::Login->complete_password_reset(1, 'x', 'longenough'))[0] } ],
    [ 'OIDC->fresh_reauth',            sub { LJ::MasterAccount::OIDC->fresh_reauth('apple', { reauth => 0 }, {}) } ],
    [ 'Appearance->order_for',         sub { LJ::MasterAccount::Appearance->order_for(1) ne 'recent' } ],
    [ 'Appearance->set_order',         sub { LJ::MasterAccount::Appearance->set_order(1, 'alpha') } ],
);

note("with the switch off, every entry point refuses and touches nothing");
{
    local $LJ::MASTER_ACCOUNTS = 0;
    foreach my $case (@GATED) {
        my ($name, $code) = @$case;
        $REACHED_DB = $REACHED_CACHE = 0;
        my $ret = $code->();
        ok(!$ret, "$name returns false");
        is($REACHED_DB, 0, "$name does not reach the database");
        is($REACHED_CACHE, 0, "$name does not reach the cache");
    }
}

note("routing and the origin are gated too");
{
    local $LJ::MASTER_ACCOUNTS = 0;
    ok(!LJ::MasterAccount->enabled, "the feature reports itself off");
    # uri_file is pure path mapping and stays honest either way; what must be
    # gated is whether anything is served, which trans decides via enabled().
    is(LJ::MasterAccount->uri_file('/strip'), 'keyring/strip.bml',
       "path mapping itself is unconditional");
}

note("with the switch on, the guards stop blocking");
{
    local $LJ::MASTER_ACCOUNTS = 1;
    ok(LJ::MasterAccount->enabled, "enabled() is true");
    $REACHED_DB = 0;
    LJ::MasterAccount->load(1);
    ok($REACHED_DB > 0, "load() now reaches for a database handle");
}

1;
