package LJ::MasterAccount;
use strict;

# A master account owns a list of journal accounts and can switch between them.
# It is a credential, not a user: it never becomes LJ::get_remote(), has no
# journal, no cluster, and no userid. Everything here is deliberately free of
# LJ::User, and any function that finds itself wanting one is a sign the
# boundary is being crossed.

# Beta and production share this database and see the same keyrings. There is
# deliberately no environment column and no per-environment cache prefix: a
# keyring acts on live journals from either site, so a beta keyring that could
# not see its production links -- or a "sign out everywhere" that revoked on
# one site and not the other -- would be the dangerous configuration, not the
# safe one. The memcached prefix exists only to keep this key family apart
# from the rest of the shared keyspace.
our $MEMCACHE_PREFIX = 'ma';

# Undef while the feature is switched off, so a path that can be answered from
# cache refuses exactly as a database path does.
sub memcache_prefix {
    return enabled() ? $MEMCACHE_PREFIX : undef;
}

# $LJ::MASTER_ACCOUNTS is the single switch. Every entry point checks it, and
# _db refuses without it, so a deploy with it off carries inert code.
sub enabled {
    return $LJ::MASTER_ACCOUNTS ? 1 : 0;
}

sub is_master_host {
    my $host = pop;
    return 0 unless $LJ::MASTER_DOMAIN && defined $host;
    $host =~ s/:\d+$//;
    return lc($host) eq lc($LJ::MASTER_DOMAIN) ? 1 : 0;
}

# Maps a request path to the file that serves it, or undef if the path is not
# part of the master surface. Host-independent on purpose: the caller uses the
# same answer to serve on the master origin and to refuse everywhere else.
#
# %LJ::MASTER_URI_MAP is the allowlist; /keyring/*.bml is accepted by pattern so
# that ordinary pages need no map entry. The pattern admits a single flat
# filename -- no slashes, no dots beyond the extension -- so it cannot be walked
# out of htdocs/keyring/.
#
# The path is the public name. Everything behind it -- the module, the tables,
# masterid -- stays "master", the same way /asylum/ pages operate on rows the
# code calls communities.
sub uri_file {
    my $uri = pop;
    return undef unless defined $uri;
    return $LJ::MASTER_URI_MAP{$uri} if $LJ::MASTER_URI_MAP{$uri};
    return "keyring/$1" if $uri =~ m!^/keyring/([\w-]+\.bml)$!;

    # The bare directory. Apache's own index handling never runs here -- this
    # host serves an allowlist, not a docroot -- so without this the link
    # every page points at would 404.
    return "keyring/index.bml" if $uri eq '/keyring/';

    return undef;
}

# --- accounts ----------------------------------------------------------------

# Everything below refuses when the feature is off, so the failure direction
# is always "inert".
#
# _db is the backstop -- no master row can be read or written without passing
# through it -- and each entry point checks as well, because some of them can
# be answered from cache without ever reaching the database.
#
# The handle is the 'masteracct' role in %LJ::DBINFO: a database of its own on
# the global server, so nothing in this feature can alter the global schema and
# update-db.pl's tabledrop list cannot reach these tables.
sub _db {
    return undef unless enabled();
    return LJ::get_dbh("masteracct");
}

sub _acct_memkey {
    my $masterid = shift;
    my $prefix = memcache_prefix() or return undef;
    return [ $masterid, "$prefix:acct:$masterid" ];
}

# Drop the cached account row. Anything that writes to master_account -- a 2FA
# mode change, an email confirmation -- calls this, or the hour-long load cache
# serves the old row.
sub clear_acct_cache {
    my (undef, $masterid) = @_;
    return unless $masterid;
    my $memkey = _acct_memkey($masterid) or return;
    LJ::MemCache::delete($memkey);
}

# The account row without credentials. Those live in master_password and are
# never carried on the account hashref, so no SELECT * anywhere can leak a
# hash into a template or a log line.
sub load {
    my (undef, $masterid) = @_;
    return undef unless enabled() && $masterid;

    my $memkey = _acct_memkey($masterid);
    my $acct = $memkey ? LJ::MemCache::get($memkey) : undef;
    return $acct if $acct;

    my $dbh = _db() or return undef;
    $acct = $dbh->selectrow_hashref(
        "SELECT masterid, email, email_status, status, display_name, " .
        "timecreate, timeactive, twofa_mode FROM master_account " .
        "WHERE masterid=?", undef, $masterid)
        or return undef;

    LJ::MemCache::set($memkey, $acct, 3600) if $memkey;
    return $acct;
}

# Not cached: the login path reads by email, and a cache keyed on an
# attacker-supplied address is a way to probe which addresses exist.
sub load_by_email {
    my (undef, $email) = @_;
    return undef unless enabled() && defined $email && length $email;

    my $dbh = _db() or return undef;
    my $masterid = $dbh->selectrow_array(
        "SELECT masterid FROM master_account WHERE email=?",
        undef, $email) or return undef;
    return LJ::MasterAccount->load($masterid);
}

sub create {
    my (undef, %opts) = @_;
    return undef unless enabled();
    my $email = $opts{email};
    return undef unless defined $email && length $email && $email =~ /\@/;

    # A keyring with no password is only creatable when an external identity is
    # being attached in the same act -- the caller says so with with_identity.
    # Without either, the keyring would have no way in at all, which is a
    # support ticket rather than an account.
    my $has_pw = defined $opts{password} && length $opts{password};
    return undef unless $has_pw || $opts{with_identity};

    my $dbh = _db() or return undef;
    my $now = time();

    # An address can already be held by a row that nothing can open, so this
    # runs before the insert rather than after the UNIQUE key refuses it.
    my $released = LJ::MasterAccount->release_unusable($email);

    $dbh->do("INSERT INTO master_account (email, email_status, status, " .
             "display_name, timecreate, twofa_mode) VALUES (?,?,?,?,?,?)",
             undef, $email, 'N', 'A', $opts{display_name}, $now, 'N');
    # email is UNIQUE, so a duplicate address fails here rather than
    # being checked first and racing between the check and the insert.
    return undef if $dbh->err;

    my $masterid = $dbh->{mysql_insertid} or return undef;

    # From here the row exists, and anything that gives up must take it with
    # it. The account row is written before the credential, and the address is
    # UNIQUE: a row left behind holds that address against its own owner, who
    # is then told to sign in to an account that has no way in.
    my $abandon = sub {
        $dbh->do("DELETE FROM master_account WHERE masterid=?", undef, $masterid);
        return undef;
    };

    if ($has_pw) {
        LJ::MasterAccount->set_password($masterid, $opts{password}) or return $abandon->();
    }

    # Assembled from what was just written rather than read back. A reader
    # that blinks between the insert and the select would otherwise fail a
    # creation that had already succeeded, and leave behind a keyring nobody
    # can sign in to.
    my $acct = {
        masterid     => $masterid,
        email        => $email,
        email_status => 'N',
        status       => 'A',
        display_name => $opts{display_name},
        timecreate   => $now,
        timeactive   => undef,
        twofa_mode   => 'N',
    };
    if ($released) {
        require LJ::MasterAccount::Login;
        LJ::MasterAccount::Login->log_event(
            masterid => $masterid, action => 'create_reclaim',
            actorid => $masterid, actortype => 'S',
            detail => "replaced unusable keyring $released");
    }
    return $acct;
}

# Give up an address held by a keyring that cannot be opened and holds
# nothing: no password, no identity, no passkey, no journals, and the address
# never confirmed. Such a row is the debris of a creation that failed partway,
# and because the address is UNIQUE it locks the owner out of making another
# keyring with their own address -- permanently, since they cannot sign in to
# delete it either.
#
# Every clause matters. A confirmed address, or any credential, or any journal,
# means somebody is on the other end of it and the row is not debris. Nothing
# here can be used to take an address from its holder, because a holder is
# exactly what it checks for.
#
# Returns the released masterid, or 0.
sub release_unusable {
    my (undef, $email) = @_;
    return 0 unless enabled() && defined $email && length $email;
    my $dbh = _db() or return 0;

    my $mid = $dbh->selectrow_array(
        "SELECT masterid FROM master_account WHERE email=? AND status='A' " .
        "AND email_status <> 'A'", undef, $email)
        or return 0;

    foreach my $held (
        "SELECT 1 FROM master_password WHERE masterid=? AND password <> '' LIMIT 1",
        "SELECT 1 FROM master_identity WHERE masterid=? LIMIT 1",
        "SELECT 1 FROM master_passkey  WHERE masterid=? LIMIT 1",
        "SELECT 1 FROM master_link     WHERE masterid=? LIMIT 1",
    ) {
        return 0 if $dbh->selectrow_array($held, undef, $mid);
    }

    # The same conditions again in the DELETE, so a credential written between
    # the check and here keeps its account instead of losing it to a race.
    my $gone = $dbh->do(
        "DELETE FROM master_account WHERE masterid=? AND status='A' " .
        "AND email_status <> 'A' " .
        "AND NOT EXISTS (SELECT 1 FROM master_password WHERE masterid=? AND password <> '') " .
        "AND NOT EXISTS (SELECT 1 FROM master_identity WHERE masterid=?) " .
        "AND NOT EXISTS (SELECT 1 FROM master_passkey  WHERE masterid=?) " .
        "AND NOT EXISTS (SELECT 1 FROM master_link     WHERE masterid=?)",
        undef, $mid, $mid, $mid, $mid, $mid);
    return 0 unless $gone && $gone == 1;

    # The empty credential row, if enrolment reached it, and anything else
    # keyed on a masterid that no longer exists.
    $dbh->do("DELETE FROM $_ WHERE masterid=?", undef, $mid)
        for qw(master_password master_session master_2fa_email
               master_totp_recovery_codes master_hotlist master_trusted_device);
    LJ::MasterAccount->clear_acct_cache($mid);
    return $mid;
}

