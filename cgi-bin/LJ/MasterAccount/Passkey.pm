package LJ::MasterAccount::Passkey;

# Passkeys (WebAuthn) as a keyring sign-in.
#
# A passkey is a private key held by an authenticator, scoped to one RP ID,
# that signs a server-issued challenge. Registered under the keyring origin it
# is unusable against the journal origin -- the browser enforces that, so the
# origin separation built for the cookie is what makes this safe here and
# nowhere else on the site.
#
# The one thing the verifying library does not tell us is whether the user was
# verified (PIN or biometric), and that bit decides whether an assertion counts
# as one factor or two. It is read here from the authenticator data the library
# has just checked the signature over -- evidence, not a hint. userVerification
# in the request is a preference the client may ignore; only the signed flag
# counts.

use strict;
use Crypt::Misc ();
use Digest::SHA ();
use LJ::MasterAccount;

our $CHALLENGE_COOKIE = '__Host-ijwebauthn';

sub _db { return LJ::get_dbh("masteracct"); }

# The RP ID is the keyring origin's host, and an authenticator scopes every
# credential to it. Beta and production share the passkey table but not an RP
# ID, so each row records the one it was registered under and every read is
# for the current one: a credential that cannot be asserted here is not listed
# here, and does not count as a way in here.
sub rp_id  { return $LJ::MASTER_DOMAIN; }
sub origin { return $LJ::MASTER_SITEROOT; }

# The verifier is loaded lazily and not at compile time: it needs a base image
# that carries it, and a page that merely lists a keyring's passkeys should not
# fail to compile on an image that cannot yet verify one.
sub _rp {
    require Authen::WebAuthn;
    return Authen::WebAuthn->new(rp_id => rp_id(), origin => origin());
}

sub _b64u_encode { return Crypt::Misc::encode_b64u($_[0]); }
sub _b64u_decode { return Crypt::Misc::decode_b64u($_[0]); }

# --- challenges ----------------------------------------------------------------
#
# One-shot, server-minted, short-lived, and bound to the browser that asked:
# the challenge lives in memcached under a random handle, the browser holds the
# handle in a __Host- cookie, and both are spent on use. A challenge the
# authenticator signed but the server no longer holds is worthless, so replay
# finds nothing.

sub _chal_memkey {
    my $handle = shift;
    my $prefix = LJ::MasterAccount->memcache_prefix or return undef;
    return undef unless defined $handle && $handle =~ /\A\w{1,64}\z/;
    return "$prefix:wachal:$handle";
}

# Returns the base64url challenge the browser must sign. $purpose is
# 'register' or 'auth', and $masterid is bound in for register so a challenge
# minted for one keyring cannot register a key on another.
sub mint_challenge {
    my (undef, $purpose, $masterid) = @_;
    return undef unless LJ::MasterAccount->enabled;
    my $challenge = _b64u_encode(LJ::rand_chars(32));
    my $handle    = LJ::rand_chars(32);
    my $key = _chal_memkey($handle) or return undef;
    LJ::MemCache::set($key, join("\0", $purpose, $masterid || 0, $challenge),
                      $LJ::MASTER_WEBAUTHN_TTL || 300);
    LJ::Session::set_cookie($CHALLENGE_COOKIE => $handle, path => '/',
        http_only => 1, secure => 1, samesite => 'Lax');
    return $challenge;
}

# Spend the challenge the browser is carrying. Returns { purpose, masterid,
# challenge } once, or undef.
sub claim_challenge {
    my (undef, $cookie_header) = @_;
    my $handle = _handle_from_header($cookie_header) or return undef;
    my $key = _chal_memkey($handle) or return undef;
    my $v = LJ::MemCache::get($key);
    LJ::MemCache::delete($key);
    LJ::Session::set_cookie($CHALLENGE_COOKIE => "", path => '/', http_only => 1,
                            secure => 1, samesite => 'Lax', delete => 1);
    return undef unless defined $v;
    my ($purpose, $masterid, $challenge) = split /\0/, $v, 3;
    return { purpose => $purpose, masterid => $masterid + 0, challenge => $challenge };
}

