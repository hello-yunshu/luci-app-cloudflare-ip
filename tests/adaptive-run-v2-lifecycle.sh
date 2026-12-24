#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"; TMP="$(mktemp -d)"
TMP="$(cd "$TMP" && pwd -P)"
trap 'rc=$?; if ((rc != 0)); then cat "$TMP/log" 2>/dev/null || true; fi; rm -rf "$TMP"; exit "$rc"' EXIT
mkdir -p "$TMP/bin"
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' >"$TMP/bin/uci"; chmod +x "$TMP/bin/uci"
export PATH="$TMP/bin:$PATH"
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip" CFIP_STATUS_DIR="$TMP/state" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_LOG_FILE="$TMP/log" CFIP_INIT_DIR="$TMP/init" CFIP_SKIP_STARTUP_DELAY=true
mkdir -p "$CFIP_STATUS_DIR" "$CFIP_RUNTIME_DIR" "$CFIP_INIT_DIR"
export CFIP_VALIDATE_CANDIDATE_JSON='{"cf_ip.main.enabled":"1","cf_ip.main.validation_domains":"one.example","cf_ip.main.ip_count":"1","cf_ip.main.ip_type":"ipv4","cf_ip.main.speedtest_protocol":"tcp","cf_ip.main.measurement_timeout":"20","cf_ip.main.candidate_budget":"100","cf_ip.main.probe_top_count":"3","cf_ip.main.probe_concurrency":"1","cf_ip.main.probe_timeout":"1","cf_ip.main.probe_batch_size":"1","cf_ip.main.max_probe_count":"3","cf_ip.main.source_policy":"balanced","cf_ip.main.reuse_enabled":"0","cf_ip.main.cron_interval":"1h","cf_ip.main.adaptive_measurement_enabled":"1","cf_ip.main.adaptive_measurement_mode":"shadow","cf_ip.main.adaptive_target_ratio_percent":"50","cf_ip.main.adaptive_min_probe_count":"1","cf_ip.main.adaptive_exploration_ratio_percent":"0","cf_ip.main.adaptive_min_evidence":"1","cf_ip.main.adaptive_evidence_window":"2","cf_ip.main.adaptive_evaluation_max_age_seconds":"604800","cf_ip.main.adaptive_audit_interval":"2","cf_ip.main.adaptive_max_probe_count":"3","cf_ip.main.adaptive_expansion_batch_size":"1","cf_ip.rill.enabled":"0","cf_ip.rill.mode":"shadow"}'

# Keep the disabled learner's state under a private, uncreated subdirectory.
CFIP_VALIDATE_CANDIDATE_JSON="$(jsonq -c --arg path "$CFIP_STATUS_DIR/learner/state.json" '.["cf_ip.rill.state_file"]=$path' <<<"$CFIP_VALIDATE_CANDIDATE_JSON")"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
ensure_cfst() { :; }
cfip_prepare_candidate_pool() {
    printf '%s\n' '[{"ip":"1.1.1.1","family":"ipv4"},{"ip":"1.1.1.2","family":"ipv4"},{"ip":"1.1.1.3","family":"ipv4"}]' >"$1"
    printf '%s\n' '1.1.1.1' '1.1.1.2' '1.1.1.3' >"$2"
    printf '%s\n' '[]' >"$3"
}
run_cfst() { printf '%s\n' '[{"ip":"1.1.1.1","family":"ipv4","cfstRank":1},{"ip":"1.1.1.2","family":"ipv4","cfstRank":2},{"ip":"1.1.1.3","family":"ipv4","cfstRank":3}]' >"$CFIP_CANDIDATES_FILE"; }
cfip_rill_probe_priority() { cp "$1" "$2"; }
probe_fixture() { jsonq 'map(. + {eligible:true,lossRate:0,downloadMBps:20,probes:[{errorClass:"none"}],probeSummary:{probeCount:1,successCount:1,totalMs:40,ttfbMs:20}})' "$1" >"$2"; }
eval "$(declare -f load_config | sed '1s/load_config/original_load_config/')"
load_config() { original_load_config "$@" || return 1; [[ "${CFIP_TEST_FORCE_HOSTS:-0}" == 1 ]] && CFIP_HOSTS_ENABLED=true || true; }
cfip_probe_candidates() { probe_fixture "$1" "$2"; }
cfip_probe_candidates_batched() { probe_fixture "$1" "$2"; }
cfip_rill_update_history() { :; }
cfip_reuse_try_current() { return 1; }
cfip_reuse_write_event() { :; }
cfip_publish_result() { touch "$TMP/lan-published"; }
write_status() { :; }
remember_history() { :; }
cfip_post_apply_probe() { local selected="$1"; jsonq -cn --arg ip "$(jsonq -r '.[0].ip' "$selected")" '{schemaVersion:2,validated:true,candidateOutcome:"success",hostOutcome:"success",censored:false,observedIp:$ip,decisionActionId:$ip,probes:[{ip:$ip,success:true,totalMs:40,ttfbMs:20}]}' >"$4"; }

