#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP/status" CFIP_LOG_FILE="$TMP/operational-history.log" CFIP_OPERATIONAL_STATE_FILE="$TMP/status/operational-health.json" CFIP_OPERATIONAL_HISTORY_FILE="$TMP/status/operational-history.json"
mkdir -p "$CFIP_STATUS_DIR"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/adaptive-measurement.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/operational-health.sh"
export CFIP_MODE=passwall CFIP_ADAPTIVE_MEASUREMENT_MODE=shadow CFIP_ADAPTIVE_EFFECTIVE_MODE=shadow CFIP_RILL_MODE=shadow
jsonq -n '{schemaVersion:1,qualificationState:"qualified",contextFingerprint:"ctx"}' >"$TMP/adaptive.json"
jsonq -n '{schemaVersion:1,fullAudit:true,auditComplete:true,auditCensored:false,winnerRecall:1,topNRecall:1,severeMiss:0}' >"$TMP/audit.json"
jsonq -n '{schemaVersion:1,fullCandidateCount:10,plannedK:5,actualUniqueProbeCount:5,expansionCount:0,fallbackUsed:false,auditRun:true,measurementDurationMs:10,probeDurationMs:5}' >"$TMP/metrics.json"
export CFIP_ADAPTIVE_STATE_FILE="$TMP/adaptive.json" CFIP_ADAPTIVE_AUDIT_FILE="$TMP/audit.json" CFIP_PROBE_METRICS_FILE="$TMP/metrics.json"
for n in 1 2 3 4 5; do
    CFIP_RUN_ID="healthy-$n"; item="$(cfip_operational_record_item true success '')"; cfip_operational_upsert_record "$item"
done
cfip_operational_update healthy baseline
test "$(jsonq -r '.rolling.meaningful' "$CFIP_OPERATIONAL_STATE_FILE")" = true
test "$(jsonq -r '.rolling.runFailureRate' "$CFIP_OPERATIONAL_STATE_FILE")" = 0
test "$(jsonq -r '.state' "$CFIP_OPERATIONAL_STATE_FILE")" = healthy

jsonq '.fallbackUsed=true | .expansionCount=1' "$TMP/metrics.json" >"$TMP/warning-metrics.json"
export CFIP_PROBE_METRICS_FILE="$TMP/warning-metrics.json"
for n in 1 2 3 4 5; do
    CFIP_RUN_ID="warning-$n"; item="$(cfip_operational_record_item true success '')"; cfip_operational_upsert_record "$item"
done
cfip_operational_update rolling warning
test "$(jsonq -r '.rolling.fallbackRate' "$CFIP_OPERATIONAL_STATE_FILE")" = 0.5
test "$(jsonq -r '.state' "$CFIP_OPERATIONAL_STATE_FILE")" = warning

cfip_rill_qualification_json() { printf '%s\n' '{"state":"regressed"}'; }
cfip_operational_update candidate-regression regression
test "$(jsonq -r '.state' "$CFIP_OPERATIONAL_STATE_FILE")" = degraded
CFIP_ADAPTIVE_MEASUREMENT_MODE=guarded; CFIP_RILL_MODE=assisted; CFIP_REUSE_ENABLED=true
cfip_operational_apply_guardrails
test "$CFIP_ADAPTIVE_MEASUREMENT_MODE" = shadow; test "$CFIP_RILL_MODE" = shadow; test "$CFIP_REUSE_ENABLED" = false

CFIP_RUN_ID=reuse-run; CFIP_REUSE_ATTEMPTED=true; CFIP_REUSE_FALLBACK_REASON=current_validation_failed
cfip_operational_record_event reuse-failure current_validation_failed validation_failure
CFIP_LAST_RESULT=success; cfip_operational_record_run
test "$(jsonq '[.records[]|select(.runId=="reuse-run")]|length' "$CFIP_OPERATIONAL_HISTORY_FILE")" = 1
test "$(jsonq -r '.records[]|select(.runId=="reuse-run")|.completed' "$CFIP_OPERATIONAL_HISTORY_FILE")" = true
test "$(jsonq -r '.records[]|select(.runId=="reuse-run")|.reuseResult' "$CFIP_OPERATIONAL_HISTORY_FILE")" = validation_failure