# Same crypto as journal passwords -- one implementation, two places it is
# stored -- without pretending a master is an LJ::User to get at it.
sub set_password {
    my (undef, $masterid, $password) = @_;
    return 0 unless enabled() && $masterid;
    return 0 unless defined $password && length $password;

    my $dbh = _db() or return 0;
    require LJ::Auth::Password;
    my $token = LJ::Auth::Password->hash_password($password) or return 0;

    # ON DUPLICATE KEY UPDATE rather than REPLACE: masterid is the primary key,
    # so REPLACE would drop the row and take totp_secret with it. Changing a
    # password must not silently unenroll the second factor.
    $dbh->do("INSERT INTO master_password (masterid, version, password) " .
             "VALUES (?,?,?) ON DUPLICATE KEY UPDATE " .
             "version=VALUES(version), password=VALUES(password)",
             undef, $masterid, 1, $token);
    return $dbh->err ? 0 : 1;
}

# Whether this keyring authenticates by password at all. A keyring created
# through a provider may never have had one, and a keyring may give its
# password up in favour of a passkey or a provider; either way a step-up that
# assumed one would lock exactly those holders out. The row can exist with an
# empty password, because the TOTP secret rides on it and outlives the
# password.
sub has_password {
    my (undef, $masterid) = @_;
    return 0 unless enabled() && $masterid;
    my $dbh = _db() or return 0;
    return $dbh->selectrow_array(
        "SELECT 1 FROM master_password WHERE masterid=? AND version=1 AND password <> '' LIMIT 1",
        undef, $masterid) ? 1 : 0;
}

# Give the password up. Only when something else opens the keyring -- a
# passkey or a provider identity -- so the same "never remove the last way in"
# rule that governs unlinking a provider or removing a passkey governs this.
# The row stays, emptied, because the TOTP secret lives on it and a second
# factor is worth keeping for the provider and presence-only passkey sign-ins
# that still go through the second-factor gate. Returns (1) or (0, reason).
sub remove_password {
    my (undef, $masterid, %args) = @_;
    return (0, 'disabled') unless enabled() && $masterid;
    return (0, 'nopassword') unless LJ::MasterAccount->has_password($masterid);
    return (0, 'lastway') if LJ::MasterAccount->ways_in($masterid) <= 1;

    my $dbh = _db() or return (0, 'dberr');
    $dbh->do("UPDATE master_password SET password='' WHERE masterid=? AND version=1",
             undef, $masterid);
    return (0, 'dberr') if $dbh->err;

    # A credential change evicts every other signed-in browser, as a second
    # factor change does: the case for going passwordless is often "someone
    # else may know it", and a session they already hold must not survive.
    require LJ::MasterAccount::Session;
    LJ::MasterAccount::Session->destroy_all($masterid, except => $args{except});

    require LJ::MasterAccount::Login;
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'password_remove',
        actorid => $masterid, actortype => 'S');
    return (1);
}

# How a keyring re-proves intent for a sensitive action -- adding a journal,
# turning the second factor on or off, and anything else that asks for more
# than a live session. Strongest available proof first:
#
#   'passkey'  a registered passkey: a fresh assertion from that device.
#   'code'     a second factor is enrolled: a fresh code from it. Stronger
#              than the password for a step-up, because it proves live
#              possession now, where a saved password only proves a browser
#              stored one once.
#   'password' no second factor, but a password exists.
#   'oidc'     a provider identity and nothing else: a fresh sign-in at the
#              provider stands in for the password this keyring does not have.
#   'none'     nothing at all to ask for, so the live session is the
#              authorization.
sub stepup_method {
    my (undef, $masterid) = @_;
    return 'none' unless enabled() && $masterid;
    # A passkey first: it proves possession of a specific registered device,
    # in the act, with no shared secret to phish and nothing for a password
    # manager to fill into the wrong field.
    require LJ::MasterAccount::Passkey;
    return 'passkey'  if LJ::MasterAccount::Passkey->count($masterid);
    require LJ::MasterAccount::TwoFactor;
    # ANY second factor, not only the authenticator: a keyring on emailed codes
    # alone is asked for a code, not for its password -- the weaker credential,
    # and the one a set second factor is there to replace.
    return 'code'     if LJ::MasterAccount::TwoFactor->has_any_factor($masterid);
    return 'password' if LJ::MasterAccount->has_password($masterid);
    require LJ::MasterAccount::OIDC;
    return 'oidc'     if LJ::MasterAccount->has_identity($masterid);
    return 'none';
}

# Verify a step-up against whatever stepup_method requires. A code is satisfied
# by TOTP, an emailed code, or a recovery code -- the recovery code being the
# escape hatch for someone who has lost their authenticator and needs, for
# instance, to turn the second factor off. Returns 1 or 0.
#
# A step-up is governed by the same durable (masterid, ip) ladder a login is.
# Without that it is the one place a factor can be ground without limit: the
# caller already holds a live session, TOTP accepts three codes at any instant,
# and nothing else here costs an attacker anything. The session is exactly what
# a walked-away browser hands over, which is the case step-up exists for.
sub stepup_verify {
    my (undef, $masterid, %args) = @_;
    my $method = LJ::MasterAccount->stepup_method($masterid);
    return 1 if $method eq 'none';

    my $ip = $args{ip};
    $ip = eval { LJ::get_remote_ip() } unless defined $ip;

    require LJ::MasterAccount::Throttle;
    my $state = LJ::MasterAccount::Throttle->check($masterid, $ip);
    if ($state->{locked}) {
        require LJ::MasterAccount::Login;
        LJ::MasterAccount::Login->log_event(
            masterid => $masterid, action => 'stepup_locked',
            actorid => $masterid, actortype => 'Y', ip => $ip,
            detail => $state->{reason});
        return 0;
    }

    my $good = 0;
    if ($method eq 'code') {
        require LJ::MasterAccount::TwoFactor;
        my $code = $args{code};
        if (defined $code && length $code) {
            # Whichever factors are set. A recovery code is tried last: it is
            # spent on use, and an authenticator or emailed code that happens
            # to look like one must not burn it.
            $good = 1 if LJ::MasterAccount::TwoFactor->verify_totp($masterid, $code);
            $good = 1 if !$good
                && LJ::MasterAccount::TwoFactor->email_factor_on($masterid)
                && LJ::MasterAccount::TwoFactor->verify_email_code($masterid, $code);
            $good = 1 if !$good
                && LJ::MasterAccount::TwoFactor->verify_recovery($masterid, $code);
        }
    } elsif ($method eq 'passkey') {
        # Set by the assertion endpoint after a fresh, verified assertion from
        # a key on THIS keyring, bound to the session that made it and spent
        # on use -- same shape as the provider re-auth, and the same reason.
        $good = LJ::MasterAccount->recent_passkey_auth($masterid, $args{sessid}) ? 1 : 0;
        LJ::MasterAccount->consume_passkey_auth($masterid, $args{sessid}) if $good;
        # The next rung down, for a browser that cannot do passkeys or a sheet
        # that was cancelled: a fresh code from an enrolled factor proves live
        # possession just as a passkey does. The password is deliberately NOT
        # accepted here -- a keyring that holds a passkey keeps its sensitive
        # actions out of reach of a phished password.
        if (!$good && defined $args{code} && length $args{code}) {
            require LJ::MasterAccount::TwoFactor;
            if (LJ::MasterAccount::TwoFactor->has_any_factor($masterid)) {
                my $code = $args{code};
                $good = 1 if LJ::MasterAccount::TwoFactor->verify_totp($masterid, $code);
                $good = 1 if !$good && LJ::MasterAccount::TwoFactor->email_factor_on($masterid)
                                    && LJ::MasterAccount::TwoFactor->verify_email_code($masterid, $code);
                $good = 1 if !$good && LJ::MasterAccount::TwoFactor->verify_recovery($masterid, $code);
            }
        }
    } elsif ($method eq 'oidc') {
        # Not something the caller can hand us: it is set by the provider
        # callback after a fresh sign-in that matched this keyring, and is
        # bound to the session that did it so one browser's re-auth cannot
        # authorise another's request.
        $good = LJ::MasterAccount->recent_provider_auth($masterid, $args{sessid}) ? 1 : 0;
        LJ::MasterAccount->consume_provider_auth($masterid, $args{sessid}) if $good;
    } else {
        $good = LJ::MasterAccount->check_password($masterid, $args{password}) ? 1 : 0;
        # A keyring made through a provider often has a password its browser
        # generated at sign-up and its owner never knew about. A login at that
        # provider stands in -- but only a fresh one, or a walked-away browser
        # still signed in to the provider would pass without anyone there.
        if (!$good && LJ::MasterAccount->recent_provider_auth($masterid, $args{sessid}, fresh => 1)) {
            LJ::MasterAccount->consume_provider_auth($masterid, $args{sessid});
            $good = 1;
        }
    }

    unless ($good) {
        LJ::MasterAccount::Throttle->record_failure($masterid, $ip);
        require LJ::MasterAccount::Login;
        LJ::MasterAccount::Login->log_event(
            masterid => $masterid, action => 'stepup_fail',
            actorid => $masterid, actortype => 'Y', ip => $ip, detail => $method);
        return 0;
    }

    return 1;
}

