package LJ::MasterAccount::Recovery;
use strict;

use LJ::MasterAccount;
use LJ::MasterAccount::Login;

# The recovery phrase: six words, shown once when a keyring is made (or
# reissued from the security page), never stored in the clear. It is not a
# way in. It is what the owner tells support to prove the keyring is theirs
# when every other credential is gone, and support's tool checks it against
# the hash and logs the answer. Words rather than characters because it is
# read out loud, typed from paper and pasted into tickets; the list below is
# short, common, distinct in sound and spelling, and free of anything that
# reads as two words.

sub _db { return LJ::MasterAccount::_db() }

our @WORDS = qw(
    acorn actor admit agent album alert amber angle ankle apple april arrow
    attic autumn badge bagel baker balance bamboo banjo barrel basket beach
    beacon beetle bench berry birch bishop blanket blossom board bonus border
    bottle branch bread breeze brick bridge broom bucket bundle butter button
    cabin cable cactus camel candle canoe canvas canyon carbon cargo carpet
    carrot castle cedar cellar cement cereal chair chalk cherry chess chimney
    circle citrus clock cloud clover coast cobalt cocoa coffee collar comet
    compass copper coral cotton cousin crane crater cricket crystal cupcake
    curtain cushion daisy dancer delta desert diesel dinner dolphin donkey
    dragon drawer drift dune eagle earth easel echo elbow elder engine
    fabric falcon feather fence ferry fiddle finch flame flute forest fossil
    fountain frost galaxy garden garlic gecko giant ginger glacier globe goose
    granite grape gravel guitar hammer harbor harvest hazel helmet heron honey
    hotel humble iceberg igloo indigo island ivory jacket jaguar jasmine jelly
    jewel jigsaw jungle kayak kettle kitten knight ladder lagoon lantern lemon
    leopard lettuce lilac linen lizard lobster locket lotus magnet mango maple
    marble meadow melon mirror mitten monkey morning mosaic mountain muffin
    napkin needle nickel noodle north nutmeg oasis ocean olive onion orange
    orbit orchid otter oyster paddle palace panda paper parcel parrot pasta
    peach pebble pelican pencil pepper piano pickle pillow pilot pirate planet
    plaza plum pocket poet polar pond poppy potato prairie pretzel prism pumpkin
    puppet puzzle quartz quill rabbit radar radio raft rainbow raven razor
    reef ribbon river robin rocket rubber ruby saddle sailor salad salmon sand
    satin scarf school scooter shadow shell silver sketch sleigh slipper
    smoke socket sofa spider spinach spiral sponge spoon spruce squash stable
    stamp stone stream studio sugar summer sunset swan sword syrup table tango
    teapot temple tennis thunder ticket tiger timber toast tomato topaz torch
    tractor trumpet tulip tunnel turkey turtle umbrella unicorn valley velvet
    violet violin wagon walnut walrus water whale wheat window winter wizard
    wolf yacht yogurt zebra zipper
);

# Phrases are compared after normalising, so the owner can read it back with
# any spacing, hyphens or capitals and still be right.
sub normalise {
    my (undef, $phrase) = @_;
    return '' unless defined $phrase;
    my $p = lc $phrase;
    $p =~ s/[^a-z]+/ /g;
    $p =~ s/^ +| +$//g;
    return $p;
}

sub generate {
    require Math::Random::Secure;
    return join ' ', map { $WORDS[ Math::Random::Secure::irand(scalar @WORDS) ] } 1 .. 6;
}

# Issue (or reissue) the phrase. Returns the plaintext, once, or undef.
# Hashed like a password: the same bcrypt-under-pepper, in the credential
# table, because it is one.
sub set_phrase {
    my (undef, $masterid, %args) = @_;
    return undef unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return undef;

    my $phrase = LJ::MasterAccount::Recovery->generate;
    require LJ::Auth::Password;
    my $token = LJ::Auth::Password->hash_password(
        LJ::MasterAccount::Recovery->normalise($phrase)) or return undef;

    # The row may not exist yet -- a keyring made through a provider has no
    # password -- and must not be replaced if it does, since the password and
    # the TOTP secret ride on it.
    $dbh->do("INSERT INTO master_password (masterid, version, password, recovery) " .
             "VALUES (?,?,'',?) ON DUPLICATE KEY UPDATE recovery=VALUES(recovery)",
             undef, $masterid, 1, $token);
    return undef if $dbh->err;

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'recovery_phrase_set',
        actorid => $masterid, actortype => 'S', sessid => $args{sessid});
    return $phrase;
}

