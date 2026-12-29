package LJ::MasterAccount::Login;
use strict;

use LJ::MasterAccount;
use LJ::MasterAccount::Session;
use LJ::MasterAccount::Throttle;

# The keyring login decision, kept out of the BML page so it can be tested
# without an HTTP layer. The page renders; this decides.

# Audit. Every state change a support ticket might ask about lands here, with
# who did it -- attribution that lives in a queryable column rather than in a
# free-text detail string, because "what has this agent done this month" has to
# be answerable.
sub log_event {
    my (undef, %ev) = @_;
    return 0 unless LJ::MasterAccount->enabled;
    my $dbh = LJ::get_dbh("masteracct") or return 0;

    my $r = eval { Apache2::RequestUtil->request };
    $dbh->do(
        "INSERT INTO master_log (masterid, userid, action, actorid, actortype, " .
        "sessid, ip, uniq, useragent, timecreate, detail) " .
        "VALUES (?,?,?,?,?,?,?,?,?,?,?)",
        undef,
        $ev{masterid} || 0, $ev{userid}, $ev{action},
        $ev{actorid}, ($ev{actortype} || 'S'), $ev{sessid},
        ($ev{ip} || ($r ? LJ::get_remote_ip() : undef)),
        ($r ? eval { LJ::UniqCookie->current_uniq } : undef),
        ($r ? substr($r->headers_in->{"User-Agent"} || '', 0, 255) : undef),
        time(), $ev{detail});
    return $dbh->err ? 0 : 1;
}

# Returns a verdict rather than acting on it, so the page decides what to
# render and the test can assert without a request.
#
#   { ok => 1, session => \%sess }
#   { ok => 0, error => 'throttled' | 'turnstile' | 'badcreds' | 'disabled' }
#
# 'badcreds' covers an unknown address and a wrong password alike. The two are
# deliberately indistinguishable: a login form that answers "no such account"
# is an account-existence oracle, and on a site whose users keep pseudonymous
# journals, confirming which addresses hold a keyring is worth having.
sub attempt {
    my (undef, %args) = @_;
    return { ok => 0, error => 'disabled' } unless LJ::MasterAccount->enabled;

    my $email = $args{email};
    my $password = $args{password};
    my $ip = $args{ip};

    return { ok => 0, error => 'badcreds' }
        unless defined $email && length $email
            && defined $password && length $password;

    # Look the account up first so throttling is scoped to it, but check the
    # throttle before the password: a locked pair must cost nothing to
    # evaluate, and must not become a timing signal for whether the address
    # exists.
    my $acct = LJ::MasterAccount->load_by_email($email);
    my $masterid = $acct ? $acct->{masterid} : 0;

    my $verdict = LJ::MasterAccount::Throttle->check($masterid, $ip);
    if ($verdict->{locked}) {
        LJ::MasterAccount::Login->log_event(
            masterid => $masterid, action => 'login_throttled',
            actortype => 'Y', ip => $ip, detail => $verdict->{reason});
        return { ok => 0, error => 'throttled', reason => $verdict->{reason} };
    }
    if ($verdict->{turnstile} && !$args{turnstile_solved}) {
        return { ok => 0, error => 'turnstile', reason => $verdict->{reason} };
    }

    # An unknown address still records a failure, under masterid 0. Otherwise
    # guessing addresses would be the one unthrottled way to probe this form.
    unless ($acct && LJ::MasterAccount->check_password($masterid, $password)) {
        LJ::MasterAccount::Throttle->record_failure(
            $masterid, $ip, turnstile_solved => $args{turnstile_solved});
        LJ::MasterAccount::Login->log_event(
            masterid => $masterid, action => 'login_fail',
            actortype => 'Y', ip => $ip);
        return { ok => 0, error => 'badcreds' };
    }

    return { ok => 0, error => 'badcreds' } unless $acct->{status} eq 'A';

    # The password is right, but a keyring with a second factor is not signed
    # in until it clears one. Instead of a session it gets a short-lived pending
    # token that says only "this password passed"; the session is minted in
    # attempt_2fa, once the factor verifies. The token is not a credential and
    # confers nothing on its own.
    return LJ::MasterAccount::Login->_establish(
        $masterid, $acct, %args, ip => $ip, first_factor => 'password');
}

