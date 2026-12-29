package LJ::MasterAccount::OIDC;
use strict;

use LJ::MasterAccount;

# External sign-in for keyrings: OpenID Connect authorization-code + PKCE.
#
# Everything here happens on the keyring origin, because that is the only host
# the master session cookie is ever set on. The whole job is: send the browser
# to a provider, get a signed id_token back, verify it hard, and map its
# (provider, subject) to a keyring. Email is never trusted and never selects a
# keyring: providers reassign addresses and some let tenants assert any
# address at all, so `sub` is the only stable identifier.
#
# Providers are configured in EFS ljconfig (%LJ::MASTER_OIDC), never the repo --
# they carry client secrets. An empty map means the feature is inert.

our $COOKIE_NAME = '__Host-ijoidc';

# Whether a provider's email claim is evidence of anything.
#
# Google and Apple verify the addresses they assert, so a verified claim from
# them means the person controls that mailbox. Microsoft's `common` authority
# is multi-tenant: anyone can stand up a tenant and assert any address they
# like, so its email claim proves only that someone signed in somewhere. The
# claim is still stored and displayed as a hint; what changes is whether it may
# be used to tell a stranger that an address already has a keyring here.
our %EMAIL_CLAIM_VERIFIED_BY = (
    google    => 1,
    apple     => 1,
    microsoft => 0,
);

sub email_claim_trusted {
    my (undef, $provider, $verified) = @_;
    return 0 unless $provider && $EMAIL_CLAIM_VERIFIED_BY{$provider};
    return $verified ? 1 : 0;
}

# Signature algorithms we will accept on an ID TOKEN, per provider. Never read
# from the token header as authority, never 'none'.
#
# All three sign ID tokens RS256 -- Apple included. Apple's ES256 belongs to a
# different key in the opposite direction: the client secret WE sign for it
# (see _client_secret). Listing ES256 here would reject every Apple token at
# the allow-list, before anything else is looked at, and the only symptom
# would be "we could not verify the provider's response". If this ever has to
# change, read the provider's own jwks_uri and match what it publishes rather
# than what its documentation implies.
our %ALLOWED_ALG = (
    google    => ['RS256'],
    microsoft => ['RS256'],
    apple     => ['RS256'],
);

sub _db { return undef unless LJ::MasterAccount->enabled; return LJ::get_dbh("masteracct"); }

# What each provider is asked to make a confirm-it's-you login fresh rather
# than silent. Google honours max_age=0 by asking for the password again;
# Microsoft takes prompt=login. Apple's web sign-in always asks the person to
# act, so it needs nothing added.
our %FRESH_LOGIN = (
    google    => { max_age => 0 },
    microsoft => { prompt  => 'login' },
);
# Providers whose fresh-login request cannot be passed silently, so a
# confirm-it's-you flow that returns no auth_time still counts. Google is not
# here: without auth_time there is no telling whether it honoured max_age.
our %FRESH_LOGIN_FORCED = (microsoft => 1, apple => 1);

sub _ua {
    require LWP::UserAgent;   # not loaded by default in this context
    my $ua = LWP::UserAgent->new(timeout => 8, max_size => 256*1024);
    $ua->agent("InsaneJournal-keyring/1.0");
    return $ua;
}

# --- provider config ---------------------------------------------------------

# The providers that are both known and fully configured. A half-filled entry
# (no client_id) is treated as absent so a typo cannot half-enable a button.
sub providers {
    return () unless LJ::MasterAccount->enabled;
    my @out;
    foreach my $p (sort keys %LJ::MASTER_OIDC) {
        my $c = $LJ::MASTER_OIDC{$p};
        next unless ref $c eq 'HASH' && $c->{client_id} && $c->{issuer};
        next unless $ALLOWED_ALG{$p};   # only providers we know how to verify
        push @out, $p;
    }
    return @out;
}

sub provider_conf {
    my (undef, $p) = @_;
    return undef unless defined $p && grep { $_ eq $p } LJ::MasterAccount::OIDC->providers;
    return $LJ::MASTER_OIDC{$p};
}

# --- discovery + JWKS --------------------------------------------------------

