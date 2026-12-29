package LJ::MasterAccount::Link;
use strict;

# Loaded explicitly rather than relied on: this module writes audit rows
# through Login and must not depend on a caller having loaded it first.
use LJ::MasterAccount;
use LJ::MasterAccount::Login;

# Linking a journal to a keyring.
#
# Both sides have to agree. The keyring side proves it with the journal's
# password, up front, before a row exists or any mail is sent; the journal
# side proves it by answering mail sent to the journal's current address.
# The password rather than a live session, because on a site that runs
# user-authored S2 a signed-in session is something an attacker can borrow,
# and linking is not a small permission -- it turns off that journal's email
# password recovery. So it costs a credential.
#
# The other half of the protection is noise, applied once the password has
# been proven: confirmation and unlinking are announced to every address that
# could have received a password reset, which for a journal whose address was
# changed recently means the previous owner's mailbox hears about it even
# though the thief controls the current one.

sub _db {
    return undef unless LJ::MasterAccount->enabled;
    return LJ::get_dbh("masteracct");
}

# Who hears about an event on this journal.
#
# By default, every address LJ::User::can_receive_password would accept: the
# current one plus every validated address in the journal's history. If an
# address is good enough to receive a password reset, it is good enough to be
# told the account is being linked or unlinked, and it is precisely the
# address a theft victim still reads.
#
# `current_only` is for the FIRST request, the one that carries the confirm
# and decline tokens. Mailing every address a journal ever validated would
# put mail in a mailbox the owner deliberately moved away from -- a parent's,
# an ex's, an old employer's -- and hand those holders a permanent veto over
# the owner's own journal. The wide fan-out is for events that already
# required the password, where warning someone whose journal is being taken
# is the whole point.
sub notify_addresses {
    my (undef, $u, %opts) = @_;
    return [] unless $u;

    my @out;
    my %seen;

    my $current = $u->email_raw;
    if (defined $current && length $current) {
        push @out, { address => $current, source => 'C' };
        $seen{lc $current} = 1;
    }

    return \@out if $opts{current_only};

    my $dbh = LJ::get_db_reader() or return \@out;
    my $rows = $dbh->selectcol_arrayref(
        "SELECT oldvalue FROM infohistory " .
        "WHERE userid=? AND what='email' AND other='A' AND oldvalue IS NOT NULL",
        undef, $u->userid) || [];

    foreach my $addr (@$rows) {
        next unless defined $addr && length $addr;
        next if $seen{lc $addr}++;
        push @out, { address => $addr, source => 'H' };
    }

    return \@out;
}

# When this journal's address last changed, as a unix timestamp.
#
# infohistory.timechange is a datetime, so this converts at the database.
# Compared to a unix timestamp in Perl, "2026-08-14 11:02:33" numifies to
# 2026, which makes every address change look decades old and silently turns
# off the recent-change guard that reads this.
sub last_email_change {
    my (undef, $u) = @_;
    return 0 unless $u;
    my $dbh = LJ::get_db_reader() or return 0;
    my $ts = $dbh->selectrow_array(
        "SELECT UNIX_TIMESTAMP(MAX(timechange)) FROM infohistory " .
        "WHERE userid=? AND what='email'", undef, $u->userid);
    return $ts || 0;
}

