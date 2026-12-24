#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Phase 3 C2-C4 focused counterexamples. Network and resolver boundaries are
# explicitly stubbed; the commit/queue/evidence logic under test is real.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/cfi-phase3-learning.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP/status" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_LOG_FILE="$TMP/log"
mkdir -p "$CFIP_STATUS_DIR" "$CFIP_RUNTIME_DIR"
source "$LIB/common.sh"
source "$LIB/observe.sh"
source "$LIB/reuse.sh"
source "$LIB/direct-path.sh"
source "$LIB/candidate-rill.sh"
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok() { printf 'PASS: %s\n' "$*"; }

# ---------------------------------------------------------------------------
# Reuse: both ordinary failure branches must perform the final authoritative
# path/evidence check before writing a quality failure.
# ---------------------------------------------------------------------------
CFIP_STATUS_FILE="$CFIP_STATUS_DIR/status.json"
CFIP_REUSE_STATE_FILE="$CFIP_STATUS_DIR/reuse-policy.json"
CFIP_REUSE_DECISION_FILE="$CFIP_RUNTIME_DIR/reuse-decision.json"
CFIP_SELECTED_FILE="$CFIP_RUNTIME_DIR/selected.json"
CFIP_OUTCOME_FILE="$CFIP_RUNTIME_DIR/outcome.json"
CFIP_TARGET_DOMAINS=one.example CFIP_IP_TYPE=ipv4 CFIP_SPEEDTEST_PROTOCOL=tcp
CFIP_SOURCE_POLICY=balanced CFIP_BYPASS_PROXY=1 CFIP_IP_COUNT=1
CFIP_REUSE_ENABLED=true CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL=86400
CFIP_REUSE_VALIDATION_TIMEOUT=5 CFIP_REUSE_LOSS_LIMIT=0.25
CFIP_REUSE_TTFB_LIMIT=3000 CFIP_REUSE_TOTAL_LIMIT=5000
CFIP_MEASUREMENT_STARTED_AT=0 CFIP_MEASUREMENT_DEADLINE=0
cfip_monotonic_seconds() { printf 100; }
cfip_operational_record_event() { :; }
cfip_measurement_path_rule_suspected() { return 1; }
cfip_dp_capture() {
    CFIP_MEASUREMENT_PATH_MODE=native; CFIP_PROBE_GUARD=standard
    CFIP_DP_MODE=native; CFIP_DP_REASON=direct_egress; CFIP_DP_PROVEN=true
    CFIP_DP_UID=""; CFIP_DP_GID=""; CFIP_DP_FINGERPRINT=fp-before
    [[ "$1" != authoritative ]] || CFIP_MEASUREMENT_PATH_FINGERPRINT=fp-before
    return 0
}
FINAL_DP_RC=0
cfip_dp_check() {
    CHECK_CALLS=$((CHECK_CALLS+1))
    if ((FINAL_DP_RC != 0)); then
        CFIP_DP_MODE=unsupported; CFIP_DP_REASON=changed_during_probe
        CFIP_DP_PROVEN=false
        return "$FINAL_DP_RC"
    fi
    CFIP_DP_PROVEN=true; return 0
}
write_reuse_state() {
    local fp now
    fp="$(cfip_reuse_config_fingerprint)"; now="$(date +%s)"
    jsonq -cn --arg fp "$fp" --argjson now "$now" '{schemaVersion:1,lastFullOptimizeAt:$now,lastValidationAt:$now,validationSuccess:true,configFingerprint:$fp,probeGuard:"standard",reuseCount:0,fullOptimizeCount:1,fullOptimizeCandidates:[],recent:[]}' >"$CFIP_REUSE_STATE_FILE"
    jsonq -cn '{best_ips:["104.16.1.1"],last_result:"success"}' >"$CFIP_STATUS_FILE"
}
run_reuse_row() {
    local name="$1" probe_rc="$2" outcome="$3" dp_rc="$4" before after rc=0
    write_reuse_state; FINAL_DP_RC="$dp_rc"; CHECK_CALLS=0
    cfip_post_apply_probe() { cp "$outcome" "$4"; return "$probe_rc"; }
    before="$(jsonq '.recent|length' "$CFIP_REUSE_STATE_FILE")"
    set +e; cfip_reuse_try_current >/dev/null 2>&1; rc=$?; set -e
    after="$(jsonq '.recent|length' "$CFIP_REUSE_STATE_FILE")"
    ((rc == 1)) || fail "$name expected fallback rc=1, got $rc"
    if ((dp_rc != 0)); then
        ((CHECK_CALLS >= 1)) || fail "$name expected final dp check before quality commit, got $CHECK_CALLS"
        if ((dp_rc == 2)); then
            [[ "$CFIP_REUSE_FALLBACK_REASON" == measurement_path_changed ]] || fail "$name reason=$CFIP_REUSE_FALLBACK_REASON"
        else
            [[ "$CFIP_REUSE_FALLBACK_REASON" == measurement_path_unavailable ]] || fail "$name reason=$CFIP_REUSE_FALLBACK_REASON"
        fi
        [[ "$CFIP_MEASUREMENT_PATH_BLOCKED" == true ]] || fail "$name not marked path blocked"
        ((after == before)) || fail "$name wrote ordinary reuse quality event"
    else
        ((after == before+1)) || fail "$name did not record ordinary quality failure with clean final path"
    fi
    ok "$name"
}
jsonq -cn '{probes:[{success:false,errorClass:"timeout",lossRate:0}]}' >"$TMP/failed.json"
jsonq -cn '{probes:[{success:true,lossRate:0.9,ttfbMs:4000,totalMs:9000}]}' >"$TMP/quality.json"
run_reuse_row reuse-probe-rc-path-change 1 "$TMP/failed.json" 2
run_reuse_row reuse-quality-path-change 0 "$TMP/quality.json" 2
run_reuse_row reuse-probe-rc-check-error 1 "$TMP/failed.json" 1

