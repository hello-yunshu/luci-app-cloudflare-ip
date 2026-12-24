#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export CFIP_LOG_FILE="$TMP/log" CFIP_STATUS_DIR="$TMP" CFIP_RILL_STATE="$TMP/state.json" CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json" CFIP_RILL_RUNTIME="$TMP/fake-runtime" CFIP_RILL_DELAYED_FEEDBACK_SECONDS=60 CFIP_RILL_DELAYED_FEEDBACK_EXPIRY_SECONDS=3600
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/source.sh"
cat > "$CFIP_RILL_RUNTIME" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
request="$(cat)"; id="$(jsonq -r '.requestId' <<<"$request")"
jsonq -cn --arg id "$id" '{requestId:$id,apiVersion:3,response:{kind:"result",output:{accepted:true}}}'
SH
chmod +x "$CFIP_RILL_RUNTIME"
cat > "$TMP/decision.json" <<'JSON'
{"decisionId":"restart-decision","selectedActionId":"104.16.1.1","partitionKey":"candidate","generation":2}
JSON
cat > "$TMP/outcome.json" <<'JSON'
{"candidateOutcome":"success","hostOutcome":"success","censored":false,"observedIp":"104.16.1.1","decisionActionId":"104.16.1.1","reward":0.8}
JSON
cfip_rill_queue_feedback "$TMP/decision.json" "$TMP/outcome.json"
jsonq -e '.[0].partitionKey == "candidate" and .[0].decision.partitionKey == "candidate"' "$CFIP_RILL_PENDING_FILE" >/dev/null
jsonq '.[].dueAt=0' "$CFIP_RILL_PENDING_FILE" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
CFIP_RUN_ID=restart-child bash -c '
  set -euo pipefail
  source "$1/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
  source "$1/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
  cfip_rill_process_pending_feedback
  test "$(cfip_rill_pending_count)" = 0
  test "$(jsonq -r .delayedCompleted "$CFIP_RILL_QUALIFICATION_FILE")" = 1
' _ "$ROOT"
# A distinct decision identity: the first decision is already terminal in the
# ledger, and a terminal decision is dropped as a duplicate before the expiry
# branch could (correctly) not count a second expiry.
jsonq -c '.decisionId="expiry-decision"' "$TMP/decision.json" > "$TMP/expiry-decision.json"
CFIP_RUN_ID=expiry-child bash -c '
  set -euo pipefail
  source "$1/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
  source "$1/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
  schema="$(cfip_rill_schema_hash)"
  jsonq -cn --arg schema "$schema" --argjson decision "$(cat "$CFIP_STATUS_DIR/expiry-decision.json")" --argjson outcome "$(cat "$CFIP_STATUS_DIR/outcome.json")" \
    "[{dueAt:0,expiresAt:1,modelGeneration:2,featureSchemaHash:\$schema,decision:\$decision,outcome:\$outcome}]" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
  cfip_rill_process_pending_feedback
  test "$(jsonq -r .delayedExpired "$CFIP_RILL_QUALIFICATION_FILE")" = 1
  # An item that expired before delivery is a real, visible outcome: it feeds
  # the feedback lifecycle too, not only the delayed-queue counter.
  test "$(jsonq -r .feedbackExpired "$CFIP_RILL_QUALIFICATION_FILE")" = 1
  test "$(jsonq -r .feedbackAttempted "$CFIP_RILL_QUALIFICATION_FILE")" = 2
  # The accepted sample from the first child is the only valid feedback.
  test "$(jsonq -r .validFeedback "$CFIP_RILL_QUALIFICATION_FILE")" = 1
  test "$(jsonq -r .trainingWindow\|length "$CFIP_RILL_QUALIFICATION_FILE")" = 1
