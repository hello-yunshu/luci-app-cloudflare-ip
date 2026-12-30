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

export CFIP_LOG_FILE="$TMP/log" CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json"
export CFIP_RILL_STATE="$TMP/state.json" CFIP_STATUS_DIR="$TMP"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"

old_state="$(jsonq -cn --arg s '{"handlerStateVersion":2,"featureCount":8,"weights":[],"actions":{}}' \
  '{formatVersion:1,partitions:[{clientIdentityName:"cloudflare-ip",partitionKey:"candidate",handlerSnapshot:{state:($s|explode),stateGeneration:4}}]}')"
printf '%s\n' "$old_state" > "$CFIP_RILL_STATE"
cfip_rill_prepare_state
quarantine="$(find "$TMP" -maxdepth 1 -name 'state.json.quarantine.*' -type f -print -quit)"
test -n "$quarantine"
test "$(jsonq -r .resetRequired "$CFIP_RILL_STATE_META_FILE")" = true
test "$(jsonq -r .resetReason "$CFIP_RILL_STATE_META_FILE")" = feature_width_mismatch

printf '%s\n' '{not-json' > "$CFIP_RILL_STATE"
cfip_rill_prepare_state
test "$(find "$TMP" -maxdepth 1 -name 'state.json.quarantine.*' -type f | wc -l | tr -d ' ')" -ge 2
test "$(jsonq -r .resetReason "$CFIP_RILL_STATE_META_FILE")" = invalid_or_legacy_snapshot

cat > "$TMP/decision.json" <<'JSON'
{"decisionId":"delayed-decision","selectedActionId":"104.16.1.1"}
JSON
cat > "$TMP/outcome.json" <<'JSON'
{"candidateOutcome":"success","hostOutcome":"success","censored":false,"observedIp":"104.16.1.1","decisionActionId":"104.16.1.1","reward":0.75}
JSON
cat > "$TMP/fake-runtime" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
id="$(jsonq -r .requestId)"
jsonq -cn --arg id "$id" '{requestId:$id,apiVersion:3,response:{kind:"result",output:{accepted:true}}}'
SH
chmod +x "$TMP/fake-runtime"
export CFIP_RILL_RUNTIME="$TMP/fake-runtime" CFIP_RUN_ID=delayed-run CFIP_RILL_DELAYED_FEEDBACK_SECONDS=600
cfip_rill_queue_feedback "$TMP/decision.json" "$TMP/outcome.json"
jsonq '.[].dueAt=0' "$CFIP_RILL_PENDING_FILE" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
cfip_rill_process_pending_feedback
test "$(cfip_rill_pending_count)" = 0
test "$(jsonq -r .delayedCompleted "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r .lastReward "$CFIP_RILL_QUALIFICATION_FILE")" = 0.75

# Delayed feedback must re-observe the selected candidate against the original
# domain set, rather than replaying the first observation forever.
printf '%s\n' '{"state":"cold","validFeedback":0,"attributedFeedback":0,"delayedCompleted":0,"errors":0,"candidateFailures":0,"window":[],"recentRewards":[]}' \
  | jsonq -c . | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE"
export CFIP_RILL_DELAYED_PROBE_TIMEOUT=1
cat > "$TMP/fresh-decision.json" <<'JSON'
{"decisionId":"fresh-delayed-decision","selectedActionId":"104.16.1.1","generation":7,"candidates":[{"ip":"104.16.1.1","family":"ipv4","lossRate":0.02,"downloadMBps":80}]}
JSON
cat > "$TMP/fresh-outcome.json" <<'JSON'
{"candidateOutcome":"success","hostOutcome":"success","censored":false,"observedIp":"104.16.1.1","decisionActionId":"104.16.1.1","probes":[{"family":"ipv4","domain":"old.example","success":true,"totalMs":900,"ttfbMs":400}]}
JSON
cfip_probe_one() {
  printf '%s\n' "$2" >> "$TMP/delayed-probes.log"
  jsonq -cn --arg domain "$2" '{success:true,family:"ipv4",domain:$domain,connectMs:10,tlsMs:10,ttfbMs:30,totalMs:60}'
}
cfip_rill_queue_feedback "$TMP/fresh-decision.json" "$TMP/fresh-outcome.json" 'fresh.example,second.example'
jsonq '.[].dueAt=0' "$CFIP_RILL_PENDING_FILE" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
cfip_rill_process_pending_feedback
test "$(wc -l < "$TMP/delayed-probes.log" | tr -d ' ')" = 2
test "$(sed -n '1p' "$TMP/delayed-probes.log")" = fresh.example
test "$(sed -n '2p' "$TMP/delayed-probes.log")" = second.example
test "$(jsonq -r '.window[-1].delayed' "$CFIP_RILL_QUALIFICATION_FILE")" = true
test "$(jsonq -r '.window[-1].rewardVersion // 2' "$CFIP_RILL_QUALIFICATION_FILE")" = 2