# ---------------------------------------------------------------------------
# Delayed feedback: each due item resolves its own selected target scope and
# execution identity. A different item must not inherit the main run scope.
# ---------------------------------------------------------------------------
export CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow CFIP_RILL_RUNTIME="$TMP/rill-runtime"
export CFIP_RILL_STATE="$TMP/rill-state.json" CFIP_RILL_PENDING_FILE="$TMP/pending.json"
export CFIP_RILL_QUALIFICATION_FILE="$TMP/qualification.json"
export CFIP_RILL_STATE_META_FILE="$TMP/meta.json" CFIP_RILL_EVIDENCE_FILE="$TMP/evidence.json"
export CFIP_RILL_HISTORY_FILE="$TMP/history.json" CFIP_RILL_PREFIX_HISTORY_FILE="$TMP/prefix.json"
export CFIP_RILL_COLO_HISTORY_FILE="$TMP/colo.json"
cat >"$CFIP_RILL_RUNTIME" <<'SH'
#!/usr/bin/env bash
req="$(cat)"
printf '%s\n' "$req" >>"$CFIP_RUNTIME_REQUESTS"
id="$(jsonq -r '.requestId' <<<"$req")"
decision="$(jsonq -r '.request.decisionId // empty' <<<"$req")"
printf 'decision=%s\n' "$decision" >>"$CFIP_RUNTIME_REQUESTS"
jsonq -cn --arg id "$id" '{requestId:$id,apiVersion:3,response:{kind:"result",output:{accepted:true}}}'
SH
chmod +x "$CFIP_RILL_RUNTIME"
export CFIP_RUNTIME_REQUESTS="$TMP/runtime-requests"
: >"$CFIP_RUNTIME_REQUESTS"
cfip_rill_schema_hash() { printf 'schema-test'; }
cfip_rill_lineage_id() { printf ''; }
cfip_rill_state_generation() { printf '0'; }
# Replace the earlier stub with a per-item resolver. Calls are logged with the
# exact candidate file/IPs and the context that will be exported to probes.
DELAYED_RESOLVE_RC=0
DELAYED_SCOPES="$TMP/delayed-scopes"
: >"$DELAYED_SCOPES"
cfip_dp_capture() {
    local ips
    ips="$(jsonq -r 'if type=="array" then .[].ip else .candidates[].ip end' "${CFIP_MEASUREMENT_CANDIDATES_FILE}" | paste -sd, -)"
    printf '%s|%s|%s\n' "$ips" "${CFIP_MEASUREMENT_CANDIDATES_FILE}" "${CFIP_DP_UID:-none}" >>"$DELAYED_SCOPES"
    ((DELAYED_RESOLVE_RC == 0)) || return 1
    CFIP_MEASUREMENT_PATH_MODE=identity; CFIP_PROBE_GUARD=openclash
    CFIP_DP_MODE=identity; CFIP_DP_REASON=item_exempt; CFIP_DP_PROVEN=true
    CFIP_DP_UID=0; CFIP_DP_GID=65534; CFIP_DP_FINGERPRINT="fp-$ips"
    CFIP_MEASUREMENT_PATH_FINGERPRINT="$CFIP_DP_FINGERPRINT"
    export CFIP_DP_MODE CFIP_DP_UID CFIP_DP_GID CFIP_PROBE_GUARD
    return 0
}
cfip_dp_check() {
    [[ "${CFIP_DP_PROVEN:-false}" == true && -n "${CFIP_MEASUREMENT_PATH_FINGERPRINT:-}" ]]
}
PROBE_CONTEXTS="$TMP/probe-contexts"
: >"$PROBE_CONTEXTS"
cfip_probe_one() {
    local selected="$1"
    printf '%s|%s|%s|%s\n' "$selected" "${CFIP_DP_MODE:-}" "${CFIP_DP_UID:-}" "${CFIP_DP_GID:-}" >>"$PROBE_CONTEXTS"
    jsonq -cn --arg ip "$selected" --arg domain "$2" --arg family "$3" '{ip:$ip,domain:$domain,family:$family,success:true,errorClass:"none",connectMs:1,tlsMs:1,ttfbMs:1,totalMs:2,pathEvidence:"connected-address",pathInterventionSuspected:false,remoteIp:$ip,expectedIp:$ip}'
}
pending_item() {
    local id="$1" ip="$2"
    jsonq -cn --arg id "$id" --arg ip "$ip" --arg schema 'schema-test' '{
      dueAt:0,expiresAt:9999999999,modelGeneration:2,featureSchemaHash:$schema,
      partitionKey:"candidate",domains:"one.example",
      decision:{decisionId:$id,selectedActionId:$ip,partitionKey:"candidate",generation:0},
      outcome:{candidateOutcome:"success",hostOutcome:"success",censored:false,observedIp:$ip,decisionActionId:$ip}
    }'
}
jsonq -s '.' <(pending_item delayed-a 198.51.100.10) <(pending_item delayed-b 203.0.113.20) >"$CFIP_RILL_PENDING_FILE"
CFIP_DP_MODE=native CFIP_DP_UID=999 CFIP_DP_GID=999 CFIP_PROBE_GUARD=standard
cfip_rill_process_pending_feedback
test "$(cfip_rill_pending_count)" = 0 || fail "trusted delayed items were not consumed"
test "$(wc -l <"$DELAYED_SCOPES" | tr -d ' ')" = 2 || fail "expected one scope resolution per item"
grep -q '^198.51.100.10|' "$DELAYED_SCOPES" && grep -q '^203.0.113.20|' "$DELAYED_SCOPES" || fail "item target scope missing"
test "$(sort "$PROBE_CONTEXTS" | uniq | wc -l | tr -d ' ')" = 2 || fail "probe did not run in per-item context"
grep -q '^198.51.100.10|identity|0|65534$' "$PROBE_CONTEXTS" || fail "item A execution context wrong"
grep -q '^203.0.113.20|identity|0|65534$' "$PROBE_CONTEXTS" || fail "item B execution context wrong"
ok delayed-feedback-per-item-scope-and-identity