sub check_password {
    my (undef, $masterid, $password) = @_;
    return 0 unless enabled() && $masterid;

    my $dbh = _db() or return 0;
    my $stored = $dbh->selectrow_array(
        "SELECT password FROM master_password WHERE masterid=? AND version=1",
        undef, $masterid);

    require LJ::Auth::Password;
    return LJ::Auth::Password->token_matches($stored, $password);
}

# Does this keyring have an external sign-in attached?
#
# This does NOT satisfy the verified-address gate on linking: a provider
# sign-in proves the provider account, not the address typed at creation (see
# LJ::MasterAccount::Link::may_initiate).
sub has_identity {
    my (undef, $masterid) = @_;
    return 0 unless enabled() && $masterid;
    my $dbh = _db() or return 0;
    return $dbh->selectrow_array(
        "SELECT 1 FROM master_identity WHERE masterid=? LIMIT 1",
        undef, $masterid) ? 1 : 0;
}

# --- links -------------------------------------------------------------------

# The journals on this keyring, most recently linked first.
#
# Returns userids, never usernames or LJ::User objects. Two reasons: the
# journal rows live in a different database, so anything richer would mean a
# cross-schema join we deliberately avoid; and userids survive a rename, which
# usernames do not -- so this cache needs no invalidation when someone renames
# a journal.
sub links {
    my (undef, $masterid) = @_;
    return [] unless enabled() && $masterid;

    my $prefix = memcache_prefix();
    my $memkey = $prefix ? [ $masterid, "$prefix:links:$masterid" ] : undef;
    my $ids = $memkey ? LJ::MemCache::get($memkey) : undef;
    return $ids if $ids;

    my $dbh = _db() or return [];
    $ids = $dbh->selectcol_arrayref(
        "SELECT userid FROM master_link WHERE masterid=? AND status='A' " .
        "ORDER BY timeactive DESC, userid DESC",
        undef, $masterid) || [];

    LJ::MemCache::set($memkey, $ids, 1800) if $memkey;
    return $ids;
}

# The recovery-state cache is keyed on the JOURNAL, not the keyring, and it
# buckets on the userid for the same reason: lostinfo.bml reaches it with only
# a userid in hand and no keyring in the request at all.
#
# Every write that could change whether a journal may recover by email has to
# clear this -- linking, unlinking, and any recovery hold, including the
# support route, which is not a link event and would otherwise be missed.
sub clear_recovery_cache {
    my (undef, $userid) = @_;
    my $prefix = memcache_prefix() or return 0;
    LJ::MemCache::delete([ $userid, "$prefix:byuser:$userid" ]);
    return 1;
}

sub clear_links_cache {
    my (undef, $masterid) = @_;
    my $prefix = memcache_prefix() or return 0;
    LJ::MemCache::delete([ $masterid, "$prefix:links:$masterid" ]);
    return 1;
}

# Loads the journals for a keyring, skipping any that no longer resolve --
# expunged accounts leave their link row behind, and a dashboard that dies on
# one is worse than one that quietly shows the rest.
sub linked_users {
    my (undef, $masterid) = @_;
    my $ids = LJ::MasterAccount->links($masterid);
    return [] unless @$ids;

    my $us = LJ::load_userids(@$ids);
    require LJ::MasterAccount::Appearance;
    return LJ::MasterAccount::Appearance->in_order($masterid,
        [ grep { $_ } map { $us->{$_} } @$ids ], sub { $_[0]->user });
}

# --- recovery state ----------------------------------------------------------

# Whether this journal may still recover by email, and why not if it may not.
#
# Two independent facts OR together and the stricter wins:
#
#   an active link whose timelockout has passed -- "blocked from T"
#   a recovery hold that has not expired       -- "suppressed until T"
#
# They are separate records because they are separate shapes. One column
# carrying both meanings invites a predicate that reads correctly and is
# inverted for one of its states.
#
# Cached under a key bucketed on the JOURNAL, not the keyring: lostinfo.bml
# reaches this with only a userid in hand and no keyring in the request at all,
# so a keyring-derived bucket could not be computed without doing the very
# read the cache exists to avoid.
sub recovery_state_for_user {
    my (undef, $userid) = @_;
    return { blocked => 0 } unless enabled() && $userid;

    my $prefix = memcache_prefix();
    my $memkey = $prefix ? [ $userid, "$prefix:byuser:$userid" ] : undef;

    my $facts;
    if ($memkey) {
        my $cached = LJ::MemCache::get($memkey);
        # sentinel: this journal has nothing to do with keyrings. Stored so the
        # common case -- almost every recovery attempt on the site -- costs one
        # cache hit rather than a query.
        return { blocked => 0 } if defined $cached && !ref $cached;
        $facts = $cached if ref $cached;
    }

    unless ($facts) {
        my $dbh = _db() or return { blocked => 0 };

        my $link = $dbh->selectrow_hashref(
            "SELECT masterid, status, timelockout FROM master_link " .
            "WHERE userid=?", undef, $userid);
        my $hold = $dbh->selectrow_array(
            "SELECT holduntil FROM master_recovery_hold WHERE userid=?",
            undef, $userid);

        unless ($link || $hold) {
            LJ::MemCache::set($memkey, 0, 3600) if $memkey;
            return { blocked => 0 };
        }

        $facts = {
            link_status => ($link ? $link->{status}      : undef),
            masterid    => ($link ? $link->{masterid}    : undef),
            timelockout => ($link ? $link->{timelockout} : undef),
            holduntil   => $hold,
        };
        LJ::MemCache::set($memkey, $facts, 3600) if $memkey;
    }

    return _recovery_verdict($facts);
}

# What gets cached above is the row FACTS, never the verdict. Both clauses here
# are comparisons against the current time, so a cached verdict would keep
# recovery open for up to the cache TTL after `timelockout` had passed -- an
# hour in which a freshly linked journal is still recoverable by its old
# address. That is the one staleness here with a security consequence, so the
# comparison is redone on every read.
sub _recovery_verdict {
    my $f = shift;
    my $now = time();
    my $state = { blocked => 0 };

    # "blocked from T" -- only once the cooling-off window has elapsed. A
    # pending link blocks nothing: both sides have not agreed yet.
    if ($f->{link_status} && $f->{link_status} eq 'A'
        && $f->{timelockout} && $f->{timelockout} <= $now) {
        $state = { blocked => 1, reason => 'linked', masterid => $f->{masterid} };
    }

    # Inside the cooling-off window email recovery is still open, but only to
    # the journal's current address. The link's confirmation mail, with its
    # undo, goes to every address the journal ever validated; if each of them
    # could also reset the password, holding an old mailbox would still be
    # enough to take the journal back from its owner and undo their link.
    elsif ($f->{link_status} && $f->{link_status} eq 'A'
           && $f->{timelockout} && $f->{timelockout} > $now) {
        $state = { blocked => 0, current_only => 1, masterid => $f->{masterid} };
    }

    # "suppressed until T" -- compared the other way round, which is the point
    # of keeping it in its own record.
    if ($f->{holduntil} && $f->{holduntil} > $now) {
        $state = { blocked => 1, reason => 'hold', holduntil => $f->{holduntil} };
    }

    return $state;
}

# --- hotlist -----------------------------------------------------------------

# Pinned journals, shown first in the switcher.
#
# Someone with two hundred journals uses perhaps six of them daily, and a list
# that makes them search for those six every time loses to the cookie-switching
# browser extensions people use instead.
sub hotlist {
    my (undef, $masterid) = @_;
    return [] unless enabled() && $masterid;

    my $prefix = memcache_prefix();
    my $memkey = $prefix ? [ $masterid, "$prefix:hot:$masterid" ] : undef;
    my $ids = $memkey ? LJ::MemCache::get($memkey) : undef;
    return $ids if $ids;

    my $dbh = _db() or return [];
    $ids = $dbh->selectcol_arrayref(
        "SELECT userid FROM master_hotlist WHERE masterid=? ORDER BY sortorder, userid",
        undef, $masterid) || [];

    LJ::MemCache::set($memkey, $ids, 1800) if $memkey;
    return $ids;
}

sub clear_hotlist_cache {
    my (undef, $masterid) = @_;
    my $prefix = memcache_prefix() or return 0;
    LJ::MemCache::delete([ $masterid, "$prefix:hot:$masterid" ]);
    return 1;
}