# Can this keyring start a link to this journal right now?
# Returns (1) or (0, reason).
sub may_initiate {
    my (undef, $masterid, $u) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    return (0, 'cannot') unless $u;   # same answer as any other refusal

    my $acct = LJ::MasterAccount->load($masterid) or return (0, 'nomaster');

    # A keyring must have proven its own address before it can start taking
    # over other accounts' recovery. There is deliberately no waiting period
    # on top: an age gate is a weak proxy for the thing actually wanted here,
    # which is evidence of control, and it charges that cost to every
    # legitimate user on the day they are most eager to set things up. Volume
    # abuse is bounded by the per-journal limit below, which is where that
    # concern belongs.
    #
    # The address must be VERIFIED, not merely present. It is rendered, masked,
    # into a message sent to someone who did not ask for it -- so an unverified
    # address lets a stranger choose the text that appears there, and the mask
    # preserves enough shape to make a chosen address recognisable. A linked
    # provider does not satisfy this on its own: it proves the provider
    # account, not the address typed at creation. A creation whose address
    # matches a trusted verified claim is marked verified at that point, so
    # those users never meet this.
    return (0, 'unverified') unless $acct->{email_status} eq 'A';

    # A journal that has said no. Both of these answer with the same refusal
    # every other unavailable journal gets, so neither is detectable from
    # outside -- see the uniform-answer rule below.
    return (0, 'cannot') if LJ::MasterAccount::Link->optout_set($u->userid);
    return (0, 'cannot')
        if LJ::MasterAccount::Link->declined_recently($masterid, $u->userid);

    # Asylums are out of scope by design, and personal journals are the only
    # thing a keyring holds.
    return (0, 'notpersonal') unless $u->journaltype eq 'P';
    return (0, 'notvisible') unless $u->is_visible;

    my $dbh = _db() or return (0, 'disabled');

    my $existing = $dbh->selectrow_hashref(
        "SELECT masterid, status, timecreate FROM master_link " .
        "WHERE userid=?", undef, $u->userid);

    # A pending row is a request, not a claim, and it expires. Without this,
    # one unconfirmed request that nobody withdraws holds the userid forever
    # and no keyring can ever link that journal again. Expiry is enforced here
    # rather than left to the reaper, on the rule that a control which depends
    # on cron is not a control; the reaper only tidies up afterwards.
    if ($existing && $existing->{status} eq 'P'
        && $existing->{timecreate}
        && time() - $existing->{timecreate} > $LJ::MASTER_LINK_PENDING_TTL) {
        $dbh->do("DELETE FROM master_link WHERE userid=? AND status='P'",
                 undef, $u->userid);
        $existing = undef unless $dbh->err;
    }

    # A request this keyring already sent is told apart from a finished link:
    # a pending journal is not in the keyring's journal list, so "already on
    # this keyring" sends the holder looking for something that is not there.
    if ($existing) {
        if ($existing->{masterid} == $masterid) {
            return (0, 'minepending') if $existing->{status} eq 'P';
            return (0, 'mine');
        }
        return (0, 'taken');
    }

    # An address changed in the last fortnight is the signature of a journal
    # that has just been stolen. Waiting it out is possible, but it costs the
    # thief two more weeks in which the real owner can still recover the
    # journal through the address it was taken from.
    my $changed = LJ::MasterAccount::Link->last_email_change($u);
    return (0, 'recentemail')
        if $changed && time() - $changed < $LJ::MASTER_LINK_EMAIL_GUARD;

    my $now = time();

    # Attempts, including the ones that went nowhere. Counting only successes
    # would let a keyring probe this form indefinitely and for free, and the
    # answers differ enough to say whether a journal is already linked. The
    # bound is deliberately loose: it exists to stop bulk probing, not to
    # punish typos.
    my $attempts = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_log WHERE masterid=? AND action='link_attempt' " .
        "AND timecreate > ?", undef, $masterid, $now - 86400) || 0;
    return (0, 'cannot') if $attempts >= ($LJ::MASTER_LINK_MAX_ATTEMPTS_PER_DAY || 60);

    # The attempt is RECORDED by the actions (initiate, link_instant), never
    # here. This predicate also answers "may this journal be shown as a
    # candidate", twice per candidate on every view of the add page; if it
    # recorded attempts itself, a handful of page views would lock the owner
    # out of adding anything for a day. A predicate must not have side effects
    # that change its own answer.

    # No per-keyring cap on requests: the journal's password comes first, so
    # a keyring can only ask about journals it already holds the password to.
    # The per-journal cap is what bounds mail to any one inbox, whoever asks.
    my $by_target = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM master_log WHERE userid=? AND action='link_start' " .
        "AND timecreate > ?", undef, $u->userid, $now - 86400) || 0;
    return (0, 'cannot')
        if $by_target >= $LJ::MASTER_LINK_MAX_PER_TARGET_DAY;

    return (1);
}

# When this keyring's own pending request for this journal was made, or 0.
sub pending_since {
    my (undef, $masterid, $u) = @_;
    return 0 unless $u;
    my $dbh = _db() or return 0;
    return $dbh->selectrow_array(
        "SELECT timecreate FROM master_link " .
        "WHERE masterid=? AND userid=? AND status='P'",
        undef, $masterid, $u->userid) || 0;
}

# Record who we told, and what happened to each. When support later has to
# decide whether a journal was stolen and then linked, the question is whether
# the real owner was reachable and warned -- and reconstructing that afterwards
# from infohistory is guesswork.
#
# Addresses are stored as digests with a masked hint: support needs to answer
# "was this address warned", which a hash answers, and clear text would put a
# second plaintext address index on the primary.
sub record_notification {
    my (undef, %args) = @_;
    my $dbh = _db() or return 0;

    require Digest::SHA;
    my $addr = $args{address};
    my $hash = Digest::SHA::sha256_hex(lc $addr);

    my $hint = $addr;
    $hint =~ s/\A(.)(.*?)(\@.)(.*?)(\.[^.]+)\z/$1 . ('*' x length($2)) . $3 . ('*' x length($4)) . $5/e;
    $hint = substr($hint, 0, 40);

    $dbh->do(
        "INSERT INTO master_notify_log (masterid, userid, event, addrhash, " .
        "addrhint, source, timesent, outcome) VALUES (?,?,?,?,?,?,?,?)",
        undef, $args{masterid}, $args{userid}, $args{event},
        $hash, $hint, $args{source}, time(), ($args{outcome} || 'Q'));
    return $dbh->err ? 0 : 1;
}

