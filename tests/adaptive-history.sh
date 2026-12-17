#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export CFIP_STATUS_DIR="$tmp" CFIP_ADAPTIVE_NOW=1000000 CFIP_IP_COUNT=2 CFIP_RUN_ID=history CFIP_ADAPTIVE_CONTEXT_FINGERPRINT=ctx
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/adaptive-measurement.sh"

echo '{"schemaVersion":1,"schedulerVersion":1,"qualificationState":"qualified"}' >"$CFIP_ADAPTIVE_STATE_FILE"
cfip_adaptive_state_json | jq -e '.schedulerVersion==3 and .qualificationState=="insufficient"'
jq -n '[range(1;13)|{ip:("192.0.2."+tostring),cfstRank:.}]' >"$tmp/input"
cfip_adaptive_write_plan "$tmp/input" "$tmp/cold"
jq -e '.selectedK==9 and (.explorationIps|length)==1 and (.selectedIps|unique|length)==9' "$tmp/cold"
jq 'map(.+{historyLastSuccess:999999,historyLastSeen:999999,historyEWMA:(if .cfstRank==12 then 50 else 2000 end)})' "$tmp/input" >"$tmp/warm"
cfip_adaptive_write_plan "$tmp/warm" "$tmp/plan"
jq -e '.selectedK==8 and .adaptiveOrder[0]=="192.0.2.12" and (.explorationIps|length)==1' "$tmp/plan"
CFIP_ADAPTIVE_NOW=2000000 cfip_adaptive_write_plan "$tmp/warm" "$tmp/stale"
jq -e '.selectedK==9 and .adaptiveOrder==.cfstOrder' "$tmp/stale"

jq '.selectedIps as $s|.candidates|sort_by(.ip as $ip|($s|index($ip))!=null)' "$tmp/plan" >"$tmp/native"
for ms in 110 160 null; do
    jq --argjson ms "$ms" 'map(.+{eligible:true,probes:[{}],probeSummary:{probeCount:1,totalMs:$ms,ttfbMs:10,lossRate:0}})|.[0].probeSummary.totalMs=100' "$tmp/native" >"$tmp/full"
    cfip_adaptive_make_audit_record "$tmp/plan" "$tmp/native" "$tmp/full" "$tmp/audit"
    jq -e --argjson ms "$ms" '.winnerRecall==0 and .auditComplete and .severeMiss==(if $ms==110 then 0 else 1 end) and .qualityDeltaToFullWinner==(if $ms then $ms-100 else null end)' "$tmp/audit"
done

jq -n '{schemaVersion:1,schedulerVersion:3,lastContextFingerprint:"ctx"}' >"$CFIP_ADAPTIVE_STATE_FILE"
jq '[. + {contextFingerprint:"ctx"}, . + {contextFingerprint:"ctx",schedulerVersion:1}]' "$tmp/audit" >"$CFIP_ADAPTIVE_EVIDENCE_FILE"
cfip_adaptive_status_json | jq -e '.evidenceWindowSize==1 and .aggregate.sampleCount==1 and .aggregate.winnerRecall==0'

# A recent failure updates lastSeen but cannot refresh a stale latency sample.
cfip_rill_history_json() {
    printf '%s\n' '{"192.0.2.1":{"lastSeen":999999,"lastSuccess":1,"ewmaTotalMs":10,"consecutiveFailures":2}}'
}
cfip_adaptive_enrich_preprobe "$tmp/input" "$tmp/failed"
cfip_adaptive_orders_json "$tmp/failed" | jq -e '
  first(.scoredCandidates[]|select(.cfstRank==1)) |
  .hasRecentLatency==false and .historyConsecutiveFailures==2 and .adaptiveScore<20' >/dev/null