# A due item that can no longer be delivered because the Runtime is absent must
# be visible: censored with a reason, on both the feedback and delayed axes.
printf '%s\n' '{"state":"cold","validFeedback":0,"attributedFeedback":0,"delayedCompleted":0,"delayedRejected":0,"feedbackCensored":0,"errors":0,"candidateFailures":0,"window":[],"recentRewards":[]}' \
  | jsonq -c . | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE"
cat > "$TMP/gone-decision.json" <<'JSON'
{"decisionId":"runtime-gone-decision","selectedActionId":"104.16.1.1","generation":1}
JSON
cat > "$TMP/gone-outcome.json" <<'JSON'
{"candidateOutcome":"success","hostOutcome":"success","censored":false,"observedIp":"104.16.1.1","decisionActionId":"104.16.1.1"}
JSON
cfip_rill_queue_feedback "$TMP/gone-decision.json" "$TMP/gone-outcome.json"
jsonq '.[].dueAt=0' "$CFIP_RILL_PENDING_FILE" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
export CFIP_RILL_RUNTIME="$TMP/runtime-that-does-not-exist"
cfip_rill_process_pending_feedback
test "$(cfip_rill_pending_count)" = 0
test "$(jsonq -r .feedbackCensored "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r .delayedRejected "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r .delayedCompleted "$CFIP_RILL_QUALIFICATION_FILE")" = 0
test "$(jsonq -r .validFeedback "$CFIP_RILL_QUALIFICATION_FILE")" = 0
test "$(jsonq -r '.feedbackEvents[-1].status' "$CFIP_RILL_QUALIFICATION_FILE")" = censored
test "$(jsonq -r '.feedbackEvents[-1].reason' "$CFIP_RILL_QUALIFICATION_FILE")" = runtime_unavailable
test "$(jsonq -r '.feedbackLedger["runtime-gone-decision"].status' "$CFIP_RILL_QUALIFICATION_FILE")" = censored
test "$(jsonq -r '.feedbackLedger["runtime-gone-decision"].reason' "$CFIP_RILL_QUALIFICATION_FILE")" = runtime_unavailable
# Re-enabling the Runtime must not resurrect the censored item.
export CFIP_RILL_RUNTIME="$TMP/fake-runtime"
cfip_rill_process_pending_feedback
test "$(cfip_rill_pending_count)" = 0
test "$(jsonq -r .feedbackCensored "$CFIP_RILL_QUALIFICATION_FILE")" = 1

printf '%s\n' '{broken' > "$CFIP_RILL_PENDING_FILE"
cfip_rill_process_pending_feedback
test "$(find "$TMP" -maxdepth 1 -name 'rill-pending-feedback.json.quarantine.*' -type f | wc -l | tr -d ' ')" -ge 1
test "$(cfip_rill_pending_count)" = 0
cfip_rill_queue_feedback "$TMP/fresh-decision.json" "$TMP/fresh-outcome.json" 'fresh.example'
cfip_rill_queue_feedback "$TMP/fresh-decision.json" "$TMP/fresh-outcome.json" 'fresh.example'
test "$(cfip_rill_pending_count)" = 1

# Regression: a queued run outcome must persist the item-scoped measurement
# context (targetIps=[selected], single-target scope fingerprint). Persisting
# the main run's full-pool context made the delayed recheck (single-target
# scope) compare unequal every time and censor every item as
# measurement_context_changed.
printf '%s\n' '{"state":"cold","validFeedback":0,"attributedFeedback":0,"delayedCompleted":0,"delayedRejected":0,"feedbackCensored":0,"errors":0,"candidateFailures":0,"window":[],"recentRewards":[]}' \
  | jsonq -c . | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE"