# --- the two halves of a link ------------------------------------------------

# The one place a round-trip attempt is counted: the action, not the check.
# The attempt is logged with its outcome, so a report of "I could not add
# it" can be answered from the log rather than guessed at.
sub _record_attempt {
    my ($masterid, $u, $why) = @_;
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, userid => ($u ? $u->userid : undef),
        action => 'link_attempt', actorid => $masterid, actortype => 'S',
        detail => (defined $why ? "why=$why" : 'ok'));
}

# Start a link. Creates the pending row, mints a confirmation token, and mails
# the journal's current address, with links to confirm and to refuse.
#
# Returns (1, $aaid) or (0, $reason).
sub initiate {
    my (undef, $masterid, $u, $password) = @_;
    my ($ok, $why) = _initiate($masterid, $u, $password);
    _record_attempt($masterid, $u, $ok ? undef : $why)
        if LJ::MasterAccount->enabled && $masterid;
    return $ok ? (1, $why) : (0, $why);
}

sub _initiate {
    my ($masterid, $u, $password) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    return (0, 'cannot') unless $u;

    # The journal's own password, checked BEFORE anything else -- before the
    # journal's state is consulted, before a row exists, before a message is
    # sent. Ordering is the whole point twice over. Checked only at
    # confirmation, typing a username would be enough to hold that journal
    # for a day and put mail in its mailbox, with no credential at all. And
    # checked after the state, the state would answer before the password
    # did: whether a journal is already on a keyring, or has refused
    # requests, would be readable by anyone who typed its name. So the
    # password comes first, everyone without it gets the same answer, and
    # only someone who has just proved they own the journal is told what is
    # actually in the way.
    #
    # auth_okay brings the site's existing per-IP failed-login handling with
    # it, so this cannot become an unthrottled password oracle.
    return (0, 'badpassword') unless LJ::auth_okay($u, $password);

    my ($may, $why) = LJ::MasterAccount::Link->may_initiate($masterid, $u);
    return (0, $why) unless $may;

    my $dbh = _db() or return (0, 'disabled');
    my $acct = LJ::MasterAccount->load($masterid) or return (0, 'nomaster');

    # A journal with no address has nowhere to receive the confirmation, so
    # the request would sit pending until it lapsed with nothing to click.
    # Said specifically rather than as the uniform refusal: the password has
    # just been proven, so this is the journal's owner and the answer ("set an
    # address on the journal first") is one they can act on. Before the
    # password check it would be an oracle; after it, it is help.
    my $addr = $u->email_raw;
    return (0, 'noemail') unless defined $addr && length $addr;

    my $now = time();

    # The token lives in the global authactions table, keyed on the JOURNAL --
    # it is the journal's owner who redeems it, and it has to be checkable from
    # a page they reach without any keyring session at all.
    my $aa = LJ::register_authaction($u->userid, 'keyringlink', $masterid)
        or return (0, 'dberr');

    # The same mail carries a way to say no. Without it the only answer
    # available to someone who did not ask for this is to wait out the expiry,
    # during which their journal cannot be linked by anyone -- including them.
    # Refusing is the more common correct response to an unexpected request
    # than ignoring it, so it gets a link of its own rather than a paragraph
    # explaining how to wait.
    my $deny = LJ::register_authaction($u->userid, 'keyringdeny', $masterid);

    $dbh->do("INSERT INTO master_link (masterid, userid, status, timecreate, " .
             "linkmethod) VALUES (?,?,'P',?,'L')",
             undef, $masterid, $u->userid, $now);
    # userid is UNIQUE, so a second keyring racing for the same journal
    # loses here rather than in a check that ran a moment earlier. The
    # winner can be this same keyring -- two presses of the button landing
    # together -- and that is a pending request of its own, not someone else's.
    if ($dbh->err) {
        return (0, 'minepending')
            if LJ::MasterAccount::Link->pending_since($masterid, $u);
        return (0, 'taken');
    }

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, userid => $u->userid, action => 'link_start',
        actorid => $masterid, actortype => 'S', detail => "aaid=$aa->{aaid}");

    LJ::MasterAccount::Link->send_notice(
        $masterid, $u, 'link_start',
        { aaid => $aa->{aaid}, authcode => $aa->{authcode},
          denyid => ($deny ? $deny->{aaid} : undef),
          denycode => ($deny ? $deny->{authcode} : undef),
          masked => mask_email($acct->{email}) },
        current_only => 1);

    return (1, $aa->{aaid});
}

