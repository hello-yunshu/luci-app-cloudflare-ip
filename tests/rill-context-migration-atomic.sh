#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Interrupted context-migration transaction.
#
# The migration writes the qualification downgrade before the new fingerprint.
# A crash between the two writes must restart as "not migrated" (and migrate
# again), never as "v2 fingerprint + untouched Assisted/Guarded qualification".
# A half-migrated file left by the previous (meta-first) order must be repaired
# on the next guard run. Repeated guard runs are no-ops, a re-verified
# qualification survives later guard runs, and a real context change clears the
# migration marker so the rebuilt qualification is usable again.
# Scenarios: 1 crash between writes, 1b fingerprint write failure, 2 half-migration
# repair, 3 repeated-run idempotency, 4 re-verification retention, 5 marker expiry.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP" CFIP_RILL_STATE="$TMP/state.json" CFIP_RILL_ENABLED=true CFIP_RILL_MODE=assisted
export CFIP_TARGET_DOMAINS=one.example CFIP_LOG_FILE="$TMP/log" CFIP_RILL_MIN_FEEDBACK_SAMPLES=10
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"

legacy_context='{"cfColoRestriction":"","ipType":"ipv4","normalizedTargetDomains":["one.example"],"speedtestProtocol":"tcp"}'
legacy_fp="$(printf '%s' "$legacy_context" | sha256sum | awk '{print $1}')"
current_fp="$(CFIP_BYPASS_PROXY=1 cfip_rill_context_fingerprint)"

seed_device() {
  rm -f "$TMP"/state.json "$TMP"/rill-qualification.json "$TMP"/rill-history.json "$TMP"/rill-evidence.json "$TMP"/rill-state-meta.json*
  printf '%s\n' '{"formatVersion":1,"partitions":[]}' > "$CFIP_RILL_STATE"
  jsonq -n '
    {state:"guarded-assisted",validFeedback:80,attributedFeedback:80,feedbackAttempted:80,feedbackAccepted:80,
     trainingWindow:[range(1;81)|{decisionId:("legacy-"+tostring),attributed:true,delayed:true,error:false,reward:0.5,at:1}],
     evaluationWindow:[range(1;81)|{decisionId:("legacy-"+tostring),comparisonResult:"win",rewardDelta:0.2,at:1}],
     evaluationHealth:"healthy",evaluationFreshAt:(now|floor)}' > "$CFIP_RILL_QUALIFICATION_FILE"
  printf '%s\n' '{"203.0.113.1":{"successCount":5}}' > "$CFIP_RILL_HISTORY_FILE"
  printf '%s\n' '[]' > "$CFIP_RILL_EVIDENCE_FILE"
  jsonq -n --arg fp "$legacy_fp" --argjson ctx "$legacy_context" '
    {lineageId:("a"*64),featureSchemaVersion:2,contextFingerprint:$fp,currentContextFingerprint:$fp,
     contextSummary:$ctx,contextChanged:false,resetRequired:false,at:(now|floor)}' > "$CFIP_RILL_STATE_META_FILE"
}

# Every accepted end state must keep the qualification unusable until Shadow
# re-verification proves it again.
assert_not_qualified() {
  local label="$1"
  jsonq -e '.qualificationRevalidationRequired==true and .validFeedback==80' "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null || {
    echo "$label: revalidation flag missing or history was dropped" >&2; exit 1; }
  test "$(jsonq -r '.state' "$CFIP_RILL_QUALIFICATION_FILE")" = shadow
  test "$(jsonq -r .contextFingerprint "$CFIP_RILL_STATE_META_FILE")" = "$current_fp"
  if cfip_rill_qualified; then echo "$label: migrated qualification was inherited" >&2; exit 1; fi
}

# 1. Crash after the qualification downgrade and before the fingerprint write.
#    The next run must migrate again and end in the complete state.
seed_device
CFIP_BYPASS_PROXY=1 cfip_rill_downgrade_qualification_for_migration "$current_fp" "$legacy_fp" "$(date +%s)"
jsonq -e --arg fp "$legacy_fp" '.contextFingerprint==$fp and .contextMigrated!=true' "$CFIP_RILL_STATE_META_FILE" >/dev/null
jsonq -e '.state=="shadow" and .qualificationRevalidationRequired==true' "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard
jsonq -e '.contextMigrated==true and .contextFingerprint!=null' "$CFIP_RILL_STATE_META_FILE" >/dev/null
assert_not_qualified "crash between writes"

# 1b. The fingerprint write fails (target is not writable): the migration must
#     abort with the qualification already downgraded and the old fingerprint
#     still stored, so the next run retries instead of inheriting the model.
seed_device
meta_before="$(cat "$CFIP_RILL_STATE_META_FILE")"
mkdir -p "$TMP/ro" && chmod 500 "$TMP/ro"
rc=0
CFIP_RILL_STATE_META_FILE="$TMP/ro/meta.json" \
  cfip_rill_migrate_context_v2 "$meta_before" "$current_fp" "$(CFIP_BYPASS_PROXY=1 cfip_rill_context_json)" "$legacy_fp" 2>/dev/null || rc=$?
