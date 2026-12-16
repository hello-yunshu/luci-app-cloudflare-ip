#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export CFIP_LOG_FILE="$TMP/log" CFIP_STATUS_DIR="$TMP" CFIP_RILL_STATE="$TMP/state.json" CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json" CFIP_RILL_RUNTIME="$TMP/fake-runtime" CFIP_RILL_DELAYED_FEEDBACK_SECONDS=60 CFIP_RILL_DELAYED_FEEDBACK_EXPIRY_SECONDS=3600
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
cat > "$CFIP_RILL_RUNTIME" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
request="$(cat)"; id="$(jq -r '.requestId' <<<"$request")"
jq -cn --arg id "$id" '{requestId:$id,apiVersion:3,response:{kind:"result",output:{accepted:true}}}'
SH
chmod +x "$CFIP_RILL_RUNTIME"
cat > "$TMP/decision.json" <<'JSON'
{"decisionId":"restart-decision","selectedActionId":"104.16.1.1","partitionKey":"candidate","generation":2}
JSON
cat > "$TMP/outcome.json" <<'JSON'
{"candidateOutcome":"success","hostOutcome":"success","censored":false,"observedIp":"104.16.1.1","decisionActionId":"104.16.1.1","reward":0.8}
JSON
cfip_rill_queue_feedback "$TMP/decision.json" "$TMP/outcome.json"
jq -e '.[0].partitionKey == "candidate" and .[0].decision.partitionKey == "candidate"' "$CFIP_RILL_PENDING_FILE" >/dev/null
jq '.[].dueAt=0' "$CFIP_RILL_PENDING_FILE" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
CFIP_RUN_ID=restart-child bash -c '
  set -euo pipefail
  source "$1/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
  source "$1/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
  cfip_rill_process_pending_feedback
  test "$(cfip_rill_pending_count)" = 0
  test "$(jq -r .delayedCompleted "$CFIP_RILL_QUALIFICATION_FILE")" = 1
' _ "$ROOT"
CFIP_RUN_ID=expiry-child bash -c '
  set -euo pipefail
  source "$1/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
  source "$1/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
  schema="$(cfip_rill_schema_hash)"
  jq -cn --arg schema "$schema" --argjson decision "$(cat "$CFIP_STATUS_DIR/decision.json")" --argjson outcome "$(cat "$CFIP_STATUS_DIR/outcome.json")" \
    "[{dueAt:0,expiresAt:1,modelGeneration:2,featureSchemaHash:\$schema,decision:\$decision,outcome:\$outcome}]" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
  cfip_rill_process_pending_feedback
  test "$(jq -r .delayedExpired "$CFIP_RILL_QUALIFICATION_FILE")" = 1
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
id="$(jq -r '.requestId' <<<"$request")"
jq -cn --arg id "$id" '{requestId:$id,apiVersion:3,response:{kind:"result",output:{accepted:true}}}'
SH
chmod +x "$CFIP_RILL_RUNTIME"
export CFIP_RUNTIME_REQUESTS="$TMP/runtime-requests.ndjson"
cfip_rill_refresh_delayed_observation() {
    jq -cn '{schemaVersion:2,validated:false,feedbackEligible:false,observationUnavailable:true,censored:true,reason:"measurement_path_intervention",candidateOutcome:"unknown",hostOutcome:"unknown"}' >"$4"
    return 2
}
jq -cn --arg schema "$schema" --argjson decision "$(cat "$TMP/decision.json")" --argjson outcome "$(cat "$TMP/outcome.json")" \
  '[{dueAt:0,expiresAt:9999999999,modelGeneration:2,featureSchemaHash:$schema,decision:$decision,outcome:$outcome,domains:"104.16.1.1"}]' | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
before="$(jq -r '.delayedRejected // 0' "$CFIP_RILL_QUALIFICATION_FILE")"
cfip_rill_process_pending_feedback
test "$(cfip_rill_pending_count)" = 0
test "$(jq -r '.delayedRejected // 0' "$CFIP_RILL_QUALIFICATION_FILE")" = "$((before+1))"
test ! -s "$CFIP_RUNTIME_REQUESTS"

# A queued outcome already carrying intervention evidence is likewise removed
# before the runtime feedback call, even when no refresh domains are present.
cfip_rill_refresh_delayed_observation() { return 1; }
blocked_outcome="$(jq -c '. + {censored:true,feedbackEligible:false,candidateOutcome:"unknown",probes:[{success:false,errorClass:"measurement_path_intervention",pathInterventionSuspected:true}]}' "$TMP/outcome.json")"
jq -cn --arg schema "$schema" --argjson decision "$(cat "$TMP/decision.json")" --argjson outcome "$blocked_outcome" \
  '[{dueAt:0,expiresAt:9999999999,modelGeneration:2,featureSchemaHash:$schema,decision:$decision,outcome:$outcome}]' | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
before="$(jq -r '.delayedRejected // 0' "$CFIP_RILL_QUALIFICATION_FILE")"
cfip_rill_process_pending_feedback
test "$(cfip_rill_pending_count)" = 0
test "$(jq -r '.delayedRejected // 0' "$CFIP_RILL_QUALIFICATION_FILE")" = "$((before+1))"
test ! -s "$CFIP_RUNTIME_REQUESTS"
grep -Fq 'Rill delayed feedback suppressed: measurement_path_intervention' "$CFIP_LOG_FILE"

# C: where the engine calls delayed feedback. It needs this run's destination
# scope, so it must run after the authoritative path capture and never during
# the scope-less startup pass, and the main measurement context must be saved
# and restored around it.
ENTRY="$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
run_start="$(grep -n '^run_v2()' "$ENTRY" | cut -d: -f1)"
test -n "$run_start"
capture="$(awk -v s="$run_start" 'NR>s && /cfip_dp_capture authoritative/ {print NR; exit}' "$ENTRY")"
feedback="$(awk -v s="$run_start" 'NR>s && /^[[:space:]]*cfip_rill_process_pending_feedback/ {print NR; exit}' "$ENTRY")"
test -n "$capture"; test -n "$feedback"
test "$feedback" -gt "$capture"
test "$(grep -c 'cfip_rill_process_pending_feedback' "$ENTRY")" = 1
scope_checked="$(awk -v s="$run_start" 'NR>s && /CFIP_MEASUREMENT_SCOPE_CHECKED=/ {print NR; exit}' "$ENTRY")"
test -n "$scope_checked"; test "$feedback" -gt "$scope_checked"
# Only a proven direct path may spend time on delayed feedback, so the call sits
# inside that branch.
guard="$(awk -v f="$feedback" 'NR<f && /CFIP_DP_PROVEN:-false\}" == true/ {l=NR} END{print l+0}' "$ENTRY")"
test "$guard" -gt 0; test "$((feedback-guard))" -le 12
restore="$(awk -v f="$feedback" 'NR>f && NR<f+8 && /eval "\$_rill_env"/ {print NR; exit}' "$ENTRY")"
test -n "$restore"
test "$(awk -v a="$scope_checked" -v b="$feedback" 'NR>a && NR<b && /declare -p CFIP_DP_MODE/ {print "saved"; exit}' "$ENTRY")" = saved

echo 'Delayed feedback restart, expiry, path-intervention suppression and run-stage timing contract passed'
