#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_REAL_JQ="$(command -v jq)"
mkdir "$TMP/bin"
cat >"$TMP/bin/jq" <<'JQ_WRAPPER'
#!/bin/sh
for arg in "$@"; do
    case "$arg" in *'test('*|*'match('*|*'capture('*|*'scan('*|*'splits('*|*'sub('*|*'gsub('*)
        echo 'fixture: optional jq regex support unavailable' >&2; exit 5 ;;
    esac
done
exec "$CFIP_REAL_JQ" "$@"
JQ_WRAPPER
chmod +x "$TMP/bin/jq"
export PATH="$TMP/bin:$PATH"
for name in rill-context-fingerprint operational-history v2-observation prefix-colo-intelligence; do
    bash "$ROOT/tests/$name.sh"
done
# The generic validation pipeline must also stay free of regex-only jq calls.
bash "$ROOT/tests/validation-probes.sh"
bash "$ROOT/tests/validation-targets-autodetect.sh"
export CFIP_STATUS_DIR="$TMP/status"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/adaptive-measurement.sh"
filter="$(cfip_jq_trim_filter)"
jq -ne --argjson cases '[
 ["", ""], [" \t\r\n", ""], ["  x y  ", "x y"],
 ["\u0085\u00a0\u1680foo \u2003 bar\u2028", "foo \u2003 bar"],
 ["\u2000foo\u2029", "foo"], ["\u202ffoo\u205f", "foo"],
 ["\u3000foo\u3000", "foo"], ["\u001cfoo\u001d", "\u001cfoo\u001d"],
 ["\u200bfoo\ufeff", "\u200bfoo\ufeff"], ["  Ä.Example  ", "Ä.Example"]
]' "$filter"'$cases | all(.[]; (.[0] | cfip_trim) == .[1])' >/dev/null
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
cfip_rill_context_json(){ return 23; }
if cfip_rill_context_fingerprint >"$TMP/hash"; then echo 'failed context was hashed as a valid fingerprint' >&2; exit 1; fi
test ! -s "$TMP/hash"
cfip_rill_context_json(){ :; }
if cfip_rill_context_fingerprint >"$TMP/hash"; then echo 'empty context was hashed as a valid fingerprint' >&2; exit 1; fi
test ! -s "$TMP/hash"

# Adaptive planning used to call jq's regex test() only on the rill stratum.
cat >"$TMP/adaptive-input.json" <<'JSON'
[
  {"ip":"203.0.113.10","family":"ipv4","cfstRank":1,"sources":["rill"],"sourceCount":1},
  {"ip":"203.0.113.11","family":"ipv4","cfstRank":2,"sources":["cfst"],"sourceCount":1}
]
JSON
export CFIP_IP_COUNT=1 CFIP_IP_TYPE=ipv4 CFIP_ADAPTIVE_MEASUREMENT_MODE=shadow
export CFIP_ADAPTIVE_NOW=1000 CFIP_ADAPTIVE_CONTEXT_FINGERPRINT=ctx CFIP_RUN_ID=portable-jq
export CFIP_ADAPTIVE_TARGET_RATIO_PERCENT=25 CFIP_ADAPTIVE_MIN_PROBE_COUNT=1
export CFIP_ADAPTIVE_MAX_PROBE_COUNT=2 CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT=10
cfip_adaptive_write_plan "$TMP/adaptive-input.json" "$TMP/adaptive-plan.json"
jq -e '.success==true and (.selectedIps|length)>0' "$TMP/adaptive-plan.json" >/dev/null

# Ranking with a comma-separated preferred-colo list must compare real colos.
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"
cat >"$TMP/native-input.json" <<'JSON'
[{"ip":"203.0.113.10","eligible":true,"reviewed":true,"review":{"flaky":false},
  "colo":"AMS","colos":["AMS"],
  "probeSummary":{"worstTotalMs":90,"totalMs":90,"ttfbMs":20,"failureRate":0}}]
JSON
CFIP_VALIDATION_MODE=generic CFIP_SPEEDTEST_CFCOLO='FRA,AMS,LAX,SJC' CFIP_ANCHOR_COLOS_JSON='["AMS"]' \
  cfip_native_rank "$TMP/native-input.json" "$TMP/native-ranked.json"
jq -e '.[0].ip=="203.0.113.10" and .[0].nativeRank==1' "$TMP/native-ranked.json" >/dev/null

# Shortlist helpers receive JSON text, not file paths.
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/validation-targets.sh"
probed='[{"ip":"203.0.113.10","family":"ipv4","eligible":true,"origin":"dns-anchor","dnsAnchor":true,"colo":"AMS","colos":["AMS"],"probeSummary":{"worstTotalMs":100,"totalMs":100,"ttfbMs":20}},{"ip":"203.0.113.11","family":"ipv4","eligible":true,"colo":"FRA","colos":["FRA"],"probeSummary":{"worstTotalMs":200,"totalMs":200,"ttfbMs":30}}]'
test "$(cfip_vt_anchor_colos "$probed")" = '["AMS"]'
test "$(cfip_vt_select_shortlist "$probed" 1 '["AMS"]')" = '["203.0.113.10"]'
echo 'Runtime JSON paths work without regex; Unicode whitespace and failed fingerprint inputs retain their contracts'
