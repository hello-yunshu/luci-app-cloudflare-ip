#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Dead-letter contract for delayed feedback that never becomes deliverable.
#
# A payload that exhausts the retry budget is kept for diagnosis, counted once,
# removed from the queue, and the counter survives later qualification writes.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP" CFIP_LOG_FILE="$TMP/log" CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow
export CFIP_RILL_STATE="$TMP/state.json" CFIP_RILL_QUALIFICATION_FILE="$TMP/qualification.json"
export CFIP_RILL_PENDING_FILE="$TMP/pending.json" CFIP_RILL_DEAD_LETTER_FILE="$TMP/dead-letter.json"
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json"
export CFIP_RILL_FEEDBACK_MAX_ATTEMPTS=3
cat > "$TMP/runtime" <<'SH'
#!/bin/sh
req="$(cat)"
id="$(printf '%s' "$req" | jsonq -r '.requestId')"
printf '{"requestId":"%s","apiVersion":3,"response":{"kind":"error","error":{"code":"internalFailure","retryable":true}}}\n' "$id"
SH
chmod +x "$TMP/runtime"
export CFIP_RILL_RUNTIME="$TMP/runtime"

source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"

schema="$(cfip_rill_schema_hash)"
jsonq -cn '{decisionId:"dead-letter-decision",runtimeSelectedActionId:"1.1.1.1",selectedActionId:"1.1.1.1",effectiveMode:"shadow"}' > "$TMP/decision.json"
jsonq -cn '{candidateOutcome:"success",hostOutcome:"success",reward:0.5,observedIp:"1.1.1.1",decisionActionId:"1.1.1.1"}' > "$TMP/outcome.json"

# One failure away from the configured budget.
jsonq -cn --arg schema "$schema" --argjson decision "$(cat "$TMP/decision.json")" --argjson outcome "$(cat "$TMP/outcome.json")" \
  '[{dueAt:0,expiresAt:9999999999,attempts:2,partitionKey:"candidate",modelGeneration:2,featureSchemaHash:$schema,decision:$decision,outcome:$outcome}]' \
  | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"

cfip_rill_process_pending_feedback

test "$(cfip_rill_pending_count)" = 0
test "$(jsonq -r 'length' "$CFIP_RILL_DEAD_LETTER_FILE")" = 1
test "$(jsonq -r '.[0].decision.decisionId' "$CFIP_RILL_DEAD_LETTER_FILE")" = dead-letter-decision
test "$(jsonq -r '.[0].lastErrorCode' "$CFIP_RILL_DEAD_LETTER_FILE")" = attempts_exhausted
test "$(jsonq -r '.feedbackDeadLettered' "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r '.validFeedback' "$CFIP_RILL_QUALIFICATION_FILE")" = 0

# The counter is not lost when later feedback rewrites the qualification record.
cfip_rill_record_qualification success true true false 0.5 "" accepted '{"decisionId":"later-accepted"}'
test "$(jsonq -r '.feedbackDeadLettered' "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r '.validFeedback' "$CFIP_RILL_QUALIFICATION_FILE")" = 1

echo 'Rill feedback dead-letter contract passed'
