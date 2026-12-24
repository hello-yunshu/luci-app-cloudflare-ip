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
export CFIP_STATUS_DIR="$TMP" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_LOG_FILE="$TMP/log"
mkdir -p "$CFIP_RUNTIME_DIR"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/reuse.sh"
CFIP_REUSE_STATE_FILE="$TMP/reuse-policy.json"; CFIP_STATUS_FILE="$TMP/status.json"; CFIP_SELECTED_FILE="$TMP/selected.json"; CFIP_OUTCOME_FILE="$TMP/outcome.json"; CFIP_REUSE_DECISION_FILE="$TMP/decision.json"
CFIP_REUSE_ENABLED=true CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL=86400 CFIP_REUSE_VALIDATION_TIMEOUT=5 CFIP_REUSE_LOSS_LIMIT=0.25 CFIP_REUSE_TTFB_LIMIT=3000 CFIP_REUSE_TOTAL_LIMIT=5000
CFIP_RILL_ENABLED=true CFIP_RILL_MODE=assisted CFIP_RILL_RUNTIME="$TMP/nonexistent-runtime" CFIP_RILL_STATE="$TMP/rill-state.json"
CFIP_MODE=passwall CFIP_TARGET_DOMAINS='one.example,two.example' CFIP_IP_TYPE=ipv4 CFIP_SPEEDTEST_PROTOCOL=tcp CFIP_PASSWALL_TARGET_DOMAIN='one.example' CFIP_OPENCLASH_CONFIG='' CFIP_OPENCLASH_TARGET_DOMAIN='' CFIP_OPENCLASH_TRANSPORT_FILTER='' CFIP_SOURCE_POLICY=balanced CFIP_IP_COUNT=1
printf '%s\n' '{"best_ips":["104.16.1.1"],"last_result":"success"}' > "$CFIP_STATUS_FILE"
fp="$(cfip_reuse_config_fingerprint)"
jsonq -cn --arg fp "$fp" '{schemaVersion:1,lastFullOptimizeAt:0,lastValidationAt:0,validationSuccess:false,configFingerprint:$fp,reuseCount:0,fullOptimizeCount:0,savedProbes:0,savedRuntimeSeconds:0,recent:[]}' > "$CFIP_REUSE_STATE_FILE"
test "$(cfip_reuse_hard_gate_reason)" = no_completed_full_optimize
jsonq -cn --arg fp "$fp" '{schemaVersion:1,lastFullOptimizeAt:(now|floor),lastValidationAt:(now|floor),validationSuccess:true,configFingerprint:$fp,reuseCount:0,fullOptimizeCount:1,savedProbes:0,savedRuntimeSeconds:0,recent:[]}' > "$CFIP_REUSE_STATE_FILE"
cfip_post_apply_probe() {
  jsonq -cn '{candidateOutcome:"success",hostOutcome:"success",censored:false,observedIp:"104.16.1.1",probes:[{success:true,lossRate:0.01,ttfbMs:20,totalMs:50}]}' > "$4"
}
cfip_reuse_try_current
test "$(jsonq -r '.actualPolicy' "$CFIP_REUSE_DECISION_FILE")" = REUSE_CURRENT
test "$(jsonq -r '.decisionKind' "$CFIP_REUSE_DECISION_FILE")" = native-reuse
test "$(jsonq -r 'has("recommendedPolicy") or has("rill")' "$CFIP_REUSE_DECISION_FILE")" = false
test ! -e "$TMP/rill-state.json"
test "$(jsonq -r '.reuseCount' "$CFIP_REUSE_STATE_FILE")" = 1
test "$(jsonq -r '.fullOptimizeCount' "$CFIP_REUSE_STATE_FILE")" = 1
test "$(jsonq -r '.[0].ip' "$CFIP_SELECTED_FILE")" = 104.16.1.1
CFIP_TARGET_DOMAINS='changed.example'
test "$(cfip_reuse_hard_gate_reason)" = configuration_changed

# T1: call the real cfip_reuse_try_current and the real probe-evidence parser.
# Only the network probe and clock are stubbed. Each row restores a valid hard
# gate and checks that a previous intervention flag cannot leak into it.
CFIP_TARGET_DOMAINS='one.example,two.example'
CFIP_MEASUREMENT_PATH_BLOCKED=false
CFIP_MEASUREMENT_EVIDENCE_INVALID=false
CFIP_REUSE_ATTEMPTED=false
CFIP_MEASUREMENT_STARTED_AT=0 CFIP_MEASUREMENT_DEADLINE=0
cfip_monotonic_seconds() { printf 100; }
cfip_operational_record_event() { :; }
cfip_measurement_path_rule_suspected() { return "${RULE_RC:-1}"; }

