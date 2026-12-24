#!/usr/bin/env bash
# Runtime JSON paths must stay independent of external JSON tools. The PATH
# shim below fails loudly if any caller tries to launch the legacy helper.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/bin"
legacy_helper="$(printf 'j%s' 'q')"
cat >"$TMP/bin/$legacy_helper" <<'SH'
#!/bin/sh
echo 'runtime attempted to launch a forbidden JSON helper' >&2
exit 97
SH
chmod +x "$TMP/bin/$legacy_helper"
export PATH="$TMP/bin:$PATH"
export CFIP_STATUS_DIR="$TMP/status"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/adaptive-measurement.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/source.sh"

# Failed or empty context must not produce a fingerprint.
cfip_rill_context_json(){ return 23; }
if cfip_rill_context_fingerprint >"$TMP/hash"; then
    echo 'failed context was hashed as a valid fingerprint' >&2
    exit 1
fi
test ! -s "$TMP/hash"
cfip_rill_context_json(){ :; }
if cfip_rill_context_fingerprint >"$TMP/hash"; then
    echo 'empty context was hashed as a valid fingerprint' >&2
    exit 1
fi
test ! -s "$TMP/hash"

# Adaptive planning must produce a complete plan without regex-only helpers.
cat >"$TMP/adaptive-input.json" <<'JSON'
[
  {"ip":"203.0.113.10","family":"ipv4","cfstRank":1,"sources":["rill"],"sourceCount":1},
  {"ip":"203.0.113.11","family":"ipv4","cfstRank":2,"sources":["cfst"],"sourceCount":1}
]
JSON
export CFIP_IP_COUNT=1 CFIP_IP_TYPE=ipv4 CFIP_ADAPTIVE_MEASUREMENT_MODE=shadow
export CFIP_ADAPTIVE_NOW=1000 CFIP_ADAPTIVE_CONTEXT_FINGERPRINT=ctx CFIP_RUN_ID=portable-json
export CFIP_ADAPTIVE_TARGET_RATIO_PERCENT=25 CFIP_ADAPTIVE_MIN_PROBE_COUNT=1
export CFIP_ADAPTIVE_MAX_PROBE_COUNT=2 CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT=10
cfip_adaptive_write_plan "$TMP/adaptive-input.json" "$TMP/adaptive-plan.json"
python3 - "$TMP/adaptive-plan.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data.get("success") is True and len(data.get("selectedIps") or []) > 0, data
PY

# Ranking with a comma-separated preferred-colo list must compare real colos.
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"
cat >"$TMP/native-input.json" <<'JSON'
[{"ip":"203.0.113.10","eligible":true,"reviewed":true,"review":{"flaky":false},
  "colo":"AMS","colos":["AMS"],
  "probeSummary":{"worstTotalMs":90,"totalMs":90,"ttfbMs":20,"failureRate":0}}]
JSON
CFIP_VALIDATION_MODE=generic CFIP_SPEEDTEST_CFCOLO='FRA,AMS,LAX,SJC' CFIP_ANCHOR_COLOS_JSON='["AMS"]' \
  cfip_native_rank "$TMP/native-input.json" "$TMP/native-ranked.json"
python3 - "$TMP/native-ranked.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data[0].get("ip") == "203.0.113.10" and data[0].get("nativeRank") == 1, data
PY

# Shortlist helpers receive JSON text, not file paths.
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/validation-targets.sh"
probed='[{"ip":"203.0.113.10","family":"ipv4","eligible":true,"origin":"dns-anchor","dnsAnchor":true,"colo":"AMS","colos":["AMS"],"probeSummary":{"worstTotalMs":100,"totalMs":100,"ttfbMs":20}},{"ip":"203.0.113.11","family":"ipv4","eligible":true,"colo":"FRA","colos":["FRA"],"probeSummary":{"worstTotalMs":200,"totalMs":200,"ttfbMs":30}}]'
test "$(cfip_vt_anchor_colos "$probed")" = '["AMS"]'
test "$(cfip_vt_select_shortlist "$probed" 1 '["AMS"]')" = '["203.0.113.10"]'
echo 'Runtime JSON paths work without external JSON tools; fingerprint failures retain their contracts'