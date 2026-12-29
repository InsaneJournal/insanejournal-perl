package LJ::MasterAccount::Throttle;
use strict;

# Failed-authentication throttling for keyring logins.
#
# A master has no cluster, so it inherits none of the loginstall machinery that
# throttles journal logins -- LJ::login_ip_banned needs an LJ::User with a
# cluster reader and a caps row, and a master has none of those. This is the
# durable replacement, and durable matters: memcached counters vanish on the
# monthly ElastiCache maintenance, which is a standing invitation to whoever is
# guessing.
#
# The ladder deliberately narrows before it widens. Locking on the
# (master, IP) pair costs an attacker one address; locking a master across all
# IPs would let anyone who knows an email address hold that keyring shut with a
# handful of requests from rotating IPs -- and since journals created under a
# keyring have no email recovery, the keyring can be the only door. A control
# that locks the legitimate owner out of everything is worse than the attack it
# prevents.
#
# So the two everyday tiers cost an attacker an address or a challenge, and the
# only tier that locks a master outright counts nothing but failures that
# already solved a Turnstile.

sub _db {
    return undef unless LJ::MasterAccount->enabled;
    return LJ::get_dbh("masteracct");
}

# Verdict for an attempt, before any credential is checked.
#   locked    => refuse outright, do not even look at the password
#   turnstile => a challenge must be solved first
sub check {
    my (undef, $masterid, $ip) = @_;
    return { locked => 0, turnstile => 0 } unless LJ::MasterAccount->enabled;

    my $dbh = _db() or return { locked => 0, turnstile => 0 };
    my $now = time();
    $masterid ||= 0;

    # tier 1 -- this pair is locked
    if ($masterid) {
        my $until = $dbh->selectrow_array(
            "SELECT lockuntil FROM master_login_fail " .
            "WHERE masterid=? AND ip=?", undef, $masterid, $ip);
        return { locked => 1, reason => 'pair' } if $until && $until > $now;
    }

    # tier 4 -- master-wide, and only reachable by an attacker who is already
    # solving challenges
    if ($masterid) {
        my $locked = $dbh->selectrow_array(
            "SELECT MAX(lockuntil) FROM master_login_fail " .
            "WHERE masterid=? AND ip=?", undef, $masterid, '*');
        return { locked => 1, reason => 'master' } if $locked && $locked > $now;
    }

    # tier 2 -- this IP has been failing against anyone
    my $ip_fails = $dbh->selectrow_array(
        "SELECT SUM(failcount) FROM master_login_fail " .
        "WHERE ip=? AND lastfail > ?",
        undef, $ip, $now - $LJ::MASTER_TURNSTILE_IP_WINDOW) || 0;
    return { locked => 0, turnstile => 1, reason => 'ip' }
        if $ip_fails >= $LJ::MASTER_TURNSTILE_IP_MAX;

    # tier 3 -- this master is under distributed attack
    if ($masterid) {
        my ($fails, $ips) = $dbh->selectrow_array(
            "SELECT SUM(failcount), COUNT(DISTINCT ip) FROM master_login_fail " .
            "WHERE masterid=? AND ip<>'*' AND lastfail > ?",
            undef, $masterid, $now - $LJ::MASTER_FAIL_PAIR_WINDOW);
        return { locked => 0, turnstile => 1, reason => 'master_distributed' }
            if ($fails || 0) >= $LJ::MASTER_TURNSTILE_MASTER_MAX
            && ($ips || 0) >= $LJ::MASTER_DISTRIBUTED_IPS;
    }

    return { locked => 0, turnstile => 0 };
}

# Record one failed attempt. $opts{turnstile_solved} marks it as having cleared
# a challenge, which is the only kind of failure tier 4 counts.
sub record_failure {
    my (undef, $masterid, $ip, %opts) = @_;
    return 0 unless LJ::MasterAccount->enabled;

    my $dbh = _db() or return 0;
    my $now = time();
    $masterid ||= 0;
    my $solved = $opts{turnstile_solved} ? 1 : 0;

    # The window is enforced by resetting a stale row rather than by deleting
    # rows on a schedule: an attacker who pauses must not have their history
    # swept for them, but a legitimate user who mistypes today should not still
    # be carrying yesterday's count.
    $dbh->do(
        "INSERT INTO master_login_fail (masterid, ip, failcount, solvedfail, " .
        "firstfail, lastfail) VALUES (?,?,1,?,?,?) " .
        "ON DUPLICATE KEY UPDATE " .
        "  failcount  = IF(lastfail < ?, 1, failcount + 1), " .
        "  solvedfail = IF(lastfail < ?, ?, solvedfail + ?), " .
        "  firstfail  = IF(lastfail < ?, ?, firstfail), " .
        "  lastfail   = ?",
        undef, $masterid, $ip, $solved, $now, $now,
        $now - $LJ::MASTER_FAIL_PAIR_WINDOW,
        $now - $LJ::MASTER_FAIL_PAIR_WINDOW, $solved, $solved,
        $now - $LJ::MASTER_FAIL_PAIR_WINDOW, $now,
        $now);
    return 0 if $dbh->err;

    return 1 unless $masterid;

    # tier 1
    my ($count) = $dbh->selectrow_array(
        "SELECT failcount FROM master_login_fail WHERE masterid=? AND ip=?",
        undef, $masterid, $ip);
    if (($count || 0) >= $LJ::MASTER_FAIL_PAIR_MAX) {
        $dbh->do("UPDATE master_login_fail SET lockuntil=? " .
                 "WHERE masterid=? AND ip=?",
                 undef, $now + $LJ::MASTER_LOCK_DURATION, $masterid, $ip);
    }

    # tier 4 -- the master-wide lock lives on a sentinel row so that clearing a
    # pair on success cannot lift it by accident
    my ($solved_total, $ips) = $dbh->selectrow_array(
        "SELECT SUM(solvedfail), COUNT(DISTINCT ip) FROM master_login_fail " .
        "WHERE masterid=? AND ip<>'*' AND lastfail > ?",
        undef, $masterid, $now - $LJ::MASTER_FAIL_PAIR_WINDOW);
    if (($solved_total || 0) >= $LJ::MASTER_LOCK_MASTER_MAX
        && ($ips || 0) >= $LJ::MASTER_DISTRIBUTED_IPS) {
        $dbh->do(
            "INSERT INTO master_login_fail (masterid, ip, failcount, " .
            "solvedfail, firstfail, lastfail, lockuntil) VALUES (?,'*',0,0,?,?,?) " .
            "ON DUPLICATE KEY UPDATE lockuntil=VALUES(lockuntil), lastfail=VALUES(lastfail)",
            undef, $masterid, $now, $now, $now + $LJ::MASTER_LOCK_DURATION);
    }

    return 1;
}

# Clears this pair only. The master-wide sentinel is left alone: a successful
# login from one address says nothing about the distributed attack that set it.
sub record_success {
    my (undef, $masterid, $ip) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;

    my $dbh = _db() or return 0;
    $dbh->do("DELETE FROM master_login_fail WHERE masterid=? AND ip=?",
             undef, $masterid, $ip);
    return $dbh->err ? 0 : 1;
}

1;