# Pin or unpin. Only journals actually on the keyring can be pinned, so a pin
# for a journal that was never linked, or has since been unlinked, is refused
# rather than stored.
sub set_hotlist {
    my (undef, $masterid, $userid, $pinned) = @_;
    return 0 unless enabled() && $masterid && $userid;

    my $links = LJ::MasterAccount->links($masterid);
    return 0 unless grep { $_ == $userid } @$links;

    my $dbh = _db() or return 0;

    if ($pinned) {
        # The cap counts pinned journals rather than reading MAX(sortorder),
        # which only ever climbs: pin and unpin the same journal twenty times
        # and a MAX-based cap trips with nothing pinned.
        my $count = $dbh->selectrow_array(
            "SELECT COUNT(*) FROM master_hotlist WHERE masterid=?", undef, $masterid) || 0;
        return 0 if $count >= $LJ::MASTER_HOTLIST_MAX;
        my $max = $dbh->selectrow_array(
            "SELECT MAX(sortorder) FROM master_hotlist WHERE masterid=?", undef, $masterid) || 0;
        $dbh->do("INSERT IGNORE INTO master_hotlist (masterid, userid, sortorder) " .
                 "VALUES (?,?,?)", undef, $masterid, $userid, $max + 1);
    } else {
        $dbh->do("DELETE FROM master_hotlist WHERE masterid=? AND userid=?",
                 undef, $masterid, $userid);
    }
    return 0 if $dbh->err;

    LJ::MasterAccount->clear_hotlist_cache($masterid);
    return 1;
}

# The switcher's payload: pinned journals first, then the rest.
#
# Usernames rather than userids, because this is the one place the switcher
# actually needs to render them -- and userpic URLs are deliberately left out.
# Two hundred of them would add two hundred requests to every journal page,
# and the switcher is a list of names, not a gallery.
sub switcher_entries {
    my (undef, $masterid) = @_;
    return [] unless enabled() && $masterid;

    my $ids = LJ::MasterAccount->links($masterid);
    return [] unless @$ids;

    my %hot = map { $_ => 1 } @{ LJ::MasterAccount->hotlist($masterid) };
    my $us = LJ::load_userids(@$ids);

    my @out;
    foreach my $id (@$ids) {
        my $u = $us->{$id} or next;      # expunged journals simply drop out
        push @out, {
            userid => $id + 0,
            user   => $u->user,
            name   => $u->name_raw,
            hot    => $hot{$id} ? 1 : 0,
        };
    }

    # Pinned first, then the rest, each group in the keyring's chosen order.
    require LJ::MasterAccount::Appearance;
    my $sort = sub { @{ LJ::MasterAccount::Appearance->in_order($masterid, [ @_ ], sub { $_[0]->{user} }) } };
    return [ $sort->(grep { $_->{hot} } @out), $sort->(grep { !$_->{hot} } @out) ];
}

# --- the switcher on journal pages -------------------------------------------

# The page currently being served, for the switcher to return to.
#
# Derived here rather than taken from anything the journal's own markup could
# influence: this value ends up in the frame's src, and the frame hands it to
# /switch.bml, which validates it again regardless.
sub current_url {
    my $r = eval { Apache2::RequestUtil->request } or return undef;
    my $host = $r->headers_in->{"Host"} or return undef;
    $host =~ s/[^\w.:-]//g;
    my $uri = $r->uri;
    $uri = '/' unless defined $uri && length $uri;
    return "https://$host$uri";
}

# A link to the keyring for the site's own navigation.
#
# Separate from the switcher strip, and shown on a different condition. The
# strip answers "which journal am I acting as", so it is only meaningful once
# you hold a keyring session and vanishes otherwise. This answers "where is my
# keyring", which is exactly the question someone signed out of one has -- so
# it is present whenever the feature is on, and the dashboard invites them to
# sign in when they arrive without a session.
sub nav_url {
    return undef unless enabled();
    return "$LJ::MASTER_SITEROOT/keyring/index.bml";
}

sub nav_label {
    return '' unless enabled();
    require "$ENV{LJHOME}/cgi-bin/ljlang.pl";
    my $label = LJ::Lang::ml('web.keyring.nav');
    # A missing string renders empty rather than erroring, which on a navbar
    # would be an invisible link rather than a visible fault.
    return length $label ? $label : 'Keyring';
}

# The markup each scheme wraps around the link differs, so the caller passes
# what it needs: a separator to place before the link, and a class if its nav
# styles anchors by one. Everything else -- whether to render at all, where it
# points, what it says -- is decided here so twenty-five schemes cannot answer
# it twenty-five ways.
sub nav_link_html {
    my (undef, %opts) = @_;
    my $url = nav_url() or return '';

    my $class = $opts{class} ? " class=\"" . LJ::ehtml($opts{class}) . "\"" : "";

    # Some schemes style the label rather than the anchor, so the text can be
    # wrapped instead of the link being classed.
    my $text = LJ::ehtml(nav_label());
    $text = "<span class=\"" . LJ::ehtml($opts{inner_class}) . "\">$text</span>"
        if $opts{inner_class};

    my $link = "<a href=\"" . LJ::ehtml($url) . "\"$class>$text</a>";

    $link = $opts{sep} . $link if defined $opts{sep} && length $opts{sep};
    $link = $link . $opts{after} if defined $opts{after} && length $opts{after};
    return $link;
}

# --- custom-domain journals ----------------------------------------------------
#
# A journal served on its own domain is a different site from the keyring
# origin, so a frame on it never receives the keyring cookie -- not under
# SameSite=Lax, and not under any browser's third-party blocking either. The
# switcher frame would sit there empty for everyone. So those pages carry a
# plain link instead, which opens a full-page switcher on the keyring origin:
# a top-level navigation, which does carry the cookie.
#
# The cookie is not loosened to make the frame work there. SameSite=None would
# repair the smallest cohort by exposing everyone else's keyring cookie to
# third-party contexts; that trade is refused.

# Whether the page being rendered is on a custom domain.
sub on_custom_domain {
    my $r = eval { Apache2::RequestUtil->request } or return 0;
    my $host = lc($r->headers_in->{'Host'} || '');
    $host =~ s/:\d+$//;
    my $dom = lc($LJ::DOMAIN || '');
    return 0 unless length $host && length $dom;
    return 0 if $host eq $dom || $host =~ /\.\Q$dom\E$/;
    return 1;
}

# Where switching from a custom-domain page should land: the same page at the
# journal's own subdomain. The switch's return check already accepts journal
# subdomains, so nothing about where a switch may redirect is widened -- a
# custom domain itself is still never a destination. Personal journals only,
# since their paths are the same on both hosts; anything else lands on the
# keyring page, as any disallowed return does.
sub launcher_return {
    return undef unless enabled();
    my $r = eval { Apache2::RequestUtil->request } or return undef;
    my $name = $r->notes->get('kr_vhost_journal') or return undef;
    my $u = LJ::load_user($name) or return undef;
    return undef unless $u->{journaltype} eq 'P';
    my $uri = $r->uri;
    $uri = '/' unless defined $uri && $uri =~ m{^/};
    return LJ::journal_base($u, 'users') . $uri;
}

# The link itself. Shown to signed-in readers and to nobody else -- and the
# same to every signed-in reader, keyring or not. Whether this reader holds a
# keyring is precisely what a custom domain cannot know, and what the page's
# own scripts must not be able to read off the markup; being signed in is
# already visible to them through S2's viewer builtins.
sub launcher_html {
    return '' unless enabled();
    return '' unless LJ::get_remote();
    my $ret  = LJ::MasterAccount->launcher_return;
    my $href = LJ::ehtml("$LJ::MASTER_SITEROOT/keyring/switcher.bml" .
                         ($ret ? "?ret=" . LJ::eurl($ret) : ''));
    my $label = LJ::ehtml(LJ::MasterAccount->nav_label);
    return "<div id='kr-launch' style='text-align:right;font:11px sans-serif;" .
           "padding:2px 8px;background:#000'>" .
           "<a href='$href' target='_top' style='color:#e6e6e6'>$label</a></div>";
}

# The switcher frame (see strip_frame_html), for layouts that never call
# print_control_strip().
#
# A visitor's way off the page is not the journal owner's to remove: an S2
# layout that simply omits print_control_strip() would otherwise render no
# switcher at all, which makes hiding it a styling choice. This rides the head
# path instead, which every layout gets, and creates the frame only if the
# ordinary path did not -- so a layout that does call print_control_strip()
# still gets exactly one.
#
# The iframe is built through the DOM rather than innerHTML because the markup
# strip_frame_html emits carries its own <script>, and script inserted as HTML
# does not run.
sub strip_frame_fallback_html {
    my (undef, $ret) = @_;
    return '' unless enabled();

    # On a custom domain the fallback places the launcher rather than the
    # frame, by the same rule: only if the ordinary path did not already.
    if (LJ::MasterAccount->on_custom_domain) {
        my $html = LJ::MasterAccount->launcher_html or return '';
        my $js = LJ::ejs($html);
        $js =~ s{</}{<\\/}g;      # never a closing tag inside the script block
        return "<script>(function(){function add(){" .
               "if(document.getElementById('kr-launch')||!document.body)return;" .
               "var d=document.createElement('div');d.innerHTML='$js';" .
               "document.body.insertBefore(d.firstChild,document.body.firstChild);}" .
               "if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',add);" .
               "else add();})();</script>";
    }

    return '' unless LJ::MasterAccount->strip_wanted;

    my $src = "$LJ::MASTER_SITEROOT/strip";
    $src .= "?ret=" . LJ::eurl($ret) if defined $ret && length $ret;
    my $esc = LJ::ehtml($src);
    # A frame this creates needs the same listener as one printed in place,
    # or it stays at zero height and the switcher never appears.
    my $listener = LJ::MasterAccount::_strip_listener_js(LJ::ehtml($LJ::MASTER_SITEROOT));

    return <<"KRFALLBACK";
<script>
(function(){
  function add(){
    if (document.getElementById("kr-frame")) return;   // the normal path ran
    var b = document.body;
    if (!b) return;
    var f = document.createElement("iframe");
    f.src = "$esc";
    f.className = "kr-frame";
    f.id = "kr-frame";
    f.title = "Keyring";
    f.setAttribute("scrolling", "no");
    f.setAttribute("frameborder", "0");
    f.setAttribute("sandbox",
      "allow-forms allow-scripts allow-same-origin allow-top-navigation-by-user-activation");
    f.style.cssText = "width:100%;height:0;border:0;display:block;overflow:hidden";
    b.insertBefore(f, b.firstChild);
  }
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", add);
  } else {
    add();
  }
})();
$listener
</script>
KRFALLBACK
}