eval "$(declare -f cfip_dp_capture | sed '1s/cfip_dp_capture/cfip_dp_capture_system/')"
eval "$(declare -f cfip_dp_check | sed '1s/cfip_dp_check/cfip_dp_check_system/')"
cfip_dp_capture() { CFIP_MEASUREMENT_PATH_MODE=native; CFIP_PROBE_GUARD=standard; CFIP_DP_MODE=native; CFIP_DP_REASON=direct_egress; CFIP_DP_PROVEN=true; CFIP_DP_FINGERPRINT=fixture; CFIP_MEASUREMENT_PATH_FINGERPRINT=fixture; return 0; }
cfip_dp_check() { CFIP_DP_PROVEN=true; CFIP_DP_MODE=native; CFIP_PROBE_GUARD=standard; CFIP_MEASUREMENT_PATH_FINGERPRINT=fixture; return 0; }
run_one() { run_v2 >/dev/null; ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1; }

first="$(run_one)"
test "$(jsonq -r '.effectiveMode' "$first/decision.json")" = off
test "$(jsonq -r '.auditRun' "$first/probe-metrics.json")" = false
second="$(run_one)"
test "$(jsonq -r '.auditRun' "$second/probe-metrics.json")" = true
test "$(jsonq -r '.transactionApplied' "$second/adaptive-audit.json")" = true
test "$(jsonq -r '.finalSelectedCandidates[0]' "$second/adaptive-audit.json")" = 1.1.1.1
test "$(jsonq -r '.appliedCandidates[0]' "$second/adaptive-audit.json")" = 1.1.1.1
test "$(jsonq -r '.qualificationState' "$CFIP_STATUS_DIR/adaptive-measurement-state.json")" = qualified
test "$(jsonq -r '.measurementDurationMs | type' "$second/probe-metrics.json")" = number
test "$(jsonq -r '.fullCandidateCount' "$second/probe-metrics.json")" = 3
test "$(jsonq -r '.plannedK' "$second/probe-metrics.json")" = 2
test "$(jsonq -r '.actualUniqueProbeCount' "$second/probe-metrics.json")" = 3
test "$(jsonq -r '.expansionCount' "$second/probe-metrics.json")" = 0
test "$(jsonq -r '.fallbackUsed' "$second/probe-metrics.json")" = false
test "$(jsonq -r '.effectiveAdaptiveMode' "$second/probe-metrics.json")" = shadow
test "$(jsonq -r '.effectiveCandidateMode' "$second/probe-metrics.json")" = shadow

export CFIP_VALIDATE_CANDIDATE_JSON="$(printf '%s' "$CFIP_VALIDATE_CANDIDATE_JSON" | sed 's/"cf_ip.main.adaptive_measurement_mode":"shadow"/"cf_ip.main.adaptive_measurement_mode":"guarded"/')"
third="$(run_one)"
test "$(jsonq -r '.effectiveAdaptiveMode' "$third/probe-metrics.json")" = guarded
test "$(jsonq 'length' "$third/adaptive-probe-input.json")" -lt 3

