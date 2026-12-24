#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# 3.0.0-r2 -> 3.2.0 context migration contract.
#
# bypassProxyEnabled was added to the fingerprint in this release. An upgrade
# with an unchanged measurement path must retain model/history and re-earn
# qualification in Shadow, while a real measurement-path change must still
# quarantine.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP" CFIP_RILL_STATE="$TMP/state.json" CFIP_RILL_ENABLED=true CFIP_RILL_MODE=assisted
export CFIP_TARGET_DOMAINS=one.example CFIP_LOG_FILE="$TMP/log" CFIP_RILL_MIN_FEEDBACK_SAMPLES=10
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"

legacy_context='{"bypassProxyEnabled":null,"cfColoRestriction":"","ipType":"ipv4","normalizedTargetDomains":["one.example"],"speedtestProtocol":"tcp"}'
legacy_fp="$(printf '%s' '{"cfColoRestriction":"","ipType":"ipv4","normalizedTargetDomains":["one.example"],"speedtestProtocol":"tcp"}' | sha256sum | awk '{print $1}')"
seed_device() {
  rm -f "$TMP"/state.json "$TMP"/rill-qualification.json "$TMP"/rill-history.json "$TMP"/rill-evidence.json "$TMP"/rill-prefix-history.json
  printf '%s\n' '{"formatVersion":1,"partitions":[]}' > "$CFIP_RILL_STATE"
  jsonq -n --arg fp "$legacy_fp" '
    {state:"guarded-assisted",validFeedback:80,attributedFeedback:80,feedbackAttempted:80,feedbackAccepted:80,
     trainingWindow:[range(1;81)|{decisionId:("legacy-"+tostring),attributed:true,delayed:true,error:false,reward:0.5,at:1}],
     evaluationWindow:[range(1;81)|{decisionId:("legacy-"+tostring),comparisonResult:"win",rewardDelta:0.2,at:1}],
     evaluationHealth:"healthy",evaluationFreshAt:(now|floor)}' > "$CFIP_RILL_QUALIFICATION_FILE"
  printf '%s\n' '{"203.0.113.1":{"successCount":5}}' > "$CFIP_RILL_HISTORY_FILE"
  printf '%s\n' '[]' > "$CFIP_RILL_EVIDENCE_FILE"
  jsonq -n --arg fp "$legacy_fp" --argjson ctx "$legacy_context" '
    {lineageId:("a"*64),featureSchemaVersion:2,contextFingerprint:$fp,currentContextFingerprint:$fp,
     contextSummary:($ctx|del(.bypassProxyEnabled)),contextChanged:false,resetRequired:false,at:(now|floor)}' > "$CFIP_RILL_STATE_META_FILE"
  cp "$CFIP_RILL_STATE" "$TMP/model.before"
  cp "$CFIP_RILL_QUALIFICATION_FILE" "$TMP/q.before"
}

# 1. Same measurement path: bypass is still enabled (the 3.0.0-r2 default).
seed_device
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard
jsonq -e '.contextSchemaVersion==2 and .contextMigrated==true and .contextChangeScope==null' "$CFIP_RILL_STATE_META_FILE" >/dev/null
test -s "$CFIP_RILL_STATE" && test -s "$CFIP_RILL_HISTORY_FILE" && test -s "$CFIP_RILL_EVIDENCE_FILE"
cmp "$TMP/model.before" "$CFIP_RILL_STATE"
jsonq -e '.state=="shadow" and .qualificationRevalidationRequired==true and .validFeedback==80 and .contextMigration.reason=="bypass_field_added"' "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null
jsonq -e '.evaluationWindow|length==80' "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null
if cfip_rill_qualified; then echo 'migrated qualification must not be inherited' >&2; exit 1; fi
# Repeated guard is a no-op with the same fingerprint.
cp "$CFIP_RILL_STATE_META_FILE" "$TMP/meta.migrated"
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard
cmp "$TMP/meta.migrated" "$CFIP_RILL_STATE_META_FILE"

# 2. Re-earning: accepted samples and comparable evaluations after the baseline
# restore Shadow qualification and clear the revalidation flag.
baseline="$(jsonq -r .revalidationBaselineAt "$CFIP_RILL_QUALIFICATION_FILE")"
for i in $(seq 1 12); do
  jsonq -cn --arg id "post-$i" '{decisionId:$id,effectiveMode:"shadow"}' > "$TMP/decision.json"
  jsonq -cn '{candidateOutcome:"success",hostOutcome:"success",reward:0.6,nativeCounterfactualReward:0.5,rillShadowReward:0.6,rewardDelta:0.1,disagreement:true,observedIp:"1.1.1.1",decisionActionId:"1.1.1.1"}' > "$TMP/outcome.json"
  cfip_rill_record_qualification success true true false 0.6 "" accepted "{\"decisionId\":\"post-$i\",\"stateGeneration\":$i}"
  cfip_rill_record_evaluation "$TMP/decision.json" "$TMP/outcome.json"
done
test "$(jsonq -r .qualificationRevalidationRequired "$CFIP_RILL_QUALIFICATION_FILE")" = false
test "$(jsonq -r .state "$CFIP_RILL_QUALIFICATION_FILE")" = shadow-qualified
test "$(jsonq -r .validFeedback "$CFIP_RILL_QUALIFICATION_FILE")" = 92
# Re-verification completed: the retained model is usable again. The hardened
# `cfip_rill_qualified` must not lock a migrated device out forever.
jsonq -e '(.revalidationCompletedAt|type)=="number"' "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null
if ! cfip_rill_qualified; then echo 're-earned qualification is still refused' >&2; exit 1; fi
# Another guard run must not downgrade the just re-verified model again.
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard
if ! cfip_rill_qualified; then echo 'guard downgraded a re-verified qualification' >&2; exit 1; fi
test "$(jsonq -r .state "$CFIP_RILL_QUALIFICATION_FILE")" = shadow-qualified

# 3. A real measurement-path change (bypass now disabled) still quarantines.
seed_device
CFIP_BYPASS_PROXY=0 cfip_rill_context_guard
jsonq -e '.contextMigrated!=true and .contextChangeScope=="measurement_path"' "$CFIP_RILL_STATE_META_FILE" >/dev/null
test ! -e "$CFIP_RILL_STATE"
ls "$TMP"/state.json.quarantine.context.* >/dev/null

echo 'Rill 3.0.0-r2 context migration and re-authentication contract passed'