# The provider's OpenID configuration. Cached; endpoints may also be pinned in
# config to skip the fetch. Returns a hashref or undef.
sub discovery {
    my (undef, $p) = @_;
    my $c = LJ::MasterAccount::OIDC->provider_conf($p) or return undef;

    # config may pin endpoints outright
    if ($c->{authorization_endpoint} && $c->{token_endpoint} && $c->{jwks_uri}) {
        return { authorization_endpoint => $c->{authorization_endpoint},
                 token_endpoint => $c->{token_endpoint},
                 jwks_uri => $c->{jwks_uri}, issuer => $c->{issuer} };
    }

    my $prefix = LJ::MasterAccount->memcache_prefix;
    my $memkey = $prefix ? "$prefix:oidcdisco:$p" : undef;
    if ($memkey) {
        my $cached = LJ::MemCache::get($memkey);
        return _json_decode($cached) if $cached;
    }

    my $url = $c->{issuer};
    $url =~ s!/$!!;
    $url .= "/.well-known/openid-configuration";
    my $res = _ua()->get($url);
    return undef unless $res->is_success;
    my $doc = _json_decode($res->decoded_content) or return undef;
    return undef unless $doc->{authorization_endpoint} && $doc->{token_endpoint}
                     && $doc->{jwks_uri} && $doc->{issuer};

    LJ::MemCache::set($memkey, $res->decoded_content, $LJ::MASTER_OIDC_DISCO_TTL || 86400)
        if $memkey;
    return $doc;
}

# The provider's signing keys, as a JWK Set hashref { keys => [...] }. The
# previous set is retained under a second key so a token signed just before a
# rotation still verifies. A miss simply refetches -- no DB fallback needed.
sub jwks {
    my (undef, $p, %opts) = @_;
    my $disco = LJ::MasterAccount::OIDC->discovery($p) or return undef;
    my $prefix = LJ::MasterAccount->memcache_prefix;
    my $memkey = $prefix ? "$prefix:jwks:$p" : undef;

    unless ($opts{force}) {
        if ($memkey) {
            my $cached = LJ::MemCache::get($memkey);
            return _json_decode($cached) if $cached;
        }
    }

    my $res = _ua()->get($disco->{jwks_uri});
    return undef unless $res->is_success;
    my $set = _json_decode($res->decoded_content);
    return undef unless $set && ref $set->{keys} eq 'ARRAY';

    if ($memkey) {
        # keep the outgoing set as "previous" so mid-rotation stays covered
        my $old = LJ::MemCache::get($memkey);
        LJ::MemCache::set("$memkey:prev", $old, $LJ::MASTER_JWKS_TTL || 43200) if $old;
        LJ::MemCache::set($memkey, $res->decoded_content, $LJ::MASTER_JWKS_TTL || 43200);
    }
    return $set;
}

# --- the flow ----------------------------------------------------------------