# Can this journal be linked with no email round-trip?
#
# The round-trip exists to prove the keyring controls the journal's recovery
# mailbox. When the keyring's OWN validated address is that journal's SOLE
# recovery address, that proof already exists: whoever holds the keyring can
# reset the journal's password through ordinary recovery, so a separate proof
# adds a hurdle without adding safety. Every clause below is load-bearing.
#
# Returns (1) or (0, reason).
sub instant_eligible {
    my (undef, $masterid, $u, $acct) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    return (0, 'nouser') unless $u;
    $acct ||= LJ::MasterAccount->load($masterid);
    return (0, 'nomaster') unless $acct;

    # The keyring must hold a proven mailbox of its own -- a validated address,
    # not merely a linked provider, since the match is against that mailbox.
    return (0, 'novalidemail')
        unless $acct->{email_status} eq 'A'
            && defined $acct->{email} && length $acct->{email};

    # The journal's address must be validated and must be that same mailbox.
    return (0, 'notvalidated') unless $u->is_validated;
    my $jemail = $u->email_raw;
    return (0, 'nomatch')
        unless defined $jemail && lc($jemail) eq lc($acct->{email});

    # ...and the journal's ONLY way back in. A second notify address means a
    # historical validated address survives, which is both a party that
    # deserves the warning and the signature of a journal whose email was
    # changed -- exactly what must not take the shortcut.
    my $addrs = LJ::MasterAccount::Link->notify_addresses($u);
    return (0, 'otherrecovery') unless @$addrs == 1;

    # Everything else -- personal, visible, unlinked, not recently re-emailed,
    # within the rate limits -- is the same gate the round-trip path applies.
    my ($may, $why) = LJ::MasterAccount::Link->may_initiate($masterid, $u);
    return (0, $why) unless $may;

    return (1);
}

# Link with no email round-trip. The caller has confirmed the holder's intent
# (and re-authenticated, where the keyring has a password) before reaching here.
#
# Returns (1) or (0, reason).
sub link_instant {
    my (undef, $masterid, $u) = @_;
    _record_attempt($masterid, $u, 'instant') if LJ::MasterAccount->enabled && $masterid && $u;

    # Re-checked here, never trusted from the page: the screen may have been
    # drawn a while ago, and the address could have changed or another keyring
    # could have linked the journal since.
    my ($ok, $why) = LJ::MasterAccount::Link->instant_eligible($masterid, $u);
    return (0, $why) unless $ok;

    my $dbh = _db() or return (0, 'disabled');
    my $now = time();

    # Active at once, recovery locked from now: there is no prior owner to
    # protect with a cooling-off window -- the keyring holder is the mailbox
    # owner. linkmethod 'E' records that this went by email match, not the
    # round-trip ('L') or create-time auto-link ('C').
    $dbh->do("INSERT INTO master_link (masterid, userid, status, linkmethod, " .
             "timecreate, timeactive, timelockout) VALUES (?,?,'A','E',?,?,?)",
             undef, $masterid, $u->userid, $now, $now, $now);
    return (0, 'taken') if $dbh->err;   # UNIQUE(userid) lost a race

    LJ::MasterAccount->clear_links_cache($masterid);
    LJ::MasterAccount->clear_recovery_cache($u->userid);

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, userid => $u->userid, action => 'link_instant',
        actorid => $masterid, actortype => 'S', detail => 'linkmethod=E');

    # The mailbox is the holder's own, so this is a confirmation to themselves
    # -- but it is still the one warning that matters if the link should not
    # have happened, so it is not skipped. Its own template: recovery locked
    # from now means there is no undo window, so no undo link to offer.
    LJ::MasterAccount::Link->send_notice($masterid, $u, 'link_instant', {});

    return (1);
}