sub has_phrase {
    my (undef, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return 0;
    return $dbh->selectrow_array(
        "SELECT 1 FROM master_password WHERE masterid=? AND recovery IS NOT NULL " .
        "AND recovery <> '' LIMIT 1", undef, $masterid) ? 1 : 0;
}

# Support's check. Every attempt is logged against the keyring with the
# agent as actor, and a keyring that has failed too many times in a day
# refuses further attempts: the phrase is short enough that an agent, or
# someone with an agent's session, must not be able to guess at it.
# Returns (1), or (0, 'wrong'|'nophrase'|'ratelimit'|'disabled').
sub verify {
    my (undef, $masterid, $given, %args) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return (0, 'disabled');

    my $failed = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_log WHERE masterid=? AND action='support_verify' " .
        "AND detail='fail' AND timecreate > ?", undef, $masterid, time() - 86400) || 0;
    return (0, 'ratelimit') if $failed >= ($LJ::MASTER_SUPPORT_VERIFY_MAX_PER_DAY || 10);

    my $stored = $dbh->selectrow_array(
        "SELECT recovery FROM master_password WHERE masterid=?", undef, $masterid);
    return (0, 'nophrase') unless defined $stored && length $stored;

    require LJ::Auth::Password;
    my $ok = LJ::Auth::Password->token_matches(
        $stored, LJ::MasterAccount::Recovery->normalise($given)) ? 1 : 0;

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'support_verify',
        actorid => $args{actorid}, actortype => 'P',
        detail => ($ok ? 'ok' : 'fail'));
    LJ::MasterAccount::Recovery->mark_verified($masterid, $args{actorid}) if $ok && $args{actorid};
    return $ok ? (1) : (0, 'wrong');
}

# A successful check opens the keyring's journal list to that agent for a
# short while, so a ticket naming several journals does not need the phrase
# typed once per journal. In cache only: losing it costs a re-check, and
# nothing here is a credential.
sub _verified_memkey {
    my ($masterid, $agentid) = @_;
    my $prefix = LJ::MasterAccount->memcache_prefix or return undef;
    return undef unless $masterid && $agentid;
    return "$prefix:supportverified:$masterid:$agentid";
}
sub mark_verified {
    my (undef, $masterid, $agentid) = @_;
    my $key = _verified_memkey($masterid, $agentid) or return 0;
    LJ::MemCache::set($key, 1, $LJ::MASTER_SUPPORT_VERIFIED_TTL || 1800);
    return 1;
}
sub recently_verified {
    my (undef, $masterid, $agentid) = @_;
    return 0 unless LJ::MasterAccount->enabled;
    my $key = _verified_memkey($masterid, $agentid) or return 0;
    return LJ::MemCache::get($key) ? 1 : 0;
}

# --- recovering a keyring nobody can sign in to -------------------------------
#
# The strength here is not in the proof, it is in the outcome.
#
# Losing a keyring never loses the journals on it: each keeps its own
# password, and disown.bml releases one with that password alone. The case
# that is genuinely stuck is the keyring gone AND the journals' own passwords
# unknown AND their email recovery blocked by the link. That is fixed by
# RELEASING the journals, not by restoring the keyring -- so mode 'R' unlinks
# every journal and deletes the keyring, and whoever forces it gains nothing
# at all. No journals, no keyring, no passwords; a loud noise and a dissolved
# convenience layer. That property survives the proof being beaten, which no
# proof can say of itself.
#
# Mode 'K' keeps the keyring, which is the outcome worth attacking, so it asks
# for what the release path does not: the recovery phrase where one is set,
# the second factor where one is enrolled, and the passwords of several of the
# keyring's own journals.
#
# Neither waits. An owner locked out of their own keyring is not helped by
# being told to come back in a week, so the emailed link completes as soon as
# it is followed. The protection comes afterwards instead: every journal on the
# keyring is told and handed a link that takes it off, and for as long as that
# offer stands the keyring cannot change any of their passwords -- the
# recovered links go back inside the cooling-off window, the same guardrail a
# brand-new link sits behind, during which a journal password change from the
# keyring is refused. An offer to leave is worth nothing if the thing you are
# leaving can lock you out first.