# Start a sign-in: mint state/nonce/PKCE and a browser-binding cookie, store the
# flow, and return the provider authorization URL to redirect to. Returns
# ($url) or (undef, $reason). Never returns a URL if the flow row was not
# stored -- otherwise the callback's atomic claim could never succeed.
sub begin_flow {
    my (undef, %args) = @_;
    my $p = $args{provider};
    my $c = LJ::MasterAccount::OIDC->provider_conf($p) or return (undef, 'noprovider');
    my $disco = LJ::MasterAccount::OIDC->discovery($p) or return (undef, 'nodiscovery');

    my $dbh = _db() or return (undef, 'disabled');

    require Crypt::Misc;
    require Digest::SHA;

    my $state    = LJ::rand_chars(32);
    my $nonce    = LJ::rand_chars(32);
    my $verifier = LJ::rand_chars(64);                      # PKCE code_verifier
    my $challenge = Crypt::Misc::encode_b64u(Digest::SHA::sha256($verifier));
    $challenge =~ s/=+$//;
    my $bindval  = LJ::rand_chars(32);
    my $bindhash = Digest::SHA::sha256_hex($bindval);

    # attacker-supplied; never an open redirect
    require LJ::MasterAccount::Switch;
    my $returnurl = LJ::MasterAccount::Switch->validate_return($args{returnurl});

    my $now = time();
    # The keyring that started this, if one did. The callback prefers the
    # cookie and falls back to this; see the column's note in the schema.
    my $sess = $args{session};
    my $reauth = ($args{reauth} && $sess) ? 1 : 0;
    $dbh->do(
        "INSERT INTO master_oidc_flow (state, provider, nonce, verifier, " .
        "bindhash, returnurl, masterid, sessid, reauth, timecreate) VALUES (?,?,?,?,?,?,?,?,?,?)",
        undef, $state, $p, $nonce, $verifier, $bindhash, $returnurl,
        ($sess ? ($sess->{masterid}, $sess->{sessid}) : (undef, undef)), $reauth, $now);
    return (undef, 'dberr') if $dbh->err;

    if (my $prefix = LJ::MasterAccount->memcache_prefix) {
        LJ::MemCache::set("$prefix:oidcflow:$state",
            join("\0", $p, $nonce, $verifier, $bindhash, $returnurl, $now),
            $LJ::MASTER_OIDC_FLOW_TTL || 600);
    }

    # bind the browser: no authority, ≤10 min, only ever compared to bindhash.
    # SameSite=None because Apple's form_post callback is a cross-site POST and
    # Lax would drop the cookie there.
    LJ::Session::set_cookie(
        $COOKIE_NAME => $bindval, path => '/', http_only => 1, secure => 1,
        samesite => 'None');

    my $redirect_uri = LJ::MasterAccount::OIDC->redirect_uri;
    my %q = (
        response_type         => 'code',
        client_id             => $c->{client_id},
        redirect_uri          => $redirect_uri,
        scope                 => ($c->{scopes} || 'openid email'),
        state                 => $state,
        nonce                 => $nonce,
        code_challenge        => $challenge,
        code_challenge_method => 'S256',
    );
    # Apple requires form_post when email scope is requested; others use query.
    $q{response_mode} = 'form_post' if $p eq 'apple';
    %q = (%q, %{ $FRESH_LOGIN{$p} || {} }) if $reauth;

    my $url = $disco->{authorization_endpoint};
    $url .= ($url =~ /\?/ ? '&' : '?') .
            join('&', map { LJ::eurl($_) . '=' . LJ::eurl($q{$_}) } sort keys %q);
    return ($url);
}

sub redirect_uri { return "$LJ::MASTER_SITEROOT/keyring/oidc.bml"; }

# Claim a flow by state: single-use. Fetches the row, then a conditional DELETE
# that must remove exactly one row is the claim -- two concurrent callbacks
# cannot both win. The memcached copy is dropped in the same step. Refuses a
# row older than the TTL even if the reaper has not run.
sub claim_flow {
    my (undef, $state) = @_;
    return undef unless defined $state && $state =~ /\A\w{1,64}\z/;
    my $dbh = _db() or return undef;

    my $row = $dbh->selectrow_hashref(
        "SELECT provider, nonce, verifier, bindhash, returnurl, " .
        "masterid, sessid, reauth, timecreate " .
        "FROM master_oidc_flow WHERE state=?", undef, $state);

    my $prefix = LJ::MasterAccount->memcache_prefix;
    LJ::MemCache::delete("$prefix:oidcflow:$state") if $prefix;

    return undef unless $row;
    my $claimed = $dbh->do(
        "DELETE FROM master_oidc_flow WHERE state=?", undef, $state);
    return undef unless $claimed && $claimed == 1;   # lost the race, or already spent

    return undef unless $row->{timecreate}
        && $row->{timecreate} > time() - ($LJ::MASTER_OIDC_FLOW_TTL || 600);
    return $row;
}

