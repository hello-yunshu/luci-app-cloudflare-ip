#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Real Rill Runtime 1.9.0 attribution contract.
#
# Verifies the decision/feedback protocol directly against the packaged runtime:
# scoped decisions, immutable decisionId/action binding, accepted feedback for
# the actual action, protocol rejection of a different action, duplicate
# acknowledgement and timeout classification. Usage: rill-real-runtime-attribution.sh <rill-runtime>
set -euo pipefail
BIN="${1:?actual packaged rill-runtime binary required}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP" CFIP_LOG_FILE="$TMP/log"
export CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow CFIP_RILL_TIMEOUT_S=10
export CFIP_RILL_STATE="$TMP/state.json" CFIP_RILL_RUNTIME="$BIN"
export CFIP_RILL_QUALIFICATION_FILE="$TMP/qualification.json"
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"

native="$TMP/native.json"; rill="$TMP/rill.json"; safe="$TMP/safe.json"
cat > "$native" <<'JSON'
[
 {"ip":"104.16.1.1","nativeRank":1,"eligible":true,"lossRate":0.01,"downloadMBps":20,"probeSummary":{"connectMs":10,"tlsMs":12,"ttfbMs":30,"totalMs":60}},
 {"ip":"104.16.1.2","nativeRank":2,"eligible":true,"lossRate":0.02,"downloadMBps":18,"probeSummary":{"connectMs":11,"tlsMs":13,"ttfbMs":32,"totalMs":62}},
 {"ip":"104.16.1.3","nativeRank":3,"eligible":true,"lossRate":0.02,"downloadMBps":17,"probeSummary":{"connectMs":12,"tlsMs":14,"ttfbMs":34,"totalMs":64}}
]
JSON
cfip_rill_safe_candidates_json "$native" 2 > "$safe"
test "$(jsonq 'length' "$safe")" = 2
CFIP_RUN_ID=real-attribution cfip_rill_rank_shadow "$native" "$rill" "$safe"
test "$(jsonq -r .actionScope "$rill")" = safe
test "$(jsonq -r '.scopeIps|length' "$rill")" = 2
test "$(jsonq -r '.candidates|map(select(.rillRank!=null))|length' "$rill")" = 2
selected="$(jsonq -r .runtimeSelectedActionId "$rill")"
test -n "$selected"
jsonq -e --arg id "$selected" '.scopeIps|index($id)!=null' "$rill" >/dev/null
top="$(jsonq -r .runtimeTopScoredActionId "$rill")"
test -n "$top"
# The decision identity is the immutable pair used by feedback.
jsonq -e --arg id "$selected" '.decisionId=="decision-real-attribution" and .runtimeSelectedActionId==$id and .selectedActionId==$id' "$rill" >/dev/null

# 1. Feedback for the actual action is accepted and trains exactly one sample.
outcome="$TMP/outcome.json"
jsonq -cn --arg ip "$selected" '{candidateOutcome:"success",hostOutcome:"success",reward:0.4,observedIp:$ip,decisionActionId:$ip}' > "$outcome"
cfip_rill_feedback "$rill" "$outcome"
test "$(jsonq -r .validFeedback "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r .feedbackAccepted "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r --arg id "decision-real-attribution" '.feedbackLedger[$id].status' "$CFIP_RILL_QUALIFICATION_FILE")" = accepted

# 2. The same decision replayed (restart) is acknowledged without a second sample.
cfip_rill_feedback "$rill" "$outcome" || test $? -eq 14
test "$(jsonq -r .validFeedback "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r .feedbackDuplicateSuppressed "$CFIP_RILL_QUALIFICATION_FILE")" = 1

# 3. The Runtime itself rejects a feedback pointing at another action of the
# same pending decision. CFI must never send this pair; assert the protocol fact
# and the local censor path separately.
CFIP_RUN_ID=real-attribution-mismatch cfip_rill_rank_shadow "$native" "$TMP/rill2.json" "$safe"
selected2="$(jsonq -r .runtimeSelectedActionId "$TMP/rill2.json")"
other="$(jsonq -r --arg id "$selected2" '.scopeIps[]|select(.!=$id)' "$TMP/rill2.json" | head -1)"
test -n "$other"
schema="$(cfip_rill_schema_hash)"
generation="$(cfip_rill_state_generation)"
request="$(jsonq -cn --arg schema "$schema" --argjson gen "$generation" --arg decision "decision-real-attribution-mismatch" --arg action "$other" '{requestId:"probe-wrong-action",apiVersion:3,clientIdentity:{name:"cloudflare-ip",version:"2.0.0"},partitionKey:"candidate",capability:"org.rill.preview.feedback",featureSchemaHash:$schema,modelGeneration:2,stateGeneration:$gen,payloadLimit:1048576,request:{method:"feedback",decisionId:$decision,selectedActionId:$action,reward:0.1,outcomeTimeMs:(now*1000|floor),generation:2}}')"
printf '%s\n' "$request" | "$BIN" preview-serve --state "$CFIP_RILL_STATE" --feature-schema-hash "$schema" --model-generation 2 \
  | jsonq -e '.response.kind=="error" and .response.error.code=="stateMismatch"' >/dev/null
