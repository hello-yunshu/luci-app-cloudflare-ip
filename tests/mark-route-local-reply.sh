#!/usr/bin/env bash
# Regression: `ip route get` answers a tproxy policy table with a route-type
# prefix ("local 203.0.113.5 dev lo table 100"). The direct-path resolver must
# accept that reply as evidence for the queried address instead of reporting
# query-target-mismatch, which previously made every marked candidate
# unresolved on real tproxy routers.
set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
lib="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/bin"
cat >"$work/bin/ip" <<'EOF'
#!/bin/sh
case "$*" in
    "-4 rule show")
        printf '0:\tfrom all lookup local\n32764:\tfrom all fwmark 0x65 lookup 100\n32766:\tfrom all lookup main\n'
        ;;
    "-4 route get "*)
        printf 'local 203.0.113.5 dev lo table 100 src 203.0.113.5 mark 0x64 uid 0 \n    cache <local> \n'
        ;;
    *)
        exit 1
        ;;
esac
EOF
chmod +x "$work/bin/ip"

PATH="$work/bin:$PATH"
# shellcheck source=/dev/null
. "$lib/common.sh"
# shellcheck source=/dev/null
. "$lib/direct-path.sh"

scope='["203.0.113.5"]'
CFIP_DP_ROUTE_MARK=100
CFIP_DP_ROUTE_MARK_EXACT=1
CFIP_DP_ROUTE_CHECKED=0
CFIP_DP_ROUTE_EVIDENCE=""
cfip_dp_route_family 4 0 "$scope" || true

[ "$CFIP_DP_ROUTE_CHECKED" = 1 ] || { echo "FAIL checked=${CFIP_DP_ROUTE_CHECKED} != 1"; exit 1; }
case "$CFIP_DP_ROUTE_EVIDENCE" in
    *query-target-mismatch*) echo "FAIL local-prefixed reply rejected: $CFIP_DP_ROUTE_EVIDENCE"; exit 1 ;;
esac
# A single `local ... dev lo table 100` reply is the tproxy policy table. The
# resolver classifies it as not-a-plain-direct-route, which is the caller's
# decision; what this regression pins is the reply being attributed at all.
case "$CFIP_DP_ROUTE_KIND" in
    direct|mixed) ;;
    *) echo "FAIL kind=${CFIP_DP_ROUTE_KIND} not classified from the local reply"; exit 1 ;;
esac

echo "mark route local-reply parsing passed"