jsonq '. + {winnerRecall:0.5,topNRecall:0.5,severeMiss:0.2,runId:"negative"}' "$second/adaptive-audit.json" >"$TMP/negative.json"
CFIP_ADAPTIVE_CONTEXT_FINGERPRINT="$(jsonq -r .contextFingerprint "$second/adaptive-audit.json")" CFIP_ADAPTIVE_NOW="$(date +%s)" cfip_adaptive_record_audit "$TMP/negative.json"
fourth="$(run_one)"
test "$(jsonq -r '.effectiveAdaptiveMode' "$fourth/probe-metrics.json")" = shadow
test "$(jsonq 'length' "$fourth/adaptive-probe-input.json")" = 3

export CFIP_VALIDATE_CANDIDATE_JSON="$(printf '%s' "$CFIP_VALIDATE_CANDIDATE_JSON" | sed 's/"cf_ip.main.adaptive_audit_interval":"2"/"cf_ip.main.adaptive_audit_interval":"1"/')"
# The authoritative publication is the only "applied" gate left: a failed Hosts
# publication must keep the audit evidence unapplied.
cfip_hosts_publish_final() { return 1; }
if (run_v2) >/dev/null; then
    echo 'expected publication failure did not occur' >&2
    exit 1
fi
failed_run="$(ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1)"
test "$(jsonq -r '.transactionApplied' "$failed_run/adaptive-audit.json")" = false
test "$(jsonq -r '.appliedCandidates | length' "$failed_run/adaptive-audit.json")" = 0

# A durable snapshot plus a Hosts application failure is a partial success,
# not a candidate-quality failure: LAN publishing still runs and Adaptive keeps
# the accepted decision while recording the failed Hosts state separately.
rm -f "$TMP/lan-published"
CFIP_TEST_FORCE_HOSTS=1
cfip_hosts_publish_final() { CFIP_HOSTS_SNAPSHOT_SAVED=true; CFIP_HOSTS_APPLY_RC=1; CFIP_HOSTS_APPLY_WARNING=managed_block_edited; return 0; }
warning_output="$(run_v2)"
warning_run="$(ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1)"
jsonq -e '.success==true and .last_result=="warning" and .hostsSaved==true and .hostsApplied==false and .hostsApplyState=="failed" and (.warning|contains("managed_block_edited"))' <<<"$warning_output" >/dev/null
test -f "$TMP/lan-published"
test "$(jsonq -r '.transactionApplied' "$warning_run/adaptive-audit.json")" = true
test "$(jsonq -r '.hostsApplyState' "$warning_run/adaptive-audit.json")" = failed
jsonq -e '.success==false and .hostsApplyState=="failed" and .snapshotSaved==true' "$warning_run/transaction.json" >/dev/null

# LAN publication is independently best-effort after a verified full run: its
# failure must not erase the durable snapshot or turn a Hosts application
# success into a candidate-quality failure.
rm -f "$TMP/lan-published"
cfip_hosts_publish_final() { CFIP_HOSTS_SNAPSHOT_SAVED=true; CFIP_HOSTS_APPLY_RC=0; CFIP_HOSTS_APPLY_WARNING=""; return 0; }
cfip_publish_result() { return 1; }
lan_warning_output="$(run_v2)"
jsonq -e '.success==true and .last_result=="warning" and .hostsSaved==true and .hostsApplied==true and (.warning|contains("LAN result publisher failed"))' <<<"$lan_warning_output" >/dev/null
cfip_publish_result() { touch "$TMP/lan-published"; }

cfip_hosts_publish_final() { CFIP_HOSTS_SNAPSHOT_SAVED=false; return 1; }
if (run_v2) >/dev/null; then
    echo 'expected snapshot persistence failure to remain a hard error' >&2
    exit 1
fi

