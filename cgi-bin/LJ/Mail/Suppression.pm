package LJ::Mail::Suppression;

# Per-address suppression list — the single "do not send to this
# address" gate. Both mail backends consult suppression_state() /
# is_suppressed() before every send; the SES feedback worker writes
# via add_suppression(); admin tooling reads via get_suppression().
#
# Keyed by address (not user) because multiple accounts can share an
# email, some sends aren't tied to any user (abuse reports, payments),
# and bounces follow the address itself.
#
# One inbox can have many spellings: at providers that deliver name+tag to
# name's inbox (LJ::LostInfo has the list), each journal often has its own
# +tag address. A dead inbox is dead under every spelling and a person who
# reported us as spam did so once for all of them, so a hard suppression on
# one spelling drops mail to the rest. Elsewhere name+x may be somebody
# else, or not exist while name works, so only the exact address counts.
#
# Transient bounces defer rather than drop: mail keeps enqueueing and
# the send-email worker holds jobs until a backoff releases (base ×
# fibonacci per bounce). Each release is a probe — if the address
# keeps bouncing transiently within the episode window, the address
# escalates to a hard suppression; if the window passes quietly, the
# state expires and mail flows normally. Permanent bounces,
# complaints, and manual entries drop immediately, as ever.
#
# reason='bounce_permanent' also flips matching user.status from 'A'
# to 'N' so the affected user hits the "update your email" UX on next
# login. Complaints intentionally don't — we can't verify the user
# meant to flag us as spam.

use strict;
use warnings;

use Carp qw(croak);
use JSON::PP ();
use LJ::LostInfo;

require "$ENV{LJHOME}/cgi-bin/ljlib.pl";

our $CACHE_TTL            = 300;        # 5 min memcache
our $TRANSIENT_BOUNCE_TTL = 7 * 86400;  # escalated transient drop expires after 7d

# Site-tunable knobs (ljconfig may override; defaults applied at use):
#   $LJ::TRANSIENT_ESCALATE_HITS  — bounces within the window before
#                                   the address hard-suppresses (5)
#   $LJ::TRANSIENT_EPISODE_WINDOW — episode length, seconds (72h)
#   $LJ::TRANSIENT_HOLD_BASE      — first hold, seconds (15m)

# v2 prefix: the cached value is a state string, and beta + prod share
# this memcache — pre-defer code truth-tested the old key's 0/1 value
# and would have read "defer:…" as suppressed.
sub _cache_key { "email_supprv2:" . lc($_[0]) }

# Whether any spelling of an inbox is suppressed, 'drop' or 'none'. Shared by
# all of them, so adding or removing one entry takes effect for the others at
# once instead of when their own cached state runs out.
sub _inbox_cache_key { "email_supprbox:" . $_[0] }

# Long-running workers cache the writer handle and trip 2006/2013
# after MySQL's wait_timeout. mysql_auto_reconnect handles 99%;
# ping-before-use + forced reconnect catches the rest.
sub _get_writer {
    my $dbh = LJ::get_db_writer() or return undef;
    eval { $dbh->{mysql_auto_reconnect} = 1 };

    return $dbh if eval { $dbh->ping };

    eval { LJ::disconnect_dbs() };
    $dbh = LJ::get_db_writer() or return undef;
    eval { $dbh->{mysql_auto_reconnect} = 1 };
    return $dbh;
}

# Returns ($state, $defer_until):
#   ('', 0)              — mail flows normally
#   ('defer', $epoch)    — enqueue as usual; the send worker holds
#                          jobs until $epoch, then probes
#   ('drop', 0)          — do not send
sub suppression_state {
    my ($address) = @_;
    return ('', 0) unless $address;

    my ($state, $until) = _address_state($address);
    return ($state, $until) if $state eq 'drop';
    return ('drop', 0) if _inbox_dropped($address);
    return ($state, $until);
}

# The inbox key if $address is at a provider where spellings share an inbox,
# else undef.
sub _shared_inbox {
    my ($address) = @_;
    my $inbox = LJ::LostInfo->inbox_key($address);
    return undef unless defined $inbox;
    my ($domain) = $inbox =~ /\@(.+)\z/;
    return LJ::LostInfo->plus_domains->{$domain} ? $inbox : undef;
}