# An unproven item stays pending and cannot reach Runtime. The following item
# with its own valid scope may still proceed in the same batch.
: >"$CFIP_RUNTIME_REQUESTS"; : >"$DELAYED_SCOPES"; : >"$PROBE_CONTEXTS"
jsonq -s '.' <(pending_item delayed-untrusted 192.0.2.30) <(pending_item delayed-trusted 192.0.2.31) >"$CFIP_RILL_PENDING_FILE"
ORIGINAL_CAPTURE="$(declare -f cfip_dp_capture)"
cfip_dp_capture() {
    local ips
    ips="$(jsonq -r '.[0].ip' "${CFIP_MEASUREMENT_CANDIDATES_FILE}")"
    printf '%s\n' "$ips" >>"$DELAYED_SCOPES"
    if [[ "$ips" == 192.0.2.30 ]]; then return 1; fi
    CFIP_DP_MODE=native; CFIP_PROBE_GUARD=standard; CFIP_DP_PROVEN=true
    CFIP_DP_UID=""; CFIP_DP_GID=""; CFIP_MEASUREMENT_PATH_FINGERPRINT=fp
    return 0
}
cfip_rill_process_pending_feedback
test "$(cfip_rill_pending_count)" = 1 || fail "unproven item was consumed"
test "$(jsonq -r '.[0].decision.decisionId' "$CFIP_RILL_PENDING_FILE")" = delayed-untrusted || fail "wrong item remained queued"
! grep -q '"decisionId":"delayed-untrusted"' "$CFIP_RUNTIME_REQUESTS" || fail "unproven item reached Runtime"
grep -q '"decisionId":"delayed-trusted"' "$CFIP_RUNTIME_REQUESTS" || fail "trusted item behind untrusted one was blocked"
ok delayed-feedback-unproven-item-retryable-and-batch-isolated

