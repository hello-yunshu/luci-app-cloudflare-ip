#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Layer D inner: runs inside a throwaway user+network namespace as root.
#
# Proves the mechanism the resolver depends on with a real kernel: a nat OUTPUT
# redirect takes locally generated TLS traffic, a socket-group return restores
# the direct path to the same address, a return in one base chain does not
# exempt a later chain, and the resolver reads the live `nft -j list ruleset`
# and identifies the exemption it may use.
#
# The evidence deliberately records getpeername(): an OUTPUT redirect is
# invisible to the client, so only the answering endpoint and the rule
# counters can distinguish direct from intercepted.
set -euo pipefail
stage="$1"
ev="$2"
export PATH="/usr/sbin:/sbin:/usr/bin:/bin"

record() { # label ok detail
    jsonq -cn --arg label "$1" --argjson ok "$2" --arg detail "$3" \
        '{label:$label,ok:$ok,detail:$detail}' >>"$ev/scenarios.ndjson"
    if [[ "$2" == true ]]; then
        printf 'PASS layer-d %s\n' "$1"
    else
        printf 'FAIL layer-d %s: %s\n' "$1" "$3" >&2
        FAILED=$((FAILED + 1))
    fi
}
FAILED=0

ip link set lo up
ip addr add 10.10.10.1/24 dev lo 2>/dev/null || true
ip route add default via 10.10.10.254 dev lo 2>/dev/null || true

mkdir -p "$ev/certs" "$ev/rt" "$ev/st"
bash "$stage/make-cert.sh" "$ev/certs"
cert="$ev/certs/cert.pem"
key="$ev/certs/key.pem"
log="$ev/services.ndjson"
: >"$log"
: >"$ev/scenarios.ndjson"

start_service() { # service bind port body readyname
    python3 "$stage/services.py" --service "$1" --bind "$2" --port "$3" \
        --cert "$cert" --key "$key" --body "$4" --log "$log" --ready "$ev/$5.ready" &
    SERVICE_PIDS+=("$!")
}
SERVICE_PIDS=()
start_service proxy 127.0.0.1 7892 "cfip-proxy:7892" proxy
start_service upstream 127.0.0.1 443 "cfip-upstream:127.0.0.1" up1
start_service upstream 127.0.0.2 443 "cfip-upstream:127.0.0.2" up2
start_service upstream 127.0.0.9 9999 "cfip-upstream:127.0.0.9" up9

TCPDUMP_PID=""
cleanup() {
    [[ -n "$TCPDUMP_PID" ]] && kill "$TCPDUMP_PID" 2>/dev/null || true
    local pid
    for pid in "${SERVICE_PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
    wait 2>/dev/null || true
}
trap cleanup EXIT

ready=true
for name in proxy up1 up2 up9; do
    for _ in $(seq 1 100); do [[ -f "$ev/$name.ready" ]] && break; sleep 0.1; done
    [[ -f "$ev/$name.ready" ]] || ready=false
done
record endpoints-ready "$ready" "TLS endpoints on 127.0.0.1:7892, 127.0.0.1:443, 127.0.0.2:443, 127.0.0.9:9999"
((FAILED == 0)) || exit 1

cat >"$ev/ruleset.nft" <<'NFT'
table inet fw4 {
	chain out_early {
		type nat hook output priority -105; policy accept;
		meta skgid 65534 counter return
		ip daddr 127.0.0.2 tcp dport 443 counter redirect to :7892
	}
	chain out_late {
		type nat hook output priority dstnat; policy accept;
		meta skgid 65534 counter return
		ip daddr 127.0.0.9 tcp dport 9999 counter redirect to :7892
	}
}
NFT
nft -f "$ev/ruleset.nft"
nft list ruleset >"$ev/nft-ruleset.txt"
nft -j list ruleset >"$ev/nft-ruleset.json"

tcpdump -i lo -Z root -U -w "$ev/lo.pcap" 2>"$ev/tcpdump.log" &
TCPDUMP_PID=$!
sleep 0.5

