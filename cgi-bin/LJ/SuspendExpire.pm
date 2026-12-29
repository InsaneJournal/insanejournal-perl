package LJ::SuspendExpire;
use strict;

# Manages the `suspend_expire` table: pending auto-unsuspends for timed
# suspensions. Written by the `suspend ... for/until` console command,
# consumed by the `suspendexpire` ljmaint task, cleared on manual
# `unsuspend`. All rows live on the global (primary) DB.

# set/replace the timed-suspension expiry for $u.
#   $expire_time : unix timestamp to auto-unsuspend at
#   $whoid       : admin userid scheduling it (for audit), optional
#   $reason      : free text, optional (truncated to column width)
# returns true on success.
sub set {
    my ($u, $expire_time, $whoid, $reason) = @_;
    my $userid = LJ::want_userid($u) or return 0;
    $expire_time = int($expire_time || 0);
    return 0 unless $expire_time > 0;

    my $dbh = LJ::get_db_writer() or return 0;
    $reason = substr(defined $reason ? $reason : '', 0, 255);
    $dbh->do("REPLACE INTO suspend_expire (userid, expire_time, whoid, reason) " .
             "VALUES (?, ?, ?, ?)",
             undef, $userid, $expire_time, int($whoid || 0), $reason);
    return $dbh->err ? 0 : 1;
}

# remove any pending expiry for $u (manual unsuspend, or re-suspend with no
# timer). Harmless no-op if there's no row. Returns true on success.
sub clear {
    my ($u) = @_;
    my $userid = LJ::want_userid($u) or return 0;
    my $dbh = LJ::get_db_writer() or return 0;
    $dbh->do("DELETE FROM suspend_expire WHERE userid = ?", undef, $userid);
    return $dbh->err ? 0 : 1;
}

# return the pending auto-unsuspend epoch for $u, or undef if none.
sub get {
    my ($u) = @_;
    my $userid = LJ::want_userid($u) or return undef;
    my $dbr = LJ::get_db_reader() or return undef;
    my ($t) = $dbr->selectrow_array("SELECT expire_time FROM suspend_expire WHERE userid = ?",
                                     undef, $userid);
    return $t;
}

# rows whose expiry has passed ($now defaults to time()); arrayref of
# hashrefs { userid, expire_time, whoid, reason }, oldest first.
sub due {
    my ($now) = @_;
    $now ||= time();
    my $dbh = LJ::get_db_writer() or return [];
    my $rows = $dbh->selectall_arrayref(
        "SELECT userid, expire_time, whoid, reason FROM suspend_expire " .
        "WHERE expire_time <= ? ORDER BY expire_time", { Slice => {} }, $now);
    return $rows || [];
}

1;