# The first factor has been proven (a password, or an external provider). Decide
# whether a second is owed: if so, hand back a pending token instead of a
# session, exactly as the password path does, so a provider sign-in cannot
# bypass an enrolled second factor. Otherwise mint the session. Shared by
# attempt() and OIDC so the 2FA gate is one gate.
sub _establish {
    my (undef, $masterid, $acct, %args) = @_;

    if (defined $acct->{twofa_mode} && $acct->{twofa_mode} ne 'N') {
        # A browser the user marked trusted skips the second factor -- the first
        # factor was already proven above. Revoked when 2FA is turned off, so a
        # stale trust cannot skip a re-enabled second factor.
        require LJ::MasterAccount::TwoFactor;
        if (LJ::MasterAccount::TwoFactor->device_trusted($masterid)) {
            LJ::MasterAccount::Login->log_event(
                masterid => $masterid, action => 'auth_trusted_device',
                actorid => $masterid, actortype => 'S', ip => $args{ip},
                detail => $args{first_factor});
            return LJ::MasterAccount::Login->_finish_login($masterid, $acct, %args);
        }
        my $pending = LJ::MasterAccount::Login->_mint_pending($masterid, remember => $args{remember});
        LJ::MasterAccount::Login->log_event(
            masterid => $masterid, action => 'auth_first_factor',
            actorid => $masterid, actortype => 'S', ip => $args{ip},
            detail => $args{first_factor});
        return { ok => 0, need_2fa => 1, mode => $acct->{twofa_mode},
                 pending => $pending, remember => $args{remember} ? 1 : 0 };
    }
    return LJ::MasterAccount::Login->_finish_login($masterid, $acct, %args);
}

# Establish a session (or the 2FA step) for a keyring whose identity a provider
# just proved. No password is involved -- the provider is the first factor.
sub establish_oidc {
    my (undef, $masterid, %args) = @_;
    return { ok => 0, error => 'disabled' } unless LJ::MasterAccount->enabled;
    my $acct = LJ::MasterAccount->load($masterid)
        or return { ok => 0, error => 'nomaster' };
    return { ok => 0, error => 'locked' } unless $acct->{status} eq 'A';
    return LJ::MasterAccount::Login->_establish(
        $masterid, $acct, ip => $args{ip}, remember => $args{remember},
        first_factor => "oidc:$args{provider}");
}

# What a pending 2FA handle points at, for a page resuming the step from a GET
# (the OIDC callback redirects into the 2FA form). Returns {masterid, mode} or
# undef. Does not consume the handle.
sub pending_info {
    my (undef, $handle) = @_;
    return undef unless LJ::MasterAccount->enabled;
    my $prefix = LJ::MasterAccount->memcache_prefix or return undef;
    return undef unless defined $handle && $handle =~ /\A\w{1,64}\z/;
    my $val = LJ::MemCache::get("$prefix:2fapending:$handle") or return undef;
    my ($masterid) = split /:/, $val;
    my $acct = LJ::MasterAccount->load($masterid + 0) or return undef;
    return { masterid => $masterid + 0, mode => $acct->{twofa_mode} };
}

# A passkey sign-in. Whether it is one factor or two is decided by the UV bit
# the assertion carried -- read from authenticator data whose signature was
# just verified, so it is evidence rather than a claim. That is why this
# differs from establish_oidc: an IdP's "we did MFA" is testimony we cannot
# check, and a provider sign-in always goes through the second-factor gate.
#
#   UV = 1  the authenticator checked a PIN or biometric: possession AND
#           knowledge/inherence, and the session is established outright.
#   UV = 0  presence only: a first factor, and the ordinary gate applies.
sub establish_passkey {
    my (undef, $masterid, %args) = @_;
    return { ok => 0, error => 'disabled' } unless LJ::MasterAccount->enabled;
    my $acct = LJ::MasterAccount->load($masterid)
        or return { ok => 0, error => 'nomaster' };
    return { ok => 0, error => 'locked' } unless $acct->{status} eq 'A';

    if ($args{uv}) {
        LJ::MasterAccount::Login->log_event(
            masterid => $masterid, action => 'auth_passkey_uv',
            actorid => $masterid, actortype => 'S', ip => $args{ip});
        return LJ::MasterAccount::Login->_finish_login(
            $masterid, $acct, ip => $args{ip}, remember => $args{remember},
            first_factor => 'passkey');
    }
    return LJ::MasterAccount::Login->_establish(
        $masterid, $acct, ip => $args{ip}, remember => $args{remember},
        first_factor => 'passkey');
}

