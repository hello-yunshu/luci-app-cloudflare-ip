#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# 200-decision long-run contract for rolling windows and feedback accounting.
#
# Exercises the 64-entry training/evaluation windows past decisions 65, 100 and
# 200, keeps rejected attempts out of training, and proves the counters stay
# internally consistent for a long autonomous run.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP" CFIP_LOG_FILE="$TMP/log"
export CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow CFIP_RILL_MIN_FEEDBACK_SAMPLES=10
export CFIP_RILL_QUALIFICATION_FILE="$TMP/qualification.json"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"

decision="$TMP/decision.json"; outcome="$TMP/outcome.json"
q() { jsonq -r "$1" "$CFIP_RILL_QUALIFICATION_FILE"; }
accepted=0; rejected=0
for i in $(seq 1 200); do
  if ((i % 5 == 0)); then
    jsonq -cn --arg id "decision-$i" '{decisionId:$id,effectiveMode:"shadow"}' > "$decision"
    jsonq -cn '{candidateOutcome:"success",hostOutcome:"success",reward:0.6,nativeCounterfactualReward:0.5,rillShadowReward:0.6,rewardDelta:0.1,disagreement:true,observedIp:"1.1.1.1",decisionActionId:"1.1.1.1"}' > "$outcome"
    cfip_rill_record_evaluation "$decision" "$outcome"
  fi
  if ((i % 7 == 0)); then
    cfip_rill_record_qualification success false false false 0.5 "" rejected "{\"decisionId\":\"decision-$i\"}"
    rejected=$((rejected+1))
  else
    cfip_rill_record_qualification success true true false 0.5 "" accepted "{\"decisionId\":\"decision-$i\",\"stateGeneration\":$i}"
    accepted=$((accepted+1))
  fi
  case "$i" in
    65|100|200)
      expected_window=$(( accepted < 64 ? accepted : 64 ))
      test "$(q '.trainingWindow|length')" = "$expected_window"
      test "$(q '.evaluationWindow|length')" -le 64
      test "$(q '.trainingWindow|map(.decisionId)|unique|length')" = "$expected_window"
      ;;
  esac
done
test "$(q .feedbackAttempted)" = 200
test "$(q .feedbackAccepted)" = "$accepted"
test "$(q .feedbackRejected)" = "$rejected"
test "$(q .validFeedback)" = "$accepted"
test "$(q .attributedFeedback)" = "$accepted"
test "$(q .feedbackCensored)" = 0
test "$(q .feedbackAttributionFailed)" = 0
test "$(q .feedbackRuntimeError)" = 0
test "$(q .errors)" = 0
test "$(q '.trainingWindow|length')" = 64
test "$(q '.trainingWindow[-1].decisionId')" = decision-200
# The oldest surviving sample is exactly the 64th most recent accepted decision.
oldest=""
remaining=64
for i in $(seq 200 -1 1); do
  ((i % 7 == 0)) && continue
  remaining=$((remaining-1))
  if ((remaining == 0)); then oldest="decision-$i"; break; fi
done
test "$(q '.trainingWindow[0].decisionId')" = "$oldest"
test "$(q .state)" = shadow-qualified
test "$(q .trainingHealth)" = healthy
test "$(q .evaluationHealth)" = healthy

# Degradation visibility: correctly attributed negative rewards are trained and
# visible, without corrupting the accounting.
for i in $(seq 201 220); do
  cfip_rill_record_qualification success true true false -1 "" accepted "{\"decisionId\":\"decision-$i\",\"stateGeneration\":$i}"
done
test "$(q .lastReward)" = -1
test "$(q .validFeedback)" = "$((accepted+20))"
test "$(q '.trainingWindow[-1].reward')" = -1
test "$(q '.trainingWindow|length')" = 64

echo 'Rill 200-decision rolling window and feedback accounting contract passed'
