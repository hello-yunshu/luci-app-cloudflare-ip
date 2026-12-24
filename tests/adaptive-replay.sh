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
export CFIP_ADAPTIVE_MEASUREMENT_ENABLED=true CFIP_ADAPTIVE_MEASUREMENT_MODE=guarded
export CFIP_ADAPTIVE_CONTEXT_FINGERPRINT=replay
lib="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
source "$lib/common.sh"
source "$lib/observe.sh"
source "$lib/adaptive-measurement.sh"
CFIP_ADAPTIVE_RUN_SEQUENCE=128
fixture="$ROOT/tests/fixtures/adaptive-replay.json"
# Anonymized 2026-12-17 full audit, in original pre-probe order. Columns:
# rank, source, previous winner, last success, EWMA, median, p95, prefix/colo
# counts, observed total/TTFB, colo success rate, CFST loss/latency/throughput.
# Only the probe stub can see columns 9 and 10.
jsonq 'map({ip:("192.0.2."+(.[0]|tostring)),family:"ipv4",cfstRank:.[0],
  sources:[.[1]],prefixKey:("prefix-"+(.[0]|tostring)),colo:(.[8]|tostring),
  lossRate:.[12],avgLatencyMs:.[13],downloadMBps:.[14]})' "$fixture" >"$tmp/raw"
cfip_rill_history_json() {
    jsonq 'map({key:("192.0.2."+(.[0]|tostring)),value:{lastSelected:.[2],lastSeen:.[3],lastSuccess:.[3],
        ewmaTotalMs:.[4],medianTotalMs:.[5],p95TotalMs:.[6]}})|from_entries' "$fixture"
}
cfip_rill_prefix_history_json() {
    jsonq 'map({key:("prefix-"+(.[0]|tostring)),value:{samples:.[7],successRate:1,lastSeen:1797500000}})|from_entries' "$fixture"
}
cfip_rill_colo_history_json() {
    jsonq '{entries:(map({key:(.[8]|tostring),value:{samples:.[8],successRate:.[11],lastSeen:1797500000}})|from_entries)}' "$fixture"
}
cfip_probe_one() {
    echo "$1" >>"$tmp/calls"
    jsonq -c --argjson rank "${1##*.}" '.[]|select(.[0]==$rank)|{success:(.[9]!=null),totalMs:.[9],ttfbMs:.[10],connectMs:1,tlsMs:1}' "$fixture"
}
jsonq -n --argjson at "$CFIP_ADAPTIVE_NOW" --arg ctx "$CFIP_ADAPTIVE_CONTEXT_FINGERPRINT" \
    --argjson scheduler "$CFIP_ADAPTIVE_SCHEDULER_VERSION" --argjson n "${CFIP_ADAPTIVE_MIN_EVIDENCE:-50}" '
    [range(1;$n)|{runId:("seed-"+tostring),at:($at-.),fullAudit:true,auditComplete:true,auditCensored:false,contextFingerprint:$ctx,
      schedulerVersion:$scheduler,featureContractVersion:1,winnerRecall:1,topNRecall:1,severeMiss:0,
      eligibleInsufficiencyRate:0,probeSavings:0.25}]' >"$CFIP_ADAPTIVE_EVIDENCE_FILE"
jsonq --argjson at "$CFIP_ADAPTIVE_NOW" '.[0]+{at:$at,runId:"seed-current"}' "$CFIP_ADAPTIVE_EVIDENCE_FILE" >"$tmp/seed"
cfip_adaptive_record_audit "$tmp/seed"
cfip_adaptive_prepare_probe_input "$tmp/raw" "$tmp/subset" "$tmp/plan"
test "$CFIP_ADAPTIVE_EFFECTIVE_MODE" = guarded
jsonq -e '.selectedK==9 and all(.candidates[];has("lossRate")|not)' "$tmp/plan" >/dev/null
jsonq -e 'length==9 and all(.[];has("lossRate") and has("prefixKey"))' "$tmp/subset" >/dev/null
cfip_adaptive_probe "$tmp/raw" "$tmp/results" example.test 2 2 4 12 "$tmp/plan" "$tmp/metrics" guarded
jsonq -e '.adaptiveFallback==false and .expansionCount==0 and .adaptiveProbed==9' "$tmp/metrics" >/dev/null
test "$(wc -l <"$tmp/calls")" -eq 9
test "$(cfip_adaptive_safe_count <"$tmp/results")" -eq 8
jsonq -e --slurpfile raw "$tmp/raw" 'all(.[]; del(.eligible,.probeSummary,.probes) as $row|($raw[0]|index($row))!=null)' "$tmp/results" >/dev/null
cfip_native_rank "$tmp/results" "$tmp/ranked"
jsonq -e '.[0:2]|map(.cfstRank)==[12,10]' "$tmp/ranked" >/dev/null
echo "Guarded replay retained both winners with 9 of 12 probes"

# Default cadence only audits multiples of 20. Those runs must not always
# choose the first excluded address when the score gap is small.
for seq in 20 40 60 80 100 120 140 160 180 200; do
    CFIP_ADAPTIVE_RUN_SEQUENCE="$seq" cfip_adaptive_write_plan "$tmp/raw" "$tmp/rotation"
    jsonq -r '.explorationIps[0]' "$tmp/rotation" >>"$tmp/explored"
done
test "$(sort -u "$tmp/explored" | wc -l)" -ge 2