# The callback. Claims the flow, checks the browser binding, exchanges the code,
# verifies the id_token hard, and returns the verified identity.
# Returns { ok=>1, provider, subject, email, returnurl, masterid, sessid }
# or { ok=>0, error }.
sub handle_callback {
    my (undef, %args) = @_;
    return { ok=>0, error=>'disabled' } unless LJ::MasterAccount->enabled;

    my $state = $args{state};
    my $code  = $args{code};
    my $flow = LJ::MasterAccount::OIDC->claim_flow($state)
        or return { ok=>0, error=>'badstate' };
    my $p = $flow->{provider};
    my $c = LJ::MasterAccount::OIDC->provider_conf($p)
        or return { ok=>0, error=>'noprovider' };

    return { ok=>0, error=>'nocode' } unless defined $code && length $code;

    # browser binding: the cookie value must hash to what we stored
    require Digest::SHA;
    my $bindval = $args{bindval};
    return { ok=>0, error=>'badbind' }
        unless defined $bindval && length $bindval
            && Digest::SHA::sha256_hex($bindval) eq $flow->{bindhash};

    my $disco = LJ::MasterAccount::OIDC->discovery($p)
        or return { ok=>0, error=>'nodiscovery' };

    # exchange the code for tokens
    my %form = (
        grant_type    => 'authorization_code',
        code          => $code,
        redirect_uri  => LJ::MasterAccount::OIDC->redirect_uri,
        client_id     => $c->{client_id},
        client_secret => LJ::MasterAccount::OIDC->_client_secret($p, $c),
        code_verifier => $flow->{verifier},
    );
    my $tres = _ua()->post($disco->{token_endpoint}, \%form);
    return { ok=>0, error=>'tokenexchange' } unless $tres->is_success;
    my $tok = _json_decode($tres->decoded_content) or return { ok=>0, error=>'tokenexchange' };
    my $idt = $tok->{id_token} or return { ok=>0, error=>'noidtoken' };

    my $claims = LJ::MasterAccount::OIDC->verify_id_token($p, $idt, $flow->{nonce}, $c);
    return { ok=>0, error=>'badtoken' } unless $claims;

    return { ok=>1, provider=>$p, subject=>$claims->{sub},
             email=>$claims->{email},
             email_verified=>_claim_true($claims->{email_verified}),
             reauth=>($flow->{reauth} ? 1 : 0),
             fresh=>LJ::MasterAccount::OIDC->fresh_reauth($p, $flow, $claims),
             auth_time=>$claims->{auth_time},
             masterid=>$flow->{masterid}, sessid=>$flow->{sessid},
             returnurl=>$flow->{returnurl} };
}

# Was this a confirm-it's-you flow that ended in a login the person actually
# performed just now? A provider sign-in normally passes silently in a browser
# already signed in to the provider, which is the walked-away browser a
# step-up exists to stop, so it counts in place of a password only when it is
# provably fresh: auth_time (when the provider last really authenticated them)
# no earlier than the flow began, give or take clock skew. A provider that
# returns no auth_time counts only if its re-login request cannot be passed
# silently (%FRESH_LOGIN). Returns 1 or 0.
sub fresh_reauth {
    my (undef, $p, $flow, $claims) = @_;
    return 0 unless $flow && $flow->{reauth} && $claims;
    my $at = $claims->{auth_time};
    if (defined $at && $at =~ /\A\d+\z/) {
        return $at >= ($flow->{timecreate} || 0) - 60 ? 1 : 0;
    }
    return $FRESH_LOGIN_FORCED{$p} ? 1 : 0;
}

# The issuer a provider mints tokens under is the one its discovery document
# declares, which is not always the authority we fetched that document from.
# Microsoft's multi-tenant authority declares a TEMPLATED issuer
# ("https://login.microsoftonline.com/{tenantid}/v2.0") and signs each token
# with the caller's real tenant GUID in both iss and tid, so comparing against
# the configured authority can never match. Substituting the token's own tid
# into the declared template still pins iss to the provider and to the tenant
# that signed the token -- it does not accept an arbitrary iss.
sub _iss_ok {
    my ($claims, $declared) = @_;
    return 0 unless defined $declared && length $declared;
    my $iss = $claims->{iss};
    return 0 unless defined $iss && length $iss;

    if ($declared =~ /\{tenantid\}/) {
        my $tid = $claims->{tid};
        # a GUID and nothing else, so a crafted tid cannot reshape the URL
        return 0 unless defined $tid
            && $tid =~ /\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/;
        $declared =~ s/\{tenantid\}/$tid/g;
    }
    return $iss eq $declared ? 1 : 0;
}