sub _inbox_dropped {
    my ($address) = @_;
    my $inbox = _shared_inbox($address);
    return 0 unless defined $inbox;

    my $key = _inbox_cache_key($inbox);
    my $cached = LJ::MemCache::get($key);
    return $cached eq 'drop' ? 1 : 0 if defined $cached;

    my $dbh = _get_writer() || LJ::get_db_reader() or return 0;
    my $dropped = @{ inbox_drop_rows($dbh, $address) } ? 1 : 0;
    LJ::MemCache::set($key, $dropped ? 'drop' : 'none', $CACHE_TTL);
    return $dropped;
}

# Entries that stop mail to every spelling of $address's inbox, permanent
# bounces first. Uncached, and includes $address's own entry if it is one.
# Empty at providers where each spelling stands alone.
sub inbox_drop_rows {
    my ($dbh, $address) = @_;
    my $inbox = _shared_inbox($address);
    return [] unless defined $inbox;

    # Addresses are stored lowercased and are the primary key, so a prefix
    # match reads a small range of it. Where the provider ignores dots they can
    # fall anywhere after the first character, which leaves only that one.
    my ($local, $domain) = split /\@/, $inbox;
    my $esc = sub { my $s = shift; $s =~ s/([\\%_])/\\$1/g; $s };
    my $start = length LJ::LostInfo->ignored_chars($domain) ? substr($local, 0, 1) : $local;
    my @like = map { $esc->($start) . '%@' . $esc->($_) }
        $domain eq 'gmail.com' ? qw(gmail.com googlemail.com) : ($domain);

    my $rows = $dbh->selectall_arrayref(
        "SELECT address, reason, bounce_type, source, added_at, expires_at, hits, defer_until
           FROM email_suppression WHERE " . join(' OR ', ('address LIKE ?') x @like),
        { Slice => {} }, @like) || [];

    return [ sort { ($b->{reason} eq 'bounce_permanent') <=> ($a->{reason} eq 'bounce_permanent')
                    || $b->{added_at} <=> $a->{added_at} }
             grep { (LJ::LostInfo->inbox_key($_->{address}) // '') eq $inbox
                    && (state_from_row($_))[0] eq 'drop'
                    && _covers_inbox($_) }
             @$rows ];
}

# A send the mail API refused (bounce_type SES-*, SMTP-*) says nothing about
# the inbox: the message never reached it.
sub _covers_inbox {
    my ($row) = @_;
    return 1 unless $row->{reason} eq 'bounce_permanent';
    return 1 if $row->{source} eq 'manual';
    return ($row->{bounce_type} || '') =~ m{^Permanent/} ? 1 : 0;
}

# The entry that decides what happens to mail for $address: its own if that
# drops mail, else one on another spelling of the inbox, else its own
# (deferred or expired) or undef. For pages that explain the state.
sub effective_suppression {
    my ($address) = @_;
    my $own = get_suppression($address);
    return $own if $own && (state_from_row($own))[0] eq 'drop';
    my $dbh = _get_writer() or return $own;
    return inbox_drop_rows($dbh, $address)->[0] || $own;
}

sub _address_state {
    my ($address) = @_;
    my $key = _cache_key($address);

    my $cached = LJ::MemCache::get($key);
    return _unpack_state($cached) if defined $cached;

    # Try the writer first (it has the reconnect/ping helper); if it's
    # down, fall back to a cluster reader so we don't accidentally
    # un-suppress an address during a writer outage. If both are gone,
    # warn loudly and fail open — we still send rather than block all
    # mail, but the breadcrumb is in the log.
    my $dbh = _get_writer() || LJ::get_db_reader();
    unless ($dbh) {
        warn "LJ::Mail::Suppression: no db reader or writer; failing open for $address";
        return ('', 0);
    }

    my $row = $dbh->selectrow_hashref(
        "SELECT reason, hits, defer_until, expires_at
           FROM email_suppression WHERE address = ?",
        undef, lc($address));

    my ($state, $until) = state_from_row($row);
    LJ::MemCache::set($key, _pack_state($state, $until), $CACHE_TTL);
    return ($state, $until);
}

# Row (or undef) → ($state, $defer_until). Public so admin tooling
# can describe a row it already fetched.
sub state_from_row {
    my ($row) = @_;
    return ('', 0) unless $row;
    return ('', 0) if $row->{expires_at} && $row->{expires_at} < time();

    if ($row->{reason} eq 'bounce_transient'
        && ($row->{hits} || 1) < ($LJ::TRANSIENT_ESCALATE_HITS || 5)) {
        return ('defer', $row->{defer_until} || 0);
    }
    return ('drop', 0);
}

sub _pack_state {
    my ($state, $until) = @_;
    return 'none' unless $state;
    return 'drop' if $state eq 'drop';
    return 'defer:' . ($until || 0);
}

sub _unpack_state {
    my ($v) = @_;
    return ('', 0) unless defined $v && length $v && $v ne 'none';
    return ('defer', $1) if $v =~ /^defer:(\d+)$/;
    return ('drop', 0);
}

# Returns 1 if mail to $address must not be sent at all. Deferred
# addresses return 0 — their mail still enqueues and the send worker
# handles the hold.
sub is_suppressed {
    my ($address) = @_;
    my ($state) = suppression_state($address);
    return $state eq 'drop' ? 1 : 0;
}

# Insert or refresh a suppression entry. Idempotent — re-adding the
# same (address, reason) updates last_seen and (for transient) bumps
# expires_at.
#
# %opts:
#   reason       (required: bounce_permanent | bounce_transient |
#                          complaint | manual)
#   source       (required: ses | smtp | manual)
#   bounce_type  (optional, e.g. 'General', 'NoEmail')
#   notes        (optional, free text — surfaced in admin UI)
#   evidence     (optional, raw event JSON or SMTP failure string)
#
# Returns 1 on success, 0 on failure.
sub add_suppression {
    my ($address, %opts) = @_;
    croak "address required" unless $address;
    croak "reason required"   unless $opts{reason};
    croak "source required"   unless $opts{source};

    my $now = time();

    # Non-transient reasons drop immediately and never expire.
    my ($hits, $episode_start, $expire, $defer_until) = (1, $now, undef, undef);
    my ($escalated, $was_escalated) = (0, 0);

    if ($opts{reason} eq 'bounce_transient') {
        my $window = $LJ::TRANSIENT_EPISODE_WINDOW || 72 * 3600;
        my $max    = $LJ::TRANSIENT_ESCALATE_HITS  || 5;

        my $prev = get_suppression($address);
        if ($prev && !($prev->{expires_at} && $prev->{expires_at} < $now)) {
            # A live non-transient entry (manual, complaint, permanent)
            # outranks a transient bounce — never downgrade a hard drop
            # to a defer. Record the sighting and keep the entry.
            if ($prev->{reason} ne 'bounce_transient') {
                my $dbh = _get_writer() or return 0;
                $dbh->do("UPDATE email_suppression
                             SET last_seen = ?, evidence = COALESCE(?, evidence)
                           WHERE address = ?",
                         undef, $now, $opts{evidence}, lc($address));
                warn "LJ::Mail::Suppression: transient bounce for $address"
                   . " noted; address already suppressed ($prev->{reason})";
                return 1;
            }

            # Same episode: bounces count from the first one's added_at.
            # An escalated address stays escalated — straggler bounces
            # from mail sent pre-escalation must not reset it to defer.
            $hits          = ($prev->{hits} || 1) + 1;
            $episode_start = $prev->{added_at};
            $was_escalated = ($prev->{hits} || 1) >= $max ? 1 : 0;
        }

        $escalated = $hits >= $max ? 1 : 0;
        if ($escalated) {
            $expire = $now + $TRANSIENT_BOUNCE_TTL;
        } else {
            $expire      = $episode_start + $window;
            $defer_until = $now + _transient_hold($hits);
        }
    }

    my $sql = q{
        INSERT INTO email_suppression
            (address, reason, bounce_type, source, added_at, last_seen, expires_at, hits, defer_until, notes, evidence)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
         ON DUPLICATE KEY UPDATE
            reason     = VALUES(reason),
            bounce_type= VALUES(bounce_type),
            source     = VALUES(source),
            added_at   = VALUES(added_at),
            last_seen  = VALUES(last_seen),
            expires_at = VALUES(expires_at),
            hits       = VALUES(hits),
            defer_until= VALUES(defer_until),
            notes      = COALESCE(VALUES(notes),    notes),
            evidence   = COALESCE(VALUES(evidence), evidence)
    };

    my @bind = (
        lc($address),
        $opts{reason},
        $opts{bounce_type},
        $opts{source},
        $episode_start,
        $now,
        $expire,
        $hits,
        $defer_until,
        $opts{notes},
        $opts{evidence},
    );

    # One retry covers the rare ping-passes-then-server-drops race.
    my $tries = 0;
    while (++$tries <= 2) {
        my $dbh = _get_writer() or do {
            warn "LJ::Mail::Suppression: no db writer (try $tries)";
            return 0;
        };
        my $sth = $dbh->prepare($sql);
        if ($sth->execute(@bind)) {
            # ON DUPLICATE KEY reports 1 affected row for a fresh
            # insert, 2 for an update of an existing row.
            my $fresh = ($sth->rows || 0) == 1;

            my $deferred = ($opts{reason} eq 'bounce_transient' && !$escalated);

            # The row (evidence included) is deleted on unsuppress, so
            # this warn is the only trace of the event that outlives
            # the row itself.
            my $snip = _evidence_snippet($opts{evidence});
            my $detail = " type=" . ($opts{bounce_type} || '-')
                       . " source=$opts{source}"
                       . ($snip ? "; diag: $snip" : "");
            if ($deferred) {
                my $hold_min = int(($defer_until - $now) / 60);
                warn "LJ::Mail::Suppression: transient bounce #$hits for"
                   . " $address — deferring sends ${hold_min}m" . $detail;
            } else {
                warn "LJ::Mail::Suppression: suppressed $address"
                   . " reason=$opts{reason}"
                   . ($opts{reason} eq 'bounce_transient'
                       ? " after $hits transient bounces" : "")
                   . ($was_escalated ? " (refresh)" : "")
                   . $detail;
            }

            # Write the state directly instead of deleting the cache
            # key. Delete races a concurrent reader's negative set —
            # if the delete arrives first, the reader's stale "none"
            # wins for the full TTL while bounces stack up at SES.
            LJ::MemCache::set(_cache_key($address),
                              _pack_state($deferred ? ('defer', $defer_until)
                                                    : ('drop', 0)),
                              $CACHE_TTL);

            my $inbox = $deferred ? undef : _shared_inbox($address);
            my $wide = defined $inbox && _covers_inbox({ %opts });
            LJ::MemCache::set(_inbox_cache_key($inbox), 'drop', $CACHE_TTL) if $wide;

            # Audit the state changes, not every bounce: episode start,
            # the escalation moment, and fresh non-transient entries.
            if ($deferred && $hits == 1) {
                _audit_statushistory($dbh, $address, 'email_defer',
                    "email deliveries deferred: " . lc($address)
                    . " transient bounce" . $detail);
            }
            elsif (!$deferred
                   && ($opts{reason} eq 'bounce_transient'
                        ? ($escalated && !$was_escalated)
                        : $fresh)) {
                my $note = "email suppressed: " . lc($address)
                         . " reason=$opts{reason}"
                         . ($opts{reason} eq 'bounce_transient'
                             ? " after $hits transient bounces since "
                               . scalar(gmtime($episode_start)) . " UTC"
                             : "")
                         . $detail
                         . ($opts{notes} ? "; $opts{notes}" : "");
                _audit_statushistory($dbh, $address, 'email_suppress', $note,
                                     undef, $wide);
            }

            if ($opts{reason} eq 'bounce_permanent') {
                _flip_user_status_to_unvalidated($dbh, $address, $wide);
            }
            return 1;
        }

        my $err = $sth->errstr || $dbh->errstr || '';
        if ($tries < 2 && $err =~ /MySQL server has gone away|Lost connection/i) {
            eval { LJ::disconnect_dbs() };
            next;
        }

        warn "LJ::Mail::Suppression: insert failed for $address: $err";
        return 0;
    }
    return 0;
}

# Drops the suppression entry locally AND from SES's account-level
# suppression list. Skipping the SES half causes the next send to be
# rejected as "Email address is suppressed" and re-added to our table.
# Entries on other spellings of the same inbox go too, since any one of them
# would keep mail to $address stopped.
# $by_userid (optional) is the staff account performing the removal,
# recorded as adminid on the audit rows.
# Returns the number of entries removed, 0 if there were none in our DB.
sub remove_suppression {
    my ($address, $ses_err_ref, $by_userid) = @_;
    croak "address required" unless $address;

    my $dbh = _get_writer() or return 0;

    my @others = grep { $_ ne lc $address }
                 map { $_->{address} } @{ inbox_drop_rows($dbh, $address) };

    my ($removed, @ses) = (0);
    foreach my $a ($address, @others) {
        my $status;
        $removed += _remove_one($dbh, $a, \$status, $by_userid);
        push @ses, $status;
    }

    my $inbox = _shared_inbox($address);
    LJ::MemCache::set(_inbox_cache_key($inbox), 'none', $CACHE_TTL) if defined $inbox;

    if ($ses_err_ref) {
        my %seen;
        $$ses_err_ref = join('; ', grep { !$seen{$_}++ } @ses);
    }
    return $removed;
}

sub _remove_one {
    my ($dbh, $address, $ses_err_ref, $by_userid) = @_;

    # Snapshot before the DELETE: the evidence blob (the remote
    # server's actual diagnostic) exists nowhere else, so this warn
    # and the audit rows below are all that survives an unsuppress.
    my $row  = get_suppression($address);
    my $snip = $row ? _evidence_snippet($row->{evidence}) : '';
    if ($row) {
        warn "LJ::Mail::Suppression: removing suppression for $address"
           . " reason=$row->{reason}"
           . " type=" . ($row->{bounce_type} || '-')
           . " source=$row->{source}"
           . " hits=" . ($row->{hits} || 1)
           . " added=" . scalar(gmtime($row->{added_at})) . " UTC"
           . ($snip ? "; diag: $snip" : "");
    }

    my $rows = $dbh->do(
        "DELETE FROM email_suppression WHERE address = ?",
        undef, lc($address));

    # Set the cleared state directly (not delete) for the same
    # race-window reason as add_suppression above.
    LJ::MemCache::set(_cache_key($address), 'none', $CACHE_TTL);

    my $deleted = ($rows && $rows ne '0E0') ? 1 : 0;
    if ($deleted && $row) {
        my $note = "email unsuppressed: " . lc($address)
                 . "; was reason=$row->{reason}"
                 . " type=" . ($row->{bounce_type} || '-')
                 . " source=$row->{source}"
                 . " since " . scalar(gmtime($row->{added_at})) . " UTC"
                 . ($snip ? "; diag: $snip" : "");
        _audit_statushistory($dbh, $address, 'email_unsuppress', $note,
                             $by_userid);
    }

    # Run SES-side removal even on local cache miss — handles drift.
    my ($ses_status, $ses_err) = _delete_from_ses_suppression_list($address);
    if ($ses_err_ref) {
        $$ses_err_ref = $ses_err
            ? "error: $ses_err"
            : $ses_status;
    }

    return $deleted;
}

# Returns ($status, $err): $status is "removed" or "error";
# $err is undef unless status is "error".
sub _delete_from_ses_suppression_list {
    my ($address) = @_;

    require LJ::Mail::SES;
    my $ses = LJ::Mail::SES->new(region => $LJ::SES_REGION || $LJ::AWS_REGION || 'us-east-2');
    return ('error', 'LJ::Mail::SES->new failed: could not resolve AWS credentials')
        unless $ses;

    my $err = $ses->delete_suppressed_destination($address);
    return ('error', $err) if $err;
    return ('removed', undef);
}

# Returns the full row (hashref) for an address, or undef.
# Bypasses cache — for admin tools wanting bounce_type / evidence / etc.
sub get_suppression {
    my ($address) = @_;
    return undef unless $address;

    my $dbh = _get_writer() or return undef;
    return $dbh->selectrow_hashref(
        "SELECT * FROM email_suppression WHERE address = ?",
        undef, lc($address));
}

# Hold duration after the Nth transient bounce: base × fibonacci,
# strictly increasing — 15m, 30m, 45m, 75m, 2h, … by default. Each
# release is a probe; the escalation threshold caps how far the
# sequence is ever consulted.
sub _transient_hold {
    my ($hits) = @_;
    my $base = $LJ::TRANSIENT_HOLD_BASE || 15 * 60;
    my ($a, $b) = (1, 2);
    for (my $i = 1; $i < ($hits || 1); $i++) {
        ($a, $b) = ($b, $a + $b);
    }
    return $base * $a;
}

# The evidence blob is SES event JSON on the feedback path and a raw
# failure string elsewhere; either way it holds the remote server's
# diagnostic. Reduce it to one short line for warns and audit rows.
sub _evidence_snippet {
    my ($evidence) = @_;
    return '' unless defined $evidence && length $evidence;

    my $snip = '';
    if ($evidence =~ /^\s*\{/) {
        # Worker-path evidence can arrive as a character string;
        # decode_json wants octets.
        my $octets = $evidence;
        utf8::encode($octets) if utf8::is_utf8($octets);
        my $data = eval { JSON::PP::decode_json($octets) };
        if (ref $data eq 'HASH') {
            my $r = eval { $data->{bounce}{bouncedRecipients}[0] } || {};
            $snip = $r->{diagnosticCode}
                 || $r->{status}
                 || $data->{bounce}{bounceSubType}
                 || $data->{complaint}{complaintFeedbackType}
                 || '';
        }
    }
    $snip = $evidence unless length $snip;
    $snip =~ s/\s+/ /g;
    $snip = substr($snip, 0, 160);
    utf8::encode($snip) if utf8::is_utf8($snip);
    return $snip;
}

# One statushistory row per account on the address, so the
# suppression's lifecycle stays visible in per-user admin history
# after the email_suppression row itself is gone. Never allowed to
# break the caller — mail keeps flowing even if auditing can't.
# $wide covers accounts on every spelling of the address's inbox.
sub _audit_statushistory {
    my ($dbh, $address, $shtype, $notes, $by_userid, $wide) = @_;

    my $uids = eval { _userids_for_address($dbh, $address, $wide) } || [];
    foreach my $uid (@$uids) {
        eval { LJ::statushistory_add($uid, $by_userid || 0, $shtype, $notes) };
    }
}

# The email table is the canonical address->userid map; user.email is
# populated only for accounts that predate the email-table migration,
# so consult both. Plain equality on purpose — both columns are
# case-insensitive collations with indexes, and LOWER() would force a
# table scan.
sub _userids_for_address {
    my ($dbh, $address, $wide) = @_;

    my %uids;
    foreach my $sql ("SELECT userid FROM email WHERE email = ?",
                     "SELECT userid FROM user WHERE email = ?") {
        my $ids = $dbh->selectcol_arrayref($sql, undef, lc($address));
        $uids{$_ + 0} = 1 foreach @{ $ids || [] };
    }
    if ($wide) {
        $uids{ $_->[0] + 0 } = 1
            foreach @{ LJ::LostInfo->find_inbox_rows($dbh, lc $address) };
    }
    return [ sort { $a <=> $b } keys %uids ];
}

# Mark every user with matching email as 'N' (unvalidated); they
# hit the "please update your email" UX on next login.
sub _flip_user_status_to_unvalidated {
    my ($dbh, $address, $wide) = @_;

    my $uids = _userids_for_address($dbh, $address, $wide);
    return 0 unless @$uids;

    my $in   = join(',', @$uids);
    my $flip = $dbh->selectcol_arrayref(
        "SELECT userid FROM user WHERE userid IN ($in) AND status = 'A'");
    $flip = [] unless ref $flip;

    if (@$flip) {
        # update_user rather than a raw UPDATE so the cached user
        # objects are invalidated along with the row.
        LJ::update_user($flip, { status => 'N' });
        warn "LJ::Mail::Suppression: flipped " . scalar(@$flip)
           . " user.status row(s) to 'N' for permanently-bounced address $address";
    }

    # Also drop the captcha-pass-user memcache flags for the affected
    # userids. A bounced-mail account shouldn't keep riding a
    # "fresh-humanity-proved" cache entry on comments for the next
    # 3 days.
    foreach my $uid (@$uids) {
        eval { LJ::MemCache::delete([$uid, "captchapass:$uid"]) };
    }

    return scalar(@$flip);
}

1;
