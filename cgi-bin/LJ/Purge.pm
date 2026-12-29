package LJ::Purge;

# Parking inactive free journals so their usernames can be claimed again.
#
# Parking never deletes anything. The journal is renamed to an ex_ name and
# keeps its userid, so entries, comments, friends, memberships, userpics and
# keyring links all stay with it, and it stays visible. The old name is then
# held by a purged placeholder row (statusvis X, clusterid 0). Signup already
# refuses a purged name and the rename page already moves a purged holder
# aside for a token holder, so the name becomes claimable with a rename token
# and nothing else.
#
# Everything here reads live data. Batch files and purge_candidate rows are a
# shortlist; park() re-checks every condition before it touches an account.

use strict;
use Carp qw(croak);
use Time::Local ();

# Caps that protect an account: Official Asylum (1), Early Inmate (2), paid
# (3), Permanently Insane (4), Orderly (6), Detox Patient (7), Hospital
# Administrator (8), paid with extra userpics (9), Permanent Extra Userpics
# (11), Insane Userpics (12). Bit 0, New Patient, is the only one a free
# account carries. Bit numbers are from %LJ::Pay::capinf in paylib.pl.
our $PROTECTED_CAPS = (1<<1)|(1<<2)|(1<<3)|(1<<4)|(1<<6)|(1<<7)|(1<<8)|(1<<9)|(1<<11)|(1<<12);

# Name of the placeholder row that holds a parked username. unpark() only ever
# removes a row carrying this marker, so it cannot delete a real account that
# later took the name.
our $PLACEHOLDER_NAME = '[parked acct]';
our $SELF_PARK_COOLDOWN_DAYS = 7;

# renames.token markers (CHAR(10)).
our $TOKEN_PARK   = '[parked]';
our $TOKEN_UNPARK = '[unparked]';
our $TOKEN_FWD    = '[parkfwd]';
our $TOKEN_DEADFWD = '[deadfwd]';

our $SECONDS_PER_YEAR = 365.25 * 86400;

# Shards whose login tracking starts late, so a missing login there does not
# prove the account was idle before that date. cluster4 is the old cluster2
# shard; its clustertrack2 and loginlog begin 2019-05-11 and no earlier copy
# survives anywhere.
sub login_history_from {
    my ($class, $clusterid) = @_;
    my $map = $LJ::PURGE_LOGIN_HISTORY_FROM
        || { 4 => Time::Local::timegm(0, 0, 0, 11, 4, 2019) };
    return $map->{$clusterid} || 0;
}

sub immediate_years { $LJ::PURGE_IMMEDIATE_YEARS || 10 }
sub notice_years    { $LJ::PURGE_NOTICE_YEARS    || 2 }

sub is_free_caps {
    my ($class, $caps) = @_;
    return (($caps || 0) & $PROTECTED_CAPS) == 0 ? 1 : 0;
}

# A key that is equal for every spelling of one inbox. Many users give each
# journal its own +tag address; all of them land in the same place, so the
# mailer groups by this key and sends one email per inbox. The key is never
# used as a destination address.
sub mailbox_key {
    my ($class, $email) = @_;
    return undef unless defined $email;
    $email = lc $email;
    $email =~ s/^\s+|\s+$//g;
    my $at = rindex($email, '@');
    return undef if $at < 1 || $at == length($email) - 1;
    my ($local, $domain) = (substr($email, 0, $at), substr($email, $at + 1));
    $local =~ s/\+.*//;
    return undef unless length $local;
    if ($domain eq 'gmail.com' || $domain eq 'googlemail.com') {
        $domain = 'gmail.com';
        $local =~ tr/.//d;
    }
    return "$local\@$domain";
}

# Candidate parking names for $user, in the order to try them. The move-away
# format, ex_<first 9 characters><0-998>, already fills the 15-character
# username limit, so after enough collisions the stem drops a character to
# make room for a 4-digit number rather than growing past the limit.
sub parking_name_candidates {
    my ($class, $user, %opts) = @_;
    my $tries = $opts{tries} || 20;
    my $rand  = $opts{rand}  || sub { int(rand($_[0])) };

    my @names;
    my $stem9 = substr($user, 0, 9);
    push @names, "ex_$stem9" . $rand->(999) for 1 .. $tries;
    my $stem8 = substr($user, 0, 8);
    push @names, "ex_$stem8" . $rand->(10000) for 1 .. $tries;
    return grep { length($_) <= 15 } @names;
}

# First free parking name for $user. $preferred (chosen at export time and
# shown in the notice email) wins while it is still free.
sub pick_parking_name {
    my ($class, $user, %opts) = @_;
    my $taken = $opts{taken} || sub { $class->_username_taken($_[0]) };
    if (my $pref = $opts{preferred}) {
        return $pref if $pref =~ /^ex_\w{1,12}$/ && length($pref) <= 15 && !$taken->($pref);
    }
    foreach my $name ($class->parking_name_candidates($user, %opts)) {
        return $name unless $taken->($name);
    }
    return undef;
}

sub _username_taken {
    my ($class, $name) = @_;
    my $dbh = LJ::get_db_writer() or croak "no db writer";
    return _sel($dbh, "SELECT COUNT(*) FROM user WHERE user=?", $name) ? 1 : 0;
}

# Which tier a candidate falls in, from its gathered signals. Pure, so the
# export, the batch parker and the tests all agree.
#
#   newest          newest activity of any kind (epoch)
#   login_from      epoch where this shard's login history starts (0 = complete)
#   mailable        has a validated, unsuppressed address to notify
#   now             evaluation time (epoch)
#   no_immediate    give 10+ year accounts a notice like everyone else
#
# Returns 'active', 'immediate', 'notice' or 'undeliverable'.
sub classify {
    my ($class, %s) = @_;
    my $now = $s{now} || time();
    my $notice_cut    = $now - $class->notice_years    * $SECONDS_PER_YEAR;
    my $immediate_cut = $now - $class->immediate_years * $SECONDS_PER_YEAR;
    my $newest = $s{newest} || 0;

    return 'active' if $newest >= $notice_cut;

    # A shard that lost its early login history can only prove idleness back
    # to where the history starts, so its accounts get a notice instead.
    my $complete = !$s{login_from} || $s{login_from} <= $immediate_cut;
    return 'immediate' if $newest < $immediate_cut && $complete && !$s{no_immediate};

    return $s{mailable} ? 'notice' : 'undeliverable';
}

