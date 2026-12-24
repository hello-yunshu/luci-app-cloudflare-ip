#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail
CFST="${1:?CFST binary path required}"; INPUT="${2:?input path required}"; ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
OUT="$TMP/result.csv"
test -x "$CFST"; grep -Eq '/32$' "$INPUT"; grep -Eq '/128$' "$INPUT"
timeout 45 "$CFST" -f "$INPUT" -n 4 -t 1 -dn 1 -dt 1 -tll 0 -o "$OUT"
test -s "$OUT"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"
CFIP_INPUT_POOL_FILE="$TMP/pool.json"
jsonq -Rn '[inputs|select(length>0)|{ip:(split("/")[0]),family:(if contains(":") then "ipv6" else "ipv4" end)}]' <"$INPUT" >"$CFIP_INPUT_POOL_FILE"
cfip_parse_cfst "$TMP/parsed.json" tcp 8 "$OUT:auto"
jsonq -e 'type=="array"' "$TMP/parsed.json" >/dev/null
if [[ -n "${CFST_EVIDENCE_DIR:-}" ]]; then
    mkdir -p "$CFST_EVIDENCE_DIR"
    cp "$INPUT" "$CFST_EVIDENCE_DIR/input.txt"
    cp "$OUT" "$CFST_EVIDENCE_DIR/result.csv"
    cp "$TMP/parsed.json" "$CFST_EVIDENCE_DIR/parsed.json"
fi
echo 'real CFST execution and CandidateObservation parse passed'
