#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
export CFIP_STATUS_DIR="$tmp" CFIP_RILL_STATE="$tmp/state" CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow CFIP_TARGET_DOMAINS=one.example CFIP_LOG_FILE="$tmp/log"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
cfip_rill_schema_hash(){ echo fixture; }
cfip_rill_status_json(){
    [[ "${CFIP_RILL_READONLY:-false}" == true ]] || return 1
    jsonq -n --argjson healthy "${healthy:-true}" '{available:true,state:"healthy",packageChannel:"stable",healthHealthy:$healthy,featureSchemaVersion:2,modelGeneration:2,featureSchemaHash:"fixture",resetRequired:true,resourcePressure:false,contextTransitionPending:false}'
}
fp="$(cfip_rill_context_fingerprint)"
now="$(date +%s)"
jsonq -n --arg fp "$fp" --argjson now "$now" '
  {resetRequired:true,resetReason:"invalid_or_legacy_snapshot",quarantinedState:true,at:($now-10000),contextFingerprint:$fp,currentContextFingerprint:$fp,contextTransitionPending:false,featureSchemaVersion:2,lineageId:("a"*64)}' >"$CFIP_RILL_STATE_META_FILE"
jsonq -n --argjson now "$now" '
  {formatVersion:1,partitions:[{clientIdentityName:"cloudflare-ip",partitionKey:"candidate",pendingDecisions:{},
  handlerSnapshot:{stateGeneration:99,state:({featureCount:22,feedback:30}|tojson|explode)},
  completedDecisions:([range(30)|("decision-"+tostring) as $id|
    {key:$id,value:{decisionId:$id,stateGeneration:.,modelGeneration:2,reward:"0.75",createdAtUnixMs:(($now-1100+.*10)*1000),outcomeTimeUnixMs:(($now-500+.*10)*1000)}}]|from_entries)}]}' >"$CFIP_RILL_STATE"
jsonq -n --arg fp "$fp" --argjson now "$now" '[range(30)|{runId:tostring,stateGeneration:.,modelGeneration:2,at:($now-1100+.*10),
  stateLineage:("a"*64),contextFingerprint:$fp,effectiveMode:"shadow",comparisonResult:"win",rewardDelta:0.2}]' >"$CFIP_RILL_EVIDENCE_FILE"
jsonq --argjson now "$now" '{trainingWindow:([{at:1}]+[range(30)|{at:($now-500+.*10),attributed:true,delayed:true,error:false,reward:0.75,candidateOutcome:"success"}]),
  evaluationWindow:map(.+{decisionId:("decision-"+.runId),evaluationSource:"shadow"})}' "$CFIP_RILL_EVIDENCE_FILE" >"$CFIP_RILL_QUALIFICATION_FILE"
cp "$CFIP_RILL_STATE_META_FILE" "$tmp/meta"
cp "$CFIP_RILL_QUALIFICATION_FILE" "$tmp/q"
cp "$CFIP_RILL_STATE" "$tmp/original"
for filter in '.resetReason="feature_width_mismatch"' '.contextFingerprint="other"' '.lineageId=("b"*64)' '.contextTransitionPending=true'; do
    jsonq "$filter" "$tmp/meta" >"$CFIP_RILL_STATE_META_FILE"
    if cfip_rill_recover_quarantine; then exit 1; fi
done
cp "$tmp/meta" "$CFIP_RILL_STATE_META_FILE"
if healthy=false cfip_rill_recover_quarantine; then exit 1; fi
if CFIP_RILL_READONLY=true cfip_rill_recover_quarantine; then exit 1; fi
jsonq '.trainingWindow[-1].reward=0' "$tmp/q" >"$CFIP_RILL_QUALIFICATION_FILE"
if cfip_rill_recover_quarantine; then exit 1; fi
cmp "$tmp/meta" "$CFIP_RILL_STATE_META_FILE"
cp "$tmp/q" "$CFIP_RILL_QUALIFICATION_FILE"
cfip_rill_recover_quarantine
jsonq -e '.resetRequired==false and .resetReason=="verified_replacement"' "$CFIP_RILL_STATE_META_FILE" >/dev/null
jsonq -e '.validFeedback==30 and .evaluationCount==30 and .state=="shadow-qualified"' "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null
backup="$(jsonq -r .recoveryBackup "$CFIP_RILL_STATE_META_FILE")"
cmp "$backup/qualification.json" "$tmp/q"
cmp "$backup/meta.json" "$tmp/meta"
cmp "$tmp/original" "$CFIP_RILL_STATE"
if cfip_rill_recover_quarantine; then exit 1; fi
echo 'Recovery requires matching shadow feedback, evaluation, health and lineage; model retained'
