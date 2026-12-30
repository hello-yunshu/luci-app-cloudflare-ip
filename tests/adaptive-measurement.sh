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
export CFIP_STATUS_DIR="$tmp"
export CFIP_IP_COUNT=2 CFIP_IP_TYPE=both
export CFIP_ADAPTIVE_MEASUREMENT_ENABLED=true CFIP_ADAPTIVE_MEASUREMENT_MODE=shadow
export CFIP_ADAPTIVE_TARGET_RATIO_PERCENT=25 CFIP_ADAPTIVE_MIN_PROBE_COUNT=2
export CFIP_ADAPTIVE_MAX_PROBE_COUNT=4 CFIP_ADAPTIVE_EXPANSION_BATCH_SIZE=2
export CFIP_ADAPTIVE_MIN_EVIDENCE=3 CFIP_ADAPTIVE_EVIDENCE_WINDOW=5
export CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS=100
export CFIP_ADAPTIVE_NOW=1000 CFIP_ADAPTIVE_CONTEXT_FINGERPRINT=ctx
export CFIP_RUN_ID=adaptive-test

source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/adaptive-measurement.sh"

cat >"$tmp/input.json" <<'EOF_INPUT'
[
  {"ip":"2.2.2.2","family":"ipv4","cfstRank":2,"sourceCount":1,"sourceReliability":0.6,"historyEWMA":30},
  {"ip":"2606:4700::1","family":"ipv6","cfstRank":3,"sourceCount":2,"sourceReliability":0.8},
  {"ip":"1.1.1.1","family":"ipv4","cfstRank":1,"sourceCount":1,"sourceReliability":0.4,"previousWinner":true},
  {"ip":"2606:4700::2","family":"ipv6","cfstRank":4,"sourceStale":true,"probes":[{"totalMs":1}]}
]
EOF_INPUT

orders="$(cfip_adaptive_orders_json "$tmp/input.json")"
test "$(jsonq -r '.baselineOrder|join(",")' <<<"$orders")" = "2.2.2.2,2606:4700::1,1.1.1.1,2606:4700::2"
test "$(jsonq -r '.adaptiveOrder|length' <<<"$orders")" = 4
test "$(jsonq -e '.candidates|all(has("probes")|not)' <<<"$orders")" = true
test "$(cfip_adaptive_contract_json | jsonq -r '.forbiddenFields|index("probes")')" = 0

cp "$tmp/input.json" "$tmp/baseline.json"
cfip_adaptive_prepare_probe_input "$tmp/input.json" "$tmp/shadow.json" "$tmp/plan.json"
cmp "$tmp/input.json" "$tmp/shadow.json"
test "$(cfip_adaptive_effective_mode)" = shadow

# Regression: protected candidates must merge with the full input list rather
# than replacing it. Passing the input path as merge-protected stdin silently
# parsed as an empty array and dropped every non-protected candidate.
CFIP_PROTECTED_CANDIDATES_JSON='[{"ip":"104.21.16.1","family":"ipv4","origin":"dns-anchor","protected":true,"dnsAnchor":true}]' \
    cfip_adaptive_prepare_probe_input "$tmp/input.json" "$tmp/protected-shadow.json" "$tmp/protected-plan.json"
test "$(jsonq 'length' "$tmp/protected-shadow.json")" = 5
test "$(jsonq '[.[]|select(.ip=="1.1.1.1")]|length' "$tmp/protected-shadow.json")" = 1
test "$(jsonq '[.[]|select(.ip=="104.21.16.1" and .protected==true)]|length' "$tmp/protected-shadow.json")" = 1
test "$(jsonq '.candidateCount' "$tmp/protected-plan.json")" = 5
test "$(jsonq -r '.selectedIps|index("104.21.16.1")!=null' "$tmp/protected-plan.json")" = true