# Known path intervention in the main probe stops before history learning and
# result publication; it must not be recorded as candidate quality evidence.
rm -f "$TMP/history-updated" "$TMP/hosts-published"
CFIP_TEST_FORCE_HOSTS=0
cfip_rill_update_history() { touch "$TMP/history-updated"; }
cfip_hosts_publish_final() { touch "$TMP/hosts-published"; return 0; }
blocked_probe='[{"ip":"1.1.1.1","family":"ipv4","eligible":false,"success":false,"errorClass":"measurement_path_intervention","pathInterventionSuspected":true,"probes":[{"success":false,"errorClass":"measurement_path_intervention","pathInterventionSuspected":true}]}]'
cfip_probe_candidates() { jsonq -n --argjson rows "$blocked_probe" '$rows' >"$2"; }
cfip_probe_candidates_batched() { jsonq -n --argjson rows "$blocked_probe" '$rows' >"$2"; }
if (run_v2) >/dev/null 2>&1; then
    echo 'expected measurement path intervention to fail the run' >&2
    exit 1
fi
test ! -e "$TMP/history-updated"
test ! -e "$TMP/hosts-published"

# R3: normal candidate probing and ranking succeed, but the authoritative final
# recheck reports intervention. No late history, Adaptive qualification or
# publication may survive from this polluted run.
cfip_probe_candidates() { probe_fixture "$1" "$2"; }
cfip_probe_candidates_batched() { probe_fixture "$1" "$2"; }
rm -f "$TMP/history-updated" "$TMP/hosts-published" "$TMP/lan-published"
evidence_before="$(jsonq 'length' "$CFIP_STATUS_DIR/adaptive-measurement-evidence.json" 2>/dev/null || printf 0)"
cfip_post_apply_probe() {
    jsonq -cn '{schemaVersion:2,validated:false,candidateOutcome:"unknown",hostOutcome:"unknown",censored:true,reason:"measurement_path_intervention",probes:[{success:false,errorClass:"measurement_path_intervention",pathInterventionSuspected:true}]}' >"$4"
}
if (run_v2) >/dev/null 2>&1; then
    echo 'expected final-recheck intervention to fail the run' >&2
    exit 1
fi
test ! -e "$TMP/history-updated"
test ! -e "$TMP/hosts-published"
test ! -e "$TMP/lan-published"
evidence_after="$(jsonq 'length' "$CFIP_STATUS_DIR/adaptive-measurement-evidence.json" 2>/dev/null || printf 0)"
test "$evidence_after" = "$evidence_before"
final_blocked_run="$(ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1)"
jsonq -e '.auditCensored==true and .auditComplete==false and .transactionApplied==false' "$final_blocked_run/adaptive-audit.json" >/dev/null
cfip_post_apply_probe() { local selected="$1"; jsonq -cn --arg ip "$(jsonq -r '.[0].ip' "$selected")" '{schemaVersion:2,validated:true,candidateOutcome:"success",hostOutcome:"success",censored:false,observedIp:$ip,decisionActionId:$ip,probes:[{ip:$ip,success:true,totalMs:40,ttfbMs:20}]}' >"$4"; }

# R1: Reuse intervention is terminal for this run; a later healthy candidate
# probe must not fall through to CFST/FULL_OPTIMIZE or publish anything.
CFIP_REUSE_ENABLED=true
cfip_reuse_hard_gate_reason() { return 1; }
cfip_reuse_try_current() {
    CFIP_REUSE_FALLBACK_REASON=measurement_path_intervention
    CFIP_MEASUREMENT_PATH_BLOCKED=true
    return 1
}
cfip_reuse_record_decision() { :; }
cfip_rill_process_pending_feedback() { :; }
ensure_cfst() { touch "$TMP/cfst-started"; return 0; }
rm -f "$TMP/cfst-started" "$TMP/history-updated" "$TMP/hosts-published" "$TMP/lan-published"
if (run_v2) >/dev/null 2>&1; then
    echo 'expected Reuse intervention to stop the run' >&2
    exit 1
fi
test ! -e "$TMP/cfst-started"
test ! -e "$TMP/history-updated"
test ! -e "$TMP/hosts-published"
test ! -e "$TMP/lan-published"
jsonq -e '.reason=="measurement_path_intervention" and .snapshotSaved==false' "$(ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1)/transaction.json" >/dev/null