# Why $u can never be parked, or undef if nothing excludes it. These are the
# hard exclusions; inactivity is judged separately by classify().
sub exclusion_reason {
    my ($class, $u, %opts) = @_;
    return "no such account" unless $u;
    return "not a personal journal or asylum" unless $u->{journaltype} =~ /^[PC]$/;
    return "not visible (statusvis $u->{statusvis})" unless $u->{statusvis} eq 'V';
    return "no cluster" unless $u->{clusterid};
    # Paid time protects an account from being parked for it, not from its
    # owner choosing to park it; the caps stay with the account either way.
    return "protected caps" unless $opts{voluntary} || $class->is_free_caps($u->{caps});
    return "site account" if $class->_site_account($u);
    return "site mail alias" if $class->_site_alias($u);
    return "holds admin privileges" if $class->_has_privs($u);
    return "already parked" if $class->parked_from($u);
    return undef;
}

# Accounts the site itself relies on, whatever their caps or activity. Many
# are looked up by name (system holds the public S2 layers), so parking one
# would point its name at a placeholder. Names matching
# @LJ::PROTECTED_USERNAMES (ex_, s_, ...) are site-made and are skipped too,
# which also stops a parked journal from being parked a second time.
sub _site_account {
    my ($class, $u) = @_;
    my $name = $u->{user};
    my %never = map { lc($_) => 1 } grep { defined && length }
        qw(system news test lj_core paidmembers premium_users),
        $LJ::FRONTPAGE_JOURNAL, $LJ::ACTIVE_JOURNAL, @LJ::PURGE_NEVER_PARK;
    return 1 if $never{lc $name};
    foreach my $re (@LJ::PROTECTED_USERNAMES) {
        return 1 if $name =~ /$re/;
    }
    return 0;
}

# Parking deletes name@ from email_aliases, so a name that carries a site
# address must stay put: one in %LJ::FIXED_ALIAS, or one whose alias row
# forwards somewhere other than the owner's own address (set by hand with the
# email_alias console command, e.g. payments@ for PayPal notices).
sub _site_alias {
    my ($class, $u) = @_;
    return 1 if exists $LJ::FIXED_ALIAS{ lc $u->{user} };
    my $dbr = _primary();
    return _sel($dbr, "SELECT COUNT(*) FROM email_aliases a LEFT JOIN email e ON e.userid=? " .
                      "WHERE a.alias=? AND (e.email IS NULL OR LOWER(TRIM(a.rcpt)) <> LOWER(TRIM(e.email)))",
                $u->{userid}, "$u->{user}\@$LJ::USER_DOMAIN") ? 1 : 0;
}

sub _has_privs {
    my ($class, $u) = @_;
    my $dbr = _primary();
    return _sel($dbr, "SELECT COUNT(*) FROM priv_map WHERE userid=?", $u->{userid}) ? 1 : 0;
}

# Every read that decides whether an account is idle dies on a database
# error. A failed query must stop the run, never read as "no activity". The
# handles are shared with the rest of the request, so RaiseError is only
# switched on for the one call.
sub _sel {
    my ($dbh, $sql, @bind) = @_;
    local $dbh->{RaiseError} = 1;
    local $dbh->{PrintError} = 0;
    return $dbh->selectrow_array($sql, undef, @bind);
}

sub _selhash {
    my ($dbh, $sql, @bind) = @_;
    local $dbh->{RaiseError} = 1;
    local $dbh->{PrintError} = 0;
    return $dbh->selectrow_hashref($sql, undef, @bind);
}

# The export reads replicas, so a scan of a whole shard doesn't load the
# masters. park() sets $LIVE for its re-check, which then reads the primary
# writer and the user's cluster master, so replica lag can't hide a login that
# just happened.
our $LIVE = 0;
sub _primary {
    my $dbh = $LIVE ? LJ::get_db_writer() : LJ::get_db_reader();
    return $dbh || croak "no primary db handle";
}
sub _cluster {
    my $u = shift;
    my $dbh = $LIVE ? LJ::get_cluster_master($u) : LJ::get_cluster_reader($u);
    return $dbh || croak "no cluster db handle for $u->{user}";
}

# The username $u had before it was parked, or undef if it is not parked.
# Only counts while $u still carries its parking name: an owner who has since
# renamed with a token is no longer parked. In list context also returns the
# placeholder's userid (kept in the [parked] row's payid).
sub parked_from {
    my ($class, $u) = @_;
    my $dbr = _primary();
    my ($from, $to, $token, $holder) = _sel($dbr,
        "SELECT fromuser, touser, token, payid FROM renames WHERE userid=? AND token IN (?,?) " .
        "ORDER BY renid DESC LIMIT 1", $u->{userid}, $TOKEN_PARK, $TOKEN_UNPARK);
    return undef unless $token && $token eq $TOKEN_PARK && $to eq $u->{user};
    return wantarray ? ($from, $holder) : $from;
}

# The parked journal whose old name a placeholder holds, or undef when $u is
# not a placeholder or that journal has since been unparked or renamed.
sub parked_journal {
    my ($class, $u) = @_;
    return undef unless $u->is_expunged && ($u->{name} || '') eq $PLACEHOLDER_NAME;
    my ($jid) = _sel(_primary(),
        "SELECT userid FROM renames WHERE fromuser=? AND token=? AND payid=? " .
        "ORDER BY renid DESC LIMIT 1", $u->{user}, $TOKEN_PARK, $u->{userid});
    my $j = $jid && LJ::load_userid($jid) or return undef;
    my $from = $class->parked_from($j);
    return defined $from && $from eq $u->{user} ? $j : undef;
}

sub _datetime_epoch {
    my $dt = shift;
    return 0 unless $dt && $dt =~ /^(\d{4})-(\d\d)-(\d\d)[ T](\d\d):(\d\d):(\d\d)/;
    return 0 if $1 == 0;
    return eval { Time::Local::timegm($6, $5, $4, $3, $2 - 1, $1) } || 0;
}