export CFIP_ADAPTIVE_MEASUREMENT_MODE=guarded
jsonq -n --argjson at "$CFIP_ADAPTIVE_NOW" --arg ctx "$CFIP_ADAPTIVE_CONTEXT_FINGERPRINT" \
    --argjson scheduler "$CFIP_ADAPTIVE_SCHEDULER_VERSION" --argjson n "${CFIP_ADAPTIVE_MIN_EVIDENCE:-50}" '
    [range(1;$n)|{runId:("seed-"+tostring),at:($at-.),fullAudit:true,auditComplete:true,auditCensored:false,contextFingerprint:$ctx,
      schedulerVersion:$scheduler,featureContractVersion:1,winnerRecall:1,topNRecall:1,severeMiss:0,
      eligibleInsufficiencyRate:0,probeSavings:0.25}]' >"$CFIP_ADAPTIVE_EVIDENCE_FILE"
jsonq --argjson at "$CFIP_ADAPTIVE_NOW" '.[0]+{at:$at,runId:"seed-current"}' "$CFIP_ADAPTIVE_EVIDENCE_FILE" >"$tmp/seed"
cfip_adaptive_record_audit "$tmp/seed"
cfip_adaptive_prepare_probe_input "$tmp/input.json" "$tmp/guarded.json" "$tmp/guarded-plan.json"
test "$(jsonq 'length' "$tmp/guarded.json")" = 2
test "$(jsonq -r '[.[].family]|sort|join(",")' "$tmp/guarded.json")" = "ipv4,ipv6"
test "$(jsonq -r '.selectedIps|index("1.1.1.1")' "$tmp/guarded-plan.json")" = 0
test "$(jsonq -r '.selectedIps|index("2606:4700::1")' "$tmp/guarded-plan.json")" = 1

cfip_probe_candidates() {
    jsonq '.[] | . + {eligible:true,lossRate:0,probeSummary:{totalMs:10,ttfbMs:5}}' "$1" | jsonq -s . >"$2"
}
cfip_adaptive_probe "$tmp/input.json" "$tmp/probed.json" example.test 1 2 2 4 "$tmp/guarded-plan.json" "$tmp/metrics.json" guarded
test "$(jsonq 'length' "$tmp/probed.json")" = 2
test "$(jsonq -r '.adaptiveFallback' "$tmp/metrics.json")" = false

cfip_probe_candidates() {
    if [[ ! -e "$tmp/expanded-first" ]]; then
        : >"$tmp/expanded-first"
        jsonq '.[] | . + {eligible:false,lossRate:1,probeSummary:{totalMs:9000,ttfbMs:9000}}' "$1" | jsonq -s . >"$2"
    else
        jsonq '.[] | . + {eligible:true,lossRate:0,probeSummary:{totalMs:10,ttfbMs:5}}' "$1" | jsonq -s . >"$2"
    fi
}
cfip_probe_candidates_batched() {
    jsonq '.[] | . + {eligible:true,lossRate:0,probeSummary:{totalMs:10,ttfbMs:5}}' "$1" | jsonq -s . >"$2"
}
cfip_adaptive_probe "$tmp/input.json" "$tmp/expanded.json" example.test 1 2 2 4 "$tmp/guarded-plan.json" "$tmp/expanded-metrics.json" guarded
test "$(jsonq -r '.adaptiveFallback' "$tmp/expanded-metrics.json")" = false
test "$(jsonq -r '.adaptiveProbed' "$tmp/expanded-metrics.json")" = 4
test "$(jsonq -r '.lastExpansionCount' "$CFIP_ADAPTIVE_STATE_FILE")" = 1

cfip_probe_candidates() { return 1; }
cfip_adaptive_probe "$tmp/input.json" "$tmp/fallback.json" example.test 1 2 2 4 "$tmp/guarded-plan.json" "$tmp/fallback-metrics.json" guarded
test "$(jsonq -r '.adaptiveFallback' "$tmp/fallback-metrics.json")" = true
test "$(jsonq 'length' "$tmp/fallback.json")" = 4

rm -f "$CFIP_ADAPTIVE_EVIDENCE_FILE"
CFIP_ADAPTIVE_AUDIT_INTERVAL=2
jsonq -n '{schemaVersion:1,runCount:0,lastContextFingerprint:"ctx",qualificationState:"insufficient",schedulerVersion:3,featureContractVersion:1}' | cfip_atomic_write "$CFIP_ADAPTIVE_STATE_FILE"
CFIP_RUN_ID=cadence-1; if cfip_adaptive_note_run; then exit 1; fi
CFIP_RUN_ID=cadence-2; cfip_adaptive_note_run
test "$(jsonq -r '.runCount' "$CFIP_ADAPTIVE_STATE_FILE")" = 2

