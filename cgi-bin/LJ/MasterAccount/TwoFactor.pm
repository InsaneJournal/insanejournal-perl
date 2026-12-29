package LJ::MasterAccount::TwoFactor;
use strict;

use LJ::MasterAccount;
use LJ::Auth::TOTP;
use Math::Random::Secure ();

# Second factors for a keyring: storage, enrolment, and verification.
#
# The RFC 6238 arithmetic lives in LJ::Auth::TOTP, which knows nothing about
# keyrings. This module is the keyring half: where the secret is kept, how it is
# wrapped, how enrolment completes, and how a code (or a recovery code) is
# checked at login. Email codes are a separate factor, further down.

our $RECOVERY_CODE_COUNT = 10;

sub _db { return undef unless LJ::MasterAccount->enabled; return LJ::get_dbh("masteracct"); }

# --- secret at rest ----------------------------------------------------------
#
# The secret is AES-wrapped by the existing pepper (encrypt_token) AND carries
# an HMAC tag over the ciphertext, because a TOTP secret is key material: a
# silent bit-flip in an unauthenticated decrypt would hand back an
# attacker-influenced HMAC key rather than fail. The tag is checked first, and
# every decrypt is wrapped so a malformed blob fails closed to "no second
# factor could be verified" -- never a 500 on the login path.

sub _wrap_secret {
    my $b32 = shift;
    require LJ::Auth::Helpers;
    my $enc = LJ::Auth::Helpers->encrypt_token($b32);
    my $tag = LJ::Auth::Helpers->mac($enc);
    return "$tag:$enc";
}

sub _unwrap_secret {
    my $stored = shift;
    return undef unless defined $stored && length $stored;
    my ($tag, $enc) = split /:/, $stored, 2;
    return undef unless defined $tag && defined $enc && length $enc;

    require LJ::Auth::Helpers;
    # Constant-time tag check before we let the cipher touch it.
    my $want = LJ::Auth::Helpers->mac($enc);
    return undef unless LJ::Auth::TOTP::_ct_eq($tag, $want);

    my $b32 = eval { LJ::Auth::Helpers->decrypt_token($enc) };
    return undef if $@ || !defined $b32 || !length $b32;
    return $b32;
}

# --- enrolment ---------------------------------------------------------------

# Step one: a fresh secret to show as a QR and to hold in the enrolling form
# until a valid code proves the app took it. Nothing is stored yet.
sub begin_enrol {
    my (undef, $masterid) = @_;
    return undef unless LJ::MasterAccount->enabled && $masterid;
    return LJ::Auth::TOTP->new_secret;
}

# The secret between showing it and confirming it is held here, bound to the
# session that passed the step-up to begin, rather than carried in the form.
# Taken from the POST, it would let anyone holding the session skip that
# step-up and install an authenticator of their own -- replacing the owner's,
# and with it their recovery codes.
sub _enrol_memkey {
    my ($masterid, $sessid) = @_;
    my $prefix = LJ::MasterAccount->memcache_prefix or return undef;
    return undef unless $masterid && $sessid;
    return "$prefix:totpenrol:$masterid:$sessid";
}
sub stash_enrol {
    my (undef, $masterid, $sessid, $secret) = @_;
    my $key = _enrol_memkey($masterid, $sessid) or return 0;
    return LJ::MemCache::set($key, _wrap_secret($secret), 15*60) ? 1 : 0;
}
sub stashed_enrol {
    my (undef, $masterid, $sessid) = @_;
    my $key = _enrol_memkey($masterid, $sessid) or return undef;
    return _unwrap_secret(LJ::MemCache::get($key));
}
sub clear_enrol {
    my (undef, $masterid, $sessid) = @_;
    my $key = _enrol_memkey($masterid, $sessid) or return 0;
    LJ::MemCache::delete($key);
    return 1;
}

