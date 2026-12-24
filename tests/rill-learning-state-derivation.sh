#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# learningState reflects what actually happened, not only the qualification.
#
# A qualified model that fell back to Native last run, an unhealthy Runtime, a
# resource-pressure pause or an explicit Observe-only choice must never be
# reported as "Smart selection is active". The derived state also follows the
# runtime gate (cfip_rill_qualified) instead of the stored qualification fields,
# so a half-migrated or hard-expired qualification cannot claim assistance.
# Cases: 1 assisted, 2 native after fallback, 3 no run yet, 4 unhealthy runtime,
# 5 resource pressure, 6 observe-only, 7 not qualified, 8 verified recovery,
# 9 half migration, 10 re-verification completed, 11 expired evidence.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP" CFIP_RILL_ENABLED=true CFIP_RILL_MODE=assisted CFIP_LOG_FILE="$TMP/log"
export CFIP_RILL_QUALIFICATION_FILE="$TMP/qualification.json" CFIP_RILL_STATE_META_FILE="$TMP/meta.json"
export CFIP_RILL_STATE="$TMP/state.json" CFIP_RILL_EVIDENCE_FILE="$TMP/evidence.json"
export CFIP_RILL_RUNTIME="$TMP/rill-runtime-stub"
: > "$CFIP_RILL_RUNTIME"; chmod +x "$CFIP_RILL_RUNTIME"
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
CFIP_STATUS_FILE="$TMP/status.json"

STUB_HEALTHY=true; STUB_STATUS=healthy; STUB_PRESSURE=false
cfip_rill_runtime_channel() { printf 'stable'; }
cfip_rill_runtime_call() {
    local request="$1" schema="$2" id
    id="$(jsonq -r '.requestId' <<<"$request")"
    jsonq -cn --arg id "$id" --arg schema "$schema" \
      '{requestId:$id,apiVersion:3,runtimeIdentity:{name:"rill-runtime",version:"1.9.0"},response:{kind:"handshake",capabilities:["org.rill.preview.decide","org.rill.preview.feedback"],featureSchemaHash:$schema,handlerApiVersion:2,channel:"stable"},stateGeneration:3,modelGeneration:2}'
}
cfip_rill_health_json() {
    jsonq -cn --arg status "$STUB_STATUS" --argjson healthy "$STUB_HEALTHY" \
      '{response:{kind:"health",status:$status,healthy:$healthy,reasonCodes:(if $healthy then [] else ["unhealthy"] end)}}'
}
cfip_rill_inspect_json() {
    if [[ "$STUB_PRESSURE" == true ]]; then
        printf '%s\n' '{"resourceUtilization":{"stateBytes":95,"pendingDecisions":1,"completedDecisions":1},"resourceProfile":{"maxModelStateBytes":100,"maxPendingDecisions":64,"maxCompletedDecisions":64}}'
    else
        printf '%s\n' '{}'
    fi
}

seed() {
    rm -f "$TMP/qualification.json" "$TMP/meta.json" "$TMP/status.json"
    jsonq -n '{state:"shadow-qualified",validFeedback:40,attributedFeedback:40,feedbackAttempted:40,feedbackAccepted:40,
            trainingWindow:[range(1;41)|{decisionId:("d-"+tostring),attributed:true,delayed:true,error:false,reward:0.5,at:(now|floor)}],
            evaluationWindow:[range(1;11)|{decisionId:("e-"+tostring),comparisonResult:"win",rewardDelta:0.2,at:(now|floor)}],
            evaluationHealth:"healthy",evaluationFreshAt:(now|floor)}' > "$CFIP_RILL_QUALIFICATION_FILE"
    jsonq -n '{lineageId:("a"*64),contextFingerprint:"x",resetRequired:false,contextTransitionPending:false}' > "$CFIP_RILL_STATE_META_FILE"
}
set_last_mode() {
    jsonq -n --arg mode "$1" '{decision:{effectiveMode:$mode}}' > "$CFIP_STATUS_FILE"
}
state_of() { cfip_rill_status_json | jsonq -r .learningState; }

# 1. Healthy and the last run really was assisted.
seed; set_last_mode assisted; CFIP_RILL_MODE=assisted
test "$(state_of)" = assisted