sub strip_wanted {
    require LJ::MasterAccount::Session;
    return LJ::MasterAccount::Session->hint_present;
}

# The frame that carries the switcher onto a journal page.
#
# Two properties matter and both are load-bearing:
#
# It is emitted only for a browser that holds a keyring, which the page knows
# from the hint cookie alone (see LJ::MasterAccount::Session->set_hint_cookie)
# -- no session lookup, no username. Everyone else, crawlers included, gets
# no frame at all. The frame itself, on the keyring origin, still reads the
# real cookie and decides what to show; the journal page never sees that.
#
# It is deliberately not behind the control-strip hook that gates the rest of
# the site chrome. That hook is a per-journal opt-out, so gating on it would
# let a journal owner remove the visitor's way out of their page -- which is
# the one piece of chrome a visitor might most want when they are somewhere
# hostile.
sub strip_frame_html {
    my (undef, $ret) = @_;
    return '' unless enabled();
    return LJ::MasterAccount->launcher_html if LJ::MasterAccount->on_custom_domain;
    return '' unless LJ::MasterAccount->strip_wanted;

    my $src = "$LJ::MASTER_SITEROOT/strip";
    $src .= "?ret=" . LJ::eurl($ret) if defined $ret && length $ret;
    my $origin = LJ::ehtml($LJ::MASTER_SITEROOT);

    # Starts at zero height and stays there unless the frame says otherwise.
    #
    # Whether this visitor holds a keyring cannot be known here: the cookie is
    # __Host- scoped to the keyring origin and is never sent to this one. So
    # the frame reports its own height, and only a frame that found a session
    # reports anything above zero.
    #
    # The message carries a number and nothing else, and the listener checks
    # the origin before believing it. A page can still notice the frame
    # growing and infer that this visitor has a keyring -- one bit, to a
    # journal owner who went looking. That is the price of it disappearing for
    # everyone else, and it is the same bit S2's viewer_* builtins already
    # hand out.
    my $esc_src = LJ::ehtml($src);

    my $listener = LJ::MasterAccount::_strip_listener_js($origin);

    # Heredoc, not qq{}: the listener is full of braces, and a brace-delimited
    # quote ends at the first unbalanced one, silently emitting the rest of
    # this function as literal text into every journal page.
    return <<"KRFRAME";
<iframe src="$esc_src" class="kr-frame" id="kr-frame" title="Keyring"
 scrolling="no" frameborder="0"
 sandbox="allow-forms allow-scripts allow-same-origin allow-top-navigation-by-user-activation"
 style="width:100%;height:0;border:0;display:block;overflow:hidden"></iframe>
<script>
$listener
</script>
KRFRAME
}

# The page side of the strip: the listener that grows the frame when it
# reports a height, and makes room for it. Shared by both ways the frame gets
# onto a page, and registered once however many of them a page runs.
#
# The frame is positioned by script rather than by stylesheet: absolute at
# top:0 once it has a height, with the body's top padding grown by that height
# so the page's own content starts below it. Padding moves only what is in the
# normal flow, though, and journal styles routinely pin navigation, titles and
# the restyled control strip with position:fixed or absolute in the top few
# pixels, where the strip would cover them. So the first time the frame has a
# height, every fixed or absolute element positioned against the page or the
# window -- not against a container, which carries it along -- is measured
# before and after the padding grows. Whatever followed the flow is left
# alone; whatever stayed put is moved down: absolute ones by the strip's
# height, fixed ones in the top half of the window by however much of the
# strip is still on screen, so they sit under it and slide back up as it
# scrolls away. Fixed elements in the bottom half (footers, "back to top") are
# left alone. The move is a margin-top, so the style's own top and transform
# still apply.
#
# Measuring rather than reading styles, because a browser reports every
# positioned element's top as a pixel value, even one the style left at auto.
#
# Elements added after that first pass are not moved. A style that wants
# exact control can use the strip's height from --kr-strip-height on <html>,
# and opt an element (and what is inside it) out with class kr-noshift.
sub _strip_listener_js {
    my $origin = shift;
    return <<"KRLISTEN";
(function(){
  if (window.krStripListener) return;
  window.krStripListener = 1;
  var applied = 0, moved = null, shown = -1;

  function num(v){ return parseFloat(v) || 0; }

  // Does el move with something it sits inside? A transform-like property
  // makes an ancestor the box even fixed elements are placed against; a
  // positioned ancestor does that for absolute ones.
  function contained(el, fixed){
    for (var a = el.parentElement; a && a !== document.body && a !== document.documentElement; a = a.parentElement) {
      var c = window.getComputedStyle(a);
      if (c.transform !== "none" || c.perspective !== "none" ||
          (c.filter && c.filter !== "none") ||
          /paint|layout|strict|content/.test(c.contain || "") ||
          /transform|perspective|filter/.test(c.willChange || "")) return true;
      if (!fixed && c.position !== "static") return true;
    }
    return false;
  }

  function candidates(){
    var out = [], all = document.body.getElementsByTagName("*");
    for (var i = 0; i < all.length; i++) {
      var el = all[i];
      if (el.id === "kr-frame") continue;
      if (el.closest && el.closest(".kr-noshift")) continue;
      var c = window.getComputedStyle(el);
      if (c.position !== "fixed" && c.position !== "absolute") continue;
      var fixed = c.position === "fixed";
      if (contained(el, fixed)) continue;
      var hidden = c.display === "none";
      out.push({ el: el, fixed: fixed, hidden: hidden, top: c.top,
                 base: num(c.marginTop),
                 at: hidden ? 0 : el.getBoundingClientRect().top });
    }
    return out;
  }

  // How much of the strip is on screen: all of it at the top of the page,
  // none once it has scrolled away.
  function showing(){
    var f = document.getElementById("kr-frame");
    if (!f) return 0;
    var b = f.getBoundingClientRect().bottom;
    return b > 0 ? Math.min(applied, b) : 0;
  }

  // Only touches the page when how much of the strip shows has changed, which
  // is only during the first strip's-height of scrolling, so it can run
  // straight from the scroll event.
  function place(force){
    if (!moved) return;
    var vis = showing();
    if (!force && vis === shown) return;
    shown = vis;
    for (var i = 0; i < moved.length; i++) {
      var m = moved[i];
      m.el.style.setProperty("margin-top", (m.base + (m.fixed ? vis : applied)) + "px", "important");
    }
  }
  function onmove(){ place(false); }

  window.addEventListener("message", function(e){
    if (e.origin !== "$origin") return;
    var d = e.data;
    if (!d || d.kr !== 1) return;
    var f = document.getElementById("kr-frame");
    if (!f || !document.body) return;

    var h = parseInt(d.h, 10) || 0;
    if (h === applied) return;

    var found = moved ? null : candidates();

    f.style.height = h + "px";
    f.style.position = "absolute";
    f.style.top = "0";
    f.style.left = "0";
    f.style.zIndex = "10000";

    // Move by the difference, not the total: this fires again on resize, and
    // adding the full height each time would walk the page down the screen.
    var b = document.body;
    var p = num(window.getComputedStyle(b).paddingTop);
    b.style.paddingTop = (p + h - applied) + "px";
    applied = h;
    document.documentElement.style.setProperty("--kr-strip-height", h + "px");

    if (found) {
      var keep = [];
      for (var i = 0; i < found.length; i++) {
        var m = found[i];
        if (m.hidden) {
          // Hidden, so nothing to measure -- but a hidden element's top is
          // reported as written, so auto means it is not anchored to the top.
          if (m.top === "auto") continue;
        } else {
          m.post = m.el.getBoundingClientRect().top;
          if (Math.abs(m.post - m.at) > 0.5) continue;
          if (m.fixed && m.at > window.innerHeight / 2) continue;
        }
        keep.push(m);
      }
      // In page order, so an element comes after anything it sits inside. One
      // with no top of its own sits wherever its parent puts it, and moving
      // that parent has already carried it; moving it as well would double
      // it. So each is checked just before it is moved.
      var vis = showing();
      moved = [];
      for (var j = 0; j < keep.length; j++) {
        var k = keep[j];
        if (!k.hidden && Math.abs(k.el.getBoundingClientRect().top - k.post) > 0.5) continue;
        k.el.style.setProperty("margin-top", (k.base + (k.fixed ? vis : applied)) + "px", "important");
        moved.push(k);
      }
      window.addEventListener("scroll", onmove, { passive: true });
      window.addEventListener("resize", onmove);
    }
    place(true);
  });
})();
KRLISTEN
}

