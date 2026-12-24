#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Feedback identity and classification contract.
#
# Covers: the Runtime decision action is immutable, a different observed IP is
# censored instead of punished/rewarded, every error class gets its own counter,
# only accepted+attributed samples train, and retries/restarts cannot count the
# same decision twice.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP" CFIP_LOG_FILE="$TMP/log"
export CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow CFIP_RILL_TIMEOUT_S=1
export CFIP_RILL_STATE="$TMP/state.json"
export CFIP_RILL_QUALIFICATION_FILE="$TMP/qualification.json"
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json"
FAKE_LOG="$TMP/requests.ndjson"; export FAKE_LOG
FAKE_MODE="$TMP/mode"; export FAKE_MODE
FAKE_ONCE="$TMP/once"; export FAKE_ONCE
RUNTIME="$TMP/runtime"
cat > "$RUNTIME" <<'RUNTIME_EOF'
#!/bin/sh
req="$(cat)"
printf '%s\n' "$req" >>"$FAKE_LOG"
mode="$(cat "$FAKE_MODE" 2>/dev/null || printf accept)"
method="$(printf '%s' "$req" | jsonq -r '.request.method')"
reqid="$(printf '%s' "$req" | jsonq -r '.requestId')"
gen="$(printf '%s' "$req" | jsonq -r '.stateGeneration')"
if [ "$method" != feedback ]; then
  printf '{"requestId":"%s","apiVersion":3,"stateGeneration":%s,"response":{"kind":"error","error":{"code":"unexpectedMethod","retryable":false}}}\n' "$reqid" "$gen"
  exit 0
fi
case "$mode" in
  accept)
    printf '{"requestId":"%s","apiVersion":3,"stateGeneration":%s,"response":{"kind":"result","output":{"accepted":true}}}\n' "$reqid" "$((gen+1))" ;;
  stateMismatch)
    printf '{"requestId":"%s","apiVersion":3,"stateGeneration":%s,"response":{"kind":"error","error":{"code":"stateMismatch","retryable":true}}}\n' "$reqid" "$gen" ;;
  advance_then_accept)
    if [ -f "$FAKE_ONCE" ]; then
      printf '{"requestId":"%s","apiVersion":3,"stateGeneration":%s,"response":{"kind":"result","output":{"accepted":true}}}\n' "$reqid" "$((gen+1))"
    else
      : >"$FAKE_ONCE"
      printf '{"requestId":"%s","apiVersion":3,"stateGeneration":%s,"response":{"kind":"error","error":{"code":"stateMismatch","retryable":true}}}\n' "$reqid" "$((gen+5))"
    fi ;;
  duplicate)
    printf '{"requestId":"%s","apiVersion":3,"stateGeneration":%s,"response":{"kind":"error","error":{"code":"duplicateFeedback","retryable":false}}}\n' "$reqid" "$gen" ;;
  unknown)
    printf '{"requestId":"%s","apiVersion":3,"stateGeneration":%s,"response":{"kind":"error","error":{"code":"unknownDecision","retryable":false}}}\n' "$reqid" "$gen" ;;
  timeout)
    sleep 5 ;;
  *)
    printf '{"requestId":"%s","apiVersion":3,"stateGeneration":%s,"response":{"kind":"error","error":{"code":"internalFailure","retryable":true}}}\n' "$reqid" "$gen" ;;
esac
RUNTIME_EOF
chmod +x "$RUNTIME"
export CFIP_RILL_RUNTIME="$RUNTIME"

source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"

decision="$TMP/decision.json"
outcome="$TMP/outcome.json"
write_decision() {
  jsonq -cn --arg id "$1" --arg action "$2" '{schemaVersion:3,decisionId:$id,selectedActionId:$action,runtimeSelectedActionId:$action,runtimeTopScoredActionId:"9.9.9.9",authorityActionId:$action,effectiveMode:"shadow",feedbackEligible:true,actionScope:"native"}' > "$decision"
}
write_outcome() {
  jsonq -cn --arg observed "$1" --argjson reward "$2" '{candidateOutcome:"success",hostOutcome:"success",reward:$reward,observedIp:$observed,decisionActionId:$observed}' > "$outcome"
}
count_requests() { [ -s "$FAKE_LOG" ] && wc -l < "$FAKE_LOG" | tr -d ' ' || printf 0; }
qual() { jsonq -r "$1" "$CFIP_RILL_QUALIFICATION_FILE"; }

# 1. An accepted, correctly attributed negative reward is a valid sample.
printf accept > "$FAKE_MODE"
write_decision run-accepted 1.1.1.1
write_outcome 1.1.1.1 -1
cfip_rill_feedback "$decision" "$outcome"
test "$(qual .validFeedback)" = 1
test "$(qual .feedbackAccepted)" = 1
test "$(qual .feedbackAttempted)" = 1
test "$(qual .feedbackRejected)" = 0
test "$(jsonq -r '.trainingWindow[0].reward' "$CFIP_RILL_QUALIFICATION_FILE")" = -1
test "$(jsonq -r '.trainingWindow[0].decisionId' "$CFIP_RILL_QUALIFICATION_FILE")" = run-accepted
test "$(jsonq -r '.feedbackLedger["run-accepted"].status' "$CFIP_RILL_QUALIFICATION_FILE")" = accepted