# The session-mint, shared by the no-2FA path and the post-2FA path so the two
# cannot drift in what a fresh master session looks like.
sub _finish_login {
    my (undef, $masterid, $acct, %args) = @_;
    my $ip = $args{ip};

    my $sess = LJ::MasterAccount::Session->create(
        $masterid,
        exptype => ($args{remember} ? 'long' : 'short'),
    ) or return { ok => 0, error => 'badcreds' };

    LJ::MasterAccount::Throttle->record_success($masterid, $ip);
    # Someone who can sign in has nothing to recover, and if a request is
    # outstanding this is the owner arriving in time to stop it. Every
    # successful sign-in lands here, whichever factor opened it.
    require LJ::MasterAccount::Recovery;
    LJ::MasterAccount::Recovery->cancel_for_signin($masterid);
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'login', actorid => $masterid,
        actortype => 'S', sessid => $sess->{sessid}, ip => $ip);

    return { ok => 1, session => $sess, account => $acct };
}

# The pending token is a random handle in memcached, holding the masterid, a
# failure count and whether the session should be a long one. That last has to
# ride here because a provider or passkey sign-in reaches the second-factor form
# by a redirect, with no form of its own to carry the choice across. It is not
# durable on purpose: a memcached flush mid-login just sends the user back to
# the password step, which costs nothing. Durable state (the throttle, the
# recovery-code spend) lives in the database, not here.
sub _mint_pending {
    my (undef, $masterid, %opts) = @_;
    my $prefix = LJ::MasterAccount->memcache_prefix or return undef;
    my $handle = LJ::rand_chars(32);
    LJ::MemCache::set("$prefix:2fapending:$handle",
                      "$masterid:0:" . ($opts{remember} ? 1 : 0),
                      $LJ::MASTER_2FA_PENDING_TTL || 300);
    return $handle;
}

# Second step: a keyring that passed its first factor now offers a code.
# method is 'totp', 'email' or 'recovery'. On success the session is minted.
sub attempt_2fa {
    my (undef, %args) = @_;
    return { ok => 0, error => 'disabled' } unless LJ::MasterAccount->enabled;

    my $handle = $args{pending};
    my $ip     = $args{ip};
    my $prefix = LJ::MasterAccount->memcache_prefix
        or return { ok => 0, error => 'expired' };
    my $key    = defined $handle && $handle =~ /\A\w{1,64}\z/
        ? "$prefix:2fapending:$handle" : undef;
    my $val    = $key ? LJ::MemCache::get($key) : undef;
    return { ok => 0, error => 'expired' } unless defined $val;

    my ($masterid, $fails, $remember) = split /:/, $val;
    $masterid += 0; $fails += 0;

    # A locked pair cannot be ground down through the second factor either.
    my $verdict = LJ::MasterAccount::Throttle->check($masterid, $ip);
    return { ok => 0, error => 'throttled', reason => $verdict->{reason} }
        if $verdict->{locked};

    my $acct = LJ::MasterAccount->load($masterid)
        or return { ok => 0, error => 'expired' };

    require LJ::MasterAccount::TwoFactor;
    my $method = $args{method} || 'totp';
    my $code   = $args{code};

    my $good =
          $method eq 'recovery' ? LJ::MasterAccount::TwoFactor->verify_recovery($masterid, $code)
        : $method eq 'email'    ? (LJ::MasterAccount::TwoFactor->email_factor_on($masterid)
                                   && LJ::MasterAccount::TwoFactor->verify_email_code($masterid, $code))
        :                         LJ::MasterAccount::TwoFactor->verify_totp($masterid, $code);

    unless ($good) {
        # Every failed factor feeds the same durable throttle a wrong password
        # does, and counts toward the per-attempt cap that destroys this token.
        LJ::MasterAccount::Throttle->record_failure($masterid, $ip);
        LJ::MasterAccount::Login->log_event(
            masterid => $masterid, action => '2fa_fail',
            actorid => $masterid, actortype => 'Y', ip => $ip, detail => $method);

        $fails++;
        my $max = $LJ::MASTER_2FA_ATTEMPT_MAX || 5;
        if ($fails >= $max) {
            LJ::MemCache::delete($key);
            return { ok => 0, error => 'toomany' };   # back to the password step
        }
        LJ::MemCache::set($key, "$masterid:$fails:" . ($remember ? 1 : 0),
                          $LJ::MASTER_2FA_PENDING_TTL || 300);
        return { ok => 0, error => 'bad2fa', pending => $handle,
                 mode => $acct->{twofa_mode} };
    }

    LJ::MemCache::delete($key);
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => '2fa_ok',
        actorid => $masterid, actortype => 'S', ip => $ip, detail => $method);

    if ($args{trust}) {
        require LJ::MasterAccount::TwoFactor;
        LJ::MasterAccount::TwoFactor->trust_device($masterid);
    }

    return LJ::MasterAccount::Login->_finish_login(
        $masterid, $acct, ip => $ip, remember => ($args{remember} || $remember));
}