# Regression: jsonq pipeline precedence used to evaluate the fingerprint length
# against the fingerprint string after `type`, rejecting an already trusted
# original measurement. A valid authority/proof/fingerprint must be consumable.
: >"$CFIP_RUNTIME_REQUESTS"
trusted_measurement="$(jsonq -cn '{bypassEnabled:true,authorityAvailable:true,trustedDirect:true,measurementClass:"authoritative-direct",probeGuard:"standard",mode:"native",uid:null,gid:null,mark:null,mask:null,pathFingerprint:"fp",targetIps:["192.0.2.32"]}')"
pending_item delayed-trusted-original 192.0.2.32 | jsonq -c --argjson mc "$trusted_measurement" \
    '.domains=null | .measurementContext=$mc | .outcome.measurementContext=$mc | [.]' >"$CFIP_RILL_PENDING_FILE"
cfip_rill_process_pending_feedback
test "$(cfip_rill_pending_count)" = 0 || fail "valid trusted original measurement stayed queued"
grep -q '"decisionId":"delayed-trusted-original"' "$CFIP_RUNTIME_REQUESTS" || fail "valid trusted original measurement was rejected before Runtime"
ok delayed-feedback-valid-original-measurement-accepted

# ---------------------------------------------------------------------------
# Post-publication Shadow/Holdout: a final path check and complete evidence
# are mandatory even when the probe object has no intervention flag.
# ---------------------------------------------------------------------------
decision="$TMP/decision.json"; rill="$TMP/rill.json"; native="$TMP/native.json"; actual="$TMP/actual.json"
jsonq -n '{decisionId:"post-commit",selectedActionId:"198.51.100.40",effectiveMode:"assisted",nativeOrder:["198.51.100.41"],authorityActionId:"198.51.100.40",candidates:[{ip:"198.51.100.40",family:"ipv4"}]}' >"$decision"
jsonq -n '{candidates:[{ip:"198.51.100.40",family:"ipv4",downloadMBps:10}]}' >"$rill"
jsonq -n '[{ip:"198.51.100.41",family:"ipv4",downloadMBps:10}]' >"$native"
jsonq -n '{reward:0.8,candidateOutcome:"success"}' >"$actual"
cfip_probe_one() { jsonq -cn --arg ip "$1" '{ip:$ip,domain:"one.example",family:"ipv4",success:true,connectMs:1,tlsMs:1,ttfbMs:1,totalMs:2,pathEvidence:"connected-address",pathInterventionSuspected:false,remoteIp:$ip,expectedIp:$ip}'; }
POST_DP_RC=2
cfip_dp_capture() { return 0; }
cfip_dp_check() { return "$POST_DP_RC"; }
set +e
cfip_rill_shadow_observe "$decision" "$rill" one.example 1 "$TMP/shadow-censored.json" >/dev/null 2>&1
shadow_rc=$?
set -e
test "$shadow_rc" -ne 0 || fail "shadow accepted despite final path change"
jsonq -e '.censored==true and .feedbackEligible==false and .observationUnavailable==true and .comparison=="unavailable"' "$TMP/shadow-censored.json" >/dev/null || fail "shadow path-change evidence not censored"
cfip_rill_holdout_due() { return 0; }
set +e
cfip_rill_holdout "$decision" "$native" "$actual" one.example 1 "$TMP/holdout-censored.json" >/dev/null 2>&1
holdout_rc=$?
set -e
test "$holdout_rc" -ne 0 || fail "holdout accepted despite final path change"
jsonq -e '.censored==true and .performed==false and .feedbackEligible==false and .holdoutFailure==false and .comparison=="unavailable" and has("nativeHoldoutReward")|not' "$TMP/holdout-censored.json" >/dev/null || fail "holdout path-change evidence is not fully censored"
ok post-commit-shadow-holdout-final-path-change-censored

