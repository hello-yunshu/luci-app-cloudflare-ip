#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip" CFIP_STATUS_DIR="$tmp" CFIP_RUNTIME_DIR="$tmp/runtime"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
CFIP_RILL_ENABLED=true; CFIP_RILL_MODE=assisted; CFIP_IP_COUNT=4; CFIP_RILL_SAFE_TOP_K=3
CFIP_NATIVE_FILE="$tmp/native"; CFIP_SELECTED_FILE="$tmp/selected"; CFIP_RILL_FILE="$tmp/rill"; CFIP_DECISION_FILE="$tmp/decision"
cfip_rill_qualified(){ return 0; }
cfip_rill_assisted_ready(){ return 0; }
cfip_rill_qualification_freshness(){ echo fresh; }
jsonq -n '[range(1;7)|{ip:("192.0.2."+tostring),nativeRank:.,family:"ipv4",eligible:true,lossRate:0,downloadMBps:20,probeSummary:{connectMs:10,tlsMs:10,ttfbMs:50,totalMs:100}}]' >"$CFIP_NATIVE_FILE"
jsonq '{success:true,selectedActionId:.[1].ip,decisionId:"audit",generation:1,candidates:(map({ip,rillRank:(if .nativeRank==2 then 1 elif .nativeRank==1 then 2 else .nativeRank end)})|sort_by(.rillRank))}' "$CFIP_NATIVE_FILE" >"$tmp/good"
run_selection() {
    jsonq '.[0:4]' "$CFIP_NATIVE_FILE" >"$CFIP_SELECTED_FILE"
    select_assisted_candidates
    build_decision
}
cp "$tmp/good" "$CFIP_RILL_FILE"
run_selection
jsonq -e 'map(.nativeRank)==[2,1,3,4]' "$CFIP_SELECTED_FILE" >/dev/null
jsonq -e '.effectiveMode=="assisted" and .confidenceLevel=="high" and .safeEnvelopeSize==3' "$CFIP_DECISION_FILE" >/dev/null
for failure in missing malformed duplicate incomplete badGeneration; do
    case "$failure" in
        missing) rm -f "$CFIP_RILL_FILE";;
        malformed) echo '{' >"$CFIP_RILL_FILE";;
        duplicate) jsonq '.candidates[0].ip=.candidates[1].ip' "$tmp/good" >"$CFIP_RILL_FILE";;
        badGeneration) jsonq '.generation=null' "$tmp/good" >"$CFIP_RILL_FILE";;
        incomplete) jsonq 'del(.candidates[-1])' "$tmp/good" >"$CFIP_RILL_FILE";;
    esac
    run_selection
    jsonq -e 'map(.nativeRank)==[1,2,3,4]' "$CFIP_SELECTED_FILE" >/dev/null
    jsonq -e '.effectiveMode=="native" and .confidenceLevel=="low" and .decisionId==null and .fallbackReason=="rill_unavailable_or_error"' "$CFIP_DECISION_FILE" >/dev/null
done
cp "$tmp/good" "$CFIP_RILL_FILE"
jsonq 'map(.lossRate=0.33)' "$tmp/native" >"$tmp/unsafe"
CFIP_NATIVE_FILE="$tmp/unsafe"
run_selection
jsonq -e '.effectiveMode=="shadow" and .confidenceLevel!="high" and .safeEnvelopeSize==0 and .fallbackReason=="no_safe_candidate"' "$CFIP_DECISION_FILE" >/dev/null
CFIP_NATIVE_FILE="$tmp/native"
run_selection
jsonq -e '.effectiveMode=="assisted" and (.selectedOrder|length)==4' "$CFIP_DECISION_FILE" >/dev/null
echo 'Auto fills the Native tail, survives missing/invalid rankings, and resumes after fallback'