' _ "$ROOT"
# R3: a refreshed delayed observation that discovers path intervention is
# rejected without sending feedback. The original successful outcome must not
# be reused as if the new observation had succeeded.
schema="$(cfip_rill_schema_hash)"
CFIP_RUN_ID=intervention-refresh
: >"$TMP/runtime-requests.ndjson"
cat >"$CFIP_RILL_RUNTIME" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
request="$(cat)"
printf '%s\n' "$request" >>"$CFIP_RUNTIME_REQUESTS"
id="$(jsonq -r '.requestId' <<<"$request")"
jsonq -cn --arg id "$id" '{requestId:$id,apiVersion:3,response:{kind:"result",output:{accepted:true}}}'
SH
chmod +x "$CFIP_RILL_RUNTIME"
export CFIP_RUNTIME_REQUESTS="$TMP/runtime-requests.ndjson"
cfip_rill_refresh_delayed_observation() {
    jsonq -cn '{schemaVersion:2,validated:false,feedbackEligible:false,observationUnavailable:true,censored:true,reason:"measurement_path_intervention",candidateOutcome:"unknown",hostOutcome:"unknown"}' >"$4"
    return 2
}
# A fresh decision identity: the queued decision above is already terminal in
# the ledger, and a terminal decision is dropped as a duplicate.
jsonq -c '.decisionId="intervention-decision"' "$TMP/decision.json" > "$TMP/intervention-decision.json"
jsonq -cn --arg schema "$schema" --argjson decision "$(cat "$TMP/intervention-decision.json")" --argjson outcome "$(cat "$TMP/outcome.json")" \
  '[{dueAt:0,expiresAt:9999999999,modelGeneration:2,featureSchemaHash:$schema,decision:$decision,outcome:$outcome,domains:"104.16.1.1"}]' | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
before="$(jsonq -r '.delayedRejected // 0' "$CFIP_RILL_QUALIFICATION_FILE")"
cfip_rill_process_pending_feedback
test "$(cfip_rill_pending_count)" = 0
test "$(jsonq -r '.delayedRejected // 0' "$CFIP_RILL_QUALIFICATION_FILE")" = "$((before+1))"
test ! -s "$CFIP_RUNTIME_REQUESTS"

# A queued outcome already carrying intervention evidence is likewise removed
# before the runtime feedback call, even when no refresh domains are present.
cfip_rill_refresh_delayed_observation() { return 1; }
blocked_outcome="$(jsonq -c '. + {censored:true,feedbackEligible:false,candidateOutcome:"unknown",probes:[{success:false,errorClass:"measurement_path_intervention",pathInterventionSuspected:true}]}' "$TMP/outcome.json")"
jsonq -c '.decisionId="blocked-decision"' "$TMP/decision.json" > "$TMP/blocked-decision.json"
jsonq -cn --arg schema "$schema" --argjson decision "$(cat "$TMP/blocked-decision.json")" --argjson outcome "$blocked_outcome" \
  '[{dueAt:0,expiresAt:9999999999,modelGeneration:2,featureSchemaHash:$schema,decision:$decision,outcome:$outcome}]' | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
before="$(jsonq -r '.delayedRejected // 0' "$CFIP_RILL_QUALIFICATION_FILE")"
cfip_rill_process_pending_feedback
test "$(cfip_rill_pending_count)" = 0
test "$(jsonq -r '.delayedRejected // 0' "$CFIP_RILL_QUALIFICATION_FILE")" = "$((before+1))"
test ! -s "$CFIP_RUNTIME_REQUESTS"
grep -Fq 'Rill delayed feedback suppressed: measurement_path_intervention' "$CFIP_LOG_FILE"

# C: the run-stage contract. Delayed feedback is now processed through one
# reachable stage helper instead of a single call gated on a proven full pool:
# a Reuse hit and a bypass-off run must reach it too, it must run at most once
# per run, and it must save/restore the main measurement context.
ENTRY="$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
run_start="$(grep -n '^run_v2()' "$ENTRY" | cut -d: -f1)"
test -n "$run_start"
# The engine calls the processor only through the helper.
test "$(grep -c 'cfip_rill_process_pending_feedback' "$ENTRY")" = 1
helper="$(awk '/^cfip_rill_feedback_stage\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "$ENTRY")"
test -n "$helper"