# A structurally unusable probe is not ordinary failure/success evidence.
cfip_dp_capture() {
    CFIP_MEASUREMENT_PATH_MODE=native; CFIP_PROBE_GUARD=standard
    CFIP_DP_MODE=native; CFIP_DP_REASON=direct_egress; CFIP_DP_PROVEN=true
    CFIP_DP_UID=""; CFIP_DP_GID=""; CFIP_DP_FINGERPRINT=fp
    CFIP_MEASUREMENT_PATH_FINGERPRINT=fp
    return 0
}
cfip_dp_check() { return 0; }
cfip_probe_one() { printf '{"success":true}\n'; }
set +e
cfip_rill_shadow_observe "$decision" "$rill" one.example 1 "$TMP/shadow-invalid.json" >/dev/null 2>&1
shadow_rc=$?
set -e
test "$shadow_rc" -ne 0 || fail "shadow accepted malformed probe"
jsonq -e '.censored==true and .feedbackEligible==false and .observationUnavailable==true and .reason=="probe_evidence_invalid"' "$TMP/shadow-invalid.json" >/dev/null || fail "shadow malformed probe not explicitly censored: $(cat "$TMP/shadow-invalid.json" 2>/dev/null)"
ok shadow-invalid-evidence-censored

# Censored post-commit observation must not produce a qualification comparison
# or evidence-store success/negative sample when record_evidence is called.
cfip_rill_qualification_json() { jsonq -cn '{state:"cold",evaluationWindow:[]}'; }
cfip_rill_quarantine_evidence_if_invalid() { return 0; }
cfip_rill_context_json() { printf '{}'; }
cfip_rill_context_fingerprint() { printf 'ctx'; }
cfip_rill_lineage_id() { printf ''; }
cfip_rill_quarantine_evidence_if_invalid() { return 0; }
printf '[]\n' >"$CFIP_RILL_EVIDENCE_FILE"
cfip_rill_record_evidence "$decision" "$TMP/shadow-censored.json" "$(cat "$TMP/holdout-censored.json")" || true
test "$(jsonq '[.[]|select(.censored!=true)]|length' "$CFIP_RILL_EVIDENCE_FILE")" = 0 || fail "censored observation written as ordinary evidence"
jsonq -e 'all(.[]; .censored==true and .evidenceSuccess==false and .comparisonResult=="unavailable" and .evaluationSource==null and .reward==null and .rewardDelta==null)' "$CFIP_RILL_EVIDENCE_FILE" >/dev/null || fail "censor diagnostic contains comparable evidence"
before_q="$(cfip_rill_qualification_json | jsonq '.evaluationWindow|length')"
cfip_rill_record_evaluation "$decision" "$TMP/shadow-censored.json" "$(cat "$TMP/holdout-censored.json")" || true
after_q="$(cfip_rill_qualification_json | jsonq '.evaluationWindow|length')"
test "$before_q" = "$after_q" || fail "censored observation entered qualification comparison"
ok censored-learning-only-diagnostic-no-comparison

echo 'phase3 learning boundary counterexamples passed'
