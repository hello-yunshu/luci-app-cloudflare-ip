#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Kernel-level evidence for the two mechanisms the resolver relies on.
#
# Runs in a throwaway network namespace with real nftables:
#   1. a nat OUTPUT redirect really takes locally generated HTTPS traffic, and
#      its counter proves the interception;
#   2. an `meta skgid <id> return` rule placed before it really restores the
#      direct path for that identity.
# The resolver is then fed the real `nft -j list ruleset` output and must
# identify the socket-group exemption it could use.
#
# Skipped when nftables or unprivileged user namespaces are unavailable; it is
# not a substitute for OpenWrt hardware verification.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
command -v nft >/dev/null 2>&1 || { echo 'SKIP measurement path netns: nft not installed'; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo 'SKIP measurement path netns: python3 not installed'; exit 0; }
command -v jsonq >/dev/null 2>&1 || { echo 'SKIP measurement path netns: jsonq not installed'; exit 0; }
unshare -Urn true 2>/dev/null || { echo 'SKIP measurement path netns: unprivileged namespaces unavailable'; exit 0; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cat >"$work/inner.sh" <<'INNER'
set -euo pipefail
root="$1"
work="$2"
hit="$work/hit"

listener() {
    python3 - "$hit" <<'PY' &
import socket, sys
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 7892))
s.listen(4)
s.settimeout(4)
try:
    conn, _ = s.accept()
    conn.close()
    open(sys.argv[1], "w").write("hit")
except Exception:
    pass
PY
    sleep 0.4
}

client() {
    python3 - <<'PY'
import socket
try:
    socket.create_connection(("203.0.113.1", 443), 2).close()
    print("connected")
except Exception:
    print("blocked")
PY
}

ip link set lo up
ip addr add 10.10.10.1/24 dev lo 2>/dev/null || true
ip route add default via 10.10.10.254 dev lo 2>/dev/null || true
nft flush ruleset
nft add table inet cfip
nft add chain inet cfip out '{ type nat hook output priority dstnat; policy accept; }'
nft add rule inet cfip out meta l4proto tcp tcp dport 443 counter redirect to :7892

listener
first="$(client)"
wait || true
[[ "$first" == connected ]] || { echo "FAIL intercepted connect was not redirected: $first" >&2; exit 1; }
[[ -e "$hit" ]] || { echo 'FAIL proxy listener never saw the redirected connection' >&2; exit 1; }
packets="$(nft -j list ruleset | jsonq '[.. | objects | .counter? // empty | .packets] | add // 0')"
((packets > 0)) || { echo 'FAIL redirect rule counter stayed at zero' >&2; exit 1; }
rm -f "$hit"
echo 'PASS nft redirect intercepts local HTTPS and its counter proves it'

# The exemption CFI depends on: a socket-group return before the redirect.
nft flush chain inet cfip out
nft add rule inet cfip out meta skgid 0 counter return
nft add rule inet cfip out meta l4proto tcp tcp dport 443 counter redirect to :7892
listener
second="$(client)"
wait || true
[[ "$second" == blocked ]] || { echo "FAIL exempt identity was still redirected: $second" >&2; exit 1; }
[[ ! -e "$hit" ]] || { echo 'FAIL proxy listener saw an exempt connection' >&2; exit 1; }
echo 'PASS socket-group return rule restores the direct path before the redirect'

# The resolver must read the real ruleset output and identify the exemption.
nft flush chain inet cfip out
nft add rule inet cfip out meta skgid 65534 counter return
nft add rule inet cfip out meta l4proto tcp tcp dport 443 counter redirect to :7892
nft -j list ruleset >"$work/ruleset.json"

cat >"$work/probe-exec" <<'SH'
#!/bin/sh
case "${CFIP_DP_MODE:-}" in
    identity)
        # The production identity gate executes `/bin/sh -c` and parses the
        # /proc/self/status lines. Simulate that exact output contract for the
        # requested execution identity instead of a legacy uid:gid line.
        [ "$#" -ge 3 ] && [ "$1" = "/bin/sh" ] && [ "$2" = "-c" ] || exit 1
        case "$3" in *"/proc/self/status"*) ;; *) exit 1 ;; esac
        uid="${CFIP_DP_UID:-0}"
        gid="${CFIP_DP_GID:-0}"
        if [ "$uid" = 0 ]; then caps=000001ffffffffff; else caps=0000000000000000; fi
        printf 'Uid=%s\t%s\t%s\t%s\n' "$uid" "$uid" "$uid" "$uid"
        printf 'Gid=%s\t%s\t%s\t%s\n' "$gid" "$gid" "$gid" "$gid"
        printf 'Groups=%s\n' "$gid"
        printf 'CapEff=%s\n' "$caps"
        exit 0
        ;;
esac
exec "$@"
SH
chmod +x "$work/probe-exec"

(
    export CFIP_RUNTIME_DIR="$work/rt" CFIP_STATUS_DIR="$work/st"
    mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR"
    source "$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/direct-path.sh"
    ip() { echo "1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.2"; }
    CFIP_PROBE_EXEC="$work/probe-exec"
    CFIP_DP_NFT_JSON_FIXTURE="$work/ruleset.json"
    CFIP_IP_TYPE=ipv4
    cfip_dp_capture
    [[ "$CFIP_DP_MODE" == identity ]] || { echo "FAIL resolver mode $CFIP_DP_MODE != identity" >&2; exit 1; }
    [[ "$CFIP_DP_GID" == 65534 ]] || { echo "FAIL resolver gid $CFIP_DP_GID != 65534" >&2; exit 1; }
    [[ "$(cfip_dp_legacy_mode)" == exempt ]] || { echo 'FAIL resolver legacy mode is not exempt' >&2; exit 1; }
    echo 'PASS resolver identified the socket-group exemption from real nft JSON'
)

# Stock fw4 starts every OUTPUT chain with an accept-only conntrack verdict map
# (`ct state vmap { established: accept, related: accept }`). It cannot redirect
# anything, so the resolver must not treat it as an unknown interception.
nft flush chain inet cfip out
nft add rule inet cfip out ct state vmap '{ established : accept, related : accept }'
nft -j list ruleset >"$work/ruleset-vmap.json"
(
    export CFIP_RUNTIME_DIR="$work/rt2" CFIP_STATUS_DIR="$work/st2"
    mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR"
    source "$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/direct-path.sh"
    ip() {
        case "$*" in
            *"route get"*)
                local args="$*" target
                target="${args##*route get }"
                echo "${target%% *} via 192.168.1.1 dev eth0 src 192.168.1.2" ;;
            *"rule show"*)
                echo "0: from all lookup local"
                echo "32766: from all lookup main" ;;
        esac
    }
    CFIP_PROBE_EXEC="$work/probe-exec"
    CFIP_DP_NFT_JSON_FIXTURE="$work/ruleset-vmap.json"
    CFIP_IP_TYPE=ipv4
    CFIP_MEASUREMENT_CANDIDATE_IPS="203.0.113.1"
    cfip_dp_capture
    [[ "$CFIP_DP_MODE" == native && "$CFIP_DP_PROVEN" == true ]] ||
        { echo "FAIL accept-only vmap changed native decision: $CFIP_DP_MODE/$CFIP_DP_REASON" >&2; exit 1; }
    echo 'PASS accept-only conntrack vmap is not mistaken for interception'
)
INNER

unshare -Urn bash "$work/inner.sh" "$root" "$work"
echo 'PASS measurement direct path proven against a real nftables ruleset in a network namespace'
