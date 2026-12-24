#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Layer A: resolver decisions on structured ruleset fixtures.
#
# Drives the real cfip_dp_capture against every fixture in
# fixtures/manifest.json. The fixtures are real `nft -j list ruleset` dumps, so
# this layer checks rule reading, not packet handling; layer D proves the rule
# behaviour on a real kernel. The executor check inside the resolver is a stub
# here and is exercised for real in layers B and D.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
here="$root/tests/simulation"
out="${SIM_OUT:-$here/evidence/layer-a}"
mkdir -p "$out"

libdir="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
fixtures="$here/fixtures"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/rt" "$tmp/st"

export CFIP_LIB_DIR="$libdir" CFIP_RUNTIME_DIR="$tmp/rt" CFIP_STATUS_DIR="$tmp/st"
# shellcheck source=/dev/null
source "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"

# The fixtures are the only firewall source in this layer.
nft() { return 1; }
iptables-save() { return 1; }
ip6tables-save() { return 1; }
iptables-legacy-save() { return 127; }
ip6tables-legacy-save() { return 127; }
uci() { return 0; }
ip() {
    local target="${4:-}"
    case "$1 $2" in
        "-4 route") echo "$target via 192.168.1.1 dev eth0 src 192.168.1.2" ;;
        "-6 route") echo "$target via fe80::1 dev eth0 src 240e::2" ;;
        *) : ;;
    esac
}

cat >"$tmp/probe-exec" <<'SH'
#!/bin/sh
# Resolver-side stub only: reports the id the resolver asked for. Whether that
# id is really reached is proven by layers B and D with the real probe-exec.
case "${CFIP_DP_MODE:-}" in
    identity) printf '%s:%s\n' "${CFIP_DP_UID:-0}" "${CFIP_DP_GID:-}"; exit 0 ;;
esac
exec "$@"
SH
chmod +x "$tmp/probe-exec"

results="$out/cases.ndjson"
: >"$results"
failures=0

# $1 manifest entry JSON, $2 fixture file, $3 label
check_case() {
    local entry="$1" file="$2" label="$3"
    local ipType candidates bypass mode legacy proven reason uid gid markDetected
    ipType="$(jsonq -r '.ipType' <<<"$entry")"
    candidates="$(jsonq -r '.candidates // ""' <<<"$entry")"
    # Existing mechanism cases used an empty scope as "no destination-scoped
    # rule". Supply one family-valid address when the expected result is
    # proven; explicit pending/blocked empty-scope cases stay untouched.
    if [[ -z "$candidates" && "$(jsonq -r '.expect.proven' <<<"$entry")" == true ]]; then
        case "$ipType" in
            ipv6) candidates="2606:4700::1111" ;;
            both) candidates="1.1.1.1 2606:4700::1111" ;;
            *) candidates="1.1.1.1" ;;
        esac
    fi
    bypass="$(jsonq -r '.bypass // "1"' <<<"$entry")"
    CFIP_PROBE_EXEC="$tmp/probe-exec"
    CFIP_DP_NFT_JSON_FIXTURE="$file" CFIP_IP_TYPE="$ipType" \
        CFIP_MEASUREMENT_CANDIDATE_IPS="$candidates" CFIP_BYPASS_PROXY="$bypass" \
        cfip_dp_capture || true
    mode="$(jsonq -r '.expect.mode' <<<"$entry")"
    legacy="$(jsonq -r '.expect.legacy' <<<"$entry")"
    proven="$(jsonq -r '.expect.proven' <<<"$entry")"
    reason="$(jsonq -r '.expect.reason // ""' <<<"$entry")"
    uid="$(jsonq -r '.expect.uid // ""' <<<"$entry")"
    gid="$(jsonq -r '.expect.gid // ""' <<<"$entry")"
    markDetected="$(jsonq -r '.expect.markDetected // false' <<<"$entry")"
    local got_mode="$CFIP_DP_MODE" got_legacy got_proven="$CFIP_DP_PROVEN" got_reason="$CFIP_DP_REASON"
    got_legacy="$(cfip_dp_legacy_mode)"
    local ok=true detail=""
    [[ "$got_mode" == "$mode" ]] || { ok=false; detail+="mode=$got_mode want=$mode; "; }
    [[ "$got_legacy" == "$legacy" ]] || { ok=false; detail+="legacy=$got_legacy want=$legacy; "; }
    [[ "$got_proven" == "$proven" ]] || { ok=false; detail+="proven=$got_proven want=$proven; "; }
    if [[ -n "$reason" && "$got_reason" != "$reason" ]]; then
        ok=false; detail+="reason=$got_reason want=$reason; "
    fi
    if [[ -n "$uid" && "$CFIP_DP_UID" != "$uid" ]]; then
        ok=false; detail+="uid=${CFIP_DP_UID} want=$uid; "
    fi
    if [[ -n "$gid" && "$CFIP_DP_GID" != "$gid" ]]; then
        ok=false; detail+="gid=${CFIP_DP_GID} want=$gid; "
    fi
    if [[ "$markDetected" == true && "$CFIP_DP_MARK_DETECTED" != true ]]; then
        ok=false; detail+="markDetected=${CFIP_DP_MARK_DETECTED} want=true; "
    fi
    jsonq -cn --arg label "$label" --arg fixture "$(basename "$file")" --arg ipType "$ipType" \
        --arg candidates "$candidates" --arg bypass "$bypass" --arg mode "$got_mode" \
        --arg legacy "$got_legacy" --argjson proven "$got_proven" --arg reason "$got_reason" \
        --arg uid "${CFIP_DP_UID:-}" --arg gid "${CFIP_DP_GID:-}" \
        --argjson markDetected "$CFIP_DP_MARK_DETECTED" --argjson ok "$ok" --arg detail "$detail" \
        '{label:$label,fixture:$fixture,ipType:$ipType,candidates:$candidates,bypass:$bypass,
          mode:$mode,legacy:$legacy,proven:$proven,reason:$reason,uid:$uid,gid:$gid,
          markDetected:$markDetected,ok:$ok,detail:$detail}' >>"$results"
    if [[ "$ok" == true ]]; then
        printf 'PASS layer-a %s\n' "$label"
    else
        printf 'FAIL layer-a %s: %s\n' "$label" "$detail" >&2
        failures=$((failures + 1))
    fi
}