# Step two: the secret is only written once a code generated from it verifies,
# so an interrupted enrolment can never leave an account demanding a code no
# authenticator can produce. Returns (1, $recovery_codes_arrayref) or (0, why).
sub complete_enrol {
    my (undef, %args) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    my $masterid = $args{masterid} or return (0, 'nomaster');
    my $secret   = $args{secret};
    my $code     = $args{code};

    return (0, 'nosecret') unless defined $secret && length $secret;
    return (0, 'badcode')
        unless defined LJ::Auth::TOTP->check($secret, $code);

    my $dbh = _db() or return (0, 'disabled');

    # The secret rides on the master_password row, which a keyring created
    # through a provider may not have yet: it is created here with an empty
    # password, and stays that way unless one is set. A passwordless keyring
    # still has a use for an authenticator -- a provider sign-in and a
    # presence-only passkey both go through the second-factor gate.
    my $wrapped = _wrap_secret($secret);
    $dbh->do(
        "INSERT INTO master_password (masterid, version, password, totp_secret) " .
        "VALUES (?,1,'',?) ON DUPLICATE KEY UPDATE totp_secret=VALUES(totp_secret)",
        undef, $masterid, $wrapped);
    return (0, 'dberr') if $dbh->err;

    my $codes = LJ::MasterAccount::TwoFactor->_generate_recovery_codes($masterid);
    LJ::MasterAccount::TwoFactor->_set_factor($masterid, 'totp', 1);
    _revoke_other_sessions($masterid, $args{except});

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => '2fa_enrol_totp',
        actorid => $masterid, actortype => 'S');

    return (1, $codes);
}

# Turn a factor off. Clears the secret and the recovery codes and returns the
# account to no-second-factor. The caller gates this behind step-up re-auth.
sub disable {
    my (undef, $masterid, %args) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return 0;
    $dbh->do("UPDATE master_password SET totp_secret=NULL WHERE masterid=?", undef, $masterid);
    $dbh->do("DELETE FROM master_totp_recovery_codes WHERE masterid=?", undef, $masterid);
    LJ::MasterAccount::TwoFactor->_set_factor($masterid, 'totp', 0);
    LJ::MasterAccount::TwoFactor->revoke_all_devices($masterid);
    _revoke_other_sessions($masterid, $args{except});
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => '2fa_disable',
        actorid => $masterid, actortype => 'S');
    return 1;
}

