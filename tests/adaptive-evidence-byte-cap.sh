#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"; tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
export CFIP_STATUS_DIR="$tmp" CFIP_ADAPTIVE_EVIDENCE_MAX_BYTES=1200
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/adaptive-measurement.sh"
pad="$(printf '%080d' 0 | tr 0 x)"
jsonq -n --arg pad "$pad" '[range(1;12)|{seq:.,padding:$pad}]' >"$tmp/evidence.json"
cfip_adaptive_write_evidence "$tmp/evidence.json"
test "$(wc -c <"$CFIP_ADAPTIVE_EVIDENCE_FILE" | tr -d ' ')" -le 1200
test "$(jsonq '.[0].seq' "$CFIP_ADAPTIVE_EVIDENCE_FILE")" -gt 1
test "$(jsonq '.[-1].seq' "$CFIP_ADAPTIVE_EVIDENCE_FILE")" = 11
test "$(cfip_adaptive_evidence_json | jsonq 'length')" -gt 0
echo 'Adaptive evidence is bounded at write time and retains newest records'
