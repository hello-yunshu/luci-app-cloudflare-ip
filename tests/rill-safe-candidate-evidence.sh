#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Safe candidate evidence contract.
#
# Missing, null, non-numeric, negative, non-finite and clearly out-of-range
# measurements are insufficient evidence. They must never be treated as zero
# (i.e. perfect) latency, must never enter the Rill safe envelope, and the
# multi-IP completion must still publish the requested number of verified rows.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
export CFIP_STATUS_DIR="$TMP" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_LOG_FILE="$TMP/log"
mkdir -p "$CFIP_RUNTIME_DIR"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
export CFIP_RILL_ENABLED=true CFIP_RILL_MODE=assisted CFIP_RILL_SAFE_TOP_K=6 CFIP_IP_COUNT=4
export CFIP_RILL_QUALIFICATION_FILE="$TMP/qualification.json" CFIP_RILL_HISTORY_FILE="$TMP/history.json"
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json"
CFIP_NATIVE_FILE="$TMP/native.json" CFIP_RILL_FILE="$TMP/rill.json"
CFIP_SELECTED_FILE="$TMP/selected.json" CFIP_DECISION_FILE="$TMP/decision.json"
printf '%s\n' '{"state":"shadow-qualified","validFeedback":40,"attributedFeedback":40,"delayedCompleted":40,"errors":0}' | jsonq '. + {evaluationHealth:"healthy",evaluationFreshAt:(now|floor)}' > "$CFIP_RILL_QUALIFICATION_FILE"
printf '%s\n' '{"104.16.0.9":{"consecutiveFailures":3}}' > "$CFIP_RILL_HISTORY_FILE"
cfip_rill_status_json() {
  jsonq -cn --arg schema "$(sha256sum "$CFIP_RILL_SCHEMA_FILE" | awk '{print $1}')" '{available:true,state:"healthy",health:"healthy",healthHealthy:true,resourcePressure:false,featureSchemaVersion:2,featureSchemaHash:$schema,modelGeneration:2,qualificationState:"shadow-qualified",resetRequired:false}'
}
cat > "$CFIP_NATIVE_FILE" <<'JSON'
[
  {"ip":"104.16.1.1","nativeRank":1,"eligible":true,"lossRate":0.01,"downloadMBps":20,"probeSummary":{"connectMs":10,"tlsMs":12,"ttfbMs":30,"totalMs":60}},
  {"ip":"104.16.1.2","nativeRank":2,"eligible":true,"lossRate":0.02,"downloadMBps":18,"probeSummary":{"connectMs":11,"tlsMs":13,"ttfbMs":32,"totalMs":62}},
  {"ip":"104.16.1.3","nativeRank":3,"eligible":true,"lossRate":0.02,"downloadMBps":17,"probeSummary":{"connectMs":12,"tlsMs":14,"ttfbMs":34,"totalMs":64}},
  {"ip":"104.16.1.4","nativeRank":4,"eligible":true,"downloadMBps":16,"probeSummary":{"connectMs":12,"tlsMs":14,"ttfbMs":34,"totalMs":64}},
  {"ip":"104.16.1.5","nativeRank":5,"eligible":true,"lossRate":0.02,"downloadMBps":16,"probeSummary":{"connectMs":12,"tlsMs":14,"ttfbMs":null,"totalMs":64}},
  {"ip":"104.16.1.6","nativeRank":6,"eligible":true,"lossRate":0.02,"downloadMBps":16,"probeSummary":{"connectMs":12,"tlsMs":14,"ttfbMs":34,"totalMs":"64"}},
  {"ip":"104.16.1.7","nativeRank":7,"eligible":true,"lossRate":0.02,"downloadMBps":16,"probeSummary":{"connectMs":-1,"tlsMs":14,"ttfbMs":34,"totalMs":64}},
  {"ip":"104.16.1.8","nativeRank":8,"eligible":true,"lossRate":0.02,"downloadMBps":16,"probeSummary":{"connectMs":12,"tlsMs":14,"ttfbMs":34,"totalMs":1000000000}},
  {"ip":"104.16.1.9","nativeRank":9,"eligible":true,"lossRate":0.02,"downloadMBps":16}
]
JSON

# 1. The shared rule keeps exactly the three fully measured candidates.
cfip_rill_safe_candidates_json "$CFIP_NATIVE_FILE" 9 | jsonq -c 'map(.ip)' > "$TMP/safe-ips"
test "$(cat "$TMP/safe-ips")" = '["104.16.1.1","104.16.1.2","104.16.1.3"]'

