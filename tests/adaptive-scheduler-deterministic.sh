#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"; tmp="$(mktemp -d)"; trap 'rm -rf "$tmp" || true' EXIT
export CFIP_STATUS_DIR="$tmp"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/adaptive-measurement.sh"
printf '%s\n' '[{"ip":"192.0.2.1","family":"ipv4","cfstRank":2,"sourceReliability":0.7},{"ip":"192.0.2.2","family":"ipv4","cfstRank":1,"sourceReliability":0.4},{"ip":"2001:db8::1","family":"ipv6","cfstRank":3,"previousWinner":true}]' >"$tmp/input.json"
cfip_adaptive_orders_json "$tmp/input.json" >"$tmp/one.json"
cfip_adaptive_orders_json "$tmp/input.json" >"$tmp/two.json"
cmp "$tmp/one.json" "$tmp/two.json"
test "$(jsonq -r '.adaptiveOrder|length' "$tmp/one.json")" = 3
echo 'Adaptive scheduler deterministic contract passed'
