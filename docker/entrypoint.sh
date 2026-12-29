#!/bin/bash
#
# Entrypoint for the site image. The first argument picks the role:
#
#   web                 Apache + mod_perl in the foreground (default)
#   worker NAME         a background worker from bin/worker/NAME
#   maint TASK...       one or more bin/ljmaint.pl tasks, then exit
#   setup               create or upgrade the database schema and load
#                       base data, translations and the system account
#   anything else       run as a command (for example: bash)
#
# Configuration is read from /config, which you mount from a volume,
# a bind mount or (on ECS) an EFS access point:
#
#   /config/ljconfig.pl   required; the site configuration
#   /config/httpd.conf    optional; replaces the image's Apache config
#
# The files are copied into place at start, so the mounted copy stays
# the source of truth and can be read-only.

set -euo pipefail

: "${LJHOME:=/home/lj}"
: "${IJ_DOMAIN:=localhost}"
: "${IJ_SERVER_ADMIN:=webmaster@localhost}"
: "${IJ_APACHE_START:=5}"
: "${IJ_APACHE_MAX:=20}"
export LJHOME IJ_DOMAIN IJ_SERVER_ADMIN IJ_APACHE_START IJ_APACHE_MAX

install_config() {
    if [ -f /config/ljconfig.pl ]; then
        cp /config/ljconfig.pl "$LJHOME/cgi-bin/ljconfig.pl"
    elif [ ! -f "$LJHOME/cgi-bin/ljconfig.pl" ]; then
        echo "No site configuration: mount ljconfig.pl at /config/ljconfig.pl" >&2
        exit 1
    fi
    if [ -f /config/httpd.conf ]; then
        cp /config/httpd.conf "$LJHOME/etc/httpd.conf"
    fi
}

# Run a command as the unprivileged lj user when started as root.
as_lj() {
    if [ "$(id -u)" = 0 ]; then
        exec setpriv --reuid=lj --regid=lj --init-groups "$@"
    fi
    exec "$@"
}

role="${1:-web}"
[ $# -gt 0 ] && shift

case "$role" in
    web)
        install_config
        # Apache starts as root to bind port 80, then drops to the
        # User/Group in httpd.conf. SIGTERM from Docker stops it cleanly.
        exec apache2 -f "$LJHOME/etc/httpd.conf" -DFOREGROUND
        ;;
    worker)
        install_config
        name="${1:?usage: worker NAME (see bin/worker/)}"
        script="$LJHOME/bin/worker/$name"
        [ -x "$script" ] || { echo "No worker $script" >&2; exit 1; }
        shift
        as_lj "$script" "$@"
        ;;
    maint)
        install_config
        [ $# -gt 0 ] || { echo "usage: maint TASK... (see bin/maint/taskinfo.txt)" >&2; exit 1; }
        as_lj "$LJHOME/bin/ljmaint.pl" "$@"
        ;;
    setup)
        install_config
        as_lj "$LJHOME/docker/setup.sh" "$@"
        ;;
    *)
        install_config 2>/dev/null || true
        exec "$role" "$@"
        ;;
esac
