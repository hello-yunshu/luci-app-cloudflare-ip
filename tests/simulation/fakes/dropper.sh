#!/bin/sh
# Minimal start-stop-daemon compatible dropper used only by the simulation
# harness. It understands the exact option set probe-exec passes and performs
# the id switch with setpriv, which is a real privilege drop.
#
#   dropper.sh -S -p /dev/null -c uid:gid -x /bin/sh -- -c script name args...
set -eu
creds=""
prog=""
while [ $# -gt 0 ]; do
    case "$1" in
        -S) shift ;;
        -p) shift 2 ;;
        -c) creds="$2"; shift 2 ;;
        -x) prog="$2"; shift 2 ;;
        --) shift; break ;;
        *) break ;;
    esac
done
[ -n "$creds" ] && [ -n "$prog" ] || exit 125
uid="${creds%%:*}"
gid="${creds#*:}"
case "$uid:$gid" in
    ''|:|*[!0-9:]*|*:|:*|*:*:*) exit 125 ;;
esac
command -v setpriv >/dev/null 2>&1 || exit 125
exec setpriv --reuid "$uid" --regid "$gid" --clear-groups "$prog" "$@"
