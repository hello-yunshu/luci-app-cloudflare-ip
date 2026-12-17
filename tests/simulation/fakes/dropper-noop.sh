#!/bin/sh
# A dropper that reports success but forgets to change ids. probe-exec must
# verify the identity itself and refuse to run the client.
set -eu
while [ $# -gt 0 ]; do
    case "$1" in
        -S) shift ;;
        -p) shift 2 ;;
        -c) shift 2 ;;
        -x) prog="$2"; shift 2 ;;
        --) shift; break ;;
        *) break ;;
    esac
done
[ -n "$prog" ] || exit 125
exec "$prog" "$@"