sub _ttl      { $LJ::MASTER_RECOVERY_TTL  || 14*24*60*60 }
sub _detach   { $LJ::MASTER_LINK_COOLOFF  || 7*24*60*60 }
our $ACTION        = 'master_recover';
our $CANCEL_ACTION = 'master_recover_cancel';

# How many journals must be proven to keep the keyring: never more than it
# holds, so a one-journal keyring is not asked for three.
sub keep_journals_needed {
    my (undef, $linked) = @_;
    my $want = $LJ::MASTER_RECOVERY_KEEP_JOURNALS;
    $want = 3 unless defined $want;
    return $linked < $want ? $linked : $want;
}

# Open a request. Returns (1, $rec) or (0, reason). The caller has already
# resolved the address to a keyring; this never reveals whether it did.
sub request {
    my (undef, $masterid, %args) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return (0, 'disabled');
    my $mode = ($args{mode} || 'R') eq 'K' ? 'K' : 'R';
    my $now  = time();

    # Durable, per keyring and per address. A request mails every journal on
    # the keyring, so an unthrottled one is a way to make a stranger's mail
    # arrive in volume.
    my $today = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_log WHERE masterid=? AND action='recovery_request' " .
        "AND timecreate > ?", undef, $masterid, $now - 86400) || 0;
    return (0, 'ratelimit') if $today >= ($LJ::MASTER_RECOVERY_MAX_PER_DAY || 3);
    if (my $ip = $args{ip}) {
        my $from_ip = $dbh->selectrow_array(
            "SELECT COUNT(*) FROM master_log WHERE ip=? AND action='recovery_request' " .
            "AND timecreate > ?", undef, $ip, $now - 86400) || 0;
        return (0, 'ratelimit') if $from_ip >= ($LJ::MASTER_RECOVERY_MAX_PER_IP || 10);
    }

    my $acct = LJ::MasterAccount->load($masterid) or return (0, 'nomaster');
    return (0, 'nomaster') unless $acct->{status} eq 'A';
    # Only to an address its owner has proven. An unconfirmed one is a claim,
    # and recovery is not the place to start believing claims.
    return (0, 'unverified') unless $acct->{email_status} eq 'A';

    # The emailed link, and the veto that rides beside it.
    my $aa = LJ::register_authaction(0, $ACTION, $masterid) or return (0, 'dberr');
    my $ca = LJ::register_authaction(0, $CANCEL_ACTION, $masterid) or return (0, 'dberr');

    # One per keyring: a second request replaces the first rather than sitting
    # beside it, so there is never more than one live way in to argue about.
    $dbh->do("DELETE FROM master_recovery WHERE masterid=?", undef, $masterid);
    $dbh->do("INSERT INTO master_recovery (masterid, mode, aaid, cancelaa, " .
             "ip, timecreate, timeexpire) VALUES (?,?,?,?,?,?,?)",
             undef, $masterid, $mode, $aa->{aaid}, $ca->{aaid},
             $args{ip}, $now, $now + _ttl());
    return (0, 'dberr') if $dbh->err;

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'recovery_request', actortype => 'Y',
        ip => $args{ip}, detail => "mode=$mode");

    my $rec = { recid => $dbh->{mysql_insertid}, masterid => $masterid, mode => $mode,
                aaid => $aa->{aaid}, authcode => $aa->{authcode},
                cancelaa => $ca->{aaid}, cancelcode => $ca->{authcode},
                timeexpire => $now + _ttl() };
    LJ::MasterAccount::Recovery->announce($acct, $rec);
    return (1, $rec);
}

# Only the keyring's own confirmed address, and only the one message. The
# journals are told after the fact instead, when there is something concrete
# to tell them and something they can do about it.
sub announce {
    my (undef, $acct, $rec) = @_;
    my $go   = "$LJ::MASTER_SITEROOT/keyring/recover.bml?a=$rec->{aaid}&c=$rec->{authcode}";
    my $stop = "$LJ::MASTER_SITEROOT/keyring/recover.bml?mode=cancel" .
               "&a=$rec->{cancelaa}&c=$rec->{cancelcode}";
    LJ::MasterAccount::Recovery->_mail_master(
        $acct->{email},
        ($rec->{mode} eq 'K' ? 'recovery_keep_owner' : 'recovery_release_owner'),
        { confirm => $go, cancel => $stop });
}