# R3 T3: Full and Reuse must classify the same Hosts operation identically.
# The publication double only replaces the file/DNS boundary; all classification,
# transaction, CLI and Adaptive annotation code under test remains real.
CFIP_ADAPTIVE_AUDIT_INTERVAL=1
CFIP_REUSE_ENABLED=false
t3_mode=full
t3_expected_state=""
t3_expected_applied=""
t3_expected_recovery=""
t3_expected_result=""
t3_expected_txn_success=""
t3_scenario=""
cfip_hosts_publish_final() {
    CFIP_HOSTS_SNAPSHOT_SAVED=true
    CFIP_HOSTS_APPLY_RC="${T3_APPLY_RC:-0}"
    CFIP_HOSTS_APPLY_WARNING="${T3_WARNING:-}"
    if [[ "$CFIP_HOSTS_APPLY_RC" != 0 && -z "$CFIP_HOSTS_APPLY_WARNING" ]]; then
        CFIP_HOSTS_APPLY_WARNING="${T3_ERROR:-hosts_apply_failed}"
    fi
    CFIP_HOSTS_RECOVERY_STATE="${T3_RECOVERY:-}"
    if [[ -z "$CFIP_HOSTS_RECOVERY_STATE" ]]; then
        if [[ "${CFIP_HOSTS_ENABLED:-false}" == true ]]; then CFIP_HOSTS_RECOVERY_STATE=not_required
        else CFIP_HOSTS_RECOVERY_STATE=not_attempted; fi
    fi
    CFIP_HOSTS_FILE_ROLLED_BACK="${T3_ROLLED_BACK:-false}"
    CFIP_HOSTS_FILE_CHANGED="${T3_FILE_CHANGED:-false}"
    CFIP_HOSTS_ERROR="${T3_ERROR:-}"
    CFIP_HOSTS_OPERATION_STATE="${T3_OPERATION:-current}"
    CFIP_HOSTS_BINDING_COUNT="${T3_BINDINGS:-1}"
    CFIP_HOSTS_CONFLICT_COUNT="${T3_CONFLICTS:-0}"
    CFIP_HOSTS_ALLOWED_COUNT="${T3_ALLOWED:-1}"
    CFIP_HOSTS_PLANNED_DOMAIN_COUNT="${T3_COVERED:-1}"
    CFIP_HOSTS_DNS_STATE="${T3_DNS:-verified}"
    return 0
}
assert_t3_record() {
    local run_dir="$1" label="$2" evidence_match=0
    jsonq -es --arg state "$t3_expected_state" --argjson applied "$t3_expected_applied" \
        --arg recovery "$t3_expected_recovery" --arg result "$t3_expected_result" \
        'last | .success==true and .hostsSaved==true and .hostsApplyState==$state
         and .hostsApplied==$applied and .recoveryState==$recovery
         and .last_result==$result' <<<"$t3_output" >/dev/null || {
        echo "FAIL T3 $label expected state=$t3_expected_state applied=$t3_expected_applied result=$t3_expected_result; CLI: $t3_output" >&2; return 1; }
    jsonq -e --arg state "$t3_expected_state" --arg recovery "$t3_expected_recovery" \
        --argjson success "$t3_expected_txn_success" \
        '.snapshotSaved==true and .hostsApplyState==$state
         and .recoveryState==$recovery and .success==$success' \
        "$run_dir/transaction.json" >/dev/null || {
        echo "FAIL T3 $label transaction: $(cat "$run_dir/transaction.json")" >&2; return 1; }
    if [[ "$t3_mode" == full && -s "$run_dir/adaptive-audit.json" ]] \
        && jsonq -e '.fullAudit==true' "$run_dir/adaptive-audit.json" >/dev/null 2>&1; then
        jsonq -e --arg state "$t3_expected_state" --arg recovery "$t3_expected_recovery" \
            '.transactionApplied==true and .hostsApplyState==$state
             and .hostsRecoveryState==$recovery' "$run_dir/adaptive-audit.json" >/dev/null || {
            echo "FAIL T3 $label audit: $(cat "$run_dir/adaptive-audit.json")" >&2; return 1; }
        jsonq -e --arg state "$t3_expected_state" --arg recovery "$t3_expected_recovery" \
            '.[-1].hostsApplyState==$state and .[-1].hostsRecoveryState==$recovery' \
            "$CFIP_STATUS_DIR/adaptive-measurement-evidence.json" >/dev/null || {
            echo "FAIL T3 $label persisted Adaptive evidence lacks $t3_expected_state/$t3_expected_recovery" >&2; return 1; }
    fi
}
run_t3_scenario() {
    local mode="$1" scenario="$2"
    t3_mode="$mode"; t3_scenario="$scenario"
    unset T3_APPLY_RC T3_WARNING T3_RECOVERY T3_ROLLED_BACK T3_FILE_CHANGED T3_ERROR \
        T3_OPERATION T3_BINDINGS T3_CONFLICTS T3_ALLOWED T3_COVERED T3_DNS
    t3_expected_applied=false; t3_expected_recovery=not_required
    t3_expected_result=success; t3_expected_txn_success=true
    case "$scenario" in
        disabled)
            CFIP_TEST_FORCE_HOSTS=0; t3_expected_state=disabled; t3_expected_recovery=not_attempted ;;
        empty-cleaned)
            CFIP_TEST_FORCE_HOSTS=1; T3_OPERATION=empty; T3_BINDINGS=0; T3_ALLOWED=0; T3_COVERED=0
            T3_FILE_CHANGED=true; t3_expected_state=cleaned ;;
        empty-idempotent)
            CFIP_TEST_FORCE_HOSTS=1; T3_OPERATION=empty; T3_BINDINGS=0; T3_ALLOWED=0; T3_COVERED=0
            t3_expected_state=no_targets ;;
        applied-idempotent)
            CFIP_TEST_FORCE_HOSTS=1; t3_expected_state=applied; t3_expected_applied=true ;;
        partial-conflict)
            CFIP_TEST_FORCE_HOSTS=1; T3_BINDINGS=2; T3_CONFLICTS=1; T3_ALLOWED=1; T3_COVERED=1
            T3_WARNING=external_conflict; t3_expected_state=partial; t3_expected_applied=true
            t3_expected_result=warning ;;
        all-conflict)
            CFIP_TEST_FORCE_HOSTS=1; T3_BINDINGS=2; T3_CONFLICTS=2; T3_ALLOWED=0; T3_COVERED=0
            T3_WARNING=external_conflict; t3_expected_state=conflict
            t3_expected_txn_success=false; t3_expected_result=warning ;;
        no-addresses)
            CFIP_TEST_FORCE_HOSTS=1; T3_ALLOWED=1; T3_COVERED=0
            t3_expected_state=no_targets; t3_expected_txn_success=false; t3_expected_result=warning ;;
        stale-waiting)
            CFIP_TEST_FORCE_HOSTS=1; T3_OPERATION=stale; T3_COVERED=1
            t3_expected_state=waiting; t3_expected_txn_success=false; t3_expected_result=warning ;;
        write-failed)
            CFIP_TEST_FORCE_HOSTS=1; T3_APPLY_RC=1; T3_ERROR=hosts_replace_failed; T3_RECOVERY=unknown
            t3_expected_state=failed; t3_expected_recovery=unknown
            t3_expected_txn_success=false; t3_expected_result=warning ;;
        rollback-verified)
            CFIP_TEST_FORCE_HOSTS=1; T3_APPLY_RC=1; T3_ERROR=hosts_readback_failed
            T3_RECOVERY=verified; T3_ROLLED_BACK=true
            t3_expected_state=failed; t3_expected_recovery=verified
            t3_expected_txn_success=false; t3_expected_result=warning ;;
        rollback-failed)
            CFIP_TEST_FORCE_HOSTS=1; T3_APPLY_RC=1; T3_ERROR=rollback_failed; T3_RECOVERY=failed
            t3_expected_state=failed; t3_expected_recovery=failed
            t3_expected_txn_success=false; t3_expected_result=warning ;;
        dns-mismatch)
            CFIP_TEST_FORCE_HOSTS=1; T3_DNS=mismatch; T3_WARNING=dns_mismatch
            t3_expected_state=applied; t3_expected_applied=true; t3_expected_result=warning ;;
        dns-unverified)
            CFIP_TEST_FORCE_HOSTS=1; T3_DNS=unverified; T3_WARNING=dns_unverified; T3_FILE_CHANGED=true
            t3_expected_state=applied; t3_expected_applied=true; t3_expected_result=warning ;;
        *) echo "unknown T3 scenario $scenario" >&2; return 2 ;;
    esac
    if [[ "$mode" == reuse ]]; then
        CFIP_REUSE_ENABLED=true
        cfip_reuse_try_current() {
            CFIP_REUSE_FALLBACK_REASON=""; CFIP_MEASUREMENT_PATH_BLOCKED=false
            CFIP_MEASUREMENT_EVIDENCE_INVALID=false
            cp "$CFIP_STATUS_FILE" /dev/null 2>/dev/null || true
            printf '%s\n' '[{"ip":"1.1.1.1","family":"ipv4"}]' >"$CFIP_SELECTED_FILE"
            return 0
        }
        t3_output="$(run_v2)" || { echo "FAIL T3 $scenario reuse run" >&2; return 1; }
    else
        CFIP_REUSE_ENABLED=false
        cfip_reuse_try_current() { return 1; }
        t3_output="$(run_v2)" || { echo "FAIL T3 $scenario full run" >&2; return 1; }
    fi
    local run_dir
    run_dir="$(ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1)"
    assert_t3_record "$run_dir" "$mode/$scenario" || return 1
    printf 'PASS T3 %s/%s state=%s applied=%s recovery=%s\n' \
        "$mode" "$scenario" "$t3_expected_state" "$t3_expected_applied" "$t3_expected_recovery"
}
for t3_scenario in disabled empty-cleaned empty-idempotent applied-idempotent partial-conflict all-conflict no-addresses stale-waiting write-failed rollback-verified rollback-failed dns-mismatch dns-unverified; do
    [[ -z "${T3_ONLY:-}" || "$T3_ONLY" == "$t3_scenario" ]] || continue
    if [[ -z "${T3_MODE_ONLY:-}" || "$T3_MODE_ONLY" == full ]]; then run_t3_scenario full "$t3_scenario"; fi
    if [[ -z "${T3_MODE_ONLY:-}" || "$T3_MODE_ONLY" == reuse ]]; then run_t3_scenario reuse "$t3_scenario"; fi