sub _handle_from_header {
    my $header = shift;
    return undef unless defined $header && length $header;
    my @seen;
    for my $pair (split /;/, $header) {
        $pair =~ s/\A\s+//;
        push @seen, $1 if $pair =~ /\A\Q$CHALLENGE_COOKIE\E=(\w+)\z/;
    }
    # two copies means two flows in one browser, or a tossed cookie; neither
    # is a state to guess our way out of
    return @seen == 1 ? $seen[0] : undef;
}

# --- registration ----------------------------------------------------------------

# Options for navigator.credentials.create(), as a hashref the page encodes.
sub registration_options {
    my (undef, $masterid) = @_;
    my $acct = LJ::MasterAccount->load($masterid) or return undef;
    my $challenge = LJ::MasterAccount::Passkey->mint_challenge('register', $masterid)
        or return undef;

    my $existing = LJ::MasterAccount::Passkey->list($masterid);
    return {
        rp   => { id => rp_id(), name => $LJ::SITENAME },
        # the user handle is opaque and stable; never the email, which changes
        user => { id => _b64u_encode("m:$masterid"),
                  name => $acct->{email}, displayName => $acct->{email} },
        challenge => $challenge,
        pubKeyCredParams => [ { type => 'public-key', alg => -7 },     # ES256
                              { type => 'public-key', alg => -257 } ], # RS256
        authenticatorSelection => {
            residentKey      => 'preferred',   # discoverable: sign in with no username
            userVerification => 'preferred',
        },
        # no attestation: we have no policy that would consult the make and
        # model, and requiring it means refusing authenticators we cannot chain
        attestation => 'none',
        timeout => 120000,
        excludeCredentials => [ map { { type => 'public-key', id => _b64u_encode($_->{credid}) } } @$existing ],
    };
}

# Verify and store. $resp is the decoded JSON the browser sent:
# { id, rawId, response => { clientDataJSON, attestationObject }, ... } with
# the binary fields base64url. Returns (1, \%row) or (0, reason).
sub complete_registration {
    my (undef, %args) = @_;
    my ($masterid, $resp, $cookie_header, $nickname) =
        @args{ qw(masterid response cookie_header nickname) };
    return (0, 'disabled') unless LJ::MasterAccount->enabled && $masterid;

    my $chal = LJ::MasterAccount::Passkey->claim_challenge($cookie_header)
        or return (0, 'nochallenge');
    return (0, 'badchallenge')
        unless $chal->{purpose} eq 'register' && $chal->{masterid} == $masterid;

    return (0, 'badresponse')
        unless ref $resp eq 'HASH' && ref $resp->{response} eq 'HASH'
            && $resp->{response}{clientDataJSON} && $resp->{response}{attestationObject};

    my $result = eval {
        _rp()->validate_registration(
            challenge_b64          => $chal->{challenge},
            requested_uv           => 'preferred',
            client_data_json_b64   => $resp->{response}{clientDataJSON},
            attestation_object_b64 => $resp->{response}{attestationObject},
            allowed_attestation_types => [ 'None', 'Self' ],
        );
    };
    if ($@ || !$result) {
        LJ::MasterAccount::Login->log_event(
            masterid => $masterid, action => 'passkey_register_fail',
            actorid => $masterid, actortype => 'Y', detail => _short_err($@));
        return (0, 'verifyfail');
    }

    my $credid = _b64u_decode($result->{credential_id});
    return (0, 'badresponse') unless defined $credid && length $credid && length $credid <= 255;

    # UV at registration is recorded so the management page can say which
    # keys will skip the second factor; the decision itself is made per
    # assertion from the signed flag, never from this column.
    my $uv = _uv_from_attestation($resp->{response}{attestationObject});

    my $dbh = _db() or return (0, 'dberr');
    my $now = time();
    my $transports = ref $resp->{response}{transports} eq 'ARRAY'
        ? substr(join(",", @{ $resp->{response}{transports} }), 0, 80) : undef;
    $nickname = substr($nickname, 0, 60) if defined $nickname;

    $dbh->do("INSERT INTO master_passkey (credid, masterid, rpid, pubkey, signcount, " .
             "uv_capable, nickname, transports, timecreate) VALUES (?,?,?,?,?,?,?,?,?)",
             undef, $credid, $masterid, rp_id(), $result->{credential_pubkey},
             $result->{signature_count} || 0, $uv ? 1 : 0, $nickname, $transports, $now);
    # credid is the primary key: a credential registered twice loses
    # here, which is right -- it belongs to whoever registered it first
    return (0, 'duplicate') if $dbh->err;

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'passkey_register',
        actorid => $masterid, actortype => 'S',
        detail => "uv=" . ($uv ? 1 : 0));
    return (1, { credid => $credid, uv => $uv ? 1 : 0 });
}

