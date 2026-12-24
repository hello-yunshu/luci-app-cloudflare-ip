#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export CFIP_STATUS_DIR="$tmp" CFIP_ADAPTIVE_NOW=1797522100 CFIP_IP_COUNT=2
export CFIP_TARGET_DOMAINS='One.example,two.example' CFIP_ADAPTIVE_MEASUREMENT_ENABLED=true CFIP_ADAPTIVE_MEASUREMENT_MODE=guarded
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/adaptive-measurement.sh"
ctx="$(cfip_adaptive_context_fingerprint)"
CFIP_ADAPTIVE_CONTEXT_FINGERPRINT="$ctx"
test "$ctx" = "$(CFIP_TARGET_DOMAINS='two.example,one.example' cfip_adaptive_context_fingerprint)"
test "$ctx" = "$(CFIP_ADAPTIVE_MEASUREMENT_MODE=shadow cfip_adaptive_context_fingerprint)"
for pair in CFIP_IP_COUNT=4 CFIP_ADAPTIVE_MIN_PROBE_COUNT=4 CFIP_ADAPTIVE_TARGET_RATIO_PERCENT=10 CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT=50 CFIP_TARGET_DOMAINS=other.example CFIP_ADAPTIVE_MAX_PROBE_COUNT=20 CFIP_ADAPTIVE_EXPANSION_BATCH_SIZE=2; do
    test "$ctx" != "$(export "${pair?}"; cfip_adaptive_context_fingerprint)"
done
jsonq -n --arg ctx "$ctx" --argjson at "$CFIP_ADAPTIVE_NOW" --argjson v "$CFIP_ADAPTIVE_SCHEDULER_VERSION" '
  {runId:"same",at:$at,schedulerVersion:$v,featureContractVersion:1,contextFingerprint:$ctx,
   fullAudit:true,auditComplete:true,auditCensored:false,winnerRecall:1,topNRecall:1,severeMiss:0,
   eligibleInsufficiencyRate:0,probeSavings:0.25}' >"$tmp/audit"
cfip_adaptive_record_audit "$tmp/audit"
cfip_adaptive_record_audit "$tmp/audit"
jsonq -e 'length==1' "$CFIP_ADAPTIVE_EVIDENCE_FILE" >/dev/null
jsonq -e '.auditSequence==1' "$CFIP_ADAPTIVE_STATE_FILE" >/dev/null
jsonq '[range(50) as $i|.]' "$tmp/audit" >"$CFIP_ADAPTIVE_EVIDENCE_FILE"
cfip_adaptive_status_json | jsonq -e '.evidenceCount==1 and .effectiveMode=="shadow"' >/dev/null
for filter in 'del(.runId)' '.runId=" "' '.contextFingerprint=""'; do
    jsonq "$filter" "$tmp/audit" >"$tmp/invalid"
    if cfip_adaptive_record_audit "$tmp/invalid"; then exit 1; fi
done
jsonq '[range(1;50) as $i|.runId=($i|tostring)|.at-=$i]' "$tmp/audit" >"$CFIP_ADAPTIVE_EVIDENCE_FILE"
cfip_adaptive_record_audit "$tmp/audit"
test "$(cfip_adaptive_effective_mode)" = guarded
for changed in '' "$(CFIP_IP_COUNT=4 cfip_adaptive_context_fingerprint)"; do
    CFIP_ADAPTIVE_CONTEXT_FINGERPRINT="$changed"
    test "$(cfip_adaptive_effective_mode)" = shadow
    cfip_adaptive_status_json | jsonq -e '.evidenceCount==0 and .qualificationState=="insufficient" and .effectiveMode=="shadow"' >/dev/null
    if cfip_adaptive_record_audit "$tmp/audit"; then exit 1; fi
done
CFIP_ADAPTIVE_CONTEXT_FINGERPRINT="$ctx"
CFIP_ADAPTIVE_AUDIT_INTERVAL=3
CFIP_ADAPTIVE_AUDITS_PER_INTERVAL=2
CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS=2592000
cfip_adaptive_status_json | jsonq -e '.samplingRequirements.scheduledRunsNeeded==75 and .samplingRequirements.averageRunsPerDayNeeded==2.5' >/dev/null
slots=(0 0 0)
for ((i=0;i<90;i++)); do
    if [[ "$(cfip_adaptive_next_audit "$i")" == 1 ]]; then slots[i%3]=$((slots[i%3]+1)); fi
done
test "${slots[*]}" = "20 20 20"
echo "Adaptive identity, independent runs, status and low-frequency cadence passed"