sub is_enrolled {
    my (undef, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return 0;
    my $s = $dbh->selectrow_array(
        "SELECT totp_secret FROM master_password WHERE masterid=?", undef, $masterid);
    return (defined $s && length $s) ? 1 : 0;
}

sub set_mode {
    my (undef, $masterid, $mode) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    return 0 unless defined $mode && $mode =~ /\A[NETB]\z/;
    my $dbh = _db() or return 0;
    $dbh->do("UPDATE master_account SET twofa_mode=? WHERE masterid=?",
             undef, $mode, $masterid);
    LJ::MasterAccount->clear_acct_cache($masterid);
    return $dbh->err ? 0 : 1;
}

# --- verification at login ---------------------------------------------------

# A TOTP code for this keyring. Returns 1 on success. A spent step is recorded
# in memcached so the same code cannot be replayed inside its own window --
# codes are valid for the whole ~90s, and a shoulder-surfed one must not be.
sub verify_totp {
    my (undef, $masterid, $code) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    return 0 unless defined $code && $code =~ /\A\d{6}\z/;

    my $dbh = _db() or return 0;
    my $stored = $dbh->selectrow_array(
        "SELECT totp_secret FROM master_password WHERE masterid=?", undef, $masterid);
    my $secret = _unwrap_secret($stored) or return 0;

    my $offset = LJ::Auth::TOTP->check($secret, $code);
    return 0 unless defined $offset;

    my $step = int(time() / $LJ::Auth::TOTP::STEP) + $offset;
    my $prefix = LJ::MasterAccount->memcache_prefix or return 0;
    my $key = "$prefix:totpused:$masterid:$step";
    return 0 if LJ::MemCache::get($key);       # already spent this step
    LJ::MemCache::set($key, 1, 90);
    return 1;
}

# --- recovery codes ----------------------------------------------------------

sub _generate_recovery_codes {
    my (undef, $masterid) = @_;
    my $dbh = _db() or return [];
    require LJ::Auth::Password;

    $dbh->do("DELETE FROM master_totp_recovery_codes WHERE masterid=?", undef, $masterid);

    my @plain;
    for my $i (0 .. $RECOVERY_CODE_COUNT - 1) {
        # Ten characters from an unambiguous alphabet (no 0/O/1/l), grouped for
        # legibility. Shown once; only the hash is kept.
        my $raw = LJ::MasterAccount::TwoFactor->_recovery_chars(10);
        my $shown = substr($raw, 0, 5) . '-' . substr($raw, 5, 5);
        push @plain, $shown;
        my $hash = LJ::Auth::Password->hash_password(lc $raw);
        $dbh->do("INSERT INTO master_totp_recovery_codes " .
                 "(masterid, codeid, codehash, status) VALUES (?,?,?,'A')",
                 undef, $masterid, $i, $hash);
    }
    return \@plain;
}

sub _recovery_chars {
    my (undef, $n) = @_;
    my @alpha = split //, 'abcdefghjkmnpqrstuvwxyz23456789';
    my $out = '';
    # a CSPRNG, not CORE::rand -- these are credentials
    $out .= $alpha[Math::Random::Secure::irand(scalar @alpha)] for 1 .. $n;
    return $out;
}

# Redeem a recovery code. Single use: the matched row is marked spent in the
# same statement that claims it, so two racing logins cannot both spend one.
# Attempts are the caller's to rate-limit (durably, per master) -- this only
# says yes or no.
sub verify_recovery {
    my (undef, $masterid, $code) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    return 0 unless defined $code && length $code;

    my $norm = lc $code;
    $norm =~ s/[^a-z0-9]//g;   # tolerate the display hyphen and spacing
    return 0 unless length $norm == 10;

    my $dbh = _db() or return 0;
    require LJ::Auth::Password;

    my $rows = $dbh->selectall_arrayref(
        "SELECT codeid, codehash FROM master_totp_recovery_codes " .
        "WHERE masterid=? AND status='A'", undef, $masterid);
    return 0 unless $rows && @$rows;

    foreach my $r (@$rows) {
        my ($codeid, $hash) = @$r;
        next unless LJ::Auth::Password->token_matches($hash, $norm);
        # Claim it: the WHERE status='A' makes the spend atomic against a race.
        my $claimed = $dbh->do(
            "UPDATE master_totp_recovery_codes SET status='U', used_time=? " .
            "WHERE masterid=? AND codeid=? AND status='A'",
            undef, time(), $masterid, $codeid);
        next unless $claimed && $claimed > 0;
        LJ::MasterAccount::Login->log_event(
            masterid => $masterid, action => '2fa_recovery_used',
            actorid => $masterid, actortype => 'S', detail => "codeid=$codeid");
        return 1;
    }
    return 0;
}

sub recovery_codes_remaining {
    my (undef, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return 0;
    return $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_totp_recovery_codes WHERE masterid=? AND status='A'",
        undef, $masterid) || 0;
}

# Fresh set, invalidating the old. Behind step-up re-auth in the caller.
sub regenerate_recovery_codes {
    my (undef, $masterid) = @_;
    return undef unless LJ::MasterAccount->enabled && $masterid;
    return LJ::MasterAccount::TwoFactor->_generate_recovery_codes($masterid);
}

# --- mode as two independent factors -----------------------------------------
#
# twofa_mode is one column with four values, but it is really two booleans:
# TOTP on, email on. Composing them by hand at each call site drifts; these do
# it once. 'B' is both, and turning one factor off downgrades to the other
# rather than to 'N'.

# Any second factor at all, as distinct from is_enrolled, which is the
# authenticator alone. Step-up wants this one: a keyring whose only factor is
# emailed codes is still a keyring with a second factor, and asking it for its
# password instead would fall back to the weaker credential.
sub has_any_factor {
    my (undef, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $acct = LJ::MasterAccount->load($masterid) or return 0;
    return (defined $acct->{twofa_mode} && $acct->{twofa_mode} ne 'N') ? 1 : 0;
}

sub _factor_flags { my $m = shift || 'N'; return ((($m eq 'T'||$m eq 'B')?1:0),(($m eq 'E'||$m eq 'B')?1:0)); }
sub _flags_mode   { my ($t,$e)=@_; return 'B' if $t&&$e; return 'T' if $t; return 'E' if $e; return 'N'; }

sub _set_factor {
    my (undef, $masterid, $factor, $on) = @_;
    my $acct = LJ::MasterAccount->load($masterid) or return 0;
    my ($t,$e) = _factor_flags($acct->{twofa_mode});
    $t = $on ? 1 : 0 if $factor eq 'totp';
    $e = $on ? 1 : 0 if $factor eq 'email';
    return LJ::MasterAccount::TwoFactor->set_mode($masterid, _flags_mode($t,$e));
}

sub totp_on  { my (undef,$m)=@_; (_factor_flags($m))[0] }
sub email_on { my (undef,$m)=@_; (_factor_flags($m))[1] }

# --- email codes -------------------------------------------------------------
#
# The accessible fallback factor. Weaker than TOTP -- it inherits the security
# of the mailbox, which is also the password-reset channel -- so it is offered,
# not recommended. The code lives in the database (hashed, with an expiry and a
# send-rate window) so a memcached flush mid-login does not strand the user and
# the rate limit cannot be reset by one; memcached is only a read cache.
#
# send_email_code and verify_email_code are also how email is switched ON, so
# they cannot refuse a keyring that has not enabled it. Every place a code
# counts AS a second factor -- sign-in, step-up, recovery -- asks
# email_factor_on first. Without that, a keyring that chose an authenticator
# could be opened with its mailbox instead, which is the one thing an
# authenticator is there to prevent.
sub email_factor_on {
    my (undef, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $acct = LJ::MasterAccount->load($masterid) or return 0;
    return LJ::MasterAccount::TwoFactor->email_on($acct->{twofa_mode}) ? 1 : 0;
}

sub _emailcode_memkey {
    my $masterid = shift;
    my $prefix = LJ::MasterAccount->memcache_prefix or return undef;
    return "$prefix:2faemail:$masterid";
}

# Send a fresh code to the keyring's confirmed address. Rate limited per window.
# Returns (1) or (0, reason).
sub send_email_code {
    my (undef, $masterid) = @_;
    return (0,'disabled') unless LJ::MasterAccount->enabled && $masterid;
    my $acct = LJ::MasterAccount->load($masterid) or return (0,'nomaster');
    return (0,'noemail')
        unless $acct->{email_status} eq 'A' && defined $acct->{email} && length $acct->{email};

    my $dbh = _db() or return (0,'disabled');
    my $now = time();

    my $row = $dbh->selectrow_hashref(
        "SELECT sendcount, windowstart FROM master_2fa_email WHERE masterid=?", undef, $masterid);
    my $count  = $row ? $row->{sendcount}  : 0;
    my $wstart = $row ? $row->{windowstart} : 0;
    if ($now - $wstart >= ($LJ::MASTER_2FA_EMAIL_SEND_WINDOW || 900)) { $count = 0; $wstart = $now; }
    return (0,'ratelimited') if $count >= ($LJ::MASTER_2FA_EMAIL_SEND_MAX || 3);

    my $code = sprintf("%06d", Math::Random::Secure::irand(1_000_000));
    require LJ::Auth::Password;
    my $hash = LJ::Auth::Password->hash_password($code) or return (0,'generic');
    my $exp  = $now + ($LJ::MASTER_2FA_EMAIL_TTL || 600);

    $dbh->do(
        "INSERT INTO master_2fa_email (masterid, codehash, codeexp, sendcount, windowstart) " .
        "VALUES (?,?,?,?,?) ON DUPLICATE KEY UPDATE " .
        "codehash=VALUES(codehash), codeexp=VALUES(codeexp), sendcount=?, windowstart=?",
        undef, $masterid, $hash, $exp, $count+1, $wstart, $count+1, $wstart);
    return (0,'generic') if $dbh->err;

    if (my $k = _emailcode_memkey($masterid)) {
        LJ::MemCache::set($k, "$exp:$hash", $LJ::MASTER_2FA_EMAIL_TTL || 600);
    }

    require "$ENV{LJHOME}/cgi-bin/ljlang.pl";
    my $mins = int(($LJ::MASTER_2FA_EMAIL_TTL || 600) / 60);
    my $subject = LJ::Lang::ml('/keyring/login.bml.mail.code.subject', { sitename => $LJ::SITENAME });
    my $body    = LJ::Lang::ml('/keyring/login.bml.mail.code.body',
                               { code => $code, mins => $mins, sitename => $LJ::SITENAME,
                                 siteroot => $LJ::SITEROOT });
    # A blank string means the .text has not been loaded; sending a codeless
    # mail would strand the login, so refuse and say so rather than send noise.
    if (!length $subject || !length $body) {
        warn "keyring: 2FA email code strings not loaded (run texttool.pl load)\n";
        return (0,'generic');
    }
    LJ::send_mail({ to => $acct->{email}, from => $LJ::BOGUS_EMAIL,
                    fromname => $LJ::SITENAME, subject => $subject, body => $body });

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => '2fa_email_sent',
        actorid => $masterid, actortype => 'S');
    return (1);
}

# Verify a sent code. Single use: cleared on success. Reads memcached first,
# falls back to the durable row, so a flush does not lock out a valid code.
sub verify_email_code {
    my (undef, $masterid, $code) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    $code =~ s/\s+//g if defined $code;
    return 0 unless defined $code && $code =~ /\A\d{6}\z/;
    my $now = time();

    my ($exp, $hash);
    if (my $k = _emailcode_memkey($masterid)) {
        my $v = LJ::MemCache::get($k);
        ($exp, $hash) = split(/:/, $v, 2) if defined $v && length $v;
    }
    my $dbh = _db();
    unless ($hash) {
        return 0 unless $dbh;
        my $row = $dbh->selectrow_hashref(
            "SELECT codehash, codeexp FROM master_2fa_email WHERE masterid=?", undef, $masterid);
        ($exp, $hash) = ($row->{codeexp}, $row->{codehash}) if $row;
    }
    return 0 unless $hash && $exp && $exp > $now;

    require LJ::Auth::Password;
    return 0 unless LJ::Auth::Password->token_matches($hash, $code);

    $dbh->do("UPDATE master_2fa_email SET codehash=NULL, codeexp=NULL WHERE masterid=?",
             undef, $masterid) if $dbh;
    if (my $k = _emailcode_memkey($masterid)) { LJ::MemCache::delete($k); }
    return 1;
}

# Turn the email factor on (after a sent code has been confirmed) or off.
sub enable_email {
    my (undef, $m, %args) = @_;
    my $ok = LJ::MasterAccount::TwoFactor->_set_factor($m, 'email', 1);
    _revoke_other_sessions($m, $args{except}) if $ok;
    return $ok;
}
sub disable_email {
    my (undef, $masterid, %args) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return 0;
    $dbh->do("DELETE FROM master_2fa_email WHERE masterid=?", undef, $masterid);
    if (my $k = _emailcode_memkey($masterid)) { LJ::MemCache::delete($k); }
    LJ::MasterAccount::TwoFactor->_set_factor($masterid, 'email', 0);
    LJ::MasterAccount::TwoFactor->revoke_all_devices($masterid);
    _revoke_other_sessions($masterid, $args{except});
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => '2fa_disable_email',
        actorid => $masterid, actortype => 'S');
    return 1;
}

# --- trusted devices ---------------------------------------------------------
#
# A browser the user marked trusted skips the second-factor step (never the
# first). The browser holds a random token in __Host-ijtrust; the server keeps
# only its hash, bound to the keyring, with an expiry. Stealing the cookie lets
# an attacker skip 2FA on that one keyring until it expires or is revoked --
# the standard remember-device trade -- so it is HttpOnly, host-only, and
# revoked whenever 2FA is turned off.
our $TRUST_COOKIE = '__Host-ijtrust';

# Changing a second factor evicts every other signed-in browser on the keyring.
# The case this is for is the one that motivates enrolling at all: the owner
# suspects someone else is in the account and turns 2FA on. If the other
# session survives that, enrolling has protected the next login and done
# nothing about the intruder already inside. The acting session is spared so
# the owner is not signed out by their own change.
sub _revoke_other_sessions {
    my ($masterid, $except) = @_;
    return 0 unless $masterid;
    require LJ::MasterAccount::Session;
    return LJ::MasterAccount::Session->destroy_all($masterid, except => $except);
}

sub _trust_memkeyless { 1 }   # trusted devices are durable only; no cache

# Mark the current browser trusted for this keyring.
sub trust_device {
    my (undef, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return 0;

    require Digest::SHA;
    my $token = LJ::rand_chars(40);
    my $now = time();
    my $exp = $now + ($LJ::MASTER_TRUST_TTL || 30*24*3600);

    my $r = eval { Apache2::RequestUtil->request };
    my $ua = $r ? substr($r->headers_in->{'User-Agent'} || '', 0, 255) : undef;

    $dbh->do("INSERT INTO master_trusted_device (masterid, tokenhash, " .
             "timecreate, timeexpire, lastseen, useragent) VALUES (?,?,?,?,?,?)",
             undef, $masterid, Digest::SHA::sha256_hex($token),
             $now, $exp, $now, $ua);
    return 0 if $dbh->err;

    LJ::Session::set_cookie($TRUST_COOKIE => $token, path => '/',
        http_only => 1, secure => 1, samesite => 'Lax', expires => $exp);
    return 1;
}

# Is the current browser a trusted device for this keyring? Reads the token from
# the raw Cookie header, hashes it, and looks for a live row bound to THIS
# keyring -- a token trusted for another keyring never skips this one's 2FA.
sub device_trusted {
    my (undef, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;

    my $r = eval { Apache2::RequestUtil->request } or return 0;
    my $token = _trust_token_from_header($r->headers_in->{'Cookie'}) or return 0;

    require Digest::SHA;
    my $hash = Digest::SHA::sha256_hex($token);
    my $dbh = _db() or return 0;
    my $row = $dbh->selectrow_hashref(
        "SELECT masterid, timeexpire FROM master_trusted_device WHERE tokenhash=?",
        undef, $hash);
    return 0 unless $row && $row->{masterid} == $masterid && $row->{timeexpire} > time();

    $dbh->do("UPDATE master_trusted_device SET lastseen=? WHERE tokenhash=?",
             undef, time(), $hash);
    return 1;
}

sub trusted_device_count {
    my (undef, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return 0;
    return $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_trusted_device WHERE masterid=? AND timeexpire > ?",
        undef, $masterid, time()) || 0;
}

# Forget every trusted device for this keyring. Called when 2FA is turned off
# (a stale trust must not silently skip a re-enabled second factor) and from
# the "forget devices" control on the second-factor page.
sub revoke_all_devices {
    my (undef, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return 0;
    $dbh->do("DELETE FROM master_trusted_device WHERE masterid=?",
             undef, $masterid);
    return 1;
}

sub _trust_token_from_header {
    my $header = shift;
    return undef unless defined $header && length $header;
    for my $pair (split /;/, $header) {
        $pair =~ s/\A\s+//;
        return $1 if $pair =~ /\A\Q$TRUST_COOKIE\E=([\w]+)\z/;
    }
    return undef;
}

sub clear_trust_cookie {
    LJ::Session::set_cookie($TRUST_COOKIE => "", path=>'/', http_only=>1,
                            secure=>1, samesite=>'Lax', delete=>1);
}

1;
