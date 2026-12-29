#!/usr/bin/perl
#
# d-straggler-cleanup.pl
#
# Brings the handful of users left BELOW dversion 10 after the d9d10 bulk
# password migration up to dversion 10, so DROP TABLE password /
# ALTER TABLE user DROP COLUMN password can run with zero users still
# depending on the legacy plaintext `password` table.
#
# Why this is needed: d9d10-passwords.pl selects `dversion = 9` EXACTLY,
# so it never touches users stranded on older dversions (e.g. accounts
# left at dv0 or dv8). Those <10 stragglers still authenticate against the
# plaintext `password` table (the dversion<=9 path), so the table can't be
# dropped until they're migrated too.
#
# ---------------------------------------------------------------------------
# SAFETY MODEL — why a blind "UPDATE user SET dversion=10 WHERE dversion<10"
# is WRONG:
#
# The dversion chain moved per-user CONTENT between storage locations:
#     d1d2  userpicblob   -> clustered userpicblob2
#     d4d5  global        -> clustered user data
#     d5d6  global        -> clustered (mkf)
#     d6d7  userpics       -> clustered
#     d7d8  polls          -> clustered (LJ::Poll->make_polls_clustered)
#     d8d9  (pure dversion bump; SMS tables already dropped globally — NO
#            per-user data move)
#     d9d10 credential plaintext -> bcrypt+AES in password2
#
# Fast-forwarding a user PAST d1d2..d7d8 would orphan any content still
# sitting in the old (pre-migration) locations. So we only fast-forward a
# user when doing so cannot strand data:
#
#   * EXPUNGED (statusvis 'X' OR clusterid 0): no shard, no content to
#     move, so every intermediate content migration is a no-op -> safe.
#   * dversion >= 8 (any statusvis): the only steps between dv8 and dv10
#     are d8d9 (a no-op bump) and d9d10 (the credential migration, which
#     this script also performs) -> safe.
#
# Any OTHER user (dversion < 8 AND not expunged) may carry content in a
# pre-migration location. We REFUSE those and list them for manual
# review rather than silently orphan their data.
#
# Credential handling is identical to d9d10-passwords.pl:
#   * expunged / blank password -> just bump dversion.
#   * has a plaintext password   -> re-store as bcrypt+AES in password2
#     (force_bcrypt), then bump dversion.
#
# ---------------------------------------------------------------------------
# DRY-RUN by default. With no --run it writes NOTHING: it loads every
# straggler, classifies it, and prints the full breakdown — which doubles
# as the `SELECT dversion, statusvis, clusterid, COUNT(*)` audit. Pass
# --run to actually migrate. --yes skips the interactive confirm (for
# non-interactive shells).
#
# The pepper-key precondition + encrypt/decrypt round-trip probe (same as
# d9d10) only fire in --run mode, so the dry-run audit works in any
# environment, pepper-configured or not.

use strict;
use warnings;
use lib "$ENV{'LJHOME'}/cgi-bin/";
require "ljlib.pl";
use Term::ReadLine;
use Getopt::Long;

use LJ::Auth::Password;
use LJ::Auth::Helpers;

my $BLOCK_SIZE = 1_000;

my $RUN        = 0;   # default: dry-run (audit only, no writes)
my $ASSUME_YES = 0;
GetOptions(
    "run" => \$RUN,
    "yes" => \$ASSUME_YES,
) or die "Usage: $0 [--run] [--yes]\n";

my $MODE = $RUN ? "RUN" : "DRY-RUN";

my $dbh = LJ::get_db_writer()
    or die "Could not connect to global master";

# --- Pepper precondition + round-trip probe: only when we'll actually
#     write credentials (--run). Mirrors d9d10-passwords.pl. ---
if ($RUN) {
    my $current_keyid = $LJ::PASSWORD_PEPPER_KEY_CURRENT_ID;
    unless ( defined $current_keyid
        && exists $LJ::PASSWORD_PEPPER_KEYS{$current_keyid}
        && length( $LJ::PASSWORD_PEPPER_KEYS{$current_keyid} || '' ) )
    {
        die <<"EOT";

ABORT: no AES pepper key configured.

  \$LJ::PASSWORD_PEPPER_KEY_CURRENT_ID = @{[ defined $current_keyid ? $current_keyid : '(undef)' ]}
  \$LJ::PASSWORD_PEPPER_KEYS{<id>}     = (missing or empty)

Set the pepper key in this environment's ljconfig and BACK IT UP out-of-band
before running. Without it, no password can be encrypted. Refusing to proceed.

EOT
    }

    my $probe = 'd-straggler-roundtrip-probe';
    my $token = eval { LJ::Auth::Helpers->encrypt_token($probe) };
    die "ABORT: pepper key failed encrypt probe: $@" if $@;
    my $back = eval { LJ::Auth::Helpers->decrypt_token($token) };
    die "ABORT: pepper key failed decrypt probe: $@" if $@;
    die "ABORT: pepper key round-trip mismatch (config corrupt?)\n"
        unless defined $back && $back eq $probe;
}