jsonq -n '[range(0;512)|{ip:("192.0." + ((.+2)/256|floor|tostring) + "." + ((.%256)|tostring)),family:"ipv4",cfstRank:(.+1),sourceReliability:0.5}]' >"$tmp/large.json"
large_orders="$(cfip_adaptive_orders_json "$tmp/large.json")"
test "$(jsonq 'length' <<<"$(jsonq -c '.adaptiveOrder' <<<"$large_orders")")" = 512
test "$(jsonq 'length' <<<"$large_orders")" -lt 1000000

jsonq -n '[{ip:"1.1.1.1",family:"ipv4",eligible:true,lossRate:0,probeSummary:{totalMs:10,ttfbMs:5}},{ip:"2606:4700::1",family:"ipv6",eligible:true,lossRate:0,probeSummary:{totalMs:20,ttfbMs:5}},{ip:"2.2.2.2",family:"ipv4",eligible:true,lossRate:0,probeSummary:{totalMs:30,ttfbMs:5}},{ip:"2606:4700::2",family:"ipv6",eligible:false,lossRate:1,probeSummary:{totalMs:0,ttfbMs:0}}]' >"$tmp/full.json"
cfip_adaptive_make_audit_record "$tmp/guarded-plan.json" "$tmp/full.json" "$tmp/full.json" "$tmp/audit.json"
test "$(jsonq -r '.fullAudit' "$tmp/audit.json")" = true
test "$(jsonq -r '.fullNativeWinner' "$tmp/audit.json")" = 1.1.1.1
test "$(jsonq -r '.K25.selectedK' "$tmp/audit.json")" = 1
test "$(jsonq -r '.K40.selectedK' "$tmp/audit.json")" = 2
test "$(jsonq -r '.K60.selectedK' "$tmp/audit.json")" = 3
printf '%s\n' '[{"ip":"1.1.1.1"}]' >"$tmp/selected.json"
jsonq -n '{effectiveMode:"native"}' >"$tmp/decision.json"
cfip_adaptive_patch_final_selection "$tmp/audit.json" "$tmp/selected.json" "$tmp/decision.json" true
test "$(jsonq -r '.appliedCandidateRecall' "$tmp/audit.json")" = 1
test "$(jsonq -r '.transactionApplied' "$tmp/audit.json")" = true

for i in 1 2 3; do
    jsonq -n --argjson at "$((1000+i))" '{runId:($at|tostring),fullAudit:true,auditComplete:true,auditCensored:false,at:$at,contextFingerprint:"ctx",schedulerVersion:3,featureContractVersion:1,winnerRecall:1,topNRecall:1,severeMiss:0,eligibleInsufficiencyRate:0,probeSavings:0.3}' >"$tmp/audit.json"
    CFIP_ADAPTIVE_NOW=$((1000+i))
    cfip_adaptive_record_audit "$tmp/audit.json"
done
test "$(jsonq -r '.qualificationState' "$CFIP_ADAPTIVE_STATE_FILE")" = qualified
test "$(cfip_adaptive_effective_mode)" = guarded
test "$(jsonq 'length' "$CFIP_ADAPTIVE_EVIDENCE_FILE")" = 3

CFIP_ADAPTIVE_NOW=1201
test "$(cfip_adaptive_qualification_is_usable; echo $?)" != 0
test "$(cfip_adaptive_effective_mode)" = shadow
test "$(jsonq -r '.qualificationState' "$CFIP_ADAPTIVE_STATE_FILE")" = stale

jsonq -n '{runId:"negative",fullAudit:true,auditComplete:true,auditCensored:false,at:1201,contextFingerprint:"ctx",schedulerVersion:3,featureContractVersion:1,winnerRecall:0.5,topNRecall:0.5,severeMiss:0.2,eligibleInsufficiencyRate:0.1,probeSavings:0.3}' >"$tmp/negative.json"
cfip_adaptive_record_audit "$tmp/negative.json"
test "$(jsonq -r '.qualificationState' "$CFIP_ADAPTIVE_STATE_FILE")" = insufficient

printf '%s\n' "Adaptive pre-probe, shadow boundary, anchors, family coverage, evidence qualification, negative and stale gates passed"
