#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Recovery window identity contract.
#
# A rolling window with legal pending delayed feedback, extra rows, or an
# older anonymous format must not misalign recovery. Unknown decision ids fail
# closed, repeated recovery is idempotent, and the original history is backed up.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP" CFIP_RILL_STATE="$TMP/state" CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow
export CFIP_TARGET_DOMAINS=one.example CFIP_LOG_FILE="$TMP/log"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
cfip_rill_schema_hash(){ echo fixture; }
cfip_rill_status_json(){
    [[ "${CFIP_RILL_READONLY:-false}" == true ]] || return 1
    jsonq -n '{available:true,state:"healthy",packageChannel:"stable",healthHealthy:true,featureSchemaVersion:2,modelGeneration:2,featureSchemaHash:"fixture",resetRequired:true,resourcePressure:false,contextTransitionPending:false}'
}
fp="$(cfip_rill_context_fingerprint)"; now="$(date +%s)"; lineage="$(printf 'a%.0s' $(seq 1 64))"
jsonq -n --arg fp "$fp" --argjson now "$now" --arg lineage "$lineage" \
  '{resetRequired:true,resetReason:"invalid_or_legacy_snapshot",quarantinedState:true,at:($now-10000),contextFingerprint:$fp,currentContextFingerprint:$fp,contextTransitionPending:false,featureSchemaVersion:2,lineageId:$lineage}' >"$CFIP_RILL_STATE_META_FILE"
jsonq -n --argjson now "$now" '
  {formatVersion:1,partitions:[{clientIdentityName:"cloudflare-ip",partitionKey:"candidate",
    pendingDecisions:([range(41;46)|("decision-"+tostring) as $id|{key:$id,value:{decisionId:$id,createdAtUnixMs:(($now-200)*1000)}}]|from_entries),
    handlerSnapshot:{stateGeneration:50,state:({featureCount:22,feedback:40}|tojson|explode)},
    completedDecisions:([range(1;41)|("decision-"+tostring) as $id|
      {key:$id,value:{decisionId:$id,stateGeneration:.,modelGeneration:2,reward:"0.7",createdAtUnixMs:(($now-1100+.*10)*1000),outcomeTimeUnixMs:(($now-500+.*10)*1000)}}]|from_entries)}]}' >"$CFIP_RILL_STATE"
jsonq -n --arg fp "$fp" --argjson now "$now" --arg lineage "$lineage" '[range(1;41)|{runId:tostring,stateGeneration:.,modelGeneration:2,at:($now-1100+.*10),stateLineage:$lineage,contextFingerprint:$fp,effectiveMode:"shadow",comparisonResult:"win",rewardDelta:0.2}]' >"$CFIP_RILL_EVIDENCE_FILE"
build_qualification() {
  jsonq -n --arg fp "$fp" --argjson now "$now" --arg lineage "$lineage" '
    {trainingWindow:([range(1;41)|{decisionId:("decision-"+tostring),stateLineage:$lineage,contextFingerprint:$fp,modelGeneration:2,stateGeneration:.,attributed:true,delayed:true,error:false,reward:0.7,candidateOutcome:"success",at:($now-500+.*10)}]
      + [range(41;46)|{decisionId:("decision-"+tostring),stateLineage:$lineage,contextFingerprint:$fp,modelGeneration:2,stateGeneration:.,attributed:true,delayed:true,error:false,reward:0.7,candidateOutcome:"success",at:($now-60)}]),
     evaluationWindow:[range(1;41)|{decisionId:("decision-"+tostring),evaluationSource:"shadow",stateLineage:$lineage,contextFingerprint:$fp,at:($now-500+.*10),comparisonResult:"win",rewardDelta:0.2,nativeReward:0.5,rillReward:0.7}],
     validFeedback:45,attributedFeedback:45,state:"shadow"}' >"$CFIP_RILL_QUALIFICATION_FILE"
}
build_qualification
cp "$CFIP_RILL_STATE_META_FILE" "$TMP/meta.orig"