probe() { # label host port mode uid gid
    local label="$1" host="$2" port="$3" mode="$4" uid="${5:-}" gid="${6:-}" rc=0 out
    out="$(CFIP_DP_MODE="$mode" CFIP_DP_UID="$uid" CFIP_DP_GID="$gid" \
        CFIP_DP_DROPPER="$stage/dropper.sh" \
        "$stage/usr/libexec/cf-ip/probe-exec" python3 "$stage/probe-client.py" \
        --host "$host" --port "$port" --ca "$cert" 2>"$ev/$label.stderr")" || rc=$?
    [[ -n "$out" ]] || out='{"error":"no output"}'
    printf '%s\n' "$out" >"$ev/$label.json"
    PROBE_RC="$rc"
    PROBE_SERVICE="$(jsonq -r '.service // ""' <<<"$out" 2>/dev/null || true)"
    PROBE_PEER="$(jsonq -c '.peer // []' <<<"$out" 2>/dev/null || true)"
    PROBE_ERROR="$(jsonq -r '.error // ""' <<<"$out" 2>/dev/null || true)"
    PROBE_CN="$(jsonq -r '.certCN // ""' <<<"$out" 2>/dev/null || true)"
}

expect_service() { # label expected
    if [[ "$PROBE_RC" == 0 && "$PROBE_SERVICE" == "$2" ]]; then
        record "$1" true "service=$PROBE_SERVICE peer=$PROBE_PEER certCN=$PROBE_CN"
    else
        record "$1" false "expected=$2 got=${PROBE_SERVICE:-none} rc=$PROBE_RC error=$PROBE_ERROR"
    fi
}

# D1: default identity is redirected to the proxy.
probe d1-gid0-redirect 127.0.0.2 443 native
expect_service d1-gid0-redirect "cfip-proxy:7892"

# D2: the same default identity reaches a direct upstream on 127.0.0.1.
probe d2-gid0-direct-127001 127.0.0.1 443 native
expect_service d2-gid0-direct-127001 "cfip-upstream:127.0.0.1"

# D3: the exempt socket group reaches the very address D1 redirected.
probe d3-gid-exempt-same-address 127.0.0.2 443 identity 0 65534
expect_service d3-gid-exempt-same-address "cfip-upstream:127.0.0.2"

# D4: the late chain still redirects the default identity: a return in the
# early chain is not a global exemption.
probe d4-late-chain-redirect 127.0.0.9 9999 native
expect_service d4-late-chain-redirect "cfip-proxy:7892"

# D5: the exemption also works in the late chain.
probe d5-late-chain-exempt 127.0.0.9 9999 identity 0 65534
expect_service d5-late-chain-exempt "cfip-upstream:127.0.0.9"

# D6: the client cannot see the redirect in getpeername().
d3_peer="$(jsonq -c '.peer' "$ev/d3-gid-exempt-same-address.json")"
record redirect-invisible-to-getpeername "$([[ "$d3_peer" == '["127.0.0.2",443]' ]] && echo true || echo false)" \
    "getpeername keeps the original destination: $d3_peer"

# D7: a dropper that cannot switch ids stops before the client writes a marker.
rm -f "$ev/bad-dropper-marker"
d7_rc=0
CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID=65534 CFIP_DP_DROPPER="$stage/dropper-fail.sh" \
    "$stage/usr/libexec/cf-ip/probe-exec" sh -c ': >"'"$ev"'/bad-dropper-marker"' \
    >/dev/null 2>&1 || d7_rc=$?
record bad-dropper-refused "$([[ "$d7_rc" == 125 && ! -e "$ev/bad-dropper-marker" ]] && echo true || echo false)" \
    "rc=$d7_rc marker=$([[ -e "$ev/bad-dropper-marker" ]] && echo present || echo absent)"

# Stop capture and keep readable text evidence.
kill "$TCPDUMP_PID" 2>/dev/null || true
wait "$TCPDUMP_PID" 2>/dev/null || true
TCPDUMP_PID=""
tcpdump -Z root -nn -r "$ev/lo.pcap" >"$ev/pcap.txt" 2>&1 || true

