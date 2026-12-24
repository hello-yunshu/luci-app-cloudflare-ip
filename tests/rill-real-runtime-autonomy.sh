#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Real Runtime autonomous lifecycle over a bounded autonomous lifecycle.
#
# Cold start -> learning -> Shadow qualification -> Assisted participation ->
# health downgrade -> automatic recovery, with an unavailability window that
# must keep Native ranking and publication working. Usage: <rill-runtime>.
set -euo pipefail
BIN="${1:?actual packaged rill-runtime binary required}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
export CFIP_STATUS_DIR="$TMP" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_LOG_FILE="$TMP/log"
mkdir -p "$CFIP_RUNTIME_DIR"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
export CFIP_RILL_ENABLED=true CFIP_RILL_MODE=assisted CFIP_RILL_SAFE_TOP_K=3 CFIP_IP_COUNT=2
export CFIP_RILL_MIN_FEEDBACK_SAMPLES=20 CFIP_RILL_TIMEOUT_S=10 CFIP_RILL_DELAYED_FEEDBACK_SECONDS=0
export CFIP_RILL_RUNTIME="$BIN" CFIP_RILL_STATE="$TMP/state.json"
export CFIP_RILL_QUALIFICATION_FILE="$TMP/qualification.json"
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json"
CFIP_NATIVE_FILE="$TMP/native.json"; CFIP_RILL_FILE="$TMP/rill.json"
CFIP_SELECTED_FILE="$TMP/selected.json"; CFIP_DECISION_FILE="$TMP/decision.json"
CFIP_OUTCOME_FILE="$TMP/outcome.json"
CFIP_TARGET_DOMAINS=one.example
AUTONOMY_HEALTHY=true; AUTONOMY_PRESSURE=false
cfip_rill_status_json() {
  local schema state
  schema="$(cfip_rill_schema_hash 2>/dev/null || printf x)"
  state="$(jsonq -r '.state // "cold"' "$CFIP_RILL_QUALIFICATION_FILE" 2>/dev/null || printf cold)"
  jsonq -cn --arg schema "$schema" --arg state "$state" --argjson healthy "$AUTONOMY_HEALTHY" --argjson pressure "$AUTONOMY_PRESSURE" \
    '{available:true,state:(if $healthy then "healthy" else "degraded" end),health:(if $healthy then "healthy" else "unhealthy" end),healthHealthy:$healthy,resourcePressure:$pressure,featureSchemaVersion:2,featureSchemaHash:$schema,modelGeneration:2,qualificationState:$state,resetRequired:false,contextTransitionPending:false,packageChannel:"stable"}'
}
# Deterministic offline probe: the runtime-selected IP looks slightly better
# than the Native top, which is what an assisted win looks like.
cfip_probe_one() {
  jsonq -cn --arg ip "$1" --arg domain "$2" --arg family "$3" '{ip:$ip,domain:$domain,family:$family,success:true,connectMs:10,tlsMs:12,ttfbMs:30,totalMs:60}'
}
# The real measurement-path proof depends on the router's nft/DNS state. This
# simulation is about Rill identity and lifecycle, so provide the same proven
# direct-path context a healthy router captures before the pool is measured.
export CFIP_DP_PROVEN=true CFIP_DP_MODE=native CFIP_PROBE_GUARD=standard
export CFIP_MEASUREMENT_PATH_FINGERPRINT=fixture
cfip_rill_recheck_target_path() { return 0; }
cfip_rill_prepare_target_path() { return 0; }