# Verify an id_token: signature under the provider's JWKS with a per-provider
# algorithm allow-list, then iss / aud / exp / nonce explicitly. Returns the
# claims hashref or undef. Fails closed on any error -- never a partial trust.
sub verify_id_token {
    my (undef, $p, $jwt, $expect_nonce, $c) = @_;
    $c ||= LJ::MasterAccount::OIDC->provider_conf($p) or return undef;
    my $algs = $ALLOWED_ALG{$p} or return undef;

    require Crypt::JWT;

    my $jwks = LJ::MasterAccount::OIDC->jwks($p) or return undef;

    my $claims = eval {
        Crypt::JWT::decode_jwt(
            token        => $jwt,
            kid_keys     => $jwks,
            accepted_alg => $algs,           # allow-list; 'none' can never match
            verify_exp   => 1,
            verify_iat   => 0,
            leeway       => 60,
        );
    };
    # a kid we do not have may be a just-rotated key: refetch once and retry
    if ($@ || !$claims) {
        my $fresh = LJ::MasterAccount::OIDC->jwks($p, force => 1) or return undef;
        $claims = eval {
            Crypt::JWT::decode_jwt(token=>$jwt, kid_keys=>$fresh,
                accepted_alg=>$algs, verify_exp=>1, verify_iat=>0, leeway=>60);
        };
        return undef if $@ || !$claims;
    }

    # explicit claim checks -- decode_jwt verified the signature and exp, these
    # are the ones that bind the token to us and to this flow.
    my $disco_v = LJ::MasterAccount::OIDC->discovery($p);
    return undef unless $disco_v && _iss_ok($claims, $disco_v->{issuer});
    return undef unless _aud_ok($claims->{aud}, $c->{client_id});
    return undef unless defined $claims->{sub} && length $claims->{sub};
    return undef unless defined $expect_nonce && $claims->{nonce}
                     && $claims->{nonce} eq $expect_nonce;

    return $claims;
}

# Apple sends email_verified as the string "true" or "false", not a boolean,
# and a plain truth test makes "false" mean verified -- which feeds
# email_claim_trusted, and so decides whether a stranger may be told that an
# address already holds a keyring. Anything that is not an affirmative is not
# one.
sub _claim_true {
    my $v = shift;
    return 0 unless defined $v;
    return $v ? 1 : 0 if ref \$v eq 'SCALAR' && $v =~ /\A[01]\z/;
    return 1 if $v eq '1' || lc($v) eq 'true';
    return 0;
}

# aud may be a string or an array; our client_id must be present.
sub _aud_ok {
    my ($aud, $client_id) = @_;
    return 0 unless defined $aud && defined $client_id;
    if (ref $aud eq 'ARRAY') { return scalar grep { $_ eq $client_id } @$aud; }
    return $aud eq $client_id ? 1 : 0;
}

# Apple's client_secret is a short-lived ES256 JWT it must generate; the others
# use a static string from config.
sub _client_secret {
    my (undef, $p, $c) = @_;
    return $c->{client_secret} unless $p eq 'apple';

    require Crypt::JWT;
    my $now = time();
    return Crypt::JWT::encode_jwt(
        payload => {
            iss => $c->{team_id}, iat => $now, exp => $now + 3600,
            aud => 'https://appleid.apple.com', sub => $c->{client_id},
        },
        key           => \($c->{private_key}),
        alg           => 'ES256',
        extra_headers => { kid => $c->{key_id} },
    );
}

# --- identity mapping --------------------------------------------------------

# (provider, subject) -> masterid, or undef. Never keyed on email.
sub identity_lookup {
    my (undef, $provider, $subject) = @_;
    return undef unless LJ::MasterAccount->enabled;
    return undef unless defined $provider && defined $subject && length $subject;
    my $dbh = _db() or return undef;
    my $mid = $dbh->selectrow_array(
        "SELECT masterid FROM master_identity WHERE provider=? AND subject=?",
        undef, $provider, $subject);
    if ($mid) {
        $dbh->do("UPDATE master_identity SET timeused=? WHERE provider=? AND subject=?",
                 undef, time(), $provider, $subject);
    }
    return $mid;
}

# Attach a provider to a keyring. The caller has proven control of that keyring
# (a live master session, or credentials) -- so a provider can never be linked
# to an account the user cannot already reach. INSERT IGNORE: linking twice is a
# no-op, and the (provider, subject) primary key stops one identity mapping to two.
sub link_identity {
    my (undef, %args) = @_;
    return 0 unless LJ::MasterAccount->enabled;
    my ($mid, $provider, $subject, $email) = @args{qw(masterid provider subject email)};
    return 0 unless $mid && defined $provider && defined $subject && length $subject;
    my $dbh = _db() or return 0;

    # refuse if this identity already belongs to a different keyring
    my $existing = $dbh->selectrow_array(
        "SELECT masterid FROM master_identity WHERE provider=? AND subject=?",
        undef, $provider, $subject);
    return ($existing == $mid ? 1 : 0) if $existing;

    $dbh->do("INSERT INTO master_identity (provider, subject, masterid, email, timecreate) " .
             "VALUES (?,?,?,?,?)",
             undef, $provider, $subject, $mid, $email, time());
    return $dbh->err ? 0 : 1;
}