sub _mail_master {
    my (undef, $to, $event, $vars) = @_;
    require "$ENV{LJHOME}/cgi-bin/ljlang.pl";
    require LJ::Mail::Suppression;
    return if !defined $to || $to !~ /\@/ || LJ::Mail::Suppression::is_suppressed($to);
    my $subject = LJ::Lang::ml("/keyring/linkconfirm.bml.mail.$event.subject",
                               { sitename => $LJ::SITENAME });
    my $body = LJ::Lang::ml("/keyring/linkconfirm.bml.mail.$event.body", {
        %$vars, sitename => $LJ::SITENAME, siteroot => $LJ::SITEROOT });
    return unless length($subject || '') && length($body || '');
    LJ::send_mail({ to => $to, from => $LJ::BOGUS_EMAIL, fromname => $LJ::SITENAME,
                    subject => $subject, body => $body });
}

# What a link is about, without acting on it. Returns the row plus a verdict,
# or undef if the token is not one of ours.
sub peek {
    my (undef, $aaid, $authcode) = @_;
    return undef unless LJ::MasterAccount->enabled;
    my $aa = LJ::is_valid_authaction($aaid, $authcode) or return undef;
    return undef unless $aa->{action} eq $ACTION && $aa->{used} ne 'Y';
    my $dbh = _db() or return undef;
    my $rec = $dbh->selectrow_hashref(
        "SELECT recid, masterid, mode, aaid, timecreate, timeexpire " .
        "FROM master_recovery WHERE aaid=?", undef, $aaid) or return undef;
    return undef if $rec->{timeexpire} <= time();
    return $rec;
}

# The veto, carried in the same message as the link. Deliberately the easiest
# thing in the whole flow to do: one click, no session, no password.
sub cancel {
    my (undef, $aaid, $authcode) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    my $aa = LJ::is_valid_authaction($aaid, $authcode) or return (0, 'badtoken');
    return (0, 'badtoken') unless $aa->{action} eq $CANCEL_ACTION;
    my $masterid = $aa->{arg1} or return (0, 'badtoken');
    my $dbh = _db() or return (0, 'dberr');
    my $gone = $dbh->do("DELETE FROM master_recovery WHERE masterid=? AND cancelaa=?",
                        undef, $masterid, $aaid);
    LJ::mark_authaction_used($aaid);
    return (0, 'gone') unless $gone && $gone == 1;
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'recovery_cancel', actortype => 'Y',
        detail => 'link');
    return (1);
}

# Any successful sign-in cancels an outstanding request. Whoever is signing in
# can reach the keyring, so there is nothing to recover -- and if they are not
# the person who asked, this is the owner arriving in time to stop it.
sub cancel_for_signin {
    my (undef, $masterid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    my $dbh = _db() or return 0;
    my $gone = $dbh->do("DELETE FROM master_recovery WHERE masterid=?", undef, $masterid);
    return 0 unless $gone && $gone == 1;
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'recovery_cancel', actorid => $masterid,
        actortype => 'S', detail => 'signin');
    return 1;
}

# What the KEEP path must still be shown before it can be completed: which
# proofs this keyring can actually demand. Returns a hashref.
sub keep_requirements {
    my (undef, $masterid) = @_;
    my $acct   = LJ::MasterAccount->load($masterid) or return undef;
    my $linked = LJ::MasterAccount->linked_users($masterid) || [];
    return {
        phrase   => LJ::MasterAccount::Recovery->has_phrase($masterid) ? 1 : 0,
        twofa    => (($acct->{twofa_mode} || 'N') ne 'N') ? 1 : 0,
        journals => LJ::MasterAccount::Recovery->keep_journals_needed(scalar @$linked),
        linked   => $linked,
    };
}

