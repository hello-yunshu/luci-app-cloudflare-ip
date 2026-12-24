#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# The 257th candidate is not cosmetic: a destination-scoped redirect that only
# covers that address must invalidate the whole-run authoritative path.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/runtime" "$TMP/status"
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
export CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_STATUS_DIR="$TMP/status"
# shellcheck source=/dev/null
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"

ip() {
    case "$2 $3" in
        "rule show") printf '0: from all lookup local\n32766: from all lookup main\n' ;;
        "route get") printf '%s via 192.0.2.1 dev eth0 src 192.0.2.2\n' "${4:-}" ;;
        *) return 0 ;;
    esac
}
uci() { printf '0\n'; }
iptables-save() { return 127; }
ip6tables-save() { return 127; }
iptables-legacy-save() { return 127; }
ip6tables-legacy-save() { return 127; }
nft() { return 1; }
CFIP_PROBE_EXEC="$TMP/probe-exec"
cat >"$CFIP_PROBE_EXEC" <<'SH'
#!/bin/sh
exec "$@"
SH
chmod +x "$CFIP_PROBE_EXEC"

python3 - "$TMP" <<'PY'
import ipaddress, json, pathlib, sys
root = pathlib.Path(sys.argv[1])
ips = [str(x) for i, x in enumerate(ipaddress.ip_network('104.16.0.0/12').hosts()) if i < 512]
assert len(ips) == 512
target = ips[256]
ruleset = {'nftables': [
    {'metainfo': {'version': '1.1.3', 'json_schema_version': 1}},
    {'table': {'family': 'inet', 'name': 'fixture', 'handle': 1}},
    {'chain': {'family': 'inet', 'table': 'fixture', 'name': 'output', 'handle': 1,
               'type': 'nat', 'hook': 'output', 'prio': -100, 'policy': 'accept'}},
    {'rule': {'family': 'inet', 'table': 'fixture', 'chain': 'output', 'handle': 2,
              'expr': [
                  {'match': {'op': '==', 'left': {'payload': {'protocol': 'ip', 'field': 'daddr'}},
                             'right': target}},
                  {'match': {'op': '==', 'left': {'payload': {'protocol': 'tcp', 'field': 'dport'}},
                             'right': 443}},
                  {'redirect': {'port': 7892}}]}}
]}
(root / 'ruleset.json').write_text(json.dumps(ruleset))
(root / 'ips.json').write_text(json.dumps(ips))
PY

CFIP_BYPASS_PROXY=1 CFIP_IP_TYPE=ipv4 CFIP_DP_NFT_JSON_FIXTURE="$TMP/ruleset.json"
mapfile -t IPS < <(jsonq -r '.[]' "$TMP/ips.json")
first256="$(IFS=,; printf '%s' "${IPS[*]:0:256}")"
all512="$(IFS=,; printf '%s' "${IPS[*]}")"

CFIP_MEASUREMENT_CANDIDATE_IPS="$first256" cfip_dp_capture authoritative
[[ "$CFIP_DP_PROVEN" == true ]] || {
    echo "FAIL fixture did not exclude the first 256 addresses: $CFIP_DP_MODE/$CFIP_DP_REASON" >&2
    exit 1
}
printf 'ok control: first 256 excluded redirect, proven=%s\n' "$CFIP_DP_PROVEN"

CFIP_MEASUREMENT_CANDIDATE_IPS="$all512" cfip_dp_capture authoritative
if [[ "$CFIP_DP_PROVEN" == true || "$CFIP_DP_MODE" != unsupported ]]; then
    echo "FAIL 257th candidate intervention was silently omitted: mode=$CFIP_DP_MODE proven=$CFIP_DP_PROVEN reason=$CFIP_DP_REASON" >&2
    jsonq -r '"scope_count=\(.|length) first=\(.[0]) last=\(.[-1])"' <<<"$CFIP_DP_SCOPE_JSON" >&2 || true
    printf 'scope_raw_length=%s complete=%s\n' "${#CFIP_MEASUREMENT_CANDIDATE_IPS}" "${CFIP_DP_SCOPE_COMPLETE:-}" >&2
    cfip_dp_compile "$CFIP_DP_SNAPSHOT_JSON" "$CFIP_DP_SCOPE_JSON" true | grep -E $'R\t.*\toutput\t' >&2 || true
    cfip_dp_compile "$CFIP_DP_SNAPSHOT_JSON" "$CFIP_DP_SCOPE_JSON" true | awk -F '\t' '$5=="output" && $8=="int" {print}' >&2 || true
    exit 1
fi
printf 'ok 257th candidate changes authoritative result: mode=%s reason=%s\n' \
    "$CFIP_DP_MODE" "$CFIP_DP_REASON"

echo 'PASS 257th-candidate intervention counterexample'