sub identities_for {
    my (undef, $masterid) = @_;
    return [] unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return [];
    return $dbh->selectall_arrayref(
        "SELECT provider, subject, email, timecreate FROM master_identity " .
        "WHERE masterid=? ORDER BY provider", { Slice=>{} }, $masterid) || [];
}

# Remove a provider link. Refuses to remove the LAST way into a keyring: one
# created through a provider may have no password, so unlinking its only
# identity would lock the owner out with no recovery path.
sub unlink_identity {
    my (undef, %args) = @_;
    my ($masterid, $provider) = @args{ qw(masterid provider) };
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    return (0, 'generic')  unless $masterid && defined $provider && length $provider;
    my $dbh = _db() or return (0, 'generic');

    my $ids = LJ::MasterAccount::OIDC->identities_for($masterid);
    return (0, 'notlinked') unless grep { $_->{provider} eq $provider } @$ids;

    # Every kind of credential counts, not just providers and the password:
    # with passkeys there are three, and this is the one place the rule lives.
    return (0, 'lastway') if LJ::MasterAccount->ways_in($masterid) <= 1;

    $dbh->do("DELETE FROM master_identity WHERE masterid=? AND provider=?",
             undef, $masterid, $provider);
    return (0, 'generic') if $dbh->err;

    require LJ::MasterAccount::Login;
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'oidc_unlink',
        actorid => $masterid, actortype => 'S', detail => $provider);
    return (1, undef);
}

# When a verified identity belongs to no keyring yet, its details are stashed
# under a one-shot handle carried in __Host-ijlinkid, so the "sign in to your
# keyring and link this" or "create a keyring" step can link it afterwards
# without re-running the provider round-trip. The stash holds a verified fact,
# not a credential; it grants nothing until the user proves control of a keyring
# (by signing in or creating one). Single-use, short-lived.
our $LINK_COOKIE = '__Host-ijlinkid';

sub stash_verified {
    my (undef, %args) = @_;
    return undef unless LJ::MasterAccount->enabled;
    my $prefix = LJ::MasterAccount->memcache_prefix or return undef;
    my $handle = LJ::rand_chars(32);
    LJ::MemCache::set("$prefix:oidclink:$handle",
        join("\0", $args{provider} // '', $args{subject} // '', $args{email} // '',
             ($args{email_verified} ? 1 : 0)),
        $LJ::MASTER_OIDC_FLOW_TTL || 600);
    LJ::Session::set_cookie($LINK_COOKIE => $handle, path => '/',
        http_only => 1, secure => 1, samesite => 'Lax');
    return $handle;
}

# Read (without consuming) the stashed identity for the current browser.
sub peek_verified {
    my (undef, $handle) = @_;
    return undef unless LJ::MasterAccount->enabled;
    my $prefix = LJ::MasterAccount->memcache_prefix or return undef;
    return undef unless defined $handle && $handle =~ /\A\w{1,64}\z/;
    my $v = LJ::MemCache::get("$prefix:oidclink:$handle") or return undef;
    # limit 4: the trailing field is the verified flag, and an email containing
    # a NUL cannot occur -- the split limit is what keeps a later field from
    # being swallowed into the one before it.
    my ($provider, $subject, $email, $verified) = split /\0/, $v, 4;
    return { provider => $provider, subject => $subject, email => $email,
             email_verified => ($verified ? 1 : 0) };
}