# Send an email second-factor code for an in-progress login, resolving the
# pending handle to the keyring here so the login page never needs the
# masterid. Rate limiting lives in send_email_code. Returns {ok=>0|1, error}.
sub send_2fa_email {
    my (undef, $pending) = @_;
    return { ok => 0, error => 'expired' } unless LJ::MasterAccount->enabled;
    my $prefix = LJ::MasterAccount->memcache_prefix
        or return { ok => 0, error => 'expired' };
    return { ok => 0, error => 'expired' }
        unless defined $pending && $pending =~ /\A\w{1,64}\z/;
    my $val = LJ::MemCache::get("$prefix:2fapending:$pending")
        or return { ok => 0, error => 'expired' };
    my ($masterid) = split /:/, $val;

    require LJ::MasterAccount::TwoFactor;
    return { ok => 0, error => 'notenabled' }
        unless LJ::MasterAccount::TwoFactor->email_factor_on($masterid + 0);
    my ($ok, $why) = LJ::MasterAccount::TwoFactor->send_email_code($masterid + 0);
    return { ok => ($ok ? 1 : 0), error => $why };
}

sub logout {
    my (undef, $sess) = @_;
    return 0 unless LJ::MasterAccount->enabled && $sess;
    LJ::MasterAccount::Login->log_event(
        masterid => $sess->{masterid}, action => 'logout',
        actorid => $sess->{masterid}, actortype => 'S', sessid => $sess->{sessid});
    LJ::MasterAccount::Session->destroy($sess->{masterid}, $sess->{sessid});
    LJ::MasterAccount::Session->clear_cookie();
    return 1;
}

# The duplicate-cookie recovery, for pages that handle their own session
# instead of going through require_session. Without it a tossed cookie renders
# "please sign in" on a page that can never sign anyone in -- the unrecoverable
# state require_session exists to avoid, reached from most of the keyring.
#
# The strings live on login.bml and are referenced by code rather than copied
# into six more .text files, because six copies of a recovery instruction is
# five chances for them to drift apart.
sub duplicate_cookie_body {
    my (undef, $bodyref) = @_;
    my $r = eval { Apache2::RequestUtil->request };
    $r->err_headers_out->add('Clear-Site-Data' => '"cookies"') if $r;
    require "$ENV{LJHOME}/cgi-bin/ljlang.pl";
    my $head = LJ::Lang::ml('/keyring/login.bml.error.duplicate.head');
    my $text = LJ::Lang::ml('/keyring/login.bml.error.duplicate.text');
    $$bodyref = "<?h1 $head h1?><?p $text p?>";
    return undef;
}