# Every activity signal for one account, as epochs (0 = none). For an asylum
# the maintainers' own signals are folded in, since an asylum has no login of
# its own and any maintainer can keep it.
sub signals {
    my ($class, $u, %opts) = @_;
    my $now = $opts{now} || time();
    my %s;

    my $dbr = _primary();
    my ($tc, $tu) = _sel($dbr,
        "SELECT timecreate, timeupdate FROM userusage WHERE userid=?", $u->{userid});
    $s{created}    = _datetime_epoch($tc);
    $s{last_entry} = _datetime_epoch($tu);

    my $dbcr = _cluster($u);
    $s{last_active} = _sel($dbcr,
        "SELECT timeactive FROM clustertrack2 WHERE userid=?", $u->{userid}) || 0;
    $s{last_comment_received} = _datetime_epoch(_sel($dbcr,
        "SELECT MAX(datepost) FROM talk2 WHERE journalid=?", $u->{userid}));
    # session renewals never touch clustertrack2, so a reader who stays logged
    # in only shows up as a live session
    $s{live_session} = _sel($dbcr,
        "SELECT COUNT(*) FROM sessions WHERE userid=? AND timeexpire > ?",
        $u->{userid}, $now) ? $now : 0;

    $s{keyring} = $class->_keyring_active($u, now => $now);

    $s{login_from} = $class->login_history_from($u->{clusterid});

    # A maintainer whose login history is incomplete makes the asylum's
    # history incomplete too, or an asylum on a full-history shard could be
    # judged idle on a maintainer's missing logins.
    if ($u->{journaltype} eq 'C') {
        my $newest_maint = 0;
        foreach my $m ($class->_maintainers($u)) {
            next unless $m->{clusterid};
            my $ms = $class->signals($m, now => $now);
            $newest_maint = $ms->{newest} if $ms->{newest} > $newest_maint;
            $s{login_from} = $ms->{login_from} if $ms->{login_from} > $s{login_from};
        }
        $s{maintainers} = $newest_maint;
    }

    my $newest = 0;
    foreach (qw(created last_entry last_active last_comment_received live_session keyring maintainers)) {
        $newest = $s{$_} if ($s{$_} || 0) > $newest;
    }
    $s{newest} = $newest;
    return \%s;
}

# Maintainers as user objects, loaded fresh. A failed lookup dies rather
# than reading as "no maintainers".
sub _maintainers {
    my ($class, $u) = @_;
    my $maint = LJ::load_rel_user($u, 'A');
    croak "maintainer lookup failed for $u->{user}" unless ref $maint eq 'ARRAY';
    return () unless @$maint;
    my $mu = LJ::load_userids(@$maint);
    return grep { $_ } map { LJ::load_userid($_->{userid}, "force") } grep { $_ } values %$mu;
}

# Newest keyring activity for the keyring this journal is linked to. Signing
# in to a keyring counts for every journal on it, even ones the owner never
# switches into, because the owner can see and keep them all from there.
sub _keyring_active {
    my ($class, $u, %opts) = @_;
    return 0 unless $LJ::MASTER_ACCOUNTS;
    my $now = $opts{now} || time();
    my $dbh = (LJ::get_dbh("masteracct") or croak "no masteracct db");
    my ($masterid, $linked) = _sel($dbh,
        "SELECT masterid, timeactive FROM master_link WHERE userid=? AND status='A'",
        $u->{userid});
    return 0 unless $masterid;
    my ($last_signin, $live) = _sel($dbh,
        "SELECT MAX(timecreate), MAX(timeexpire) FROM master_session WHERE masterid=?",
        $masterid);
    my $newest = $linked || 0;
    $newest = $last_signin if ($last_signin || 0) > $newest;
    $newest = $now if ($live || 0) > $now;
    return $newest;
}

# Validated addresses that a notice could go to: the account's own, or for an
# asylum, its maintainers'. Suppressed addresses are left out. Returns a list
# of { userid, email, mailbox } for status-A addresses only.
sub notice_addresses {
    my ($class, $u) = @_;
    my @people = ($u);
    if ($u->{journaltype} eq 'C') {
        @people = grep { $_->{statusvis} eq 'V' } $class->_maintainers($u);
    }

    my @out;
    foreach my $p (@people) {
        next unless $p->{status} eq 'A';
        my $email = $p->email_raw or next;
        my $key = $class->mailbox_key($email) or next;
        next if $class->unmailable_domain($key);
        next if $class->_suppressed($email);
        push @out, { userid => $p->{userid}, email => $email, mailbox => $key };
    }
    return @out;
}