# --- CSRF tokens bound to the keyring session --------------------------------
#
# LJ::form_auth builds its challenge from the JOURNAL remote and the JOURNAL
# session id, falling back to the anonymous uniq cookie when signed out of
# journals. On the keyring origin that is wrong twice over: the journal session
# id changes on every switch, so a token minted in one strip tab dies as soon as
# another tab switches -- the multi-tab case a keyring exists to serve -- and a
# keyring session with no journal session binds to a uniq shared with
# everything else that browser does.
#
# Built on the HMAC-SHA1 shape of LJ::Auth::ajax_auth_token rather than
# LJ::challenge_generate, which signs with a raw MD5 suffix and hands out
# tokens that stay valid for a day and bind no target.
our $TOKEN_VERSION = 'mtok1';

# `uri` is the path the form POSTS TO, not the page being rendered: the
# switcher is rendered on /strip and posts to /keyring/switch.bml, so a token
# bound to the rendering request could never verify. Required rather than
# defaulted, so that mismatch cannot come back by omission.
sub form_auth {
    my (undef, %args) = @_;
    return '' unless enabled();
    my $sess = $args{session} or return '';
    unless (defined $args{uri} && length $args{uri}) {
        warn "LJ::MasterAccount->form_auth called without a destination uri\n";
        return '';
    }

    # Non-fatal when the secret is unavailable, for the reason LJ::Auth gives:
    # get_secret needs the db writer, and an empty token interpolates harmlessly
    # and is refused on the way back in.
    my ($stime, $secret) = LJ::get_secret();
    return '' unless $stime && $secret;

    my $mtime = time();
    my $sig = _master_token_sig($stime, $mtime, $secret, $sess,
                                _token_uri($args{uri}), _token_target($args{target}));
    return "$TOKEN_VERSION:$stime:$mtime:$sig";
}

sub check_form_auth {
    my (undef, %args) = @_;
    return 0 unless enabled();
    my $sess = $args{session} or return 0;
    my $tok  = $args{token};
    return 0 unless defined $tok && length $tok;

    my ($ver, $stime, $mtime, $sig) = split /:/, $tok, 4;
    return 0 unless defined $ver && $ver eq $TOKEN_VERSION;
    return 0 unless defined $stime && $stime =~ /\A\d+\z/;
    return 0 unless defined $mtime && $mtime =~ /\A\d+\z/;
    return 0 unless defined $sig   && length $sig;

    # The primitive this copies performs NO age check, and cannot: $stime has
    # one-hour granularity and names which secret signed the token, not when it
    # was minted, and nothing in this tree reaps `secrets`. Expiry is enforced
    # here or nowhere. $mtime is the real mint time and is inside the HMAC, so
    # it cannot be moved -- which is also why a token minted 59 minutes into an
    # hour gets its full life rather than expiring on arrival.
    my $age = time() - $mtime;
    return 0 if $age < 0;                                  # forged future mint
    return 0 if $age > ($LJ::MASTER_TOKEN_TTL || 1800);

    my $secret = LJ::get_secret($stime) or return 0;
    my $want = _master_token_sig($stime, $mtime, $secret, $sess,
                                 _token_uri($args{uri}), _token_target($args{target}));
    require LJ::Auth;
    return LJ::Auth::_ct_eq($want, $sig) ? 1 : 0;
}

# On the checking side the current request IS the destination, so defaulting
# to it is correct there and only there.
sub _token_uri {
    my $uri = shift;
    return $uri if defined $uri && length $uri;
    my $r = eval { Apache2::RequestUtil->request } or return '';
    return $r->uri || '';
}

sub _token_target {
    my $t = shift;
    return defined $t && length $t ? $t : '';
}

# NUL-joined, not colon-joined, for the reason LJ::Auth::_ajax_sig gives: a
# colon is legal inside a URI, so a colon-delimited canonical string lets two
# different (uri, target) pairs sign identically.
sub _master_token_sig {
    my ($stime, $mtime, $secret, $sess, $uri, $target) = @_;
    require Digest::HMAC_SHA1;
    my $canon = join("\0", $TOKEN_VERSION, $stime, $mtime,
                     $sess->{masterid}, $sess->{sessid}, $uri, $target);
    return Digest::HMAC_SHA1::hmac_sha1_hex($canon, $secret);
}

# --- provider re-auth, standing in for a password this keyring may not have ---
#
# A keyring created through Google or Microsoft can hold no password, and the
# step-up tiers otherwise bottom out at 'none' for it -- meaning adding a
# journal or turning 2FA off would be re-checked by nothing at all. A fresh
# sign-in at the provider is the equivalent proof: it demonstrates possession
# now, rather than knowledge of a secret stored once.
#
# The marker is bound to the master session that performed the re-auth, so a
# re-auth completed in one browser cannot authorise a request from another.
sub _provider_auth_memkey {
    my ($masterid, $sessid) = @_;
    my $prefix = memcache_prefix() or return undef;
    return undef unless $masterid && $sessid;
    return "$prefix:reauth:$masterid:$sessid";
}

# fresh => 1 records that the provider made the person log in just now (see
# OIDC->fresh_reauth); only that kind stands in for a password.
sub mark_provider_auth {
    my (undef, $masterid, $sessid, %opts) = @_;
    return 0 unless enabled();
    my $key = _provider_auth_memkey($masterid, $sessid) or return 0;
    LJ::MemCache::set($key, $opts{fresh} ? 'fresh' : 1, $LJ::MASTER_REAUTH_TTL || 300);
    return 1;
}

sub recent_provider_auth {
    my (undef, $masterid, $sessid, %opts) = @_;
    return 0 unless enabled();
    my $key = _provider_auth_memkey($masterid, $sessid) or return 0;
    my $v = LJ::MemCache::get($key) or return 0;
    return 0 if $opts{fresh} && $v ne 'fresh';
    return 1;
}

# Spent on use, so one re-auth authorises one action. A window that stayed open
# would be a reusable sudo window, which is a separate decision and not one to
# arrive at by accident.
sub consume_provider_auth {
    my (undef, $masterid, $sessid) = @_;
    my $key = _provider_auth_memkey($masterid, $sessid) or return 0;
    LJ::MemCache::delete($key);
    return 1;
}

# Delete a keyring. The journals on it are NOT deleted -- they keep their own
# passwords and are signed in to directly, exactly as before they were linked.
# What is deleted is the keyring and everything that opens it.
#
# Ordering matters: links are released first, because a failure after that
# point leaves journals free (recoverable, merely untidy) rather than leaves
# them held by a keyring whose credentials are already gone.
#
# Returns (1, \%summary) or (0, reason).
sub delete_account {
    my (undef, $masterid, %args) = @_;
    return (0, 'disabled') unless enabled() && $masterid;
    my $dbh = _db() or return (0, 'disabled');

    my $acct = LJ::MasterAccount->load($masterid) or return (0, 'nomaster');
    return (0, 'alreadygone') if $acct->{status} eq 'D';

    require LJ::MasterAccount::Link;
    require LJ::MasterAccount::Session;
    require LJ::MasterAccount::TwoFactor;
    require LJ::MasterAccount::Login;

    my $now = time();
    my %summary = (released => 0, pending => 0);

    # Release the links, and hold recovery on each released journal for the
    # same window an ordinary unlink uses. Without the hold, deleting a
    # keyring would be a way to link journals and then hand their email
    # password recovery straight back -- the pivot the hold exists to close.
    my $links = $dbh->selectcol_arrayref(
        "SELECT userid FROM master_link WHERE masterid=? AND status='A'",
        undef, $masterid) || [];

    foreach my $userid (@$links) {
        $dbh->do("DELETE FROM master_link WHERE userid=? AND masterid=?",
                 undef, $userid, $masterid);
        next if $dbh->err;
        $dbh->do("INSERT INTO master_recovery_hold (userid, holduntil, reason, " .
                 "timecreate) VALUES (?,?,?,?) " .
                 "ON DUPLICATE KEY UPDATE holduntil=VALUES(holduntil), reason=VALUES(reason)",
                 undef, $userid, $now + ($LJ::MASTER_UNLINK_HOLD || 0), 'U', $now);
        LJ::MasterAccount->clear_recovery_cache($userid);
        $summary{released}++;
    }

    # Pending requests. Their targets would otherwise stay held until expiry
    # by a keyring that no longer exists.
    my $pending = $dbh->selectcol_arrayref(
        "SELECT userid FROM master_link WHERE masterid=? AND status='P'",
        undef, $masterid) || [];
    if (@$pending) {
        $dbh->do("DELETE FROM master_link WHERE masterid=? AND status='P'",
                 undef, $masterid);
        unless ($dbh->err) {
            LJ::MasterAccount->clear_recovery_cache($_) for @$pending;
            $summary{pending} = scalar @$pending;
        }
    }

    # Everything that opens this keyring. The identities especially: leaving
    # one means signing in with that provider still resolves here, which is a
    # dead end the user cannot clear themselves.
    $dbh->do("DELETE FROM master_identity WHERE masterid=?", undef, $masterid);
    $dbh->do("DELETE FROM master_passkey WHERE masterid=?", undef, $masterid);
    $dbh->do("DELETE FROM master_hotlist WHERE masterid=?", undef, $masterid);
    $dbh->do("DELETE FROM master_totp_recovery_codes WHERE masterid=?", undef, $masterid);
    $dbh->do("DELETE FROM master_2fa_email WHERE masterid=?", undef, $masterid);
    $dbh->do("UPDATE master_password SET totp_secret=NULL WHERE masterid=?", undef, $masterid);
    LJ::MasterAccount::TwoFactor->revoke_all_devices($masterid);
    LJ::MasterAccount::Session->destroy_all($masterid);

    # Keep the row for the audit trail, and move the address aside so it can
    # be used for a new keyring. The address is recorded in the log line below
    # rather than lost, because "which keyring held this address" is the
    # question support gets asked.
    my $freed = $acct->{email};
    $dbh->do("UPDATE master_account SET status='D', email=?, email_status='N' " .
             "WHERE masterid=?",
             undef, "deleted-$masterid\@invalid", $masterid);
    return (0, 'dberr') if $dbh->err;

    LJ::MasterAccount->clear_acct_cache($masterid);
    LJ::MasterAccount->clear_links_cache($masterid);
    # The pin rows were deleted above; without this their cache outlives them
    # by its TTL, so a deleted keyring's pins can still be read back.
    LJ::MasterAccount->clear_hotlist_cache($masterid);

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'delete',
        actorid => ($args{actorid} || $masterid),
        # P: a support agent. Y: an unauthenticated act -- the recovery link
        # from the mail, where nobody was signed in to anything.
        actortype => ($args{support} ? 'P' : $args{recovery} ? 'Y' : 'S'),
        detail => "email=$freed released=$summary{released} pending=$summary{pending}");

    return (1, \%summary);
}