# Journals that share the keyring's own validated address, each classed as
# instant-linkable or round-trip.
#
# Only the keyring's own mailbox is matched -- never a linked journal's address
# -- because this is a reverse lookup and the holder has proven control of that
# mailbox alone. Matching an address that merely appears on a journal they
# linked could surface a stranger's account that happens to share it.
sub candidates_for {
    my (undef, $masterid) = @_;
    return [] unless LJ::MasterAccount->enabled;
    my $acct = LJ::MasterAccount->load($masterid) or return [];
    return [] unless $acct->{email_status} eq 'A'
                  && defined $acct->{email} && length $acct->{email};

    # The keyring's address and its subaddress variants: mail providers
    # deliver user+anything@ to user@'s mailbox, and people who keep a journal
    # per character keep an address per character the same way. A variant is
    # the same mailbox for the purpose of listing the journal here; it is NOT
    # the same address for the purpose of linking without the email
    # round-trip, which instant_eligible still holds to exact equality.
    my ($local, $domain) = lc($acct->{email}) =~ /\A([^@]+)@(.+)\z/ or return [];
    $local =~ s/\+.*//;
    my $esc = sub { (my $x = shift) =~ s/([%_\\])/\\$1/g; $x };   # LIKE's own wildcards
    my $like = $esc->($local) . '+%@' . $esc->($domain);
    my $dbh = LJ::get_db_reader() or return [];
    my $ids = $dbh->selectcol_arrayref(
        "SELECT userid FROM email WHERE email=? OR email LIKE ?",
        undef, "$local\@$domain", $like) || [];
    return [] unless @$ids;

    my @out;
    foreach my $uid (@$ids) {
        my $u = LJ::load_userid($uid) or next;
        my ($may, $why) = LJ::MasterAccount::Link->may_initiate($masterid, $u);
        my $entry = { user => $u->user, userid => $uid, instant => 0 };
        if ($may) {
            my ($instant) = LJ::MasterAccount::Link->instant_eligible($masterid, $u, $acct);
            $entry->{instant} = $instant ? 1 : 0;
        }
        # A journal held back by the recent-email-change guard stays on the
        # list, with the date it frees up: this is the holder's own mailbox,
        # so saying so tells them nothing about anyone else and spares them
        # trying, failing, and wondering. Anything else that cannot be linked
        # drops out.
        elsif ($why eq 'recentemail') {
            my $changed = LJ::MasterAccount::Link->last_email_change($u);
            $entry->{blocked} = 'recentemail';
            $entry->{until}   = $changed + $LJ::MASTER_LINK_EMAIL_GUARD;
        }
        else { next }
        push @out, $entry;
    }
    @out = sort { ($b->{instant} <=> $a->{instant})
               || (($a->{blocked} ? 1 : 0) <=> ($b->{blocked} ? 1 : 0))
               || ($a->{user} cmp $b->{user}) } @out;
    return \@out;
}

sub mask_email {
    my $addr = shift // '';
    $addr =~ s/\A(.)(.*?)(\@.)(.*?)(\.[^.]+)\z/$1 . ('*' x length($2)) . $3 . ('*' x length($4)) . $5/e;
    return $addr;
}

# Mail the addresses notify_addresses returns for this event, and record
# each one.
#
# The keyring's own address is never shown in full -- only masked. The person
# reading this may not know the keyring's owner, and if the link is hostile,
# handing them the attacker's address is handing the attacker a reply-to.
sub send_notice {
    require LJ::Mail::Suppression;
    require "$ENV{LJHOME}/cgi-bin/ljlang.pl";
    my (undef, $masterid, $u, $event, $vars, %opts) = @_;
    $vars ||= {};

    my $subject = LJ::Lang::ml("/keyring/linkconfirm.bml.mail.$event.subject",
                               { sitename => $LJ::SITENAME });
    my $body = LJ::Lang::ml("/keyring/linkconfirm.bml.mail.$event.body", {
        user     => $u->user,
        sitename => $LJ::SITENAME,
        masked   => $vars->{masked},
        confirm  => "$LJ::MASTER_SITEROOT/keyring/linkconfirm.bml" .
                    "?a=$vars->{aaid}&c=$vars->{authcode}",
        decline  => (defined $vars->{denyid}
                     ? "$LJ::MASTER_SITEROOT/keyring/linkconfirm.bml" .
                       "?mode=decline&a=$vars->{denyid}&c=$vars->{denycode}"
                     : ''),
        undo     => $vars->{undo_url} // ("$LJ::MASTER_SITEROOT/keyring/linkconfirm.bml" .
                    "?mode=undo&a=$vars->{aaid}&c=$vars->{authcode}"),
        # how long the undo in a confirmation lasts, and how long recovery is
        # held after an unlink; each template says the one it needs
        days     => $vars->{days} // int(($LJ::MASTER_LINK_COOLOFF || 7*86400) / 86400),
        hours    => int(($LJ::MASTER_UNLINK_HOLD || 0) / 3600),
        siteroot => $LJ::SITEROOT,
    });
    $subject = '' unless defined $subject;
    $body    = '' unless defined $body;

    my $addrs = LJ::MasterAccount::Link->notify_addresses(
        $u, current_only => $opts{current_only});
    foreach my $a (@$addrs) {
        my $outcome = 'Q';

        # An address already on the suppression list is recorded as skipped
        # rather than silently dropped: "we tried and could not reach them" and
        # "we never tried" are different answers when support is deciding
        # whether an owner was warned.
        if (LJ::Mail::Suppression::is_suppressed($a->{address})) {
            $outcome = 'P';
        } elsif (!length $subject || !length $body) {
            # The .text file has not been loaded into the database yet.
            # Sending anyway would deliver a blank notice -- worse than
            # nothing, because it burns the one warning a theft victim gets
            # and looks like spam. Refuse, record it, and say so in the log
            # so a missed texttool step surfaces as an error rather than as
            # silence.
            $outcome = 'E';
            warn "keyring: refusing to send '$event' notice for " . $u->user .
                 " -- mail strings not loaded (run texttool.pl load)\n";
        } else {
            LJ::send_mail({
                to       => $a->{address},
                from     => $LJ::BOGUS_EMAIL,
                fromname => $LJ::SITENAME,
                subject  => $subject,
                body     => $body,
            });
        }

        LJ::MasterAccount::Link->record_notification(
            masterid => $masterid, userid => $u->userid, event => $event,
            address => $a->{address}, source => $a->{source}, outcome => $outcome);
    }
    return scalar @$addrs;
}