# 2. Qualified, but the last run fell back to Native: never claim assisted.
seed; set_last_mode native; CFIP_RILL_MODE=assisted
test "$(state_of)" = native
test "$(cfip_rill_status_json | jsonq -r .learningReason)" = last_run_not_assisted

# 3. No run recorded yet: nothing has proven assistance.
seed; rm -f "$CFIP_STATUS_FILE"; CFIP_RILL_MODE=assisted
test "$(state_of)" = native

# 4. Runtime unhealthy: Native regardless of the last run.
seed; set_last_mode assisted; STUB_HEALTHY=false; STUB_STATUS=degraded; CFIP_RILL_MODE=assisted
test "$(state_of)" = native
test "$(cfip_rill_status_json | jsonq -r .learningReason)" = runtime_unhealthy
STUB_HEALTHY=true; STUB_STATUS=healthy

# 5. Resource pressure: Native, with the pause reason.
seed; set_last_mode assisted; STUB_PRESSURE=true
test "$(state_of)" = native
test "$(cfip_rill_status_json | jsonq -r .learningReason)" = resource_pressure
STUB_PRESSURE=false

# 6. Observe only: the configured mode wins over a previous assisted run.
seed; set_last_mode assisted; CFIP_RILL_MODE=shadow
test "$(state_of)" = observe

# 7. Not qualified: learning, even when the last run was assisted.
jsonq '.state="learning"' "$CFIP_RILL_QUALIFICATION_FILE" > "$TMP/q" && mv "$TMP/q" "$CFIP_RILL_QUALIFICATION_FILE"
set_last_mode assisted; CFIP_RILL_MODE=assisted
test "$(state_of)" = learning

# 8. A quarantined snapshot that can be verified is recovering, not attention.
seed; set_last_mode native
jsonq '. + {resetRequired:true,resetReason:"invalid_or_legacy_snapshot"}' "$CFIP_RILL_STATE_META_FILE" > "$TMP/m" && mv "$TMP/m" "$CFIP_RILL_STATE_META_FILE"
test "$(state_of)" = recovering

# 9. Half-migrated qualification: the stored state still says guarded-assisted,
#    but the runtime gate already refuses it (the fingerprint was committed
#    before the downgrade, or a crash landed between the two writes). The UI
#    must follow the gate, never the stale field.
seed; set_last_mode assisted; CFIP_RILL_MODE=assisted
jsonq '. + {contextMigrated:true}' "$CFIP_RILL_STATE_META_FILE" > "$TMP/m" && mv "$TMP/m" "$CFIP_RILL_STATE_META_FILE"
test "$(jsonq -r '.state' "$CFIP_RILL_QUALIFICATION_FILE")" = shadow-qualified
if cfip_rill_qualified; then echo 'half migration must not stay qualified' >&2; exit 1; fi
test "$(state_of)" = learning
test "$(cfip_rill_status_json | jsonq -r .learningReason)" = context_migration_revalidation
test "$(cfip_rill_status_json | jsonq -r .runtimeQualified)" = false

# 10. The same file after Shadow re-verification completed is assisted again.
jsonq '. + {revalidationCompletedAt:(now|floor)}' "$CFIP_RILL_QUALIFICATION_FILE" > "$TMP/q" && mv "$TMP/q" "$CFIP_RILL_QUALIFICATION_FILE"
test "$(state_of)" = assisted
test "$(cfip_rill_status_json | jsonq -r .runtimeQualified)" = true

# 11. Qualified-looking state whose evidence hard-expired: the gate refuses it,
#     so the status must not claim assistance either.
seed; set_last_mode assisted; CFIP_RILL_MODE=assisted
old="$(( $(date +%s) - 2000000 ))"
jsonq --argjson at "$old" '.evaluationFreshAt=$at | .evaluationWindow |= map(.at=$at)' "$CFIP_RILL_QUALIFICATION_FILE" > "$TMP/q" && mv "$TMP/q" "$CFIP_RILL_QUALIFICATION_FILE"
test "$(jsonq -r '.state' "$CFIP_RILL_QUALIFICATION_FILE")" = shadow-qualified
test "$(state_of)" = native
test "$(cfip_rill_status_json | jsonq -r .learningReason)" = qualification_not_verified

echo 'Rill learningState derives from the actual mode, live health and the runtime gate'
