#!/bin/bash
#
# Create or upgrade the database schema and load base data. Safe to run
# again after every upgrade: each step only adds what is missing.
# Run through the image entrypoint, which installs the configuration:
#
#   docker compose run --rm setup
#
# Set IJ_SYSTEM_PASSWORD to create (or reset the password of) the
# 'system' account, which holds site-wide admin privileges.

set -euo pipefail
cd "$LJHOME"

echo "== Waiting for the database"
for i in $(seq 1 60); do
    if perl -I"$LJHOME/cgi-bin" -e 'require "ljlib.pl"; exit(LJ::get_dbh("master") ? 0 : 1)' 2>/dev/null; then
        break
    fi
    [ "$i" = 60 ] && { echo "Database not reachable after 120 s" >&2; exit 1; }
    sleep 2
done

# The global database first (with --populate, which needs its tables),
# then each user cluster in @LJ::CLUSTERS.
echo "== Global schema and base data"
bin/upgrading/update-db.pl --runsql --populate --innodb
echo "== User cluster schema"
bin/upgrading/update-db.pl --runsql --cluster=user --innodb

echo "== Translation strings"
bin/upgrading/texttool.pl load

if [ -n "${IJ_SYSTEM_PASSWORD:-}" ]; then
    echo "== System account (an 'already exists' message here is normal)"
    printf '%s\n' "$IJ_SYSTEM_PASSWORD" | bin/upgrading/make_system.pl
fi

echo "== Done"