done

# R4 S2: the real rule parser runs inside run_v2 only after the full source
# pool exists. Address exclusions may clear an unrelated rule; relevant rules
# stop before CFST, history or Hosts publication. Inventory failure is unknown.
CFIP_TEST_FORCE_HOSTS=0
CFIP_REUSE_ENABLED=false
cfip_reuse_try_current() { return 1; }
cfip_probe_one() {
    jsonq -cn --arg ip "$1" '{success:true,pathEvidence:"connected-address",pathInterventionSuspected:false,remoteIp:$ip,expectedIp:$ip,errorClass:"none",curlExit:0,httpCode:200}'
}
# Keep the firewall inventory test independent of the host routing table.
ip() {
    if [[ "$1 $2 $3" == "-4 rule show" ]]; then echo "32766: from all lookup main"; return 0; fi
    [[ "$1 $2 $3" == "-4 route get" ]] || return 1
    printf '%s via 192.0.2.1 dev eth0 src 192.0.2.2\n' "$4"
}
s2_cfst_calls=0
run_cfst() {
    s2_cfst_calls=$((s2_cfst_calls+1))
    printf '%s\n' '[{"ip":"1.1.1.1","family":"ipv4","cfstRank":1},{"ip":"1.1.1.2","family":"ipv4","cfstRank":2},{"ip":"1.1.1.3","family":"ipv4","cfstRank":3}]' >"$CFIP_CANDIDATES_FILE"
}
cfip_hosts_publish_final() { touch "$TMP/s2-hosts-published"; return 0; }
cfip_rill_update_history() { touch "$TMP/s2-history"; }
export CFIP_DP_NFT_JSON_FIXTURE="$ROOT/tests/fixtures/measurement-direct-path/native.json"
export CFIP_DP_DISABLE_LEGACY_BACKEND_PROBE=1
export CFIP_TEST_NAT_RULE='-A OUTPUT -p tcp -d 198.51.100.0/24 --dport 443 -j REDIRECT --to-ports 7890'
s2_context_snapshot="$TMP/s2-context.json"
# Feed the real legacy inventory through its nat/mangle-specific command path.
# The unrelated destination must not match any of the three measured addresses.
iptables-save() { [[ "$*" != *"-t nat"* ]] || printf '%s\n' "$CFIP_TEST_NAT_RULE"; }
ip6tables-save() { :; }
cfip_dp_capture() {
    [[ -n "${CFIP_MEASUREMENT_CANDIDATES_FILE:-}" && -r "${CFIP_MEASUREMENT_CANDIDATES_FILE:-/nonexistent}" ]] &&
        jsonq -c '[.[].ip]' "$CFIP_MEASUREMENT_CANDIDATES_FILE" >"$s2_context_snapshot" || true
    cfip_dp_capture_system "$@"
}
cfip_dp_check() { cfip_dp_check_system "$@"; }
run_v2 >"$TMP/s2-clear.out" 2>&1
clear_run="$(ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1)"
jsonq -e 'length==3' "$clear_run/input-pool.json" >/dev/null
jsonq -e 'sort==["1.1.1.1","1.1.1.2","1.1.1.3"]' "$s2_context_snapshot" >/dev/null
test "$s2_cfst_calls" -eq 1
echo 'PASS S2 Full unrelated destination rule cleared with complete candidate pool'