# Consume the stash and link the identity to a keyring the caller has already
# proven the user controls. Single-use: the stash is deleted first.
sub consume_and_link {
    my (undef, $handle, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $v = LJ::MasterAccount::OIDC->peek_verified($handle) or return 0;
    my $prefix = LJ::MasterAccount->memcache_prefix;
    LJ::MemCache::delete("$prefix:oidclink:$handle") if $prefix;
    LJ::MasterAccount::OIDC->clear_link_cookie;
    return LJ::MasterAccount::OIDC->link_identity(
        masterid => $masterid, provider => $v->{provider},
        subject => $v->{subject}, email => $v->{email});
}

sub link_handle_from_header {
    my (undef, $header) = @_;
    return undef unless defined $header && length $header;
    for my $pair (split /;/, $header) {
        $pair =~ s/\A\s+//;
        return $1 if $pair =~ /\A\Q$LINK_COOKIE\E=(.*)\z/s;
    }
    return undef;
}

sub clear_link_cookie {
    LJ::Session::set_cookie($LINK_COOKIE => "", path=>'/', http_only=>1,
                            secure=>1, samesite=>'Lax', delete=>1);
}

sub _json_decode {
    my $s = shift;
    return undef unless defined $s && length $s;
    require JSON;
    my $d = eval { JSON->new->utf8->decode($s) };
    return $@ ? undef : $d;
}

# Read the browser-binding cookie from the raw header, hard-failing on a
# duplicate the way every other __Host- cookie here does.
sub bindval_from_header {
    my (undef, $header) = @_;
    return (undef, undef) unless defined $header && length $header;
    my @found;
    for my $pair (split /;/, $header) {
        $pair =~ s/\A\s+//;
        next unless $pair =~ /\A\Q$COOKIE_NAME\E=(.*)\z/s;
        push @found, $1;
    }
    return (undef, undef)       unless @found;
    return (undef, 'duplicate') if @found > 1;
    return ($found[0], undef);
}

sub clear_cookie {
    LJ::Session::set_cookie($COOKIE_NAME => "", path=>'/', http_only=>1,
                            secure=>1, samesite=>'None', delete=>1);
}

# A provider sign-in button, drawn the way each provider requires rather than
# as a bare link.
#
# Google and Microsoft both publish brand rules for these: their own mark, on a
# white field, with wording from a short allowed list. Following them is not
# decoration -- a button that looks unofficial is exactly what a phishing page
# looks like, so the familiar shape is doing security work as well as brand
# work. Sizes and colours here are theirs, not ours.
#
# Styled inline rather than through a stylesheet because the keyring pages load
# none, and a button that arrives unstyled while its CSS 404s is worse than a
# plain link.
our %BUTTON = (
    google    => { border => '#dadce0', fg => '#3c4043', icon => 18,
                   font => "'Roboto',Arial,sans-serif" },
    microsoft => { border => '#8c8c8c', fg => '#5e5e5e', icon => 20,
                   font => "'Segoe UI',Tahoma,sans-serif" },
    apple     => { border => '#000000', fg => '#000000', icon => 18,
                   font => "-apple-system,'Helvetica Neue',sans-serif" },
);

sub button_html {
    my (undef, %args) = @_;
    my $p     = $args{provider} or return '';
    my $href  = $args{href}     or return '';
    my $label = defined $args{label} ? $args{label} : ucfirst($p);

    my $b = $BUTTON{$p};
    # An unknown provider still gets a usable control rather than nothing.
    return "<a class='keyring-oidc-btn' href='" . LJ::ehtml($href) . "'>" .
           LJ::ehtml($label) . "</a>" unless $b;

    my $icon = "$LJ::IMGPREFIX/keyring/$p.svg";

    # The 40px height is from the providers' own specifications; the button
    # must not be smaller than this or the mark stops being legible.
    my $style = join('',
        "display:inline-flex;align-items:center;gap:10px;",
        "height:40px;padding:0 14px;margin:0 8px 8px 0;",
        "border:1px solid $b->{border};border-radius:4px;",
        "background:#fff;color:$b->{fg};",
        "font-family:$b->{font};font-size:14px;font-weight:500;",
        "text-decoration:none;white-space:nowrap;vertical-align:middle;");

    return "<a class='keyring-oidc-btn keyring-oidc-$p' " .
           "href='" . LJ::ehtml($href) . "' style='" . LJ::ehtml($style) . "'>" .
           "<img src='" . LJ::ehtml($icon) . "' alt='' width='$b->{icon}' " .
           "height='$b->{icon}' style='display:block' />" .
           "<span>" . LJ::ehtml($label) . "</span></a>";
}

1;