# Scheduled drain: skip empty/future queues before locking. Recheck under
# lock so a concurrent run can drain the queue without duplicate feedback.
(
  eval "$(sed -n '/^cfip_feedback_due() {/,/^cfip_rill_feedback_stage() {/p' "$ENTRY" | sed '$d')"
  CFIP_RILL_PENDING_FILE="$TMP/scheduled.json"
  CFIP_ENABLED=true CFIP_BYPASS_PROXY=1
  locks=0 calls=0
  run_locked_entry(){ locks=$((locks+1)); shift; "$@"; }
  load_config(){ :; }
  reconcile_committed_context(){ :; }
  cfip_rill_feedback_stage(){
    [[ "$1" == scheduled && "$CFIP_DP_NO_WRITE" == 1 && "$CFIP_RILL_REQUIRE_DP" == true ]]
    calls=$((calls+1))
  }
  cmd_rill_feedback
  echo '[{"dueAt":9999999999}]' >"$CFIP_RILL_PENDING_FILE"
  cmd_rill_feedback
  test "$locks" = 0
  echo '[{"dueAt":1}]' >"$CFIP_RILL_PENDING_FILE"
  CFIP_ENABLED=false cmd_rill_feedback
  CFIP_RILL_ENABLED=false cmd_rill_feedback
  CFIP_RILL_MODE=off cmd_rill_feedback
  test "$calls" = 0
  cmd_rill_feedback
  test "$calls" = 1
  run_locked_entry(){ echo '[]' >"$CFIP_RILL_PENDING_FILE"; shift; "$@"; }
  cmd_rill_feedback
  test "$calls" = 1
)

# Behaviour: one call processes, a second call in the same run is a no-op, and
# the main path/measurement context survives the (deliberately mutating) call.
COUNTER="$TMP/feedback-calls"; : >"$COUNTER"
(
  set -euo pipefail
  CFIP_DP_MODE=native CFIP_DP_FINGERPRINT=fp-main CFIP_DP_PROVEN=false CFIP_DP_SCOPE_JSON='["1.1.1.1"]'
  cfip_log(){ :; }
  cfip_rill_process_pending_feedback(){
    printf 'x\n' >>"$COUNTER"
    CFIP_DP_MODE=mark; CFIP_DP_FINGERPRINT=fb-only; CFIP_DP_PROVEN=true
    CFIP_MEASUREMENT_CANDIDATES_FILE=/tmp/feedback-targets
    return 0
  }
  eval "$helper"
  # A bypass-off / unproven pool still reaches the stage.
  cfip_rill_feedback_stage full-path
  test "$(wc -l <"$COUNTER")" = 1
  test "$CFIP_DP_MODE" = native
  test "$CFIP_DP_FINGERPRINT" = fp-main
  test "$CFIP_DP_PROVEN" = false
  test "${CFIP_MEASUREMENT_CANDIDATES_FILE:-}" = ""
  # At most once per run: a Reuse hit in the same run cannot process again.
  cfip_rill_feedback_stage reuse-hit
  test "$(wc -l <"$COUNTER")" = 1
)

# Reachability of the three policies.
capture="$(awk -v s="$run_start" 'NR>s && /cfip_dp_capture authoritative/ {print NR; exit}' "$ENTRY")"
full_call="$(awk -v s="$run_start" 'NR>s && /^[[:space:]]*cfip_rill_feedback_stage full-path/ {print NR; exit}' "$ENTRY")"
scope_checked="$(awk -v s="$run_start" 'NR>s && /CFIP_MEASUREMENT_SCOPE_CHECKED=/ {print NR; exit}' "$ENTRY")"
test -n "$capture"; test -n "$full_call"; test -n "$scope_checked"
test "$full_call" -gt "$capture"
test "$full_call" -gt "$scope_checked"
# Full policy call must not sit inside a proven-pool guard any more.
test "$(awk -v f="$full_call" 'NR<f && NR>f-8 && /CFIP_DP_PROVEN/ {c++} END{print c+0}' "$ENTRY")" = 0
# Reuse policy: the stage runs in the Reuse success branch before it returns.
reuse_call="$(awk -v s="$run_start" 'NR>s && /^[[:space:]]*cfip_rill_feedback_stage reuse-hit/ {print NR; exit}' "$ENTRY")"
reuse_try="$(awk -v s="$run_start" 'NR>s && /cfip_reuse_try_current/ {print NR; exit}' "$ENTRY")"
test -n "$reuse_call"; test -n "$reuse_try"
test "$reuse_call" -gt "$reuse_try"
test "$(awk -v c="$reuse_call" 'NR>c && NR<c+12 && /write_status false done "\$reuse_result"/ {n++} END{print n+0}' "$ENTRY")" = 1

echo 'Delayed feedback restart, expiry, path-intervention suppression and run-stage timing contract passed'