test "$rc" -ne 0
jsonq -e '.state=="shadow" and .qualificationRevalidationRequired==true' "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null
jsonq -e --arg fp "$legacy_fp" '.contextFingerprint==$fp and .contextMigrated!=true' "$CFIP_RILL_STATE_META_FILE" >/dev/null
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard
assert_not_qualified "failed fingerprint write"

# 2. Old write order: meta already carries the v2 fingerprint while the
#    qualification is still guarded-assisted. The guard must repair it instead
#    of early-returning on the matching fingerprint.
seed_device
jsonq --arg fp "$current_fp" --arg previous "$legacy_fp" --argjson ctx "$(CFIP_BYPASS_PROXY=1 cfip_rill_context_json)" '
  . + {contextSchemaVersion:2,contextFingerprint:$fp,currentContextFingerprint:$fp,contextSummary:$ctx,
       previousContextFingerprint:$previous,contextMigrated:true,contextMigratedAt:(now|floor)}' \
  "$CFIP_RILL_STATE_META_FILE" > "$TMP/meta.half" && mv "$TMP/meta.half" "$CFIP_RILL_STATE_META_FILE"
jsonq -e '.state=="guarded-assisted" and .qualificationRevalidationRequired==null' "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null
# The audited half-migrated file must never be usable, even before the guard
# runs: the v2 fingerprint plus an unrevalidated qualification fails closed.
if cfip_rill_qualified; then echo "half migration was accepted before repair" >&2; exit 1; fi
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard
assert_not_qualified "half migration repair"

# 3. Repeated guard runs are no-ops: the revalidation baseline is preserved so a
#    restart cannot restart the re-verification clock.
baseline="$(jsonq -r '.revalidationBaselineAt' "$CFIP_RILL_QUALIFICATION_FILE")"
cp "$CFIP_RILL_STATE_META_FILE" "$TMP/meta.repaired"
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard
test "$(jsonq -r '.revalidationBaselineAt' "$CFIP_RILL_QUALIFICATION_FILE")" = "$baseline"
cmp "$TMP/meta.repaired" "$CFIP_RILL_STATE_META_FILE"
jsonq -e '.qualificationRevalidationRequired==true and .state=="shadow"' "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null

# 4. Once re-verification completed, later guard runs must keep the model
#    qualified. Downgrading it again would loop forever and Assisted would
#    never be used.
seed_device
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard
completed="$(date +%s)"
jsonq --argjson at "$completed" '. + {state:"shadow-qualified",qualificationRevalidationRequired:false,revalidationCompletedAt:$at}' \
  "$CFIP_RILL_QUALIFICATION_FILE" > "$TMP/q.done" && mv "$TMP/q.done" "$CFIP_RILL_QUALIFICATION_FILE"
if ! cfip_rill_qualified; then echo "re-verified qualification was refused before the guard" >&2; exit 1; fi
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard
if ! cfip_rill_qualified; then echo "a later guard run downgraded the re-verified qualification" >&2; exit 1; fi
test "$(jsonq -r '.state' "$CFIP_RILL_QUALIFICATION_FILE")" = shadow-qualified
test "$(jsonq -r '.revalidationCompletedAt' "$CFIP_RILL_QUALIFICATION_FILE")" = "$completed"
test "$(jsonq -r '.qualificationRevalidationRequired' "$CFIP_RILL_QUALIFICATION_FILE")" = false

# 5. A real context change must clear the migration marker; otherwise a
#    re-qualified model would be rejected forever with no marker to expire.
seed_device
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard
jsonq -e '.contextMigrated==true' "$CFIP_RILL_STATE_META_FILE" >/dev/null
CFIP_BYPASS_PROXY=0 cfip_rill_context_guard
jsonq -e '.contextMigrated!=true and .contextChangeScope=="measurement_path"' "$CFIP_RILL_STATE_META_FILE" >/dev/null
# Re-learning on the new measurement path reaches a healthy qualification.
jsonq -n --argjson at "$(date +%s)" '
  {state:"shadow-qualified",validFeedback:40,attributedFeedback:40,feedbackAttempted:40,feedbackAccepted:40,
   qualificationRevalidationRequired:false,revalidationBaselineAt:null,revalidationCompletedAt:null,
   trainingWindow:[range(1;41)|{decisionId:("new-"+tostring),attributed:true,delayed:true,error:false,reward:0.5,at:$at}],
   evaluationWindow:[range(1;11)|{decisionId:("new-e"+tostring),comparisonResult:"win",rewardDelta:0.2,at:$at}],
   evaluationHealth:"healthy",evaluationFreshAt:$at}' > "$CFIP_RILL_QUALIFICATION_FILE"
CFIP_BYPASS_PROXY=0 cfip_rill_context_guard
if ! cfip_rill_qualified; then echo "a cleared migration marker still blocks qualification" >&2; exit 1; fi
test "$(jsonq -r '.state' "$CFIP_RILL_QUALIFICATION_FILE")" = shadow-qualified

echo 'Interrupted Rill context migration is atomic and self-repairing'