printf '%s\n' '{broken' >"$CFIP_OPERATIONAL_HISTORY_FILE"
cfip_operational_history_json >/dev/null
test -n "$(find "$CFIP_STATUS_DIR" -name 'operational-history.json.quarantine.*' -print)"
echo 'Operational history bounded/quarantine/rolling/reuse-failure contracts passed'

# Legacy misses cannot downgrade the new scheduler. Independent failures remain.
jsonq -n '{schemaVersion:1,records:[range(20)|{completed:true,result:"success",auditRun:true,
    winnerRecall:0,topNRecall:0,severeMiss:1,adaptiveQualificationState:"degraded"}]}' >"$CFIP_OPERATIONAL_HISTORY_FILE"
cfip_operational_rollup_json | jsonq -e '.comparableAuditCount==0 and .severeMissRate==null and
    .adaptiveRegression==false and .sampleCounts.runOutcome==20' >/dev/null
jsonq -n '{schemaVersion:1,state:"degraded",reasonCodes:["adaptive_regression"],
    rolling:{meaningful:true,windowSize:20,comparableAuditCount:20,auditMeaningful:true,severeMissRate:0.35}}' >"$CFIP_OPERATIONAL_STATE_FILE"
cp "$CFIP_OPERATIONAL_STATE_FILE" "$TMP/legacy"
cfip_operational_apply_guardrails
test "$CFIP_OPERATIONAL_GUARDRAIL_APPLIED" = false
cmp "$TMP/legacy" "$CFIP_OPERATIONAL_STATE_FILE"
jsonq '.rolling.runFailureMeaningful=true|.rolling.runFailureRate=0.5' "$TMP/legacy" >"$CFIP_OPERATIONAL_STATE_FILE"
test "$(cfip_operational_state_json | jsonq -r .state)" = degraded
cfip_operational_record_item true success '' | jsonq -e '.schedulerVersion==3' >/dev/null
jsonq '.records |= map(.schedulerVersion=3 | .auditComplete=true | .auditCensored=false)' "$CFIP_OPERATIONAL_HISTORY_FILE" >"$TMP/current"
cfip_operational_rollup_json "$(cat "$TMP/current")" | jsonq -e '.comparableAuditCount==20 and .severeMissRate==1' >/dev/null

# An old adaptive-only alarm may outlive all audits in the rolling window.
jsonq '.rolling.comparableAuditCount=0' "$TMP/legacy" >"$CFIP_OPERATIONAL_STATE_FILE"
cfip_operational_state_json | jsonq -e '.state=="healthy" and .reasonCodes==[]' >/dev/null
jsonq '.reasonCodes+=["candidate_regression"]|.rolling.comparableAuditCount=0' "$TMP/legacy" >"$CFIP_OPERATIONAL_STATE_FILE"
cfip_operational_state_json | jsonq -e '.state=="degraded" and .reasonCodes==["candidate_regression"]' >/dev/null

# The audit is diagnostic only. Retain the run outcome, never its recall.
jsonq '.auditComplete=false | .auditCensored=true | .severeMiss=1' "$TMP/audit.json" >"$TMP/censored"
CFIP_ADAPTIVE_AUDIT_FILE="$TMP/censored"
item="$(cfip_operational_record_item true success '')"
history="$(jsonq -n --argjson item "$item" '{records:[range(5)|$item]}')"
cfip_operational_rollup_json "$history" | jsonq -e '.comparableAuditCount==0 and .auditMeaningful==false
  and .severeMissRate==null and .sampleCounts.runOutcome==5' >/dev/null