my $total = $dbh->selectrow_array(
    "SELECT COUNT(*) FROM user WHERE dversion < 10");
print "\n--- Straggler cleanup [$MODE] ---\n";
print "\tUsers below dversion 10: $total\n\n";

unless ($total) {
    print "Nothing to do — every user is already at dversion 10.\n";
    print "Phase 3e (DROP TABLE password / DROP COLUMN user.password) is clear.\n\n";
    exit;
}

if ( $RUN && !$ASSUME_YES ) {
    my $term = Term::ReadLine->new('straggler migrator');
    my $line = $term->readline(
        "Fast-forward eligible stragglers to dversion 10 (and bcrypt their passwords)? [N/y] ");
    unless ( $line =~ /^y/i ) {
        print "Aborted; no changes made.\n\n";
        exit;
    }
}

my ( $seen, $migrated, $bumped, $refused ) = ( 0, 0, 0, 0 );
my @refused_list;

# Snapshot the straggler userids up front. In --run mode the dversion
# bump shrinks the dversion<10 set as we go, so re-SELECTing in a loop
# (the d9d10 pattern) works too, but a one-shot snapshot keeps refused
# users from being re-walked forever and is fine at this scale (~hundreds).
my $uids = $dbh->selectcol_arrayref(
    "SELECT userid FROM user WHERE dversion < 10 ORDER BY userid");
die $dbh->errstr if $dbh->err;

foreach my $uid (@$uids) {
    $seen++;
    my $u = LJ::load_userid($uid)
        or die "Invalid userid: $uid\n";

    my $dv   = $u->dversion;
    my $name = $u->{user} // '?';

    # --- REFUSE: live user below dv8 may have content in pre-migration
    #     storage that fast-forwarding would orphan. Manual review. ---
    if ( $dv < 8 && !$u->is_expunged ) {
        $refused++;
        push @refused_list,
            sprintf( "  REFUSED  %s(%d) dv%d statusvis=%s clusterid=%d",
            $name, $uid, $dv, $u->statusvis, $u->clusterid );
        next;
    }

    # --- Eligible: expunged (any dv) or dv>=8. Safe to fast-forward. ---
    if ( $u->is_expunged ) {
        print "${MODE}: BUMP     $name($uid) dv$dv EXPUNGED -> dv10\n";
        _bump_dversion($u) if $RUN;
        $bumped++;
        next;
    }

    my $password = LJ::Auth::Password->_get_password($u);
    if ( defined $password && length $password ) {
        print "${MODE}: MIGRATE  $name($uid) dv$dv (bcrypt+AES) -> dv10\n";
        if ($RUN) {
            LJ::Auth::Password->set( $u, $password, force_bcrypt => 1 );
            _bump_dversion($u);
        }
        $migrated++;
    }
    else {
        print "${MODE}: BUMP     $name($uid) dv$dv NO_PASSWORD -> dv10\n";
        _bump_dversion($u) if $RUN;
        $bumped++;
    }
}

print "\n--- $MODE summary ---\n";
print "\tseen:     $seen\n";
print "\tmigrated: $migrated (plaintext -> bcrypt+AES)\n";
print "\tbumped:   $bumped (expunged / blank password)\n";
print "\trefused:  $refused (live, dversion < 8 — manual review)\n";

if (@refused_list) {
    print "\nRefused users (NOT migrated — fast-forwarding could orphan "
        . "pre-migration content):\n";
    print "$_\n" for @refused_list;
    print "\nHandle these by hand: run the appropriate dXdY content "
        . "migration(s) for their dversion first, or confirm they carry no "
        . "old-storage content and bump them deliberately.\n";
}

if ($RUN) {
    my $left = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM user WHERE dversion < 10");
    print "\nUsers below dversion 10 after run: $left\n";
    print $left
        ? "Phase 3e still blocked: $left straggler(s) remain (see refused list).\n\n"
        : "All clear — Phase 3e (DROP TABLE password / DROP COLUMN user.password) can proceed.\n\n";
}
else {
    print "\nDRY-RUN: nothing written. Re-run with --run to migrate the "
        . ($migrated + $bumped) . " eligible straggler(s).\n\n";
}

# Bump a single user to dversion 10 and drop their pw cache so the next read
# reloads from the correct table. (LJ::Auth::Password->set already clears the
# pw cache when it writes; the no-password / expunged paths don't call it.)
sub _bump_dversion {
    my $u = shift;
    LJ::update_user( $u, { dversion => 10 } );
    $u->{dversion} = 10;
    LJ::memcache_kill( $u->id, "userid" );
    LJ::MemCache::delete( [ $u->id, "pw:" . $u->id ] );
    delete $u->{_password};
}