run_matrix_row() {
    local name="$1" probe_rc="$2" fixture="$3" expected_rc="$4" expected_reason="$5"
    local actual_rc=0 events before after
    if [[ -n "${ONLY_ROW:-}" && "$name" != "$ONLY_ROW" ]]; then return 0; fi
    CFIP_MEASUREMENT_PATH_BLOCKED=false
    CFIP_MEASUREMENT_EVIDENCE_INVALID=false
    jsonq -cn --arg fp "$(cfip_reuse_config_fingerprint)" '{schemaVersion:1,lastFullOptimizeAt:(now|floor),lastValidationAt:(now|floor),validationSuccess:true,configFingerprint:$fp,reuseCount:0,fullOptimizeCount:1,savedProbes:0,savedRuntimeSeconds:0,recent:[]}' >"$CFIP_REUSE_STATE_FILE"
    printf '%s\n' '{"best_ips":["104.16.1.1"],"last_result":"success"}' >"$CFIP_STATUS_FILE"
    case "$fixture" in
        blocked)
            jsonq -cn '{probes:[{success:false,errorClass:"measurement_path_intervention",pathInterventionSuspected:true}]}' >"$TMP/probe-fixture.json" ;;
        invalid) printf '%s\n' '{not-json' >"$TMP/probe-fixture.json" ;;
        failed)
            jsonq -cn '{probes:[{success:false,errorClass:"timeout"}]}' >"$TMP/probe-fixture.json" ;;
        success)
            jsonq -cn '{probes:[{success:true,lossRate:0.01,ttfbMs:20,totalMs:50}]}' >"$TMP/probe-fixture.json" ;;
    esac
    cfip_post_apply_probe() {
        cp "$TMP/probe-fixture.json" "$4"
        return "$PROBE_RC"
    }
    PROBE_RC="$probe_rc"
    rm -f "$CFIP_OUTCOME_FILE" "$CFIP_REUSE_DECISION_FILE"
    before="$(jsonq -r '.recent|length' "$CFIP_REUSE_STATE_FILE")"
    set +e
    cfip_reuse_try_current >/dev/null 2>&1
    actual_rc=$?
    set -e
    test "$actual_rc" -eq "$expected_rc" || { echo "$name rc=$actual_rc expected=$expected_rc" >&2; return 1; }
    test "$(jsonq -r '.reason' "$CFIP_REUSE_DECISION_FILE")" = "$expected_reason" || { echo "$name wrong decision" >&2; return 1; }
    after="$(jsonq -r '.recent|length' "$CFIP_REUSE_STATE_FILE")"
    case "$expected_reason" in
        measurement_path_intervention|probe_evidence_invalid)
            test "${CFIP_MEASUREMENT_PATH_BLOCKED:-false}" = "$([[ "$expected_reason" == measurement_path_intervention ]] && echo true || echo false)"
            test "${CFIP_MEASUREMENT_EVIDENCE_INVALID:-false}" = "$([[ "$expected_reason" == probe_evidence_invalid ]] && echo true || echo false)"
            test ! -e "$CFIP_OUTCOME_FILE" || { echo "$name copied blocked outcome" >&2; return 1; }
            test "$after" -eq "$before" || { echo "$name recorded ordinary quality failure" >&2; return 1; }
            ;;
        current_validation_failed)
            test "$CFIP_MEASUREMENT_PATH_BLOCKED" = false
            test "$CFIP_MEASUREMENT_EVIDENCE_INVALID" = false
            test "$after" -eq $((before+1))
            jsonq -e '.recent[-1].event=="reuse-failure" and .recent[-1].reason=="current_validation_failed"' "$CFIP_REUSE_STATE_FILE" >/dev/null
            ;;
        validated_current_ip)
            test "$CFIP_MEASUREMENT_PATH_BLOCKED" = false
            test "$CFIP_MEASUREMENT_EVIDENCE_INVALID" = false
            test -s "$CFIP_OUTCOME_FILE"
            test "$after" -eq $((before+1))
            jsonq -e '.recent[-1].event=="reuse-success"' "$CFIP_REUSE_STATE_FILE" >/dev/null
            ;;
    esac
    echo "PASS reuse matrix $name probe_rc=$probe_rc reason=$expected_reason"
}

run_matrix_row nonzero-blocked 1 blocked 1 measurement_path_intervention
run_matrix_row zero-blocked 0 blocked 1 measurement_path_intervention
run_matrix_row nonzero-invalid 1 invalid 1 probe_evidence_invalid
run_matrix_row zero-invalid 0 invalid 1 probe_evidence_invalid
run_matrix_row nonzero-clear 1 failed 1 current_validation_failed
run_matrix_row zero-clear 0 success 0 validated_current_ip

# R4 S2: rule diagnosis runs after the real current candidate file exists and
# before any validation probe. A rule block must not fall through to success.
RULE_RC=0
PROBE_RC=0
probe_calls=0
cfip_post_apply_probe() { probe_calls=$((probe_calls+1)); return 0; }
set +e
cfip_reuse_try_current >/dev/null 2>&1
rule_block_rc=$?
set -e
RULE_RC=1
test "$rule_block_rc" -eq 1
test "$probe_calls" -eq 0
test "$CFIP_MEASUREMENT_PATH_BLOCKED" = true
test "$(jsonq -r '.reason' "$CFIP_REUSE_DECISION_FILE")" = measurement_path_intervention
echo 'PASS Reuse rule check uses current candidates before validation probe'
echo 'Reuse-current hard-gate, native execution and real three-state matrix passed'