printf '[]\n' | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
cfip_dp_capture() {
  [[ "${1:-}" == authoritative ]] || return 1
  local scope
  scope="$(jsonq -r '.[0].ip' "${CFIP_MEASUREMENT_CANDIDATES_FILE}" 2>/dev/null || true)"
  [[ -n "$scope" ]] || return 1
  CFIP_DP_MODE=native; CFIP_DP_REASON=direct_egress; CFIP_DP_PROVEN=true
  CFIP_MEASUREMENT_PATH_MODE=native; CFIP_PROBE_GUARD=standard
  CFIP_DP_UID=""; CFIP_DP_GID=""
  CFIP_DP_FINGERPRINT="fp-scope-${scope}-${STUB_PATH_TAG:-stable}"
  CFIP_MEASUREMENT_PATH_FINGERPRINT="fp-scope-${scope}-${STUB_PATH_TAG:-stable}"
  return 0
}
cfip_dp_check() { CFIP_DP_PROVEN=true; CFIP_DP_MODE=native; CFIP_PROBE_GUARD=standard; return 0; }
cat > "$TMP/scope-decision.json" <<'JSON'
{"decisionId":"scope-decision","selectedActionId":"104.16.1.1","generation":1,"candidates":[{"ip":"104.16.1.1","family":"ipv4","lossRate":0.02,"downloadMBps":80}]}
JSON
cat > "$TMP/scope-outcome.json" <<'JSON'
{"candidateOutcome":"success","hostOutcome":"success","censored":false,"observedIp":"104.16.1.1","decisionActionId":"104.16.1.1","probes":[{"family":"ipv4","domain":"fresh.example","success":true,"totalMs":900,"ttfbMs":400}]}
JSON
CFIP_BYPASS_PROXY=1 CFIP_MEASUREMENT_PATH_MODE=native CFIP_PROBE_GUARD=standard CFIP_DP_MODE=native CFIP_DP_REASON=direct_egress CFIP_DP_PROVEN=true \
  CFIP_MEASUREMENT_PATH_FINGERPRINT=fp-scope-main-pool CFIP_DP_FINGERPRINT=fp-scope-main-pool STUB_PATH_TAG=stable \
  cfip_rill_queue_feedback "$TMP/scope-decision.json" "$TMP/scope-outcome.json" 'fresh.example'
test "$(jsonq -r '.[0].measurementContext.targetIps[0] // ""' "$CFIP_RILL_PENDING_FILE")" = "104.16.1.1"
jsonq '.[].dueAt=0' "$CFIP_RILL_PENDING_FILE" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
CFIP_BYPASS_PROXY=1 CFIP_MEASUREMENT_PATH_MODE=native CFIP_PROBE_GUARD=standard CFIP_DP_MODE=native CFIP_DP_REASON=direct_egress CFIP_DP_PROVEN=true \
  CFIP_MEASUREMENT_PATH_FINGERPRINT=fp-scope-main-pool CFIP_DP_FINGERPRINT=fp-scope-main-pool STUB_PATH_TAG=stable \
  cfip_rill_process_pending_feedback
test "$(cfip_rill_pending_count)" = 0
test "$(jsonq -r .delayedCompleted "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r '.delayedRejected // 0' "$CFIP_RILL_QUALIFICATION_FILE")" = 0

# The same scope-aware fingerprint still rejects an item when the target's real
# execution path changes between queue time and delayed recheck.
printf '%s\n' '{"state":"cold","validFeedback":0,"attributedFeedback":0,"delayedCompleted":0,"delayedRejected":0,"feedbackCensored":0,"errors":0,"candidateFailures":0,"window":[],"recentRewards":[]}' \
  | jsonq -c . | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE"
printf '[]\n' | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
jsonq -c '.decisionId="scope-changed-decision"' "$TMP/scope-decision.json" > "$TMP/scope-changed-decision.json"
CFIP_BYPASS_PROXY=1 CFIP_MEASUREMENT_PATH_MODE=native CFIP_PROBE_GUARD=standard CFIP_DP_MODE=native CFIP_DP_REASON=direct_egress CFIP_DP_PROVEN=true \
  CFIP_MEASUREMENT_PATH_FINGERPRINT=fp-scope-main-pool CFIP_DP_FINGERPRINT=fp-scope-main-pool STUB_PATH_TAG=stable \
  cfip_rill_queue_feedback "$TMP/scope-changed-decision.json" "$TMP/scope-outcome.json" 'fresh.example'
jsonq '.[].dueAt=0' "$CFIP_RILL_PENDING_FILE" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE"
CFIP_BYPASS_PROXY=1 CFIP_MEASUREMENT_PATH_MODE=native CFIP_PROBE_GUARD=standard CFIP_DP_MODE=native CFIP_DP_REASON=direct_egress CFIP_DP_PROVEN=true \
  CFIP_MEASUREMENT_PATH_FINGERPRINT=fp-scope-main-pool CFIP_DP_FINGERPRINT=fp-scope-main-pool STUB_PATH_TAG=changed \
  cfip_rill_process_pending_feedback
test "$(cfip_rill_pending_count)" = 0
test "$(jsonq -r .delayedRejected "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r .delayedCompleted "$CFIP_RILL_QUALIFICATION_FILE")" = 0

echo 'Rill state migration and delayed feedback tests passed'
