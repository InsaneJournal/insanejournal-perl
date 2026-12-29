#!/usr/bin/perl
#
# d9d10-passwords.pl
#
# Bumps every user from dversion=9 to dversion=10, migrating their stored
# credential from plaintext in the `password` table to bcrypt-under-AES-pepper
# in the `password2` table (see LJ::Auth::Password / LJ::Auth::Helpers).
#
# dversion 10 = "passwords bcrypt+AES in password2 (never plaintext)".
#
# Ported from Dreamwidth's d10-passwords.pl, adapted to IJ idioms:
#   * IJ uses LJ::update_user($u,{dversion=>N}) + LJ::MemCache::delete, not
#     DW's $u->update_self / $u->memc_delete (which don't exist here).
#   * IJ does NOT gate on is_person. Communities authenticate against the
#     `password` table too (with a blank password after conversion), and
#     shared journals legitimately carry a password. So instead of skipping
#     non-person journals, we migrate ANY journal that has a non-empty stored
#     password, and simply bump dversion for those that don't (blank-password
#     communities, expunged accounts, etc.). A blank credential can't
#     authenticate under either scheme, so bumping is safe.
#
# CRITICAL PRECONDITION: the AES pepper key MUST be configured in this
# environment's ljconfig ($LJ::PASSWORD_PEPPER_KEYS{$LJ::PASSWORD_PEPPER_KEY_CURRENT_ID})
# and BACKED UP OUT-OF-BAND before running. encrypt_token() croaks without
# it, and once data is written the key becomes load-bearing: lose it and every
# migrated password is unrecoverable. The script aborts up front if it's missing.

use strict;
use warnings;
use lib "$ENV{'LJHOME'}/cgi-bin/";
require "ljlib.pl";
use Term::ReadLine;
use Getopt::Long;

use LJ::Auth::Password;
use LJ::Auth::Helpers;

my $BLOCK_SIZE = 1_000;

# --- Sharding support ------------------------------------------------------
# bcrypt at $LJ::BCRYPT_COST (12) is the bottleneck: ~3-4 hashes/sec/core, so
# a single-threaded pass over ~4.4M users takes days. The work is embarrassingly
# parallel by userid and the migration is idempotent (it only ever selects
# dversion = 9), so we can run N disjoint workers, each owning the userids where
# userid % N == this-shard. Launch one per core:
#
#   for i in $(seq 0 $(($(nproc)-1))); do
#     tmux new-session -d -s "pwmig$i" \
#       "LJHOME=/home/lj perl bin/upgrading/d9d10-passwords.pl \
#          --shards=$(nproc) --shard=$i --yes 2>&1 | tee /tmp/pwmig$i.log"
#   done
#
# --yes skips the interactive confirm (required for non-interactive tmux panes).
# Re-running is safe: already-migrated users are dversion 10 and won't match.
my $SHARDS    = 1;
my $SHARD     = 0;
my $ASSUME_YES = 0;
GetOptions(
    "shards=i" => \$SHARDS,
    "shard=i"  => \$SHARD,
    "yes"      => \$ASSUME_YES,
) or die "Usage: $0 [--shards=N --shard=I] [--yes]\n";

die "ABORT: --shards must be >= 1\n"           if $SHARDS < 1;
die "ABORT: --shard must be in 0..@{[$SHARDS-1]}\n"
    if $SHARD < 0 || $SHARD >= $SHARDS;

# WHERE fragment + log prefix that isolate this shard's userids.
my $SHARD_WHERE = $SHARDS > 1 ? " AND userid % $SHARDS = $SHARD" : "";
my $SHARD_TAG   = $SHARDS > 1 ? "[shard $SHARD/$SHARDS] " : "";

my $dbh = LJ::get_db_writer()
    or die "Could not connect to global master";

# --- Fail fast if the pepper key isn't configured. Migrating without it
#     would croak on the first user anyway; better to say so clearly. ---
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
before running this migration. Without it, no password can be encrypted (and,
once written, none can be decrypted). Refusing to proceed.

