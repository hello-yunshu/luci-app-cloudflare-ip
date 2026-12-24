#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP" CFIP_RILL_STATE="$TMP/state.json" CFIP_LOG_FILE="$TMP/log"
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json"
export CFIP_RILL_QUALIFICATION_FILE="$TMP/qualification.json"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"

cat >"$TMP/outcome.json" <<'JSON'
{"candidateOutcome":"success","reward":0.7,"nativeCounterfactualReward":0.6,"rillShadowReward":0.7,"rewardDelta":0.1,"disagreement":true}
JSON
for _ in $(seq 1 40); do
  cfip_rill_record_qualification success true true false 0.7 "$TMP/outcome.json"
done
test "$(jsonq -r '.state' "$CFIP_RILL_QUALIFICATION_FILE")" = shadow-qualified
test "$(jsonq -r '.window|length' "$CFIP_RILL_QUALIFICATION_FILE")" = 40
test "$(jsonq -r '.disagreements' "$CFIP_RILL_QUALIFICATION_FILE")" = 40
test "$(jsonq -r '.disagreementWin' "$CFIP_RILL_QUALIFICATION_FILE")" = 40

cat >"$TMP/error-outcome.json" <<'JSON'
{"candidateOutcome":"success","reward":0.7,"nativeCounterfactualReward":0.6,"rillShadowReward":0.7,"rewardDelta":0.1,"disagreement":true}
JSON
# A rejected submission is not a training sample and not evidence that the
# model regressed: it must not extend the window, inflate validFeedback or
# revoke a qualification earned by accepted samples.
for _ in $(seq 1 5); do
  cfip_rill_record_qualification success false false true 0.7 "$TMP/error-outcome.json" rejected "{\"decisionId\":\"rejected-$_\"}"
done
test "$(jsonq -r '.state' "$CFIP_RILL_QUALIFICATION_FILE")" = shadow-qualified
test "$(jsonq -r '.window|length' "$CFIP_RILL_QUALIFICATION_FILE")" = 40
test "$(jsonq -r '.validFeedback' "$CFIP_RILL_QUALIFICATION_FILE")" = 40
test "$(jsonq -r '.feedbackRejected' "$CFIP_RILL_QUALIFICATION_FILE")" = 5
test "$(jsonq -r '.errors' "$CFIP_RILL_QUALIFICATION_FILE")" = 0

# A Runtime failure is not a training sample, but it must stay a health signal.
# Enough failures inside the rolling window have to raise the error rate, make
# training health insufficient and downgrade the qualification, while leaving
# validFeedback untouched.
for _ in $(seq 1 4); do
  cfip_rill_record_qualification success false false true 0.7 "" runtime_error "{\"decisionId\":\"runtime-error-$_\"}"
done
test "$(jsonq -r '.trainingWindow|length' "$CFIP_RILL_QUALIFICATION_FILE")" = 44
test "$(jsonq -r '.validFeedback' "$CFIP_RILL_QUALIFICATION_FILE")" = 40
test "$(jsonq -r '.feedbackRuntimeError' "$CFIP_RILL_QUALIFICATION_FILE")" = 4
test "$(jsonq -r '.recentWindowErrors' "$CFIP_RILL_QUALIFICATION_FILE")" = 4
test "$(jsonq -r '.trainingHealth' "$CFIP_RILL_QUALIFICATION_FILE")" = insufficient
test "$(jsonq -r '.state' "$CFIP_RILL_QUALIFICATION_FILE")" = shadow
echo 'Rill rolling qualification, rejected isolation and error-rate downgrade contract passed'