# The gate every keyring page opens with. Returns the session, or renders the
# reason there isn't one into $$bodyref and returns undef -- so a page is three
# lines of preamble rather than each one re-deriving what a missing cookie,
# a duplicate cookie and a disabled feature each mean.
#
# Keeping this in one place is the point: the duplicate case in particular has
# a non-obvious remedy, and a page that got it wrong would look like an
# ordinary failed login.
sub require_session {
    my (undef, $bodyref, $ml, %opts) = @_;

    unless (LJ::MasterAccount->enabled) {
        $$bodyref = "<?h1 $ml->{'.error.unavailable.head'} h1?>" .
                    "<?p $ml->{'.error.unavailable.text'} p?>";
        return undef;
    }

    my ($sess, $err) = LJ::MasterAccount::Session->current();

    if ($err && $err eq 'duplicate') {
        # This origin cannot delete a cookie that was set for the whole domain,
        # so the only way out is to clear site data -- which also signs them
        # out of their journal. Worth explaining rather than silently failing.
        my $r = eval { Apache2::RequestUtil->request };
        $r->err_headers_out->add('Clear-Site-Data' => '"cookies"') if $r;
        $$bodyref = "<?h1 $ml->{'.error.duplicate.head'} h1?>" .
                    "<?p $ml->{'.error.duplicate.text'} p?>";
        return undef;
    }

    return $sess if $sess;

    # A page reached deliberately (linking a journal, editing the hotlist) can
    # say "sign in" and stop. The dashboard is also where someone lands from
    # the site navigation with no idea what any of this is, so it passes its
    # own introduction instead.
    # A coderef, so the caller's introduction is only built on the path that
    # shows it rather than on every signed-in page load.
    $$bodyref = ($opts{needlogin_body} ? $opts{needlogin_body}->() : undef) ||
                ("<?h1 $ml->{'.error.needlogin.head'} h1?><?p " .
                 BML::ml('.error.needlogin.text',
                         { aopts => "href='$LJ::MASTER_SITEROOT/keyring/login.bml'" }) .
                 " p?>");
    return undef;
}

# --- creation and address confirmation ---------------------------------------

# Mint a confirmation token for a keyring's own address.
#
# Stored in the global authactions table with userid 0. That column means "the
# journal this concerns" everywhere else, and a keyring has no userid -- putting
# a masterid there would let a masterid collide with a real userid in a table
# other code reads. arg1 carries the masterid instead.
sub send_verification {
    my (undef, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled;
    my $acct = LJ::MasterAccount->load($masterid) or return 0;
    return 1 if $acct->{email_status} eq 'A';

    my $aa = LJ::register_authaction(0, 'keyringverify', $masterid) or return 0;

    require "$ENV{LJHOME}/cgi-bin/ljlang.pl";
    my $subject = LJ::Lang::ml('/keyring/verify.bml.mail.subject',
                               { sitename => $LJ::SITENAME });
    my $body = LJ::Lang::ml('/keyring/verify.bml.mail.body', {
        sitename => $LJ::SITENAME,
        siteroot => $LJ::SITEROOT,
        confirm  => "$LJ::MASTER_SITEROOT/keyring/verify.bml?a=$aa->{aaid}&c=$aa->{authcode}",
    });

    # Same rule as the link notices: an empty template means the strings are
    # not loaded, and a blank confirmation mail is worse than none.
    unless (length($subject || '') && length($body || '')) {
        warn "keyring: refusing to send verification for master $masterid " .
             "-- mail strings not loaded (run texttool.pl load)\n";
        return 0;
    }

    LJ::send_mail({
        to => $acct->{email}, from => $LJ::BOGUS_EMAIL,
        fromname => $LJ::SITENAME, subject => $subject, body => $body,
    });

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'verify_sent',
        actorid => $masterid, actortype => 'S');
    return 1;
}