rm -f "$TMP/s2-hosts-published" "$TMP/s2-history"
CFIP_TEST_NAT_RULE='-A OUTPUT -p tcp --dport 443 -j REDIRECT --to-ports 7890'
set +e
run_v2 >"$TMP/s2-blocked.out" 2>&1
s2_block_rc=$?
set -e
blocked_run="$(ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1)"
test "$s2_block_rc" -ne 0
test "$s2_cfst_calls" -eq 1
test ! -e "$TMP/s2-hosts-published"
test ! -e "$TMP/s2-history"
jsonq -e '.reason=="measurement_path_rule_intervention" and .snapshotSaved==false' "$blocked_run/transaction.json" >/dev/null
# Expected failure returns inside this sourced test instead of running the
# process EXIT trap. Release its writer lock before the next real run_v2.
release_lock || true
trap - EXIT INT TERM
echo 'PASS S2 Full relevant rule blocks before CFST/history/Hosts publication'

unset CFIP_TEST_NAT_RULE CFIP_DP_NFT_JSON_FIXTURE
nft() { return 1; }
iptables-save() { return 1; }
ip6tables-save() { return 1; }
# Drop the earlier capture wrapper and reload the real resolver so this case
# actually exercises an unreadable firewall inventory.
unset -f cfip_dp_capture cfip_dp_capture_real cfip_dp_check
source "$CFIP_LIB_DIR/direct-path.sh"
set +e
run_v2 >"$TMP/s2-unknown.out" 2>&1
s2_unknown_rc=$?
set -e
# An unreadable inventory is unknown, not a direct-path proof. With bypass on,
# the authoritative stage must stop before CFST, history or Hosts publication.
test "$s2_unknown_rc" -ne 0
test "$s2_cfst_calls" -eq 1
test ! -e "$TMP/s2-hosts-published"
test ! -e "$TMP/s2-history"
unknown_run="$(ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1)"
jsonq -e '.reason=="measurement_path_rule_intervention" and .snapshotSaved==false
    and .measurementPath.proven==false
    and ((.detail // "") | (contains("firewall_inventory_unavailable") or contains("rule_inventory_unreadable") or contains("legacy_inventory_unreadable")))' \
    "$unknown_run/transaction.json" >/dev/null
grep -q 'measurement direct path unavailable or changed' "$CFIP_LOG_FILE"
echo 'PASS S2 unreadable rule inventory blocks publication instead of proving a direct path'

echo 'run_v2 Adaptive lifecycle covered Shadow, audit, Guarded subset, fallback downgrade, applied/unapplied evidence, partial Hosts success, independent LAN failure, hard snapshot failure, final-recheck, Reuse path quarantine and S2 rule timing'