# Redeem a confirmation token from the mail.
#
# No password here: it was proven at initiation, before the mail went out.
# Holding the token proves the other half -- control of the journal's
# mailbox -- and the two together are what the link costs. A live journal
# session would be easier and is deliberately not accepted, because on a site
# running user-authored S2 a session is borrowable, and linking is not a small
# permission: it turns off this journal's email recovery.
#
# Returns (1) or (0, reason).
sub confirm {
    my (undef, %args) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;

    my $aa = LJ::is_valid_authaction($args{aaid}, $args{authcode})
        or return (0, 'badtoken');
    return (0, 'badtoken') unless $aa->{action} eq 'keyringlink';
    return (0, 'used') if $aa->{used} eq 'Y';

    my $u = LJ::load_userid($aa->{userid}) or return (0, 'nouser');
    my $masterid = $aa->{arg1} + 0;

    my $dbh = _db() or return (0, 'disabled');

    my $link = $dbh->selectrow_hashref(
        "SELECT masterid, status, timecreate FROM master_link " .
        "WHERE userid=?", undef, $u->userid);
    return (0, 'gone') unless $link && $link->{masterid} == $masterid;

    # The same expiry may_initiate applies, checked here too: the mail may have
    # sat unread for a week, and the token outliving the request would let a
    # confirmation land long after the journal had been released.
    return (0, 'expired')
        if $link->{status} eq 'P' && $link->{timecreate}
           && time() - $link->{timecreate} > $LJ::MASTER_LINK_PENDING_TTL;
    return (0, 'already') if $link->{status} eq 'A';

    # The password was proven at initiation. Reaching this point means holding
    # the token that was mailed, which is the mailbox half of the same two
    # proofs -- not a weaker check, the other one.

    my $now = time();

    # The address must still be old at confirmation time, not just when the
    # link was started. Otherwise the guard is trivially stepped around:
    # initiate on a quiet account, change the address, then confirm -- and the
    # notice about the change goes to a mailbox the thief now controls. The
    # guard is re-checked rather than the lockout pushed forward: a
    # max(now, last_email_change) reads like a defence and is not one, since
    # last_email_change is always in the past and the max is always now.
    my $changed = LJ::MasterAccount::Link->last_email_change($u);
    return (0, 'recentemail')
        if $changed && $now - $changed < $LJ::MASTER_LINK_EMAIL_GUARD;

    my $lockout = $now + $LJ::MASTER_LINK_COOLOFF;

    $dbh->do("UPDATE master_link SET status='A', timeactive=?, timelockout=? " .
             "WHERE masterid=? AND userid=?",
             undef, $now, $lockout, $masterid, $u->userid);
    return (0, 'dberr') if $dbh->err;

    LJ::mark_authaction_used($aa->{aaid});
    LJ::MasterAccount->clear_links_cache($masterid);
    LJ::MasterAccount->clear_recovery_cache($u->userid);

    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, userid => $u->userid, action => 'link_confirm',
        actorid => $masterid, actortype => 'S');

    # The undo token rides in the confirmation mail, keyed on the journal like
    # the confirmation token was: the person who needs it is the journal's
    # owner, reading mail, with no keyring session and possibly no idea what a
    # keyring is. Without it the only way out is to recover the journal's
    # password and then disown it -- three steps, at the exact moment someone
    # has just discovered a link they did not expect.
    my $undo = LJ::register_authaction($u->userid, 'keyringunlink', $masterid);

    LJ::MasterAccount::Link->send_notice(
        $masterid, $u, 'link_confirm',
        $undo ? { aaid => $undo->{aaid}, authcode => $undo->{authcode} } : {});

    return (1);
}

# --- unlink ------------------------------------------------------------------