# Complete a request. $args carries whatever the mode needs; the row is
# claimed first, by a DELETE whose predicate repeats every gate, so a request
# cancelled or superseded between the check and the act does not complete.
# Returns (1, \%summary) or (0, reason, %extra).
sub complete {
    my (undef, $aaid, $authcode, %args) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    my $rec = LJ::MasterAccount::Recovery->peek($aaid, $authcode)
        or return (0, 'badtoken');

    # Deliberately NOT bound to the browser that asked. The message may be
    # opened on another device or days later, and binding would buy nothing,
    # since whoever can read the message can open the link in their own
    # browser too. What defends this flow is the outcome: release gains an
    # attacker nothing, keep demands the proofs below, and afterwards every
    # journal is told and offered a way off. Until then, a sign-in or the
    # cancel link stops the request.
    my $masterid = $rec->{masterid};
    my $dbh = _db() or return (0, 'dberr');

    if ($rec->{mode} eq 'K') {
        my ($ok, $why, %e) = LJ::MasterAccount::Recovery->_check_keep_proofs(
            $masterid, %args);
        return (0, $why, %e) unless $ok;
    }

    # Claimed before anything is changed, and by the same predicate that found
    # it: a sign-in or a veto in the meantime wins the race.
    my $claimed = $dbh->do("DELETE FROM master_recovery WHERE recid=? AND aaid=? " .
                           "AND timeexpire > ?",
                           undef, $rec->{recid}, $aaid, time());
    return (0, 'gone') unless $claimed && $claimed == 1;
    LJ::mark_authaction_used($aaid);

    return LJ::MasterAccount::Recovery->_do_release($masterid)
        if $rec->{mode} eq 'R';
    return LJ::MasterAccount::Recovery->_do_keep($masterid, $args{password});
}

# Every proof the keep path demands, in one place so the page cannot render a
# form that asks for less than this accepts.
sub _check_keep_proofs {
    my (undef, $masterid, %args) = @_;
    my $req = LJ::MasterAccount::Recovery->keep_requirements($masterid)
        or return (0, 'nomaster');

    if ($req->{phrase}) {
        my ($ok) = LJ::MasterAccount::Recovery->verify(
            $masterid, $args{phrase}, actorid => undef);
        return (0, 'badphrase') unless $ok;
    }
    if ($req->{twofa}) {
        # Whatever the keyring has: an authenticator code, one of its recovery
        # codes, or a code mailed to its own address. An emailed code is the
        # weakest of the three and is the reason the phrase and the journals
        # are asked for as well rather than instead.
        #
        # The code is the one proof here with no limit of its own -- the
        # phrase is capped per day and journal passwords go through the
        # journal's bad-login handling -- so it answers to the same
        # (keyring, IP) ladder a sign-in does.
        require LJ::MasterAccount::TwoFactor;
        require LJ::MasterAccount::Throttle;
        my $ip = $args{ip};
        $ip = eval { LJ::get_remote_ip() } unless defined $ip;
        return (0, 'throttled')
            if LJ::MasterAccount::Throttle->check($masterid, $ip)->{locked};
        my $code = LJ::trim($args{code});
        my $ok = length $code
              && (LJ::MasterAccount::TwoFactor->verify_totp($masterid, $code)
               || LJ::MasterAccount::TwoFactor->verify_recovery($masterid, $code)
               || (LJ::MasterAccount::TwoFactor->email_factor_on($masterid)
                   && LJ::MasterAccount::TwoFactor->verify_email_code($masterid, $code)));
        unless ($ok) {
            LJ::MasterAccount::Throttle->record_failure($masterid, $ip);
            return (0, 'bad2fa');
        }
    }

    # The journals' own passwords. Distinct journals, all on this keyring,
    # each checked through the journal's ordinary credential path -- so this
    # inherits its hashing, its bad-login recording and its IP bans.
    my $need = $req->{journals};
    if ($need) {
        my %on_ring = map { $_->user => $_ } @{ $req->{linked} };
        my %seen;
        my $proven = 0;
        my $given  = $args{journals} || [];
        foreach my $pair (@$given) {
            my $name = LJ::canonical_username($pair->{user} || '');
            next unless $name && !$seen{$name}++;
            my $u = $on_ring{$name} or next;
            next unless defined $pair->{password} && length $pair->{password};
            $proven++ if LJ::auth_okay($u, $pair->{password});
        }
        return (0, 'badjournals', need => $need, proven => $proven)
            if $proven < $need;
    }
    return (1);
}