# 2. An empty evidence set must not invent safety.
printf '%s\n' '[{"ip":"104.16.2.1","eligible":true,"probeSummary":{"totalMs":5}}]' > "$TMP/incomplete.json"
test "$(cfip_rill_safe_candidates_json "$TMP/incomplete.json" 3 | jsonq 'length')" = 0

# 3. Requested 4 IPs, safe envelope only 3: the Runtime decision stays primary,
# the safe three are published and the shortfall is filled from the Native
# ranking without dropping metadata.
cat > "$CFIP_RILL_FILE" <<'JSON'
{"success":true,"decisionId":"safe-scope","selectedActionId":"104.16.1.2","runtimeSelectedActionId":"104.16.1.2","runtimeTopScoredActionId":"104.16.1.1","actionScope":"safe","scopeIps":["104.16.1.1","104.16.1.2","104.16.1.3"],"generation":7,"candidates":[
  {"ip":"104.16.1.1","rillRank":1,"rillScore":0.9},
  {"ip":"104.16.1.2","rillRank":2,"rillScore":0.8},
  {"ip":"104.16.1.3","rillRank":3,"rillScore":0.7},
  {"ip":"104.16.1.4","rillRank":null,"rillScore":null},
  {"ip":"104.16.1.5","rillRank":null,"rillScore":null},
  {"ip":"104.16.1.6","rillRank":null,"rillScore":null},
  {"ip":"104.16.1.7","rillRank":null,"rillScore":null},
  {"ip":"104.16.1.8","rillRank":null,"rillScore":null},
  {"ip":"104.16.1.9","rillRank":null,"rillScore":null}
]}
JSON
cfip_rill_safe_candidates_json "$CFIP_NATIVE_FILE" "$CFIP_RILL_SAFE_TOP_K" > "$CFIP_RILL_FILE.safe"
export CFIP_ASSISTED_SAFE_FILE="$CFIP_RILL_FILE.safe"
select_assisted_candidates
test "$(jsonq -r 'length' "$CFIP_SELECTED_FILE")" = 4
test "$(jsonq -r '.[0].ip' "$CFIP_SELECTED_FILE")" = 104.16.1.2
test "$(jsonq -r '.[1].ip' "$CFIP_SELECTED_FILE")" = 104.16.1.1
test "$(jsonq -r '.[2].ip' "$CFIP_SELECTED_FILE")" = 104.16.1.3
test "$(jsonq -r '.[3].ip' "$CFIP_SELECTED_FILE")" = 104.16.1.4
test "$(jsonq -r '.[3].probeSummary.totalMs' "$CFIP_SELECTED_FILE")" = 64
build_decision
test "$(jsonq -r .effectiveMode "$CFIP_DECISION_FILE")" = assisted
test "$(jsonq -r .authorityActionId "$CFIP_DECISION_FILE")" = 104.16.1.2
test "$(jsonq -r .runtimeSelectedActionId "$CFIP_DECISION_FILE")" = 104.16.1.2
test "$(jsonq -r .runtimeTopScoredActionId "$CFIP_DECISION_FILE")" = 104.16.1.1
test "$(jsonq -r .feedbackEligible "$CFIP_DECISION_FILE")" = true

# 4. No safe candidate at all: Native order is restored and assisted is not
# claimed, even though a ranking exists.
unset CFIP_ASSISTED_SAFE_FILE
printf '%s\n' '[{"ip":"104.16.3.1","nativeRank":1,"eligible":true,"probeSummary":{"totalMs":5}}]' > "$CFIP_NATIVE_FILE"
cat > "$CFIP_RILL_FILE" <<'JSON'
{"success":true,"decisionId":"no-safe","selectedActionId":"104.16.3.1","runtimeSelectedActionId":"104.16.3.1","actionScope":"native","scopeIps":["104.16.3.1"],"generation":8,"candidates":[{"ip":"104.16.3.1","rillRank":1,"rillScore":3}]}
JSON
select_assisted_candidates
test "$(jsonq -r '.[0].ip' "$CFIP_SELECTED_FILE")" = 104.16.3.1
build_decision
test "$(jsonq -r .effectiveMode "$CFIP_DECISION_FILE")" = shadow
test "$(jsonq -r .fallbackReason "$CFIP_DECISION_FILE")" = no_safe_candidate
test "$(jsonq -r .confidenceLevel "$CFIP_DECISION_FILE")" = medium

echo 'Rill safe candidate evidence and multi-IP completion contract passed'