# Remove a journal from a keyring.
#
# The routes that reach this authorise differently:
#
#   'keyring'  the keyring holder, from the dashboard
#   'journal'  the journal's owner, with the journal's own password
#   'support'  a support agent, from the admin tool, after adjudicating
#
# The second is the break-glass. Someone who has lost their keyring, or never
# agreed to the link, gets their journal back with the credential they still
# have -- and an email thief cannot use it, because it wants the password.
#
# The row is DELETEd rather than tombstoned. History lives in master_log; a
# retained row would hold the unique key and make re-linking impossible.
sub unlink_journal {
    my (undef, %args) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;

    my $u = $args{u} or return (0, 'nouser');
    my $route = $args{route} || 'keyring';

    my $dbh = _db() or return (0, 'disabled');

    # The journal's own credential is checked before anything about the link
    # is read. Checked after, an unlinked journal answered at once and a linked
    # one only after the password hash, which told anyone who asked -- this
    # route needs no session -- which journals are on a keyring. Through
    # auth_okay, so it inherits the existing per-IP failed-login throttling
    # rather than becoming an unthrottled password oracle of its own.
    if ($route eq 'journal' || $route eq 'undo') {
        return (0, 'badpassword') unless LJ::auth_okay($u, $args{password});
    }

    my $link = $dbh->selectrow_hashref(
        "SELECT masterid, status, timelockout FROM master_link " .
        "WHERE userid=?", undef, $u->userid)
        or return (0, 'notlinked');

    if ($route eq 'keyring' || $route eq 'pwundo') {
        # 'pwundo' is the password-change undo ending the relationship that
        # authorised the change: internal, from JournalPassword, with the
        # masterid the undo row recorded.
        return (0, 'notyours')
            unless $args{masterid} && $link->{masterid} == $args{masterid};
    } elsif ($route eq 'support') {
        # The agent is the actor and must be named; the caps and the
        # second-agent rule live in LJ::MasterAccount::Support, which is the
        # only caller.
        return (0, 'noactor') unless $args{support} && $args{actorid};
    } elsif ($route eq 'journal') {
        # Checked above, before the link was read.
    } elsif ($route eq 'undo') {
        # The link from the confirmation mail. That mail also goes to every
        # address the journal ever validated, so reaching a mailbox proves
        # nothing about who owns the journal now: an old address alone must not
        # be able to undo the owner's link. The journal's password is checked
        # above, with the token as a second factor -- bound to one journal, one
        # keyring and one use -- so this is neither a general unlink button nor
        # a one-click one.
        my $aa = LJ::is_valid_authaction($args{aaid}, $args{authcode})
            or return (0, 'badtoken');
        return (0, 'badtoken') unless $aa->{action} eq 'keyringunlink';
        return (0, 'used') if $aa->{used} eq 'Y';
        return (0, 'badtoken') unless $aa->{userid} == $u->userid
                                   && $aa->{arg1} + 0 == $link->{masterid};

        # The undo window is the cooling-off window, and nothing else enforces
        # it: authactions carry no expiry, is_valid_authaction checks no date,
        # and nothing reaps that table. Without this the token would be good
        # forever while the mail says it is not, and whoever holds an address
        # the journal used years ago could sit on one and unlink at will.
        return (0, 'expired')
            if $link->{timelockout} && time() >= $link->{timelockout};

        LJ::mark_authaction_used($aa->{aaid});
    } else {
        return (0, 'badroute');
    }

    my $masterid = $link->{masterid};
    my $now = time();

    $dbh->do("DELETE FROM master_link WHERE userid=?", undef, $u->userid);
    return (0, 'dberr') if $dbh->err;

    # An outstanding password undo outlives the link, on every route. It is
    # the owner's way back from a password the keyring set, and the keyring
    # knows that password -- so if unlinking cleared it, the keyring could
    # void the undo by unlinking from its own side or through disown.bml.
    # JournalPassword->undo restores the password whether or not the link
    # still exists; the row expires on its own window.

    # The pin goes with the link. An orphan hotlist row is invisible -- the
    # switcher reads it through the link list -- but it still counts against
    # the pin cap, and comes back as a surprise if the journal is ever
    # re-linked.
    $dbh->do("DELETE FROM master_hotlist WHERE masterid=? AND userid=?",
             undef, $masterid, $u->userid);
    LJ::MasterAccount->clear_hotlist_cache($masterid);

    # Recovery does not come back instantly. The window blocks the pivot where
    # someone who has taken a mailbox unlinks and immediately runs a password
    # reset -- they would otherwise have turned the keyring's own protection
    # into a way through it.
    #
    # It costs a genuine owner a day, which is real. They still hold the
    # journal's password throughout, so it costs them a path they do not need.
    $dbh->do("INSERT INTO master_recovery_hold (userid, holduntil, reason, " .
             "timecreate) VALUES (?,?,?,?) " .
             "ON DUPLICATE KEY UPDATE holduntil=VALUES(holduntil), reason=VALUES(reason)",
             undef, $u->userid, $now + $LJ::MASTER_UNLINK_HOLD,
             ($args{support} ? 'S' : 'U'), $now);

    LJ::MasterAccount->clear_links_cache($masterid);
    LJ::MasterAccount->clear_recovery_cache($u->userid);

    LJ::MasterAccount::Login->log_event(
        masterid  => $masterid, userid => $u->userid, action => 'unlink',
        actorid   => ($args{actorid} || ($route eq 'keyring' ? $masterid : undef)),
        actortype => ($args{support} ? 'P' : 'S'),
        detail    => "route=$route");

    # Every address is told, not just the current one -- the same set that was
    # warned when the link was made, for the same reason. Except by support,
    # whose notices are deliberately quiet (see LJ::MasterAccount::Support).
    LJ::MasterAccount::Link->send_notice($masterid, $u, 'unlink', {},
        current_only => ($route eq 'support' ? 1 : 0));

    return (1);
}