while IFS= read -r entry; do
    name="$(jsonq -r '.name' <<<"$entry")"
    check_case "$entry" "$fixtures/$name.json" "fixture:$name"
done < <(jsonq -c '.fixtures[]' "$fixtures/manifest.json")

index=0
while IFS= read -r entry; do
    index=$((index + 1))
    name="$(jsonq -r '.name' <<<"$entry")"
    check_case "$entry" "$fixtures/$name.json" "case:$name#$index"
done < <(jsonq -c '.extraCases[]' "$fixtures/manifest.json")

# The two hand-written/real mix must be visible in the evidence, not implied.
jsonq -r '.fixtures[] | [.name,.origin,.mechanism] | @tsv' "$fixtures/manifest.json" >"$out/fixture-origins.tsv"

# Existing fixture-based regression suite: the simulation layer must not change
# any decision the repository already pins.
if bash "$root/tests/measurement-direct-path.sh" >"$out/measurement-direct-path.log" 2>&1; then
    printf 'PASS layer-a regression:measurement-direct-path\n'
    printf '{"label":"regression:measurement-direct-path","ok":true}\n' >>"$results"
else
    printf 'FAIL layer-a regression:measurement-direct-path (see measurement-direct-path.log)\n' >&2
    printf '{"label":"regression:measurement-direct-path","ok":false}\n' >>"$results"
    failures=$((failures + 1))
fi

# Fixtures must still be reproducible from their nft sources.
if bash "$here/generate-fixtures.sh" --check >"$out/fixture-check.log" 2>&1; then
    printf 'PASS layer-a fixture-reproducibility\n'
else
    cat "$out/fixture-check.log" >&2
    printf 'FAIL layer-a fixture-reproducibility\n' >&2
    failures=$((failures + 1))
fi

total="$(jsonq -s 'length' "$results")"
passed="$(jsonq -s 'map(select(.ok)) | length' "$results")"
if ((failures > 0)); then
    echo "layer A: $passed/$total checks passed, $failures failed" | tee "$out/summary.txt" >&2
    exit 1
fi
echo "layer A: $passed/$total checks passed" | tee "$out/summary.txt"