mismatch_outcome="$TMP/mismatch-outcome.json"
jsonq -cn --arg ip "$other" '{candidateOutcome:"success",hostOutcome:"success",reward:0.4,observedIp:$ip,decisionActionId:$ip}' > "$mismatch_outcome"
cfip_rill_feedback "$TMP/rill2.json" "$mismatch_outcome" || test $? -eq 13
test "$(jsonq -r .validFeedback "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r .feedbackAttributionFailed "$CFIP_RILL_QUALIFICATION_FILE")" = 1

# 4. Duplicate feedback at the protocol level is an idempotent acknowledgement.
generation="$(cfip_rill_state_generation)"
dupe_request="$(jsonq -cn --arg schema "$schema" --argjson gen "$generation" --arg action "$selected" '{requestId:"probe-duplicate",apiVersion:3,clientIdentity:{name:"cloudflare-ip",version:"2.0.0"},partitionKey:"candidate",capability:"org.rill.preview.feedback",featureSchemaHash:$schema,modelGeneration:2,stateGeneration:$gen,payloadLimit:1048576,request:{method:"feedback",decisionId:"decision-real-attribution",selectedActionId:$action,reward:0.4,outcomeTimeMs:(now*1000|floor),generation:2}}')"
printf '%s\n' "$dupe_request" | "$BIN" preview-serve --state "$CFIP_RILL_STATE" --feature-schema-hash "$schema" --model-generation 2 \
  | jsonq -e '.response.kind=="error" and .response.error.code=="duplicateFeedback" and .response.error.retryable==false' >/dev/null

# 5. A hung runtime is classified as a retryable runtime error and never trains.
CFIP_RUN_ID=real-attribution-timeout cfip_rill_rank_shadow "$native" "$TMP/rill3.json" "$safe"
selected3="$(jsonq -r .runtimeSelectedActionId "$TMP/rill3.json")"
jsonq -cn --arg ip "$selected3" '{candidateOutcome:"success",hostOutcome:"success",reward:0.4,observedIp:$ip,decisionActionId:$ip}' > "$TMP/outcome3.json"
cat > "$TMP/slow-runtime" <<'SLOW'
#!/bin/sh
cat >/dev/null
sleep 5
SLOW
chmod +x "$TMP/slow-runtime"
rc=0
CFIP_RILL_RUNTIME="$TMP/slow-runtime" CFIP_RILL_TIMEOUT_S=1 \
  cfip_rill_feedback "$TMP/rill3.json" "$TMP/outcome3.json" || rc=$?
test "$rc" -ne 0
test "$(jsonq -r .validFeedback "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r .feedbackRuntimeError "$CFIP_RILL_QUALIFICATION_FILE")" = 1

# 6. Exploration: the Runtime sometimes selects an action that is not its
# top-scored one. The immutable pair must bind to the *selected* action, the
# scoped ranking must still place it inside the safe envelope, and feedback for
# that exploration action must be accepted and trained.
explored=0
for i in $(seq 1 24); do
  CFIP_RUN_ID="real-attribution-explore-$i" cfip_rill_rank_shadow "$native" "$TMP/rill-explore.json" "$safe" || continue
  explore_selected="$(jsonq -r .runtimeSelectedActionId "$TMP/rill-explore.json")"
  explore_top="$(jsonq -r .runtimeTopScoredActionId "$TMP/rill-explore.json")"
  jsonq -e --arg id "$explore_selected" '.scopeIps|index($id)!=null' "$TMP/rill-explore.json" >/dev/null
  jsonq -cn --arg ip "$explore_selected" '{candidateOutcome:"success",hostOutcome:"success",reward:0.3,observedIp:$ip,decisionActionId:$ip}' >"$TMP/explore-outcome.json"
  cfip_rill_feedback "$TMP/rill-explore.json" "$TMP/explore-outcome.json"
  if [[ "$explore_selected" != "$explore_top" ]]; then
    explored=1
    jsonq -e --arg id "decision-real-attribution-explore-$i" --arg selected "$explore_selected" \
      '.feedbackLedger[$id].status=="accepted"' "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null || {
        echo "exploration feedback was not attributed to the selected action" >&2; exit 1; }
    break
  fi
done
test "$explored" = 1
test "$(jsonq -r .feedbackRuntimeError "$CFIP_RILL_QUALIFICATION_FILE")" = 1

echo 'Real Rill Runtime 1.9.0 decision/feedback attribution contract passed (exploration observed)'