# Refuse a pending link. The proof is the token from the mail, which went to
# the journal's current address -- the same standard confirming is held to,
# and the right one: the person entitled to say no is whoever the journal's
# mail reaches, not whoever holds the keyring that asked.
#
# Returns (1) or (0, reason).
sub decline {
    my (undef, %args) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;

    my $aa = LJ::is_valid_authaction($args{aaid}, $args{authcode})
        or return (0, 'badtoken');
    return (0, 'badtoken') unless $aa->{action} eq 'keyringdeny';
    return (0, 'used') if $aa->{used} eq 'Y';

    my $u = LJ::load_userid($aa->{userid}) or return (0, 'nouser');
    my $masterid = $aa->{arg1} + 0;

    my $dbh = _db() or return (0, 'disabled');

    # Only a PENDING row, and only the one this token was issued for. A link
    # that has since been confirmed is not undone here -- that is the undo
    # link's job, and it has its own token and its own cooling-off window.
    my $rows = $dbh->do(
        "DELETE FROM master_link WHERE userid=? AND masterid=? AND status='P'",
        undef, $u->userid, $masterid);
    return (0, 'dberr') if $dbh->err;

    LJ::mark_authaction_used($aa->{aaid});

    # Nothing pending: the request already expired, was confirmed, or was
    # declined already. Said plainly rather than as an error, because from the
    # recipient's side the outcome they wanted is the one they have.
    return (1, 'nothing') unless $rows && $rows > 0;

    LJ::MasterAccount->clear_links_cache($masterid);
    LJ::MasterAccount->clear_recovery_cache($u->userid);
    LJ::MasterAccount::Login->log_event(
        masterid => $masterid, userid => $u->userid, action => 'link_declined',
        actorid => $u->userid, actortype => 'S');

    return (1);
}

# A journal that has refused requests outright. Kept in the keyring's own
# database rather than as a userprop, beside the links and declines it governs,
# so deleting the feature deletes the refusal with it.
sub optout_set {
    my (undef, $userid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $userid;
    my $dbh = _db() or return 0;
    return $dbh->selectrow_array(
        "SELECT 1 FROM master_link_optout WHERE userid=? LIMIT 1",
        undef, $userid) ? 1 : 0;
}

# Lift a journal's refusal, on the journal's own password. Set from the
# decline page (linkconfirm.bml) with no credential at all -- the person
# holding the journal's mail is exactly who should be able to refuse -- but
# lifted only by someone who can prove they own the journal, since the
# refusal exists to keep strangers out. Answers the same way whether or not a
# refusal was set: the password proves ownership, so the owner may know, and
# a distinct "nothing was set" answer is one more oracle for everyone else.
sub allow_requests {
    my (undef, %args) = @_;
    my $u = $args{u};
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    return (0, 'nouser') unless $u;
    return (0, 'badpassword') unless LJ::auth_okay($u, $args{password});
    LJ::MasterAccount::Link->set_optout($u->userid, 0) or return (0, 'dberr');
    LJ::MasterAccount::Login->log_event(
        masterid => 0, userid => $u->userid, action => 'link_optout_clear',
        actortype => 'S', detail => 'route=journal');
    return (1);
}

sub set_optout {
    my (undef, $userid, $on) = @_;
    return 0 unless LJ::MasterAccount->enabled && $userid;
    my $dbh = _db() or return 0;
    if ($on) {
        $dbh->do("INSERT IGNORE INTO master_link_optout (userid, timecreate) " .
                 "VALUES (?,?)", undef, $userid, time());
    } else {
        $dbh->do("DELETE FROM master_link_optout WHERE userid=?",
                 undef, $userid);
    }
    return $dbh->err ? 0 : 1;
}

# Has this journal already told this keyring no?
#
# Remembered, not merely logged: otherwise the same keyring could ask again
# the next day -- and because declining frees the row, refusing would RAISE
# how often an unwanted asker could reach you. A no lasts
# $LJ::MASTER_DECLINE_MEMORY.
sub declined_recently {
    my (undef, $masterid, $userid) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid && $userid;
    my $dbh = _db() or return 0;
    my $since = time() - ($LJ::MASTER_DECLINE_MEMORY || 90*24*60*60);
    return $dbh->selectrow_array(
        "SELECT 1 FROM master_log WHERE userid=? AND timecreate > ? " .
        "AND masterid=? AND action='link_declined' LIMIT 1",
        undef, $userid, $since, $masterid) ? 1 : 0;
}

1;