# Requests this keyring has sent that nobody has answered yet.
#
# Not cached: the list is short, it is read only on the dashboard, and it
# changes from the OTHER side -- the journal's owner confirms or declines
# without this keyring doing anything, so a cached copy would go stale in the
# direction that matters (showing pending when it is not).
sub pending_links {
    my (undef, $masterid) = @_;
    return [] unless enabled() && $masterid;
    my $dbh = _db() or return [];
    return $dbh->selectall_arrayref(
        "SELECT userid, timecreate FROM master_link " .
        "WHERE masterid=? AND status='P' ORDER BY timecreate",
        { Slice => {} }, $masterid) || [];
}

# Withdraw a request this keyring made. The keyring side may always take back
# its own unanswered request -- it is the one that sent it, and leaving it to
# expire holds someone else's journal for no reason.
#
# Only 'P': a confirmed link is unlinked instead, which is a different act
# with a recovery hold attached.
sub cancel_pending_link {
    my (undef, $masterid, $userid) = @_;
    return (0, 'disabled') unless enabled() && $masterid && $userid;
    my $dbh = _db() or return (0, 'disabled');

    my $rows = $dbh->do(
        "DELETE FROM master_link WHERE masterid=? AND userid=? AND status='P'",
        undef, $masterid, $userid);
    return (0, 'dberr') if $dbh->err;
    return (0, 'notpending') unless $rows && $rows > 0;

    LJ::MasterAccount->clear_recovery_cache($userid);
    require LJ::MasterAccount::Login;
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, userid => $userid, action => 'link_cancelled',
        actorid => $masterid, actortype => 'S');
    return (1);
}

# --- step-up UI, shared -------------------------------------------------------
#
# Every page that gates an action behind a step-up renders its field from
# here, and the emailed-code control lives only here: a keyring on emailed
# codes has to be able to ask for one on the page that is asking it, not only
# at sign-in.

# Does this keyring use emailed codes (alone or alongside an authenticator)?
sub stepup_uses_email {
    my (undef, $masterid) = @_;
    require LJ::MasterAccount::TwoFactor;
    return LJ::MasterAccount::TwoFactor->email_factor_on($masterid);
}

# The user pressed "email me a code" on a step-up form. Send one and tell the
# page to re-render rather than perform its action. Rate-limited inside
# send_email_code, so a held-down button costs nothing extra.
sub stepup_send_requested {
    my (undef, $masterid, $post) = @_;
    return 0 unless $post && $post->{stepup_send};
    return 0 unless LJ::MasterAccount->stepup_uses_email($masterid);
    require LJ::MasterAccount::TwoFactor;
    my ($ok) = LJ::MasterAccount::TwoFactor->send_email_code($masterid);
    return $ok ? 'sent' : 'notsent';
}

# The control for an emailed code: shown beside the code field whenever email
# is one of the keyring's factors. `$sent` is the value stepup_send_requested
# returned on this request, so the page can say a code is on its way.
sub stepup_email_control_html {
    my (undef, $masterid, $ml, $sent) = @_;
    return '' unless LJ::MasterAccount->stepup_uses_email($masterid);
    my $out = '';
    if ($sent && $sent eq 'sent') {
        $out .= "<p><b>" . ($ml->{'.stepup.email.sent'} || 'A code has been emailed to you.') . "</b></p>";
    } elsif ($sent && $sent eq 'notsent') {
        $out .= "<p><b>" . ($ml->{'.stepup.email.notsent'} || 'A code could not be sent just now. Please wait a moment and try again.') . "</b></p>";
    }
    $out .= "<p><input type='submit' name='stepup_send' value='" .
            LJ::ehtml($ml->{'.stepup.email.send'} || 'Email me a code') . "' /></p>";
    return $out;
}

# --- how many ways into this keyring exist ---------------------------------------
#
# The "never remove the last way in" rule needs one count across all three
# kinds of credential -- password, provider identities, passkeys -- or a
# keyring with one provider, two passkeys and no password is refused a
# provider unlink it should be allowed. Provider unlink and passkey removal
# both ask here.
sub ways_in {
    my (undef, $masterid) = @_;
    return 0 unless enabled() && $masterid;
    my $n = 0;
    $n++ if LJ::MasterAccount->has_password($masterid);
    require LJ::MasterAccount::OIDC;
    $n += scalar @{ LJ::MasterAccount::OIDC->identities_for($masterid) || [] };
    require LJ::MasterAccount::Passkey;
    $n += LJ::MasterAccount::Passkey->count($masterid);
    return $n;
}

# --- passkey step-up marker, mirror of the provider one --------------------------
sub _passkey_auth_memkey {
    my ($masterid, $sessid) = @_;
    my $prefix = memcache_prefix() or return undef;
    return undef unless $masterid && $sessid;
    return "$prefix:pkauth:$masterid:$sessid";
}
sub mark_passkey_auth {
    my (undef, $masterid, $sessid) = @_;
    return 0 unless enabled();
    my $key = _passkey_auth_memkey($masterid, $sessid) or return 0;
    LJ::MemCache::set($key, 1, $LJ::MASTER_REAUTH_TTL || 300);
    return 1;
}
sub recent_passkey_auth {
    my (undef, $masterid, $sessid) = @_;
    return 0 unless enabled();
    my $key = _passkey_auth_memkey($masterid, $sessid) or return 0;
    return LJ::MemCache::get($key) ? 1 : 0;
}
sub consume_passkey_auth {
    my (undef, $masterid, $sessid) = @_;
    my $key = _passkey_auth_memkey($masterid, $sessid) or return 0;
    LJ::MemCache::delete($key);
    return 1;
}

# Adding a way in -- a passkey, an authenticator, a provider -- needs a step-up
# just as removing one does, and for a sharper reason: a key or account added
# from a walked-away session would itself satisfy every step-up after it. The
# step-up is taken on the page that offers the addition, but the write happens
# a ceremony later (the browser's passkey prompt, a round trip to the
# provider), so the step-up leaves this marker, bound to the session, and the
# write spends it.
sub _credadd_memkey {
    my ($masterid, $sessid) = @_;
    my $prefix = memcache_prefix() or return undef;
    return undef unless $masterid && $sessid;
    return "$prefix:credadd:$masterid:$sessid";
}
sub mark_credential_add {
    my (undef, $masterid, $sessid) = @_;
    return 0 unless enabled();
    my $key = _credadd_memkey($masterid, $sessid) or return 0;
    LJ::MemCache::set($key, 1, $LJ::MASTER_REAUTH_TTL || 300);
    return 1;
}
sub recent_credential_add {
    my (undef, $masterid, $sessid) = @_;
    return 0 unless enabled();
    my $key = _credadd_memkey($masterid, $sessid) or return 0;
    return LJ::MemCache::get($key) ? 1 : 0;
}
sub consume_credential_add {
    my (undef, $masterid, $sessid) = @_;
    return 0 unless enabled();
    my $key = _credadd_memkey($masterid, $sessid) or return 0;
    return 0 unless LJ::MemCache::get($key);
    LJ::MemCache::delete($key);
    return 1;
}

