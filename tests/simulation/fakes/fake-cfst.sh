#!/bin/sh
# Stand-in for the CloudflareSpeedTest binary. It does not measure anything: it
# records the identity and proxy environment it was started with, then writes a
# CFST-shaped CSV. Layers B/C use it to prove the executor contract, never to
# claim a measurement.
set -eu
out=""
marker="${CFIP_FAKE_CFST_MARKER:-}"
log="${CFIP_FAKE_CFST_LOG:-}"
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        -f) shift 2 ;;
        -n|-t|-dn|-dt|-tll|-tl|-cfcolo) shift 2 ;;
        *) shift ;;
    esac
done
[ -z "$marker" ] || : >"$marker"
if [ -n "$log" ]; then
    printf '{"client":"fake-cfst","uid":%s,"gid":%s,"httpProxy":"%s","httpsProxy":"%s"}\n' \
        "$(id -u)" "$(id -g)" "${HTTP_PROXY:-}" "${HTTPS_PROXY:-}" >>"$log"
fi
[ -z "$out" ] || printf 'IP Address,Download Speed (MB/s)\n127.0.0.2,20.0\n' >"$out"