# Counters live inside the rule expression list, not on the rule object.
if nft -j list ruleset >"$ev/nft-ruleset-after.json" 2>/dev/null; then
    redirect_hits="$(jsonq '[.nftables[] | select(has("rule")) | .rule.expr
        | select(any(.[]?; has("redirect")))
        | [.[] | select(has("counter")) | .counter.packets] | add] | add // 0' \
        "$ev/nft-ruleset-after.json")"
    exempt_hits="$(jsonq '[.nftables[] | select(has("rule")) | .rule.expr
        | select(any(.[]?; has("return")))
        | [.[] | select(has("counter")) | .counter.packets] | add] | add // 0' \
        "$ev/nft-ruleset-after.json")"
    record redirect-counters "$([[ "$redirect_hits" -gt 0 && "$exempt_hits" -gt 0 ]] && echo true || echo false)" \
        "redirected packets=$redirect_hits exempted packets=$exempt_hits"
    cp "$ev/nft-ruleset-after.json" "$ev/nft-ruleset.json"
    nft list ruleset >"$ev/nft-ruleset.txt"
fi

# D8: the resolver reads the live ruleset and proves the identity it can use.
resolver_log="$ev/resolver.log"
(
    export CFIP_LIB_DIR="$stage/usr/libexec/cf-ip"
    export CFIP_RUNTIME_DIR="$ev/rt" CFIP_STATUS_DIR="$ev/st"
    # shellcheck source=/dev/null
    source "$stage/usr/bin/cf-ip-auto-v2"
    iptables-save() { return 1; }
    CFIP_DP_NFT_JSON_FIXTURE="$ev/nft-ruleset.json"
    CFIP_IP_TYPE=ipv4
    CFIP_MEASUREMENT_CANDIDATE_IPS="127.0.0.2 127.0.0.9"
    CFIP_PROBE_EXEC="$stage/usr/libexec/cf-ip/probe-exec"
    CFIP_DP_DROPPER="$stage/dropper.sh"
    cfip_dp_capture
    printf 'mode=%s reason=%s proven=%s uid=%s gid=%s\n' \
        "$CFIP_DP_MODE" "$CFIP_DP_REASON" "$CFIP_DP_PROVEN" "${CFIP_DP_UID:-}" "${CFIP_DP_GID:-}"
    compiled="$(cfip_dp_compile "$(cat "$ev/nft-ruleset.json")" '["127.0.0.2","127.0.0.9"]' true)"
    printf 'walk_gid0=%s walk_gid65534=%s\n' \
        "$(cfip_dp_walk "$compiled" 0 0 4)" "$(cfip_dp_walk "$compiled" 0 65534 4)"
    CFIP_MEASUREMENT_PATH_FINGERPRINT="$CFIP_DP_FINGERPRINT"
    first="$CFIP_DP_FINGERPRINT"
    cfip_dp_capture
    printf 'fingerprint_stable=%s ' "$([[ "$first" == "$CFIP_DP_FINGERPRINT" ]] && echo true || echo false)"
    cfip_dp_check
    printf 'check_rc=%s\n' "$?"
) >"$resolver_log" 2>&1 || true
cat "$resolver_log"
grep -q 'mode=identity reason=identity_exempt proven=true uid=0 gid=65534' "$resolver_log" &&
    record resolver-live-ruleset true "identity 0:65534 proven on the live ruleset" ||
    record resolver-live-ruleset false "$(tr '\n' ' ' <"$resolver_log")"
grep -q 'walk_gid0=intercept walk_gid65534=direct' "$resolver_log" &&
    record resolver-walk-proof true "gid 0 intercepts, gid 65534 is direct" ||
    record resolver-walk-proof false "$(grep walk_ "$resolver_log" || true)"
grep -q 'fingerprint_stable=true check_rc=0' "$resolver_log" &&
    record resolver-fingerprint true "live counters did not change the path fingerprint" ||
    record resolver-fingerprint false "$(grep fingerprint_stable "$resolver_log" || true)"

# No service error may be silently ignored: a TLS failure would make the
# answering-endpoint assertions meaningless.
if jsonq -e 'select(has("error"))' "$log" >/dev/null 2>&1; then
    record tls-endpoints-clean false "$(jsonq -r 'select(has("error")) | .service+": "+.error' "$log" | head -3 | tr '\n' ' ')"
else
    record tls-endpoints-clean true "all accepted connections completed TLS"
fi

if ((FAILED > 0)); then
    echo "layer D: $FAILED failed checks (see scenarios.ndjson)" >"$ev/summary.txt"
    exit 1
fi
echo "layer D: all checks passed ($(jsonq -s 'length' "$ev/scenarios.ndjson") checks)" >"$ev/summary.txt"
