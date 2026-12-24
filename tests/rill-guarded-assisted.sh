#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
export CFIP_STATUS_DIR="$TMP" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_LOG_FILE="$TMP/log"
mkdir -p "$CFIP_RUNTIME_DIR"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"

export CFIP_RILL_ENABLED=true CFIP_RILL_MODE=assisted CFIP_RILL_SAFE_TOP_K=2 CFIP_IP_COUNT=1
export CFIP_RILL_QUALIFICATION_FILE="$TMP/qualification.json" CFIP_RILL_HISTORY_FILE="$TMP/history.json"
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json"
CFIP_NATIVE_FILE="$TMP/native.json" CFIP_RILL_FILE="$TMP/rill.json"
printf '%s\n' '{"state":"shadow-qualified","validFeedback":40,"attributedFeedback":40,"delayedCompleted":40,"errors":0}' | jsonq '. + {evaluationHealth:"healthy",evaluationFreshAt:(now|floor)}' > "$CFIP_RILL_QUALIFICATION_FILE"
printf '%s\n' '{"203.0.113.9":{"consecutiveFailures":0}}' > "$CFIP_RILL_HISTORY_FILE"
cfip_rill_status_json() {
  jsonq -cn --arg schema "$(sha256sum "$CFIP_RILL_SCHEMA_FILE" | awk '{print $1}')" '{available:true,state:"healthy",health:"healthy",healthHealthy:true,resourcePressure:false,featureSchemaVersion:2,featureSchemaHash:$schema,modelGeneration:2,qualificationState:"shadow-qualified",resetRequired:false}'
}
cat > "$CFIP_NATIVE_FILE" <<'JSON'
[
  {"ip":"104.16.1.1","nativeRank":1,"eligible":true,"lossRate":0.01,"downloadMBps":12,"probeSummary":{"connectMs":20,"tlsMs":30,"ttfbMs":100,"totalMs":500}},
  {"ip":"104.16.1.2","nativeRank":2,"eligible":true,"lossRate":0.01,"downloadMBps":11,"probeSummary":{"connectMs":22,"tlsMs":31,"ttfbMs":110,"totalMs":520}},
  {"ip":"203.0.113.9","nativeRank":3,"eligible":true,"lossRate":0.01,"downloadMBps":10,"probeSummary":{"connectMs":25,"tlsMs":35,"ttfbMs":120,"totalMs":560}}
]
JSON
CFIP_SELECTED_FILE="$TMP/selected.json"
CFIP_DECISION_FILE="$TMP/decision.json"

# 1. Runtime chose a Native candidate that is outside the validated safe
# envelope (safe top-2 are 104.16.1.1/104.16.1.2). CFI must keep the Native
# selection, report observe-only and never claim assisted/high.
cat > "$CFIP_RILL_FILE" <<'JSON'
{"success":true,"decisionId":"assisted-outside","selectedActionId":"203.0.113.9","runtimeSelectedActionId":"203.0.113.9","actionScope":"native","scopeIps":["104.16.1.1","104.16.1.2","203.0.113.9"],"generation":4,"candidates":[
  {"ip":"203.0.113.9","rillRank":1,"rillScore":0.99},
  {"ip":"104.16.1.2","rillRank":2,"rillScore":0.80},
  {"ip":"104.16.1.1","rillRank":3,"rillScore":0.70}
]}
JSON
select_assisted_candidates
test "$(jsonq -r '.[0].ip' "$CFIP_SELECTED_FILE")" = 104.16.1.1
build_decision
test "$(jsonq -r .effectiveMode "$CFIP_DECISION_FILE")" = shadow
test "$(jsonq -r .fallbackReason "$CFIP_DECISION_FILE")" = runtime_selection_outside_safe_envelope
test "$(jsonq -r .selectedActionId "$CFIP_DECISION_FILE")" = 203.0.113.9
test "$(jsonq -r .authorityActionId "$CFIP_DECISION_FILE")" = 104.16.1.1
test "$(jsonq -r .confidenceLevel "$CFIP_DECISION_FILE")" = medium
test "$(jsonq -r .rillTop3Overlap "$CFIP_DECISION_FILE")" = 3

# 2. Runtime chose inside the safe envelope: assisted is allowed, the Runtime
# action is published as the authority and remains the only feedback target.
cat > "$CFIP_RILL_FILE" <<'JSON'
{"success":true,"decisionId":"assisted-inside","selectedActionId":"104.16.1.2","runtimeSelectedActionId":"104.16.1.2","actionScope":"safe","scopeIps":["104.16.1.1","104.16.1.2"],"generation":5,"candidates":[
  {"ip":"104.16.1.2","rillRank":1,"rillScore":0.90},
  {"ip":"104.16.1.1","rillRank":2,"rillScore":0.80},
  {"ip":"203.0.113.9","rillRank":null,"rillScore":null}
]}
JSON
select_assisted_candidates
test "$(jsonq -r '.[0].ip' "$CFIP_SELECTED_FILE")" = 104.16.1.2
build_decision
test "$(jsonq -r .effectiveMode "$CFIP_DECISION_FILE")" = assisted
test "$(jsonq -r .selectedActionId "$CFIP_DECISION_FILE")" = 104.16.1.2
test "$(jsonq -r .runtimeSelectedActionId "$CFIP_DECISION_FILE")" = 104.16.1.2
test "$(jsonq -r .authorityActionId "$CFIP_DECISION_FILE")" = 104.16.1.2
test "$(jsonq -r .rillSelectedActionId "$CFIP_DECISION_FILE")" = 104.16.1.2
test "$(jsonq -r .feedbackEligible "$CFIP_DECISION_FILE")" = true
test "$(jsonq -r .confidenceLevel "$CFIP_DECISION_FILE")" = high

# 3. Multi-IP: the Runtime action stays primary, diversity fills the rest from
# the safe envelope and then from the Native ranking.
CFIP_IP_COUNT=2
select_assisted_candidates
test "$(jsonq -r 'length' "$CFIP_SELECTED_FILE")" = 2
test "$(jsonq -r '.[0].ip' "$CFIP_SELECTED_FILE")" = 104.16.1.2
test "$(jsonq -r '.[1].ip' "$CFIP_SELECTED_FILE")" = 104.16.1.1
echo 'Rill guarded assisted envelope tests passed'