# Release: the journals go back to being ordinary journals and the keyring
# ceases to exist. delete_account already unlinks every journal with the same
# recovery hold an ordinary unlink uses, releases pending requests, clears
# every way in and frees the address -- which is exactly this outcome, so it
# is called rather than reimplemented.
sub _do_release {
    my (undef, $masterid) = @_;
    # Captured first: delete_account takes the links with it, and these are
    # the journals that have to be told what happened to them.
    my @was = @{ LJ::MasterAccount->linked_users($masterid) || [] };
    my ($ok, $summary) = LJ::MasterAccount->delete_account(
        $masterid, actorid => $masterid, recovery => 1);
    return (0, $summary) unless $ok;
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'recovery_release', actortype => 'Y',
        detail => "released=" . scalar @was);

    # They are already off, so there is nothing to offer them -- only to say
    # so, to every address each of them could recover to.
    require LJ::MasterAccount::Link;
    LJ::MasterAccount::Link->send_notice($masterid, $_, 'recovery_released', {})
        for @was;
    return (1, { mode => 'R', released => scalar @was });
}

# Keep: the keyring survives with a new password and NOTHING else. Every other
# way in is removed, because the one thing we cannot tell from here is which
# of them the person who locked the owner out had added.
sub _do_keep {
    my (undef, $masterid, $password) = @_;
    return (0, 'badpassword') unless defined $password && length $password >= 8;
    my $dbh = _db() or return (0, 'dberr');

    require LJ::MasterAccount::Session;
    require LJ::MasterAccount::TwoFactor;
    LJ::MasterAccount->set_password($masterid, $password) or return (0, 'dberr');
    $dbh->do("DELETE FROM master_identity WHERE masterid=?", undef, $masterid);
    $dbh->do("DELETE FROM master_passkey  WHERE masterid=?", undef, $masterid);
    $dbh->do("UPDATE master_account SET twofa_mode='N' WHERE masterid=?", undef, $masterid);
    $dbh->do("UPDATE master_password SET totp_secret=NULL WHERE masterid=?", undef, $masterid);
    $dbh->do("DELETE FROM master_totp_recovery_codes WHERE masterid=?", undef, $masterid);
    $dbh->do("DELETE FROM master_2fa_email WHERE masterid=?", undef, $masterid);
    LJ::MasterAccount::TwoFactor->revoke_all_devices($masterid);
    LJ::MasterAccount::Session->destroy_all($masterid);
    LJ::MasterAccount->clear_acct_cache($masterid);

    # The old phrase went with the old owner's notes, and the new one is the
    # only thing support will have to go on next time.
    my $phrase = LJ::MasterAccount::Recovery->set_phrase($masterid);

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'recovery_keep', actortype => 'Y');

    my $offered = LJ::MasterAccount::Recovery->offer_detach($masterid);
    return (1, { mode => 'K', phrase => $phrase, offered => $offered });
}

# The keyring changed hands, so every journal on it gets told and gets a way
# off. Two things make the offer real rather than decorative:
#
# The links go back inside the cooling-off window. That is the same guardrail
# a newly made link sits behind, and a journal password change from the
# keyring is refused for its whole length -- so for as long as the offer
# stands, whoever now holds the keyring cannot lock a journal out of it.
# Without this the offer would be a race the journal's owner could lose while
# asleep.
#
# And the link each journal receives is the ordinary emailed unlink (the
# 'undo' route of LJ::MasterAccount::Link::unlink_journal), which is bound to
# one journal, one keyring and one use, and is valid for exactly that same
# window. One mechanism, whose expiry is the window just set.
#
# Returns how many journals were offered the way out.
sub offer_detach {
    my (undef, $masterid) = @_;
    my $dbh = _db() or return 0;
    require LJ::MasterAccount::Link;

    my $until = time() + _detach();
    my $days  = int(_detach() / 86400);
    my @linked = @{ LJ::MasterAccount->linked_users($masterid) || [] };
    my $n = 0;

    foreach my $u (@linked) {
        $dbh->do("UPDATE master_link SET timelockout=? WHERE masterid=? AND userid=? " .
                 "AND status='A'", undef, $until, $masterid, $u->userid);
        next if $dbh->err;
        LJ::MasterAccount->clear_recovery_cache($u->userid);

        # Keyed on the journal and naming the keyring, exactly as the link
        # confirmation's own undo token is.
        my $aa = LJ::register_authaction($u->userid, 'keyringunlink', $masterid) or next;
        LJ::MasterAccount::Link->send_notice(
            $masterid, $u, 'recovery_detach',
            { aaid => $aa->{aaid}, authcode => $aa->{authcode}, days => $days });
        $n++;
    }
    LJ::MasterAccount->clear_links_cache($masterid);
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, action => 'recovery_detach_offer', actortype => 'Y',
        detail => "offered=$n until=$until");
    return $n;
}

1;