# Same test the mailer applies, so an address it would silently drop never
# counts as notified.
sub _suppressed {
    my ($class, $email) = @_;
    require LJ::Mail::Suppression;
    my $dbr = _primary();
    my $row = _selhash($dbr,
        "SELECT reason, hits, defer_until, expires_at FROM email_suppression WHERE address=?",
        lc $email);
    my ($state) = LJ::Mail::Suppression::state_from_row($row);
    return 1 if $state eq 'drop';
    return 1 if @{ LJ::Mail::Suppression::inbox_drop_rows($dbr, $email) };
    return exists $class->_bounced_keys->{ $class->mailbox_key($email) // '' } ? 1 : 0;
}

# Domains whose inboxes are not worth a notice: retired providers that
# hard-bounce nearly everything, and public throwaway inboxes anyone can read.
# An account whose only address is on one of these is parked as undeliverable.
# The defaults came from a DNS check of every queued notice domain: no mail
# server (null MX, no such domain, DNS failing) or no MX and only a parked
# web page behind the A record.
our @UNMAILABLE_DOMAINS = qw(
    yahoo.cn fairwells.com indefinitely.org mail.usf.edu privacyharbor.com
    uiu.us charlottelydia.com inspiringpoems.net vexinginsanity.org misplacedmuse.org
    zaphias.net sunday-train.org 7u7rdldlbvcnklclnpx.tk amaryl2mg.com buysell.pl
    carlightshop.com cash4nothing.de changeling.verschijnsel.com chaosbloomstudio.com citizenjournalnews.com
    cloudt12server01.com desapalooza.com ecocap.cf evocativefics.net feedbackinteractif.com
    footscooterchina.com ggapothecary.com hiddenparloratx.com internet-v-kaluge.ru ivanjohansson.com
    joedanger.net liquidation-specialists.com loadingya.com lostlegacygame.com merliaz.xyz
    millennialmap.com mister-tvister.su mlq6wylqe3.ga mp-j.gq my.uri.edu
    never-wake-up.net nicheconquest.com piratemonkeys.net planetmoz.com platinumpussycat.com
    refugeeblues.com roledex.com seniorxdating.com skinsolutionsstore.info spywtarpa.ga
    tokyobar.org vstartup4q.com zensenbutai.com zf4r34ie.com rpgs.fslife.co.uk
    awdrt.org couponx.ru frenchboys.net ledspecialties.com mailmetrash.com
    rhyta.com sailormoon.com cuoly.com wemel.site 8xf.net
    acmta.com amserve.com ashotmail.com beyondtherift.com dhrelva.terragenaonline.net
    duchessalchemy.com edmondpt.com go8.com.au gratitudestudios.com hughes.net
    jungletorch.com kuririnmail.com moodpoison.com msamandarush.com nokiamail.com
    operamail.com pakistancriminalrecords.com skiff.com tingn.com tisdalesource.com
    tmo.blackberry.net vzw.blackberry.net watrf.com winecoolerhq.com
);
sub unmailable_domain {
    my ($class, $email) = @_;
    my ($domain) = lc($email // '') =~ /\@([^\@]+)$/ or return 0;
    my @list = @LJ::PURGE_UNMAILABLE_DOMAINS ? @LJ::PURGE_UNMAILABLE_DOMAINS : @UNMAILABLE_DOMAINS;
    return (grep { lc($_) eq $domain } @list) ? 1 : 0;
}

# Hard bounces by inbox: mailbox key => newest bounce time. The suppression
# list holds the exact address that bounced, but one inbox has many
# spellings (+tags, Gmail dots), and a bounce on any of them means the inbox
# is dead for all. The table is small, so it is read whole and kept for a
# minute; a long send run still sees bounces that arrive while it runs.
our $BOUNCED_KEYS_TTL = 60;
my ($bounced_keys, $bounced_keys_at);
sub _bounced_keys {
    my ($class) = @_;
    return $bounced_keys if $bounced_keys && time() - $bounced_keys_at < $BOUNCED_KEYS_TTL;
    my $dbh = _primary();
    local $dbh->{RaiseError} = 1;
    local $dbh->{PrintError} = 0;
    my $rows = $dbh->selectall_arrayref(
        "SELECT s.address, s.added_at FROM email_suppression s WHERE $LJ::Purge::HARD_BOUNCE_SQL " .
        "AND (s.expires_at IS NULL OR s.expires_at = 0 OR s.expires_at >= UNIX_TIMESTAMP())");
    my %k;
    foreach my $r (@$rows) {
        my $key = $class->mailbox_key($r->[0]) or next;
        $k{$key} = $r->[1] if !defined $k{$key} || $r->[1] > $k{$key};
    }
    ($bounced_keys, $bounced_keys_at) = (\%k, time());
    return $bounced_keys;
}
sub _forget_bounced_keys { undef $bounced_keys }

# --- dead rename redirects --------------------------------------------------

# Where redirect $userid points, read straight from the global userprop
# table (renamedto is an indexed prop). Through _sel, so a failed read dies
# instead of looking like "no target".
sub _redirect_target {
    my ($class, $userid) = @_;
    return _sel(_primary(),
        "SELECT up.value FROM userprop up JOIN userproplist l ON l.upropid=up.upropid " .
        "WHERE l.name='renamedto' AND up.userid=?", $userid);
}

sub _user_by_name {
    my ($class, $name) = @_;
    my $canon = LJ::canonical_username($name);
    return undef unless defined $canon && length $canon;
    return _selhash(_primary(),
        "SELECT userid, user, statusvis, clusterid, name FROM user WHERE user=?", $canon);
}

# Days a journal stays parked before the old usernames that redirect to it
# are freed as well. Until then a restore brings them back with the journal;
# after that they go the way of the journal's own name. 0 keeps them for good.
sub parked_redirect_days {
    return defined $LJ::PURGE_FREE_PARKED_REDIRECT_DAYS ? $LJ::PURGE_FREE_PARKED_REDIRECT_DAYS : 14;
}

# When the journal $userid, now named $name, was parked (epoch), or undef if
# it isn't parked under that name.
sub _parked_at {
    my ($class, $userid, $name) = @_;
    my ($token, $to, $when) = _sel(_primary(),
        "SELECT token, touser, UNIX_TIMESTAMP(rendate) FROM renames WHERE userid=? " .
        "AND token IN (?,?) ORDER BY renid DESC LIMIT 1", $userid, $TOKEN_PARK, $TOKEN_UNPARK);
    return undef unless $token && $token eq $TOKEN_PARK && lc($to) eq lc($name);
    return $when || 0;
}

# Why the rename redirect $u (statusvis R) should give up its username, or
# undef if it should stay or can't be judged. Follows chains of redirects. A
# redirect goes when the journal at the end is purged (statusvis X), doesn't
# exist, or has been parked for parked_redirect_days(). Left alone: a deleted
# (D) target, since its owner can still undelete it; a redirect with no
# target recorded; a loop; and a target that is a parking placeholder
# (park() repoints forwards, so that would mean something went wrong and
# wants a look). Any read failure dies. Options: now (epoch, for tests).
sub dead_redirect_reason {
    my ($class, $u, %opts) = @_;
    return undef unless $u && $u->{statusvis} eq 'R';
    my $days = $class->parked_redirect_days;
    my $now = $opts{now} || time();
    my %seen;
    my $cur = $u;
    for (1 .. 10) {
        return undef if $seen{ $cur->{userid} }++;
        my $dest = $class->_redirect_target($cur->{userid});
        return undef unless defined $dest && length $dest;
        my $du = $class->_user_by_name($dest);
        return "target '$dest' does not exist" unless $du;
        if ($du->{statusvis} eq 'X') {
            return undef if ($du->{name} || '') eq $PLACEHOLDER_NAME;
            return "target '$dest' was purged";
        }
        if ($du->{statusvis} ne 'R') {
            return undef if $du->{statusvis} eq 'D' || $days <= 0;
            my $at = $class->_parked_at($du->{userid}, $du->{user});
            return undef unless defined $at && $now - $at >= $days * 86400;
            return sprintf("target '%s' parked %d days ago", $dest, ($now - $at) / 86400);
        }
        $cur = $du;
    }
    return undef;
}

# Turns a dead redirect (see dead_redirect_reason) into a purged username: statusvis X on cluster 0,
# the same state as a parking placeholder, so signup refuses it, a rename
# token claims it, and the wipe of purged accounts (which only takes rows
# that still have a cluster) leaves it alone. The redirect had no content of
# its own. Its old target goes in a [deadfwd] renames row. Returns 1, or 0
# with errref set.
sub free_dead_redirect {
    my ($class, $u, %opts) = @_;
    my $errref = $opts{errref};
    my $fail = sub { $$errref = $_[0] if ref $errref; return 0; };

    local $LIVE = 1;
    my $dbh = LJ::get_db_writer() or return $fail->("database unavailable");
    my $row = _selhash($dbh, "SELECT userid, user, statusvis FROM user WHERE userid=?", $u->{userid})
        or return $fail->("account vanished");
    my $why = $class->dead_redirect_reason($row, now => $opts{now})
        or return $fail->("not a dead redirect");
    return 1 if $opts{dry_run};

    my $dest = $class->_redirect_target($row->{userid});

    # The update re-asserts that it's still a redirect, so a change since the
    # check leaves it alone.
    my $n = $dbh->do("UPDATE user SET statusvis='X', statusvisdate=NOW(), journaltype='P', clusterid=0 " .
                     "WHERE userid=? AND user=? AND statusvis='R'", undef, $row->{userid}, $row->{user});
    return $fail->("update failed: " . $dbh->errstr) if $dbh->err;
    return $fail->("'$row->{user}' changed; left alone") unless $n && $n == 1;

    my @warn;
    $dbh->do("DELETE up FROM userprop up JOIN userproplist l ON l.upropid=up.upropid " .
             "WHERE l.name='renamedto' AND up.userid=?", undef, $row->{userid});
    push @warn, "renamedto not cleared" if $dbh->err;
    $dbh->do("DELETE FROM email_aliases WHERE alias=?", undef, "$row->{user}\@$LJ::USER_DOMAIN");
    push @warn, "alias not removed" if $dbh->err;
    $dbh->do("INSERT INTO renames (token, payid, userid, fromuser, touser, rendate) " .
             "VALUES (?,0,?,?,?,NOW())", undef, $TOKEN_DEADFWD, $row->{userid}, $row->{user},
             defined $dest ? $dest : '');
    push @warn, "renames row not written" if $dbh->err;
    LJ::statushistory_add($row->{userid}, $opts{remote}, "purge_deadfwd",
                          "Freed dead redirect '$row->{user}': $why");
    LJ::memcache_kill($row->{userid}, "userid");
    LJ::MemCache::delete("uidof:$row->{user}");
    $class->_list_freed($dbh, $row->{userid}, $row->{user});
    $class->_fire_freed($row->{userid});
    $$errref = join("; ", @warn) if @warn && ref $errref;
    return 1;
}

# Frees every redirect that dead_redirect_reason() lets go. Options: commit
# (without it only reports), limit (stop after this many), rate (frees per
# second), log (sub taking one line). Returns a hash of counts.
sub free_dead_redirects {
    my ($class, %opts) = @_;
    my $log = $opts{log} || sub { print "$_[0]\n" };
    my $rate = defined $opts{rate} ? $opts{rate} : 20;
    my $dbr = LJ::get_db_reader() or die "no db reader\n";
    my $ids = $dbr->selectcol_arrayref("SELECT userid FROM user WHERE statusvis='R' ORDER BY userid");
    die "query failed: " . $dbr->errstr . "\n" if $dbr->err;

    my %count = (checked => scalar @$ids);
    foreach my $id (@$ids) {
        LJ::start_request();
        my $u = LJ::load_userid($id, "force") or next;
        my $why = $class->dead_redirect_reason($u);
        unless ($why) {
            $count{kept}++;
            next;
        }
        my $err;
        if ($class->free_dead_redirect($u, dry_run => !$opts{commit}, errref => \$err)) {
            $log->(($opts{commit} ? "freed" : "would free") . " $u->{user}: $why");
            $count{ $opts{commit} ? 'freed' : 'would free' }++;
            $count{done}++;
        } else {
            $log->("left $u->{user}: $err");
            $count{left}++;
        }
        last if $opts{limit} && $count{done} && $count{done} >= $opts{limit};
        select(undef, undef, undef, 1 / $rate) if $opts{commit} && $rate > 0;
    }
    delete $count{done};
    return %count;
}

# --- notices ---------------------------------------------------------------

# Subject and body of the notice for one inbox. $journals are
# { user, parkname, journaltype }; $date is the parking date as shown to the
# reader. Plain text: it is the most reliable format for addresses that
# haven't been read in years.
sub notice_email {
    my ($class, %a) = @_;
    my @j = @{ $a{journals} };
    my $date = $a{date};
    my $site = $LJ::SITENAMESHORT || 'InsaneJournal';
    my $root = $LJ::SITEROOT || 'https://www.insanejournal.com';

    my $label = sub { $_[0]{journaltype} eq 'C' ? "asylum $_[0]{user}" : "journal $_[0]{user}" };
    my ($subject, $intro, $list, $keep);
    if (@j == 1) {
        $subject = "Your $site username $j[0]{user} will be freed on $date";
        $intro = "Your $site " . $label->($j[0]) . " hasn't been used in over two years.";
        $list = "On $date, unless it's used before then, we'll rename $j[0]{user} to " .
                "$j[0]{parkname}.";
        $keep = $j[0]{journaltype} eq 'C'
            ? "To keep the asylum and its username, any maintainer just needs to log in before $date:"
            : "To keep your journal and username, just log in before $date:";
    } else {
        $subject = "Your $site usernames will be freed on $date";
        $intro = "These $site journals and asylums connected to this email address " .
                 "haven't been used in over two years:";
        $list = join("\n", map { "  " . $_->{user} . "  ->  " . $_->{parkname} } @j) .
                "\n\nOn $date, unless they're used before then, we'll rename each one " .
                "to the name shown.";
        $keep = "To keep them, just log in to each one before $date (for an asylum, " .
                "any maintainer logging in is enough):";
    }

    my $body = <<"EOT";
Hi,

$intro To free up usernames for new members, we're parking inactive free journals.

$list

Nothing will be deleted. Entries, comments, userpics and friends stay with each journal, and it stays visible under its new name. The old username will then be available to other members.

$keep
$root/login.bml

If you forgot your password, you can reset it here:
$root/lostinfo.bml

If you don't need the name anymore, you don't have to do anything. You can still log in later under the new name.

Thanks for being part of $site.

The $site team
EOT
    return ($subject, $body);
}

# The suppression rows that mean "this address is gone": permanent bounces
# reported back by SES after delivery was attempted. Rows the mail worker
# writes for an API rejection (bounce_type SES-*, SMTP-*) are left out: the
# message never left, so they say nothing about the address.
our $HARD_BOUNCE_SQL = "s.reason='bounce_permanent' AND s.source='ses' AND s.bounce_type LIKE 'Permanent/%'";

# Addresses this account is noticed at, whatever their state now: its own,
# or for an asylum each visible maintainer's. Validation isn't required here
# because a hard bounce itself marks the address unvalidated.
sub _mailed_addresses {
    my ($class, $u) = @_;
    my @people = $u->{journaltype} eq 'C'
        ? grep { $_->{statusvis} eq 'V' } $class->_maintainers($u) : ($u);
    my %seen;
    return grep { !$seen{$_}++ } map { lc $_ } grep { $_ } map { $_->email_raw } @people;
}

# True if every address this account was noticed at has hard-bounced since
# $since. For an asylum one working maintainer is enough to keep the notice
# standing. Complaints don't count: a complaint is a delivered message.
sub bounced_since {
    my ($class, $u, $since) = @_;
    my @addrs = $class->_mailed_addresses($u) or return 0;
    my $dbr = _primary();
    my $keys = $class->_bounced_keys;
    foreach my $a (@addrs) {
        my $t = $keys->{ $class->mailbox_key($a) // '' };
        next if defined $t && $t >= ($since || 0);
        return 0 unless _sel($dbr,
            "SELECT COUNT(*) FROM email_suppression s WHERE s.address=? AND $HARD_BOUNCE_SQL " .
            "AND s.added_at >= ?", $a, $since || 0);
    }
    return 1;
}

# True if the account can't be mailed only because its address complained,
# soft-bounced repeatedly, or was suppressed by hand. Such an account still
# had its notice period honoured, so it is never parked early for it.
sub complaint_hold {
    my ($class, $u) = @_;
    my @addrs = $class->_mailed_addresses($u) or return 0;
    my $dbr = _primary();
    require LJ::Mail::Suppression;
    foreach my $a (@addrs) {
        return 1 if _sel($dbr,
            "SELECT COUNT(*) FROM email_suppression WHERE address=? " .
            "AND reason IN ('complaint','bounce_transient','manual')", $a);
        return 1 if grep { $_->{reason} ne 'bounce_permanent' }
            @{ LJ::Mail::Suppression::inbox_drop_rows($dbr, $a) };
    }
    return 0;
}

# Inboxes noticed between $since and $until and how many of them have since
# hard-bounced or complained, as (noticed, bounced, complained), counted per
# inbox since one email goes to each. Only personal journals are counted: an
# asylum is mailed at its maintainers' addresses, which this table doesn't
# record.
sub notice_rates {
    my ($class, $since, $until) = @_;
    $until ||= time() + 1;
    my $dbh = LJ::get_db_writer() or croak "no db writer";
    my ($noticed, $bounced, $complained) = _sel($dbh,
        "SELECT COUNT(DISTINCT pc.mailbox), " .
        "COUNT(DISTINCT IF($HARD_BOUNCE_SQL, pc.mailbox, NULL)), " .
        "COUNT(DISTINCT IF(s.reason='complaint', pc.mailbox, NULL)) " .
        "FROM purge_candidate pc JOIN user u ON u.userid=pc.userid AND u.journaltype='P' " .
        "JOIN email e ON e.userid=pc.userid " .
        "LEFT JOIN email_suppression s ON s.address=LOWER(e.email) AND s.added_at >= pc.time_noticed " .
        "WHERE pc.state IN ('noticed','bounced','parked','kept') " .
        "AND pc.time_noticed >= ? AND pc.time_noticed < ?", $since, $until);
    return ($noticed || 0, $bounced || 0, $complained || 0);
}

# Live re-check used by park(): the account must still be excluded by nothing
# and still fall in a tier that may be parked now. $allow lists the tiers the
# caller is acting on ('immediate', 'undeliverable', 'notice' after its 30
# days); $no_immediate is classify()'s. Returns (tier, signals) or (undef, reason).
sub recheck {
    my ($class, $u, %opts) = @_;
    local $LIVE = 1;
    if (my $why = $class->exclusion_reason($u, voluntary => $opts{voluntary})) {
        return (undef, $why);
    }
    if ($opts{voluntary}) {
        # Each park frees the name and tells everyone watching for it, so an
        # owner flipping a journal back and forth would spam those watchers.
        my $recent = _sel(_primary(),
            "SELECT COUNT(*) FROM renames WHERE userid=? AND token IN (?,?) " .
            "AND rendate > NOW() - INTERVAL ? DAY",
            $u->{userid}, $TOKEN_PARK, $TOKEN_UNPARK, $SELF_PARK_COOLDOWN_DAYS);
        return (undef, "parked or restored in the last $SELF_PARK_COOLDOWN_DAYS days") if $recent;
        return ('self', {});
    }
    my $s = $class->signals($u, now => $opts{now});
    my $mailable = $class->notice_addresses($u) ? 1 : 0;
    my $tier = $class->classify(%$s, mailable => $mailable, now => $opts{now},
                                no_immediate => $opts{no_immediate});
    my %allow = map { $_ => 1 } @{ $opts{allow} || [] };
    return (undef, "tier is '$tier'") unless $allow{$tier};
    return ($tier, $s);
}

# One park or unpark per account at a time, across processes, so two batch
# runs can't both pass the re-check for the same account.
sub _lock {
    my ($class, $dbh, $userid) = @_;
    return $dbh->selectrow_array("SELECT GET_LOCK(?, 0)", undef, "purge_park:$userid") ? 1 : 0;
}
sub _unlock {
    my ($class, $dbh, $userid) = @_;
    $dbh->selectrow_array("SELECT RELEASE_LOCK(?)", undef, "purge_park:$userid");
}

# Parks $u. Options:
#   allow     tiers that may be parked by this call (see recheck)
#   no_immediate  see classify
#   batch     batch id, for the audit trail
#   preferred parking name chosen at export time
#   remote    acting user (admin or owner) for statushistory, or undef for a script
#   dry_run   check and choose a name, change nothing
#   voluntary the owner asked for it: no idleness test and paid accounts may
#             park, but site accounts and privilege holders still can't, and
#             an account parked or restored recently waits out the cooldown
#   errref    scalar ref for a failure reason
# Returns the parking name on success, undef on failure.
#
# The tables involved may not be transactional, so each step that can fail
# undoes the ones before it. A failure that can't be undone says so in the
# error, starting "MANUAL FIX".
sub park {
    my ($class, $u, %opts) = @_;
    my $errref = $opts{errref};
    my $fail = sub { $$errref = $_[0] if ref $errref; return undef; };

    my $dbh = LJ::get_db_writer() or return $fail->("database unavailable");
    $class->_lock($dbh, $u->{userid})
        or return $fail->("'$u->{user}' is being parked or restored by another process");
    my $ret = eval { $class->_park_locked($dbh, $u, $fail, %opts) };
    my $died = $@;
    $class->_unlock($dbh, $u->{userid});
    return $fail->("error: $died") if $died;
    return $ret;
}

sub _park_locked {
    my ($class, $dbh, $u, $fail, %opts) = @_;

    # reload so the checks see the row as it is now, not as the batch saw it
    $u = LJ::load_userid($u->{userid}, "force") or return $fail->("not parked: account vanished");

    my ($tier, $why) = $class->recheck($u, allow => $opts{allow}, now => $opts{now},
                                       no_immediate => $opts{no_immediate},
                                       voluntary => $opts{voluntary});
    return $fail->("not parked: $why") unless $tier;

    my $old = $u->{user};
    my $park = $class->pick_parking_name($old, preferred => $opts{preferred})
        or return $fail->("error: no free parking name for '$old'");
    return $park if $opts{dry_run};

    # Forwards into this account are found by renames.touser = current name,
    # so they have to be collected before the rename.
    my @forwards = $u->rename_links_in;

    # The [parked] row goes in first: if it can't be written nothing else
    # happens, and parked_from() ignores it until the rename lands.
    $dbh->do("INSERT INTO renames (token, payid, userid, fromuser, touser, rendate) " .
             "VALUES (?,0,?,?,?,NOW())", undef, $TOKEN_PARK, $u->{userid}, $old, $park)
        or return $fail->("audit row failed: " . $dbh->errstr);
    my $renid = $dbh->{mysql_insertid};
    my $drop_audit = sub { $dbh->do("DELETE FROM renames WHERE renid=?", undef, $renid) };

    # The update itself re-asserts visible and free, so caps granted after
    # the re-check still stop it.
    my $err;
    my @guard = $opts{voluntary}
        ? (user_where => "statusvis='V'")
        : (user_where => "statusvis='V' AND (caps & ?) = 0", user_where_args => [ $PROTECTED_CAPS ]);
    unless ($u->rename_username($park, errref => \$err, @guard)) {
        $drop_audit->();
        # The guarded update matched nothing: the account was renamed, paid
        # for or hidden after the re-check. That is a decision, not an error.
        return $fail->($err =~ /changed since it was loaded/ ? "not parked: $err"
                                                              : "rename failed: $err");
    }

    my $holder = $class->_create_placeholder($old, $u->{journaltype}, \$err);
    unless ($holder) {
        # The old name is free right now and open to signup. Put it back.
        my $pu = LJ::load_userid($u->{userid}, "force");
        my $err2;
        if ($pu && $pu->rename_username($old, errref => \$err2)) {
            $drop_audit->();
            return $fail->("placeholder failed: $err; rename reverted");
        }
        return $fail->("MANUAL FIX: placeholder for '$old' failed ($err) and renaming " .
                       "'$park' back failed (" . ($err2 || 'reload failed') . ")");
    }
    $dbh->do("UPDATE renames SET payid=? WHERE renid=?", undef, $holder, $renid);
    $class->_list_freed($dbh, $holder, $old);

    # Left alone, a forward would follow the old name to whoever buys it.
    foreach my $fname (@forwards) {
        my $fu = LJ::load_user($fname) or next;
        LJ::set_userprop($fu, "renamedto", $park);
        $dbh->do("INSERT INTO renames (token, payid, userid, fromuser, touser, rendate) " .
                 "VALUES (?,0,?,?,?,NOW())", undef, $TOKEN_FWD, $fu->{userid}, $fname, $park);
    }

    # oldname@ must not deliver to the parked owner once someone else holds it
    $dbh->do("DELETE FROM email_aliases WHERE alias=?", undef, "$old\@$LJ::USER_DOMAIN");

    LJ::statushistory_add($u->{userid}, $opts{remote}, "purge_park",
                          "Parked '$old' as '$park' (tier $tier" .
                          (defined $opts{batch} ? ", batch $opts{batch}" : "") . ")");

    $dbh->do("UPDATE purge_candidate SET state='parked', parkname=?, time_resolved=UNIX_TIMESTAMP() " .
             "WHERE userid=?", undef, $park, $u->{userid});

    # People tracking this journal for its name being freed are told now.
    $class->_fire_freed($u->{userid}, $holder);

    return $park;
}

# Puts a freed name on the purged usernames list, newest first. The list only
# shows names whose holder is still purged under that name, so a claimed or
# restored name drops off it by itself. A failure here never undoes the park.
sub _list_freed {
    my ($class, $dbh, $userid, $name) = @_;
    $dbh->do("REPLACE INTO expunged_users (userid, user, expunge_time) VALUES (?,?,UNIX_TIMESTAMP())",
             undef, $userid, $name);
    warn "purged usernames list not updated for '$name': " . $dbh->errstr if $dbh->err;
}

# Notifies subscribers that the name once held by $userid is free. A failure
# here never undoes the park.
sub _fire_freed {
    my ($class, $userid, $holder) = @_;
    eval {
        require LJ::Event::UserExpunged;
        my $u = LJ::load_userid($userid, "force") or return;
        LJ::Event::UserExpunged->new($u, $holder)->fire;
    };
    warn "UserExpunged event for $userid not fired: $@" if $@;
}

# Creates the purged row that holds $name. Returns its userid, or 0 with
# errref set; a half-made row is removed again.
sub _create_placeholder {
    my ($class, $name, $journaltype, $errref) = @_;
    my $dbh = LJ::get_db_writer() or do { $$errref = "no db writer"; return 0 };
    my $id;
    my $ok = eval {
        $dbh->do("INSERT INTO user (user, clusterid, dversion, caps, journaltype, " .
                 "statusvis, statusvisdate, status, name) VALUES (?, 0, ?, 0, ?, 'X', NOW(), 'N', ?)",
                 undef, $name, $LJ::MAX_DVERSION, $journaltype, $PLACEHOLDER_NAME)
            or die "user insert: " . $dbh->errstr . "\n";
        $id = $dbh->{'mysql_insertid'} or die "user insert returned no insertid\n";
        $dbh->do("INSERT INTO useridmap (userid, user) VALUES (?, ?)", undef, $id, $name)
            or die "useridmap insert: " . $dbh->errstr . "\n";
        $dbh->do("INSERT INTO userusage (userid, timecreate) VALUES (?, NOW())", undef, $id)
            or die "userusage insert: " . $dbh->errstr . "\n";
        1;
    };
    unless ($ok) {
        $$errref = $@ || 'unknown error';
        $class->_delete_placeholder($dbh, $id, $name) if $id;
        return 0;
    }
    LJ::MemCache::delete("uidof:$name");
    return $id;
}

# Removes placeholder $id holding $name. Matching on the marker as well as
# the id means a placeholder that a token holder has since claimed (and so
# renamed) is left untouched. Returns true if the row was removed.
sub _delete_placeholder {
    my ($class, $dbh, $id, $name) = @_;
    my $gone = $dbh->do("DELETE FROM user WHERE userid=? AND user=? AND statusvis='X' " .
                        "AND clusterid=0 AND name=?", undef, $id, $name, $PLACEHOLDER_NAME);
    return 0 unless $gone && $gone > 0;
    $dbh->do("DELETE FROM useridmap WHERE userid=?", undef, $id);
    $dbh->do("DELETE FROM userusage WHERE userid=?", undef, $id);
    $dbh->do("DELETE FROM expunged_users WHERE userid=?", undef, $id);
    LJ::MemCache::delete("uidof:$name");
    return 1;
}

# Reverses park() while the old name is still held by its own placeholder.
# Once a rename token has claimed the name it belongs to the buyer and this
# refuses. Returns the restored username, or undef with errref set.
sub unpark {
    my ($class, $u, %opts) = @_;
    my $errref = $opts{errref};
    my $fail = sub { $$errref = $_[0] if ref $errref; return undef; };

    my $dbh = LJ::get_db_writer() or return $fail->("database unavailable");
    $class->_lock($dbh, $u->{userid})
        or return $fail->("'$u->{user}' is being parked or restored by another process");
    my $ret = eval { $class->_unpark_locked($dbh, $u, $fail, %opts) };
    my $died = $@;
    $class->_unlock($dbh, $u->{userid});
    return $fail->("error: $died") if $died;
    return $ret;
}

sub _unpark_locked {
    my ($class, $dbh, $u, $fail, %opts) = @_;
    local $LIVE = 1;

    $u = LJ::load_userid($u->{userid}, "force") or return $fail->("account vanished");
    my ($old, $holderid) = $class->parked_from($u);
    return $fail->("'$u->{user}' is not a parked journal") unless $old;
    my $park = $u->{user};

    # A token rename since the parking means the owner has moved on, even if
    # they renamed back to the parking name; undoing would take their choice
    # of name away. Token renames carry a real token; ours are bracketed.
    my $renamed = _sel($dbh,
        "SELECT COUNT(*) FROM renames WHERE userid=? AND token NOT LIKE '[%' AND renid > " .
        "(SELECT MAX(renid) FROM renames WHERE userid=? AND token=?)",
        $u->{userid}, $u->{userid}, $TOKEN_PARK);
    return $fail->("'$park' has been renamed with a token since it was parked; not undone")
        if $renamed;

    my $holder = $dbh->selectrow_hashref(
        "SELECT userid, statusvis, clusterid, name FROM user WHERE user=?", undef, $old);
    # The placeholder must be the one this parking made: if a buyer claimed
    # the name and was later parked in turn, the name now has a placeholder
    # of the buyer's, which is not ours to remove.
    return $fail->("'$old' has been claimed by another account")
        unless $holder && $holder->{statusvis} eq 'X' && !$holder->{clusterid}
            && $holder->{name} eq $PLACEHOLDER_NAME
            && (!$holderid || $holder->{userid} == $holderid);
    return $fail->("dry run: would restore '$old'") if $opts{dry_run};

    $class->_delete_placeholder($dbh, $holder->{userid}, $old)
        or return $fail->("'$old' changed while restoring; nothing done");

    my $err;
    unless ($u->rename_username($old, errref => \$err)) {
        my $err2;
        my $again = $class->_create_placeholder($old, $u->{journaltype}, \$err2);
        $dbh->do("UPDATE renames SET payid=? WHERE userid=? AND token=? AND touser=?",
                 undef, $again, $u->{userid}, $TOKEN_PARK, $park) if $again;
        return $fail->($again ? "rename back failed: $err; still parked"
                              : "MANUAL FIX: rename back to '$old' failed ($err) and its " .
                                "placeholder could not be recreated ($err2)");
    }

    # forwards that park() repointed come back to the restored name
    my $fwd = $dbh->selectcol_arrayref(
        "SELECT fromuser FROM renames WHERE token=? AND touser=?", undef, $TOKEN_FWD, $park) || [];
    foreach my $fname (@$fwd) {
        my $fu = LJ::load_user($fname) or next;
        LJ::load_user_props($fu, "renamedto");
        next unless $fu->{statusvis} eq 'R' && lc($fu->{renamedto} || '') eq lc $park;
        LJ::set_userprop($fu, "renamedto", $old);
    }

    $dbh->do("INSERT INTO renames (token, payid, userid, fromuser, touser, rendate) " .
             "VALUES (?,0,?,?,?,NOW())", undef, $TOKEN_UNPARK, $u->{userid}, $park, $old);
    LJ::statushistory_add($u->{userid}, $opts{remote}, "purge_unpark",
                          "Restored '$old' from parking name '$park'");
    $dbh->do("UPDATE purge_candidate SET state='undone', time_resolved=UNIX_TIMESTAMP() " .
             "WHERE userid=?", undef, $u->{userid});
    return $old;
}

1;
