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
export CFIP_STATUS_DIR="$tmp" CFIP_ADAPTIVE_NOW=1000000 CFIP_IP_COUNT=2 CFIP_RUN_ID=history CFIP_ADAPTIVE_CONTEXT_FINGERPRINT=ctx
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/adaptive-measurement.sh"

echo '{"schemaVersion":1,"schedulerVersion":1,"qualificationState":"qualified"}' >"$CFIP_ADAPTIVE_STATE_FILE"
cfip_adaptive_state_json | jsonq -e '.schedulerVersion==3 and .qualificationState=="insufficient"'
jsonq -n '[range(1;13)|{ip:("192.0.2."+tostring),cfstRank:.}]' >"$tmp/input"
cfip_adaptive_write_plan "$tmp/input" "$tmp/cold"
jsonq -e '.selectedK==9 and (.explorationIps|length)==1 and (.selectedIps|unique|length)==9' "$tmp/cold"
jsonq 'map(.+{historyLastSuccess:999999,historyLastSeen:999999,historyEWMA:(if .cfstRank==12 then 50 else 2000 end)})' "$tmp/input" >"$tmp/warm"
cfip_adaptive_write_plan "$tmp/warm" "$tmp/plan"
jsonq -e '.selectedK==8 and .adaptiveOrder[0]=="192.0.2.12" and (.explorationIps|length)==1' "$tmp/plan"
CFIP_ADAPTIVE_NOW=2000000 cfip_adaptive_write_plan "$tmp/warm" "$tmp/stale"
jsonq -e '.selectedK==9 and .adaptiveOrder==.cfstOrder' "$tmp/stale"

jsonq '.selectedIps as $s|.candidates|sort_by(.ip as $ip|($s|index($ip))!=null)' "$tmp/plan" >"$tmp/native"
for ms in 110 160 null; do
    jsonq --argjson ms "$ms" 'map(.+{eligible:true,probes:[{}],probeSummary:{probeCount:1,totalMs:$ms,ttfbMs:10,lossRate:0}})|.[0].probeSummary.totalMs=100' "$tmp/native" >"$tmp/full"
    cfip_adaptive_make_audit_record "$tmp/plan" "$tmp/native" "$tmp/full" "$tmp/audit"
    jsonq -e --argjson ms "$ms" '.winnerRecall==0 and .auditComplete and .severeMiss==(if $ms==110 then 0 else 1 end) and .qualityDeltaToFullWinner==(if $ms then $ms-100 else null end)' "$tmp/audit"
done

jsonq -n '{schemaVersion:1,schedulerVersion:3,lastContextFingerprint:"ctx"}' >"$CFIP_ADAPTIVE_STATE_FILE"
jsonq '[. + {contextFingerprint:"ctx"}, . + {contextFingerprint:"ctx",schedulerVersion:1}]' "$tmp/audit" >"$CFIP_ADAPTIVE_EVIDENCE_FILE"
cfip_adaptive_status_json | jsonq -e '.evidenceWindowSize==1 and .aggregate.sampleCount==1 and .aggregate.winnerRecall==0'

# A recent failure updates lastSeen but cannot refresh a stale latency sample.
cfip_rill_history_json() {
    printf '%s\n' '{"192.0.2.1":{"lastSeen":999999,"lastSuccess":1,"ewmaTotalMs":10,"consecutiveFailures":2}}'
}
cfip_adaptive_enrich_preprobe "$tmp/input" "$tmp/failed"
cfip_adaptive_orders_json "$tmp/failed" | jsonq -e '
  first(.scoredCandidates[]|select(.cfstRank==1)) |
  .hasRecentLatency==false and .historyConsecutiveFailures==2 and .adaptiveScore<20' >/dev/null