# --- authentication ----------------------------------------------------------------

# Options for navigator.credentials.get(). With no masterid the browser may
# offer any discoverable credential for this RP -- sign-in with no username,
# which is most of the point.
sub authentication_options {
    my (undef, $masterid) = @_;
    my $challenge = LJ::MasterAccount::Passkey->mint_challenge('auth', $masterid)
        or return undef;
    my %o = (
        challenge => $challenge,
        rpId => rp_id(),
        userVerification => 'preferred',
        timeout => 120000,
    );
    if ($masterid) {
        my $keys = LJ::MasterAccount::Passkey->list($masterid);
        $o{allowCredentials} = [ map { { type => 'public-key', id => _b64u_encode($_->{credid}) } } @$keys ];
    }
    return \%o;
}

# Verify an assertion. Returns (1, { masterid, uv, credid }) or (0, reason).
# `expect_masterid` is set for a step-up: the key must belong to the session's
# keyring, or someone else's passkey would authorise this keyring's action.
sub complete_authentication {
    my (undef, %args) = @_;
    my ($resp, $cookie_header, $expect) = @args{ qw(response cookie_header expect_masterid) };
    return (0, 'disabled') unless LJ::MasterAccount->enabled;

    my $chal = LJ::MasterAccount::Passkey->claim_challenge($cookie_header)
        or return (0, 'nochallenge');
    return (0, 'badchallenge') unless $chal->{purpose} eq 'auth';

    return (0, 'badresponse')
        unless ref $resp eq 'HASH' && ref $resp->{response} eq 'HASH'
            && $resp->{rawId} && $resp->{response}{clientDataJSON}
            && $resp->{response}{authenticatorData} && $resp->{response}{signature};

    my $credid = _b64u_decode($resp->{rawId});
    return (0, 'badresponse') unless defined $credid && length $credid;

    my $dbh = _db() or return (0, 'dberr');
    my $row = $dbh->selectrow_hashref(
        "SELECT masterid, pubkey, signcount FROM master_passkey WHERE credid=? AND rpid=?",
        undef, $credid, rp_id()) or return (0, 'unknownkey');

    # a challenge minted with a keyring in mind, or a step-up, must land on
    # that keyring's key and no other
    my $bound = $expect || $chal->{masterid};
    return (0, 'wrongkeyring') if $bound && $row->{masterid} != $bound;

    my $result = eval {
        _rp()->validate_assertion(
            challenge_b64          => $chal->{challenge},
            credential_pubkey_b64  => $row->{pubkey},
            # 0 disables the library's own counter check: many platform
            # authenticators always report 0, and a hard failure there locks
            # people out over firmware quirks. The regression check is below,
            # and it logs rather than refuses.
            stored_sign_count      => 0,
            requested_uv           => 'preferred',
            client_data_json_b64   => $resp->{response}{clientDataJSON},
            authenticator_data_b64 => $resp->{response}{authenticatorData},
            signature_b64          => $resp->{response}{signature},
        );
    };
    if ($@ || !$result) {
        LJ::MasterAccount::Login->log_event(
            masterid => $row->{masterid}, action => 'passkey_auth_fail',
            actorid => $row->{masterid}, actortype => 'Y', detail => _short_err($@));
        return (0, 'verifyfail');
    }

    # The signature the library just verified covers this byte, so it is
    # evidence. This is the one place the two-factor decision is made.
    my $uv = _uv_from_authdata($resp->{response}{authenticatorData});

    my $newcount = $result->{signature_count} || 0;
    if ($row->{signcount} > 0 && $newcount > 0 && $newcount <= $row->{signcount}) {
        # a counter going backwards is the textbook cloned-key signal, and also
        # what a restored phone backup looks like; log it loudly, do not refuse
        LJ::MasterAccount::Login->log_event(
            masterid => $row->{masterid}, action => 'passkey_counter_regress',
            actorid => $row->{masterid}, actortype => 'Y',
            detail => "stored=$row->{signcount} got=$newcount");
    }
    $dbh->do("UPDATE master_passkey SET signcount=?, lastused=? WHERE credid=? AND rpid=?",
             undef, $newcount, time(), $credid, rp_id());

    return (1, { masterid => $row->{masterid}, uv => $uv ? 1 : 0, credid => $credid });
}