flags="none"; assisted_seen=false; downgrade_seen=false; recovery_seen=false; unavailable_ok=0
for i in $(seq 1 "${CFIP_AUTONOMY_DECISIONS:-80}"); do
  export CFIP_RUN_ID="autonomy-$i"
  if (( i >= 55 && i <= 58 )); then AUTONOMY_HEALTHY=false; else AUTONOMY_HEALTHY=true; fi
  jsonq -n --argjson i "$i" '[range(0;5)|{ip:("104.16."+(tostring)+".1"),nativeRank:(.+1),eligible:true,family:"ipv4",lossRate:0.01,downloadMBps:(20-.),probeSummary:{connectMs:(10+.),tlsMs:(12+.),ttfbMs:(30+.),totalMs:(60+.)}}]' > "$CFIP_NATIVE_FILE"
  rm -f "$CFIP_RILL_FILE" "$CFIP_RILL_FILE.safe"
  runtime="$CFIP_RILL_RUNTIME"
  if (( i % 50 == 0 )); then CFIP_RILL_RUNTIME=/bin/false; fi
  if cfip_rill_safe_candidates_json "$CFIP_NATIVE_FILE" 3 > "$CFIP_RILL_FILE.safe" 2>/dev/null &&
     [[ "$(jsonq 'length' "$CFIP_RILL_FILE.safe" 2>/dev/null || printf 0)" -gt 0 ]]; then
    export CFIP_ASSISTED_SAFE_FILE="$CFIP_RILL_FILE.safe"
  else
    unset CFIP_ASSISTED_SAFE_FILE 2>/dev/null || true
    CFIP_ASSISTED_SAFE_FILE=""
  fi
  rank_ok=true
  cfip_rill_rank_shadow "$CFIP_NATIVE_FILE" "$CFIP_RILL_FILE" "$CFIP_ASSISTED_SAFE_FILE" || rank_ok=false
  [[ "$rank_ok" == true ]] || rm -f "$CFIP_RILL_FILE"
  select_assisted_candidates || true
  build_decision
  CFIP_RILL_RUNTIME="$runtime"
  effective="$(jsonq -r .effectiveMode "$CFIP_DECISION_FILE")"
  if [[ "$effective" == assisted ]]; then
    [[ "$assisted_seen" == true && "$downgrade_seen" == true ]] && recovery_seen=true
    assisted_seen=true
  elif [[ "$assisted_seen" == true && "$effective" == shadow ]]; then
    downgrade_seen=true
  fi
  if [[ "$rank_ok" != true ]]; then
    jsonq -e --slurpfile native "$CFIP_NATIVE_FILE" '.effectiveMode!="assisted" and (.selectedOrder==($native[0]|map(.ip)[0:2]))' "$CFIP_DECISION_FILE" >/dev/null
    unavailable_ok=$((unavailable_ok+1))
  fi
  if [[ -s "$CFIP_RILL_FILE" ]]; then
    runtime_action="$(jsonq -r '.runtimeSelectedActionId // empty' "$CFIP_DECISION_FILE")"
    if [[ -n "$runtime_action" ]]; then
      observed="$runtime_action"
      if [[ "$effective" == assisted ]]; then observed="$(jsonq -r .authorityActionId "$CFIP_DECISION_FILE")"; fi
      jsonq -cn --arg ip "$observed" --argjson reward "$(awk -v i="$i" 'BEGIN{print (i%11==0)?-0.4:0.3}')" '{candidateOutcome:"success",hostOutcome:"success",reward:$reward,observedIp:$ip,decisionActionId:$ip,validated:true,feedbackEligible:true}' > "$CFIP_OUTCOME_FILE"
      cfip_rill_queue_feedback "$CFIP_DECISION_FILE" "$CFIP_OUTCOME_FILE" "" || true
    fi
    jsonq -cn --arg id "$CFIP_RUN_ID" '{decisionId:$id,effectiveMode:"shadow"}' > "$TMP/comparison-decision.json"
    jsonq -cn --argjson reward "$(awk -v i="$i" 'BEGIN{print (i%9==0)?-0.2:0.1}')" '{candidateOutcome:"success",hostOutcome:"success",reward:0.5,nativeCounterfactualReward:0.4,rillShadowReward:0.5,rewardDelta:0.1,disagreement:true,observedIp:"104.16.0.1",decisionActionId:"104.16.0.1"}' > "$TMP/comparison-outcome.json"
    cfip_rill_record_evaluation "$TMP/comparison-decision.json" "$TMP/comparison-outcome.json" || true
  fi
  cfip_rill_process_pending_feedback || true
done

q() { jsonq -r "$1" "$CFIP_RILL_QUALIFICATION_FILE"; }
if [[ "${CFIP_AUTONOMY_DEBUG:-false}" == true ]]; then
  echo "debug: assisted=$assisted_seen downgrade=$downgrade_seen recovery=$recovery_seen unavailable=$unavailable_ok" >&2
  jsonq -c '{state,feedbackAttempted,feedbackAccepted,feedbackRejected,feedbackCensored,feedbackAttributionFailed,feedbackRuntimeError,validFeedback,delayedRejected,training:(.trainingWindow|length),pending:(.feedbackPending//null)}' "$CFIP_RILL_QUALIFICATION_FILE" >&2
  jsonq -c 'map({reason:(.lastDeferralReason//null),attempts,decisionId,observed:(.outcome.observedIp//null)})' "$CFIP_RILL_PENDING_FILE" >&2 2>/dev/null || true
fi
test "$assisted_seen" = true
test "$downgrade_seen" = true
test "$recovery_seen" = true
test "$(q .state)" = shadow-qualified
test "$(q .validFeedback)" = "$(q .feedbackAccepted)"
test "$(q .feedbackAttempted)" = "$(( $(q .feedbackAccepted) + $(q .feedbackRejected) + $(q .feedbackExpired) + $(q .feedbackCensored) + $(q .feedbackAttributionFailed) + $(q .feedbackRuntimeError) + $(q .feedbackDuplicateSuppressed) ))"
test "$(q '.trainingWindow|length')" -le 64
test "$(q '.evaluationWindow|length')" -le 64
test "$(jsonq '.|length' "$CFIP_RILL_PENDING_FILE" 2>/dev/null || printf 0)" -le 64
test "$(q .feedbackRuntimeError)" = 0
test "$unavailable_ok" -ge 1
test "$(q '.trainingWindow|map(.decisionId)|unique|length')" = "$(q '.trainingWindow|length')"

echo "Real Runtime bounded autonomous lifecycle passed (assisted=$assisted_seen downgrade=$downgrade_seen recovery=$recovery_seen unavailable=$unavailable_ok accepted=$(q .feedbackAccepted) censored=$(q .feedbackAttributionFailed))"