EOT
}

# Sanity-check that the pepper key actually round-trips before we touch any
# user rows. Catches a malformed (e.g. not-base64) key immediately.
{
    my $probe = 'd9d10-roundtrip-probe';
    my $token = eval { LJ::Auth::Helpers->encrypt_token($probe) };
    die "ABORT: pepper key failed encrypt probe: $@" if $@;
    my $back = eval { LJ::Auth::Helpers->decrypt_token($token) };
    die "ABORT: pepper key failed decrypt probe: $@" if $@;
    die "ABORT: pepper key round-trip mismatch (config corrupt?)\n"
        unless defined $back && $back eq $probe;
}

unless ($ASSUME_YES) {
    my $term = Term::ReadLine->new('d9-d10 migrator');
    my $line = $term->readline(
        "Migrate passwords to bcrypt+AES and bump users to dversion 10? [N/y] ");
    unless ( $line =~ /^y/i ) {
        print "Not upgrading to dversion 10\n\n";
        exit;
    }
}

print "\n--- ${SHARD_TAG}Upgrading users to dversion 10 (bcrypt+AES passwords) ---\n\n";

my $total = $dbh->selectrow_array(
    "SELECT COUNT(*) FROM user WHERE dversion = 9$SHARD_WHERE");
print "\t${SHARD_TAG}Total users at dversion 9: $total\n\n";

my ( $migrated, $bumped, $seen ) = ( 0, 0, 0 );

while (1) {
    my $uids = $dbh->selectcol_arrayref(
        "SELECT userid FROM user WHERE dversion = 9$SHARD_WHERE LIMIT $BLOCK_SIZE");
    die $dbh->errstr if $dbh->err;
    last unless $uids && @$uids;

    foreach my $uid (@$uids) {
        $seen++;
        my $u = LJ::load_userid($uid)
            or die "Invalid userid: $uid\n";

        # Expunged accounts have no recoverable credential — just bump.
        if ( $u->is_expunged ) {
            _bump_dversion($u);
            $bumped++;
            print "${SHARD_TAG}BUMPED   @{[ $u->{user} // '?' ]}($uid) EXPUNGED\n";
            next;
        }

        # Read whatever plaintext is on file (works only while dversion<=9).
        my $password = LJ::Auth::Password->_get_password($u);

        if ( defined $password && length $password ) {
            # Re-store under bcrypt+AES into password2. force_bcrypt makes
            # ->set use the modern path even though the user is still
            # dversion 9 at this instant.
            LJ::Auth::Password->set( $u, $password, force_bcrypt => 1 );
            _bump_dversion($u);
            $migrated++;
            print "${SHARD_TAG}MIGRATED @{[ $u->{user} // '?' ]}($uid)\n";
        }
        else {
            # No credential (blank-password community/shared, etc.). Nothing
            # to hash; just advance the dversion.
            _bump_dversion($u);
            $bumped++;
            print "${SHARD_TAG}BUMPED   @{[ $u->{user} // '?' ]}($uid) NO_PASSWORD\n";
        }
    }

    print "\t${SHARD_TAG}...$seen seen ($migrated migrated, $bumped bumped) of $total\n";
}

print "\n--- ${SHARD_TAG}Done: $seen users processed; "
    . "$migrated migrated, $bumped bumped to dversion 10 ---\n";

# Bump a single user to dversion 10 and drop their pw cache so the next read
# reloads from the correct table. (LJ::Auth::Password->set already clears the
# pw cache when it writes, but the no-password / expunged paths don't call it.)
sub _bump_dversion {
    my $u = shift;
    LJ::update_user( $u, { dversion => 10 } );
    $u->{dversion} = 10;
    LJ::memcache_kill( $u->id, "userid" );
    LJ::MemCache::delete( [ $u->id, "pw:" . $u->id ] );
    delete $u->{_password};
}