# --- the flags byte ------------------------------------------------------------
#
# authenticatorData = rpIdHash(32) | flags(1) | signCount(4) | ...
# flags: bit 0 UP (present), bit 2 UV (verified). The library verifies the
# signature over the whole buffer, so reading the byte after validation is
# reading something signed.
sub _uv_from_authdata {
    my $b64 = shift;
    my $raw = eval { _b64u_decode($b64) };
    return 0 unless defined $raw && length $raw > 32;
    return (ord(substr($raw, 32, 1)) & 0x04) ? 1 : 0;
}

# The attestation object is CBOR; authData is inside it. Only needed to record
# uv_capable at registration, so a decode failure here is not fatal.
sub _uv_from_attestation {
    my $b64 = shift;
    my $raw = eval { _b64u_decode($b64) } or return 0;
    my $obj = eval { require CBOR::XS; CBOR::XS::decode_cbor($raw) } or return 0;
    my $ad  = ref $obj eq 'HASH' ? $obj->{authData} : undef;
    return 0 unless defined $ad && length $ad > 32;
    return (ord(substr($ad, 32, 1)) & 0x04) ? 1 : 0;
}

sub _short_err { my $e = shift; $e = '' unless defined $e; $e =~ s/\s+at \S+ line \d+.*//s; return substr($e, 0, 120); }

# --- management ------------------------------------------------------------------

sub list {
    my (undef, $masterid) = @_;
    return [] unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return [];
    return $dbh->selectall_arrayref(
        "SELECT credid, nickname, uv_capable, timecreate, lastused FROM master_passkey " .
        "WHERE masterid=? AND rpid=? ORDER BY timecreate", { Slice => {} }, $masterid, rp_id()) || [];
}

sub count {
    my (undef, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return 0;
    return $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_passkey WHERE masterid=? AND rpid=?",
        undef, $masterid, rp_id()) || 0;
}

# Remove one passkey. Refuses to remove the LAST way into the keyring, the
# same rule unlink_identity applies to providers; a keyring may hold no
# password at all, so the rule is load-bearing rather than defensive.
sub remove {
    my (undef, $masterid, $credid) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled && $masterid;
    return (0, 'generic') unless defined $credid && length $credid;
    my $dbh = _db() or return (0, 'dberr');

    return (0, 'lastway') if LJ::MasterAccount->ways_in($masterid) <= 1;

    my $rows = $dbh->do("DELETE FROM master_passkey WHERE masterid=? AND credid=? AND rpid=?",
                        undef, $masterid, $credid, rp_id());
    return (0, 'dberr') if $dbh->err;
    return (0, 'notfound') unless $rows && $rows > 0;

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'passkey_remove',
        actorid => $masterid, actortype => 'S');
    return (1);
}

1;