# 2. Replaying the same decision (restart/duplicate consumer) is idempotent.
cfip_rill_feedback "$decision" "$outcome" || test $? -eq 14
test "$(qual .validFeedback)" = 1
test "$(qual .feedbackDuplicateSuppressed)" = 1
test "$(qual .feedbackAccepted)" = 1

# 3. Observed IP differs from the Runtime action: censored, no request is sent.
before="$(count_requests)"
write_decision run-mismatch 1.1.1.1
write_outcome 2.2.2.2 -1
cfip_rill_feedback "$decision" "$outcome" || test $? -eq 13
test "$(count_requests)" = "$before"
test "$(qual .validFeedback)" = 1
test "$(qual .feedbackAttributionFailed)" = 1
test "$(qual .feedbackCensored)" = 0
test "$(jsonq -r '.trainingWindow|length' "$CFIP_RILL_QUALIFICATION_FILE")" = 1

# 4. Runtime rejects the action binding: permanent, counted as rejected, not as
# valid feedback and not as a runtime error.
printf stateMismatch > "$FAKE_MODE"
write_decision run-stalemismatch 1.1.1.1
write_outcome 1.1.1.1 0.5
cfip_rill_feedback "$decision" "$outcome" || test $? -eq 9
test "$(qual .validFeedback)" = 1
test "$(qual .feedbackRejected)" = 1
test "$(qual .errors)" = 0

# 5. A stale generation is retried once and then accepted.
printf advance_then_accept > "$FAKE_MODE"
rm -f "$FAKE_ONCE"
write_decision run-generation 1.1.1.1
write_outcome 1.1.1.1 0.5
cfip_rill_feedback "$decision" "$outcome"
test "$(qual .validFeedback)" = 2
test "$(qual .feedbackAccepted)" = 2
test "$(qual .feedbackRejected)" = 1

# 6. duplicateFeedback means the Runtime already trained this decision: no
# second sample, and no rejection.
printf duplicate > "$FAKE_MODE"
write_decision run-duplicate-runtime 1.1.1.1
write_outcome 1.1.1.1 0.5
cfip_rill_feedback "$decision" "$outcome" || test $? -eq 14
test "$(qual .validFeedback)" = 2
test "$(qual .feedbackDuplicateSuppressed)" = 2

# 7. Unknown decision: permanent rejection, never trained.
printf unknown > "$FAKE_MODE"
write_decision run-unknown 1.1.1.1
write_outcome 1.1.1.1 0.5
cfip_rill_feedback "$decision" "$outcome" || test $? -eq 9
test "$(qual .validFeedback)" = 2
test "$(qual .feedbackRejected)" = 2

# 8. Transport timeout: runtime error, no training, no valid feedback.
printf timeout > "$FAKE_MODE"
write_decision run-timeout 1.1.1.1
write_outcome 1.1.1.1 0.5
rc=0; cfip_rill_feedback "$decision" "$outcome" || rc=$?
test "$rc" -ne 0
test "$(qual .validFeedback)" = 2
test "$(qual .feedbackRuntimeError)" = 1
test "$(qual .errors)" = 1
test "$(qual .feedbackAccepted)" = 2
# Retrying the same decision must not multiply the error row: one failing
# sample stays one row, so a transient outage cannot push the error rate up.
rc=0; cfip_rill_feedback "$decision" "$outcome" || rc=$?
test "$rc" -ne 0
test "$(qual .feedbackRuntimeError)" = 2
test "$(jsonq -r '[.trainingWindow[]|select(.error==true)]|length' "$CFIP_RILL_QUALIFICATION_FILE")" = 1

# 9. The host result is blocked (publication failed), so the observation cannot
# support attribution: censored, no request, no training, but visible.
printf accept > "$FAKE_MODE"
before="$(count_requests)"
write_decision run-host-blocked 1.1.1.1
jsonq -cn --arg action 1.1.1.1 '{candidateOutcome:"success",hostOutcome:"blocked",reward:0.5,observedIp:$action,decisionActionId:$action}' > "$outcome"
cfip_rill_feedback "$decision" "$outcome" || test $? -eq 13
test "$(count_requests)" = "$before"
test "$(qual .validFeedback)" = 2
test "$(qual .feedbackCensored)" = 1
test "$(qual .feedbackAttempted)" = 10
# Two accepted samples plus the Runtime error row from case 8, which counts as
# a health signal but never as training evidence.
test "$(jsonq -r '.trainingWindow|length' "$CFIP_RILL_QUALIFICATION_FILE")" = 3
test "$(jsonq -r '[.trainingWindow[]|select(.error==true and .attributed==false)]|length' "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r '.feedbackLedger["run-host-blocked"].status' "$CFIP_RILL_QUALIFICATION_FILE")" = censored
# The reason is structured evidence, not only a log line: without it a lost
# sample can be counted but never explained.
test "$(jsonq -r '.feedbackEvents[-1].reason' "$CFIP_RILL_QUALIFICATION_FILE")" = host_outcome_blocked
test "$(jsonq -r '.feedbackLedger["run-host-blocked"].reason' "$CFIP_RILL_QUALIFICATION_FILE")" = host_outcome_blocked

echo 'Rill feedback attribution, classification and idempotency contract passed'