# 1. Five rows belong to decisions whose delayed feedback is still pending. They
# are legal, must not be treated as corruption, and must not be required as
# proof: the 40 completed decisions are enough.
cfip_rill_recover_quarantine
jsonq -e '.resetRequired==false and .resetReason=="verified_replacement"' "$CFIP_RILL_STATE_META_FILE" >/dev/null
jsonq -e '.validFeedback==40 and .evaluationCount==40 and .state=="shadow-qualified"' "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null
backup="$(jsonq -r .recoveryBackup "$CFIP_RILL_STATE_META_FILE")"
test -s "$backup/qualification.json" && test -s "$backup/meta.json"

# 2. Repeated recovery is a no-op and never rewrites already recovered state.
cp "$CFIP_RILL_STATE_META_FILE" "$TMP/meta.recovered"
cp "$CFIP_RILL_QUALIFICATION_FILE" "$TMP/q.recovered"
if cfip_rill_recover_quarantine; then exit 1; fi
cmp "$TMP/meta.recovered" "$CFIP_RILL_STATE_META_FILE"
cmp "$TMP/q.recovered" "$CFIP_RILL_QUALIFICATION_FILE"

# 3. A window row naming a decision that is neither completed nor pending is
# missing evidence: fail closed and leave the original bytes untouched.
cp "$TMP/meta.orig" "$CFIP_RILL_STATE_META_FILE"
build_qualification
jsonq '.trainingWindow += [{decisionId:"decision-999",stateLineage:$lineage,contextFingerprint:$fp,modelGeneration:2,stateGeneration:99,attributed:true,delayed:true,error:false,reward:0.7,at:$now}]' \
  --arg fp "$fp" --arg lineage "$lineage" --argjson now "$now" "$CFIP_RILL_QUALIFICATION_FILE" >"$TMP/q.corrupt"
mv "$TMP/q.corrupt" "$CFIP_RILL_QUALIFICATION_FILE"
cp "$CFIP_RILL_QUALIFICATION_FILE" "$TMP/q.before-fail"
if cfip_rill_recover_quarantine; then exit 1; fi
cmp "$TMP/meta.orig" "$CFIP_RILL_STATE_META_FILE"
cmp "$TMP/q.before-fail" "$CFIP_RILL_QUALIFICATION_FILE"

# 4. Mixing identified and anonymous rows is ambiguous: refuse instead of
# silently matching by reward and time.
build_qualification
jsonq '.trainingWindow += [{attributed:true,delayed:true,error:false,reward:0.7,at:($now-30)}]' --argjson now "$now" "$CFIP_RILL_QUALIFICATION_FILE" >"$TMP/q.mixed"
mv "$TMP/q.mixed" "$CFIP_RILL_QUALIFICATION_FILE"
if cfip_rill_recover_quarantine; then exit 1; fi
cmp "$TMP/meta.orig" "$CFIP_RILL_STATE_META_FILE"

# 5. An interrupted qualification write must not leave a half-recovered meta:
# the original bytes stay and a later retry can still succeed.
build_qualification
cp "$CFIP_RILL_QUALIFICATION_FILE" "$TMP/q.saved"
rm -f "$CFIP_RILL_QUALIFICATION_FILE"; mkdir "$CFIP_RILL_QUALIFICATION_FILE"
if cfip_rill_recover_quarantine 2>/dev/null; then exit 1; fi
cmp "$TMP/meta.orig" "$CFIP_RILL_STATE_META_FILE"
rmdir "$CFIP_RILL_QUALIFICATION_FILE"; mv "$TMP/q.saved" "$CFIP_RILL_QUALIFICATION_FILE"
cfip_rill_recover_quarantine
jsonq -e '.resetRequired==false' "$CFIP_RILL_STATE_META_FILE" >/dev/null
test "$(jsonq -r .validFeedback "$CFIP_RILL_QUALIFICATION_FILE")" = 40

echo 'Rill recovery window identity, legal pending feedback and idempotency contract passed'