# The holder asking for the confirmation again, because the first one never
# arrived. Every token sent stays good until used, so a late first mail still
# works. Capped per keyring per day, counting the one sent at creation: each
# send is a mail to an address nobody has proven yet, and the cap is what stops
# an unconfirmed keyring being used to send it over and over.
#
# Returns (1), or (0, reason): 'confirmed' if there is nothing to confirm,
# 'ratelimit', or 'failed'.
sub resend_verification {
    my (undef, $masterid) = @_;
    return (0, 'failed') unless LJ::MasterAccount->enabled && $masterid;
    my $acct = LJ::MasterAccount->load($masterid) or return (0, 'failed');
    return (0, 'confirmed') if $acct->{email_status} eq 'A';

    my $dbh = LJ::get_dbh("masteracct") or return (0, 'failed');
    my $sent = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_log WHERE masterid=? AND action='verify_sent' " .
        "AND timecreate > ?", undef, $masterid, time() - 86400);
    return (0, 'failed') if $dbh->err;
    return (0, 'ratelimit') if $sent >= ($LJ::MASTER_VERIFY_SEND_MAX_PER_DAY || 5);

    return LJ::MasterAccount::Login->send_verification($masterid) ? (1) : (0, 'failed');
}

# --- a forgotten keyring password -------------------------------------------
#
# A reset link mailed to the keyring's confirmed address. It proves control of
# that mailbox and nothing more, so it resets the password only: a second
# factor still applies at sign-in afterwards, and every browser signed in to
# the keyring is signed out. One answer for every address, whatever happens
# behind it, so the form cannot be used to learn which addresses hold a
# keyring.

our $RESET_ACTION = 'keyringpwreset';

sub _reset_ttl { $LJ::MASTER_PWRESET_TTL || 3600 }

# Returns (1, what) or (0, why); the page shows the same thing either way.
# what is 'sent', or 'nopassword' for a keyring that signs in only through a
# provider, which is told that instead of being handed a password.
sub request_password_reset {
    my (undef, $email, %args) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    my $acct = LJ::MasterAccount->load_by_email($email) or return (0, 'nomaster');
    return (0, 'nomaster') unless $acct->{status} eq 'A';
    return (0, 'unverified') unless $acct->{email_status} eq 'A';
    my $masterid = $acct->{masterid};

    # Each request is a mail to someone, so it is capped per keyring and per
    # address it comes from.
    my $dbh = LJ::get_dbh("masteracct") or return (0, 'disabled');
    my $now = time();
    my $mine = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_log WHERE masterid=? AND action IN ('pwreset_sent','pwreset_nopw') " .
        "AND timecreate > ?", undef, $masterid, $now - 86400);
    return (0, 'failed') if $dbh->err;
    return (0, 'ratelimit') if $mine >= ($LJ::MASTER_PWRESET_MAX_PER_DAY || 3);
    if (defined $args{ip} && length $args{ip}) {
        my $theirs = $dbh->selectrow_array(
            "SELECT COUNT(*) FROM master_log WHERE ip=? AND action IN ('pwreset_sent','pwreset_nopw') " .
            "AND timecreate > ?", undef, $args{ip}, $now - 86400);
        return (0, 'failed') if $dbh->err;
        return (0, 'ratelimit') if $theirs >= ($LJ::MASTER_PWRESET_MAX_PER_IP || 10);
    }

    require "$ENV{LJHOME}/cgi-bin/ljlang.pl";
    my %vars = (sitename => $LJ::SITENAME, siteroot => $LJ::SITEROOT);
    my ($what, $subj_key, $body_key);
    if (LJ::MasterAccount->has_password($masterid)) {
        my $aa = LJ::register_authaction(0, $RESET_ACTION, "$masterid:" . ($now + _reset_ttl()))
            or return (0, 'failed');
        $vars{reset}   = "$LJ::MASTER_SITEROOT/keyring/reset.bml?a=$aa->{aaid}&c=$aa->{authcode}";
        $vars{minutes} = int(_reset_ttl() / 60);
        ($what, $subj_key, $body_key) = ('sent', 'mail.subject', 'mail.body');
    } else {
        require LJ::MasterAccount::OIDC;
        my %seen;
        $vars{providers} = join(", ", map { ucfirst($_->{provider}) }
            grep { !$seen{$_->{provider}}++ } @{ LJ::MasterAccount::OIDC->identities_for($masterid) || [] });
        $vars{signin} = "$LJ::MASTER_SITEROOT/keyring/login.bml";
        ($what, $subj_key, $body_key) = ('nopassword', 'mail.nopw.subject', 'mail.nopw.body');
    }

    my $subject = LJ::Lang::ml("/keyring/forgot.bml.$subj_key", \%vars);
    my $body    = LJ::Lang::ml("/keyring/forgot.bml.$body_key", \%vars);
    # An empty template means the strings are not loaded; a blank mail is
    # worse than none.
    unless (length($subject || '') && length($body || '')) {
        warn "keyring: refusing to send password reset for master $masterid " .
             "-- mail strings not loaded (run texttool.pl load)\n";
        return (0, 'failed');
    }
    LJ::send_mail({
        to => $acct->{email}, from => $LJ::BOGUS_EMAIL,
        fromname => $LJ::SITENAME, subject => $subject, body => $body,
    });
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => ($what eq 'sent' ? 'pwreset_sent' : 'pwreset_nopw'),
        actortype => 'Y', ip => $args{ip});
    return (1, $what);
}