# The step-up field, rendered once for every page that gates an action.
#
# Four ways a keyring can prove itself and many pages that ask: this is the
# one place that knows how each looks. Pages supply their session and their
# %ML (labels fall back to plain English if a page lacks a string, since an
# empty label is an invisible field). `$sent` is what stepup_send_requested
# returned this request.
#
# Returns markup to place INSIDE the form the action submits; the passkey
# branch's script finds and submits that form on success.
sub stepup_field_html {
    my (undef, $masterid, $ml, $sent, %opts) = @_;
    $ml ||= {};
    my $method = LJ::MasterAccount->stepup_method($masterid);
    my $l = sub { my ($k, $d) = @_; my $v = $ml->{$k}; defined $v && length $v ? $v : $d };

    if ($method eq 'code') {
        return "<p><label for='stepup_code'>" .
               LJ::ehtml($l->('.stepup.code.label', 'Enter a code from your authenticator:')) .
               "</label> <input type='text' name='stepup_code' id='stepup_code' size='16' " .
               "inputmode='numeric' autocomplete='one-time-code' /></p>" .
               LJ::MasterAccount->stepup_email_control_html($masterid, $ml, $sent);
    }
    if ($method eq 'password') {
        # A linked provider is offered beside the password (see stepup_verify).
        require LJ::MasterAccount::OIDC;
        require LJ::MasterAccount::Session;
        my $ids = LJ::MasterAccount::OIDC->identities_for($masterid) || [];
        my ($sess) = LJ::MasterAccount::Session->current();
        if (@$ids && $sess
            && LJ::MasterAccount->recent_provider_auth($masterid, $sess->{sessid}, fresh => 1)) {
            my $pl = LJ::ehtml($l->(".provider.$ids->[0]{provider}", ucfirst($ids->[0]{provider})));
            (my $done = $l->('.stepup.oidc.done', 'Confirmed with [[provider]]. Press the button to finish.'))
                =~ s/\[\[provider\]\]/$pl/g;
            return "<p class='kr-oidc-stepup-done'>$done</p>";
        }
        # autocomplete=current-password so a password manager fills the
        # account password here, not a one-time code.
        my $out = "<p><label for='kpw'>" .
                  LJ::ehtml($l->('.stepup.label', 'Confirm your keyring password:')) .
                  "</label> <input type='password' name='kpw' id='kpw' size='20' " .
                  "autocomplete='current-password' /></p>";
        if (@$ids) {
            my $back = LJ::eurl($opts{return_url} || LJ::MasterAccount::current_url());
            my %seen;
            my @links = map {
                my $pr = $_->{provider};
                my $pl = LJ::ehtml($l->(".provider.$pr", ucfirst($pr)));
                "<a href='" . LJ::ehtml("$LJ::MASTER_SITEROOT/keyring/oidc.bml?provider=" .
                    LJ::eurl($pr) . "&reauth=1&ret=$back") . "'>$pl</a>"
            } grep { !$seen{$_->{provider}}++ } @$ids;
            $out .= "<p><small>" . LJ::ehtml($l->('.stepup.oidc.instead', 'Or confirm with your sign-in instead:')) .
                    " " . join(" &middot; ", @links) . "</small></p>";
        }
        return $out;
    }
    if ($method eq 'passkey') {
        # The action's own submit button runs the ceremony: pressing "Remove
        # the password" (or whatever the form does) brings up the passkey
        # sheet, and only a successful assertion lets the submission through.
        # A separate "confirm with your passkey" control beside a submit
        # button reads as two steps and leaves the submit button looking like
        # the one that fails.
        #
        # The script intercepts the form's submit event, runs the ceremony,
        # and re-submits with the same button once the server has recorded
        # the assertion. If the sheet is cancelled, or the browser cannot do
        # passkeys at all, a code field is offered instead where the keyring
        # has a second factor -- the next rung down, and one a browser
        # without WebAuthn can still climb.
        my $wait  = $l->('.stepup.passkey.wait', 'Follow the prompt from your device...');
        my $fail  = $l->('.stepup.passkey.fail', 'That did not work. Try again.');
        my $unsup = $l->('.stepup.passkey.unsupported', 'This browser cannot use passkeys.');
        my $js = sub { my $s = shift; $s = '' unless defined $s;
                       $s =~ s/\\/\\\\/g; $s =~ s/'/\\'/g; $s =~ s/</\\x3c/g; "'$s'" };
        require LJ::MasterAccount::TwoFactor;
        my $fallback = LJ::MasterAccount::TwoFactor->has_any_factor($masterid)
            ? "<div class='kr-stepup-fallback' hidden='hidden'><p><label for='stepup_code'>" .
              LJ::ehtml($l->('.stepup.code.label', 'Enter a code from your authenticator:')) .
              "</label> <input type='text' name='stepup_code' id='stepup_code' size='16' " .
              "inputmode='numeric' autocomplete='one-time-code' /></p>" .
              LJ::MasterAccount->stepup_email_control_html($masterid, $ml, $sent) . "</div>"
            : "";
        return "<p class='kr-pk-stepup-note'>" .
               LJ::ehtml($l->('.stepup.passkey', 'You will be asked for your passkey.')) .
               " <span class='kr-pk-stepup-status'></span></p>" .
               "<noscript><p>" . LJ::ehtml($l->('.stepup.passkey.noscript', 'Confirming with a passkey needs JavaScript.')) . "</p></noscript>" .
               $fallback .
               "<script src='$LJ::JSPREFIX/keyring-passkey.js'></script>" .
               "<script>(function(){" .
               "var notes=document.querySelectorAll('p.kr-pk-stepup-note');" .
               "Array.prototype.forEach.call(notes,function(n){if(n._kr)return;n._kr=1;" .
               "var f=n.closest('form');if(!f)return;" .
               "var st=n.querySelector('.kr-pk-stepup-status');" .
               "var fb=f.querySelector('.kr-stepup-fallback');" .
               "var showfb=function(){if(fb){fb.hidden=false;}};" .
               "if(!window.KeyringPasskey||!KeyringPasskey.supported()){st.textContent=" . $js->($unsup) . ";showfb();return;}" .
               "f.addEventListener('submit',function(e){" .
               "if(f._krPkOk)return;" .
               # a code typed into the fallback is its own proof; let it through
               "var c=f.querySelector('input[name=stepup_code]');if(c&&c.value){return;}" .
               "e.preventDefault();var sub=e.submitter;st.textContent=" . $js->($wait) . ";" .
               "KeyringPasskey.authenticate({purpose:'stepup'}).then(function(r){" .
               "if(r&&r.ok){f._krPkOk=1;if(f.requestSubmit){try{f.requestSubmit(sub||undefined);}catch(x){f.requestSubmit();}}else{f.submit();}}" .
               "else{st.textContent=" . $js->($fail) . ";showfb();}})" .
               ".catch(function(){st.textContent=" . $js->($fail) . ";showfb();});});});" .
               "})();</script>";
    }
    if ($method eq 'oidc') {
        # A fresh sign-in at the provider is the proof. Once the callback has
        # recorded one for this session, the form simply submits; until then
        # the action's own button sends the browser to the provider, which
        # returns it here, and the button is pressed again to finish.
        require LJ::MasterAccount::OIDC;
        my $ids = LJ::MasterAccount::OIDC->identities_for($masterid);
        my $pr  = @$ids ? $ids->[0]{provider} : undef;
        return "" unless $pr;
        my $plabel = LJ::ehtml($l->(".provider.$pr", ucfirst($pr)));
        my $back = LJ::eurl($opts{return_url} || LJ::MasterAccount::current_url());
        my $url = "$LJ::MASTER_SITEROOT/keyring/oidc.bml?provider=" . LJ::eurl($pr) . "&reauth=1&ret=$back";

        require LJ::MasterAccount::Session;
        my ($sess) = LJ::MasterAccount::Session->current();
        if ($sess && LJ::MasterAccount->recent_provider_auth($masterid, $sess->{sessid})) {
            (my $done = $l->('.stepup.oidc.done', 'Confirmed with [[provider]]. Press the button to finish.'))
                =~ s/\[\[provider\]\]/$plabel/g;
            return "<p class='kr-oidc-stepup-done'>$done</p>";
        }
        (my $note = $l->('.stepup.oidc.note', 'You will be sent to [[provider]] to confirm it is you, and brought back here to finish.'))
            =~ s/\[\[provider\]\]/$plabel/g;
        my $ehref = LJ::ehtml($url);
        my $jsurl = $url; $jsurl =~ s/\\/\\\\/g; $jsurl =~ s/'/\\'/g; $jsurl =~ s/</\\x3c/g;
        return "<p class='kr-oidc-stepup-note'>$note <noscript><a href='$ehref'>$plabel</a></noscript></p>" .
               "<script>(function(){" .
               "var notes=document.querySelectorAll('p.kr-oidc-stepup-note');" .
               "Array.prototype.forEach.call(notes,function(n){if(n._kr)return;n._kr=1;" .
               "var f=n.closest('form');if(!f)return;" .
               "f.addEventListener('submit',function(e){e.preventDefault();window.location.href='$jsurl';});});" .
               "})();</script>";
    }
    return "";
}

1;