# The keyring a reset link is for, while it is unused and in date; else undef.
# authactions carry no expiry of their own, so the deadline rides in arg1.
sub peek_password_reset {
    my (undef, $aaid, $authcode) = @_;
    return undef unless LJ::MasterAccount->enabled;
    my $aa = LJ::is_valid_authaction($aaid, $authcode) or return undef;
    return undef unless $aa->{action} eq $RESET_ACTION && $aa->{used} ne 'Y';
    my ($masterid, $expires) = ($aa->{arg1} // '') =~ /\A(\d+):(\d+)\z/ or return undef;
    return undef unless $expires > time();
    my $acct = LJ::MasterAccount->load($masterid) or return undef;
    return undef unless $acct->{status} eq 'A';
    return $acct;
}

# Spend a reset link on a new password. The caller has checked the two typed
# passwords match. Returns (1, $masterid) or (0, reason).
sub complete_password_reset {
    my (undef, $aaid, $authcode, $password) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    return (0, 'short') unless defined $password && length $password >= 8;
    my $acct = LJ::MasterAccount::Login->peek_password_reset($aaid, $authcode)
        or return (0, 'badtoken');
    my $masterid = $acct->{masterid};

    # Spent before anything changes, so the link cannot be used twice.
    LJ::mark_authaction_used($aaid);
    LJ::MasterAccount->set_password($masterid, $password) or return (0, 'failed');
    require LJ::MasterAccount::Session;
    LJ::MasterAccount::Session->destroy_all($masterid);
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'password_reset', actortype => 'Y');
    return (1, $masterid);
}

# Redeem one. Returns (1, $masterid) or (0, reason).
sub verify_address {
    my (undef, $aaid, $authcode) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;

    my $aa = LJ::is_valid_authaction($aaid, $authcode) or return (0, 'badtoken');
    return (0, 'badtoken') unless $aa->{action} eq 'keyringverify';
    return (0, 'used') if $aa->{used} eq 'Y';

    my $masterid = $aa->{arg1} + 0;
    my $dbh = LJ::get_dbh("masteracct") or return (0, 'disabled');

    $dbh->do("UPDATE master_account SET email_status='A' WHERE masterid=?",
             undef, $masterid);
    return (0, 'dberr') if $dbh->err;

    LJ::mark_authaction_used($aa->{aaid});
    my $prefix = LJ::MasterAccount->memcache_prefix;
    LJ::MemCache::delete([ $masterid, "$prefix:acct:$masterid" ]) if $prefix;

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'verify_done',
        actorid => $masterid, actortype => 'S');
    return (1, $masterid);
}

# Mark a keyring's address verified without a round-trip. Only ever called when
# a provider that actually verifies addresses has asserted this one AND the
# account was created with it -- see create.bml. Microsoft's multi-tenant
# endpoint does not qualify, because any tenant can assert any address.
sub mark_email_verified {
    my (undef, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = LJ::get_dbh("masteracct") or return 0;
    $dbh->do("UPDATE master_account SET email_status='A' WHERE masterid=?",
             undef, $masterid);
    return 0 if $dbh->err;
    LJ::MasterAccount->clear_acct_cache($masterid);
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'verify_provider',
        actorid => $masterid, actortype => 'S');
    return 1;
}

1;
