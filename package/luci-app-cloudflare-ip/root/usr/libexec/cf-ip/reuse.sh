#!/usr/bin/env bash
# Deterministic current-IP reuse policy. Native hard gates are the only
# authority; this path never invokes the Rill Runtime.

CFIP_REUSE_STATE_FILE="${CFIP_REUSE_STATE_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/reuse-policy.json}"
CFIP_REUSE_ATTEMPTED=false
CFIP_REUSE_FALLBACK_REASON=""

cfip_reuse_state_json() {
    cfip_report_cli reuse-state
}

# Only the inputs that really change what a candidate has to satisfy belong in
# the fingerprint: the real validation targets, address family, measure protocol
# and source policy. Hosts aliases and counts are display-only, so editing them
# never invalidates a validated result or resets learning.
cfip_reuse_config_fingerprint() {
    cfip_report_cli reuse-config-fingerprint
}

cfip_reuse_write_event() {
    local event="$1" reason="${2:-}" validation_probes="${3:-0}" validation_runtime="${4:-0}" candidates_file="${5:-}"
    CFIP_OP_EVENT="$event" CFIP_OP_REASON="$reason" \
        CFIP_OP_VALIDATION_PROBES="$validation_probes" CFIP_OP_VALIDATION_RUNTIME="$validation_runtime" \
        CFIP_OP_CANDIDATES_FILE="$candidates_file" \
        cfip_report_cli reuse-write-event
}

cfip_reuse_hard_gate_reason() {
    local reason
    if reason="$(cfip_report_cli reuse-hard-gate-reason)"; then
        printf '%s' "$reason"
        return 0
    fi
    return 1
}

cfip_reuse_record_decision() {
    local actual="$1" forced="${2:-false}" reason="${3:-}" output="${CFIP_REUSE_DECISION_FILE:-${CFIP_RUNTIME_DIR:-/tmp/cf_ip}/reuse-decision.json}"
    cfip_report_cli reuse-record-decision "$actual" "$forced" "$reason" "$output"
}

# The initial authoritative capture only covers the start of validation. No
# quality event (including an ordinary failure) may be committed after the
# rules, route or execution identity changed during the probe. Standalone unit
# shells that do not load the resolver retain the old seam; the packaged run
# always has cfip_dp_check.
cfip_reuse_final_path_check() {
    local required="$1" rc=0
    [[ "$required" == true ]] || return 0
    declare -F cfip_dp_check >/dev/null 2>&1 || return 2
    cfip_dp_check || rc=$?
    if ((rc != 0)) || [[ "${CFIP_DP_PROVEN:-false}" != true ]]; then
        ((rc != 0)) || rc=1
        CFIP_MEASUREMENT_PATH_BLOCKED=true
        if ((rc == 2)); then
            CFIP_MEASUREMENT_PATH_REASON=measurement_path_changed
            CFIP_REUSE_FALLBACK_REASON=measurement_path_changed
        else
            CFIP_MEASUREMENT_PATH_REASON=measurement_path_unavailable
            CFIP_REUSE_FALLBACK_REASON=measurement_path_unavailable
        fi
        cfip_reuse_record_decision FULL_OPTIMIZE false "$CFIP_REUSE_FALLBACK_REASON"
        cfip_log "reuse validation suppressed: final path re-check failed (rc=$rc, ${CFIP_DP_MODE:-unknown}/${CFIP_DP_REASON:-unknown}); no reuse quality event was recorded"
        return 1
    fi
    return 0
}

cfip_reuse_try_current() {
    local reason current probe_output saved_probes saved_runtime="0" start state
    local reuse_dp_required=false
    CFIP_REUSE_ATTEMPTED=false
    CFIP_MEASUREMENT_PATH_BLOCKED=false
    CFIP_MEASUREMENT_EVIDENCE_INVALID=false
    reason="$(cfip_reuse_hard_gate_reason)" || reason=""
    if [[ -n "$reason" ]]; then
        CFIP_REUSE_FALLBACK_REASON="$reason"
        cfip_reuse_record_decision FULL_OPTIMIZE true "$reason"
        return 1
    fi
    current="$(mktemp "${TMPDIR:-/tmp}/cfip-reuse-current.XXXXXX")" || return 1
    if ! cfip_report_cli reuse-current-candidates "$CFIP_STATUS_FILE" "$current"; then
        rm -f "$current"; CFIP_REUSE_FALLBACK_REASON=current_ip_count_insufficient; cfip_reuse_record_decision FULL_OPTIMIZE true "$CFIP_REUSE_FALLBACK_REASON"; return 1
    fi
    start="$(date +%s)"; CFIP_PHASE=reuse_validation; CFIP_MEASUREMENT_STARTED_AT="$(cfip_monotonic_seconds)"; CFIP_MEASUREMENT_DEADLINE=$((CFIP_MEASUREMENT_STARTED_AT+CFIP_REUSE_VALIDATION_TIMEOUT))
    CFIP_REUSE_ATTEMPTED=true
    cp "$current" "$CFIP_SELECTED_FILE"
    # Reuse validation measures exactly these addresses, so the direct-path
    # decision must be re-resolved with that scope before anything trusts it.
    # The startup pass ran without a candidate scope and cannot prove a
    # destination-scoped exemption. Tests may source this file alone, so the
    # capture is skipped only when the resolver is not loaded.
    if [[ "${CFIP_BYPASS_PROXY:-1}" != 0 ]] && declare -F cfip_dp_capture >/dev/null 2>&1; then
        reuse_dp_required=true
        CFIP_MEASUREMENT_CANDIDATES_FILE="$CFIP_SELECTED_FILE"
        cfip_dp_capture authoritative || CFIP_MEASUREMENT_PATH_MODE=unsupported
        if [[ "$CFIP_MEASUREMENT_PATH_MODE" == unsupported ]] || [[ "${CFIP_DP_PROVEN:-false}" != true ]]; then
            CFIP_MEASUREMENT_PATH_BLOCKED=true
            CFIP_MEASUREMENT_PATH_REASON=measurement_path_rule_intervention
            CFIP_REUSE_FALLBACK_REASON=measurement_path_intervention
            cfip_reuse_record_decision FULL_OPTIMIZE false "$CFIP_REUSE_FALLBACK_REASON"
            cfip_log "reuse validation suppressed: measurement path unproven (${CFIP_DP_REASON:-unknown}); no reuse success, result or feedback was recorded"
            rm -f "$current"; return 1
        fi
    fi
    # The current IP set is now known. Only definite exclusions may clear an
    # otherwise relevant rule; unknown context stays possible intervention.
    # The Direct Path resolver already proved this run's candidate-scoped path.
    # The legacy text heuristic walks the same table without modelling socket-id
    # exemptions, so it would flag the rules the resolver accepted (an
    # OpenClash/PassWall-style `meta skgid ... return` in front of a redirect).
    # A proven native/identity/mark decision therefore supersedes it.
    if [[ "${CFIP_DP_PROVEN:-false}" == true && ( "${CFIP_DP_MODE:-}" == native || "${CFIP_DP_MODE:-}" == identity || "${CFIP_DP_MODE:-}" == mark ) ]]; then
        :
    elif [[ "${CFIP_BYPASS_PROXY:-1}" != 0 ]] && declare -F cfip_measurement_path_rule_suspected >/dev/null 2>&1; then
        CFIP_MEASUREMENT_CANDIDATES_FILE="$CFIP_SELECTED_FILE"
        if cfip_measurement_path_rule_suspected; then
            CFIP_MEASUREMENT_PATH_BLOCKED=true
            CFIP_MEASUREMENT_PATH_REASON=measurement_path_rule_intervention
            CFIP_REUSE_FALLBACK_REASON=measurement_path_intervention
            cfip_reuse_record_decision FULL_OPTIMIZE false "$CFIP_REUSE_FALLBACK_REASON"
            rm -f "$current"; return 1
        else
            local reuse_rule_rc=$?
            if ((reuse_rule_rc==2)); then
                CFIP_MEASUREMENT_PATH_RULE_UNKNOWN=true
                cfip_log "measurement path rule inventory unavailable during Reuse; not proof of a direct path"
            fi
        fi
    fi
    probe_output="$(mktemp "${TMPDIR:-/tmp}/cfip-reuse-outcome.XXXXXX")" || { rm -f "$current"; return 1; }
    local probe_rc=0 reuse_path_rc=0
    cfip_post_apply_probe "$current" "$CFIP_TARGET_DOMAINS" "$CFIP_REUSE_VALIDATION_TIMEOUT" "$probe_output" || probe_rc=$?
    # Re-check after the network operation, before interpreting either a
    # transport failure or a quality regression as ordinary candidate quality.
    if ! cfip_reuse_final_path_check "$reuse_dp_required"; then
        rm -f "$current" "$probe_output"; return 1
    fi
    if declare -F cfip_probe_records_path_blocked >/dev/null 2>&1; then
        cfip_probe_records_path_blocked "$probe_output" 2>/dev/null || reuse_path_rc=$?
    else
        reuse_path_rc=2
    fi
    case "$reuse_path_rc" in
        0)
            CFIP_REUSE_FALLBACK_REASON=measurement_path_intervention
            CFIP_MEASUREMENT_PATH_BLOCKED=true
            cfip_reuse_record_decision FULL_OPTIMIZE false "$CFIP_REUSE_FALLBACK_REASON"
            cfip_log "reuse validation suppressed: measurement path intervention; no reuse success or feedback was recorded"
            rm -f "$current" "$probe_output"; return 1
            ;;
        1) ;;
        2|*)
            CFIP_REUSE_FALLBACK_REASON=probe_evidence_invalid
            CFIP_MEASUREMENT_EVIDENCE_INVALID=true
            cfip_reuse_record_decision FULL_OPTIMIZE false "$CFIP_REUSE_FALLBACK_REASON"
            cfip_log "reuse validation suppressed: probe evidence is missing, invalid or unreadable (path_rc=$reuse_path_rc)"
            rm -f "$current" "$probe_output"; return 1
            ;;
    esac
    if cfip_probe_records_executor_failed "$probe_output"; then
        # Unsupported adapter / missing helper / HTTP2-less executor describes
        # the environment, not candidate quality: abort the round, keep the
        # previous result and Hosts, and never write validation_failure.
        local executor_reason
        executor_reason="$(cfip_report_cli reuse-executor-reason "$probe_output" 2>/dev/null || printf 'measurement_executor_failed')"
        CFIP_REUSE_FALLBACK_REASON="$executor_reason"
        CFIP_GENERIC_ROUND_ERROR_REASON="$executor_reason"
        cfip_reuse_record_decision FULL_OPTIMIZE false "$executor_reason"
        cfip_reuse_write_event reuse-unsupported "$executor_reason"
        cfip_log "reuse validation stopped: validation targets unsupported in current execution conditions (${executor_reason}); previous results and Hosts were preserved"
        rm -f "$current" "$probe_output"; return 1
    fi
    if ((probe_rc != 0)); then
        CFIP_REUSE_FALLBACK_REASON=current_validation_failed
        cfip_reuse_record_decision FULL_OPTIMIZE false "$CFIP_REUSE_FALLBACK_REASON"
        cfip_reuse_write_event reuse-failure "$CFIP_REUSE_FALLBACK_REASON"
        declare -F cfip_operational_record_event >/dev/null 2>&1 && cfip_operational_record_event reuse-failure "$CFIP_REUSE_FALLBACK_REASON" validation_failure
        rm -f "$current" "$probe_output"; return 1
    fi
    if ! CFIP_REUSE_LOSS_LIMIT="$CFIP_REUSE_LOSS_LIMIT" CFIP_REUSE_TTFB_LIMIT="$CFIP_REUSE_TTFB_LIMIT" CFIP_REUSE_TOTAL_LIMIT="$CFIP_REUSE_TOTAL_LIMIT" \
      cfip_report_cli reuse-quality-ok "$probe_output" >/dev/null 2>&1; then
        CFIP_REUSE_FALLBACK_REASON=current_quality_regression
        cfip_reuse_record_decision FULL_OPTIMIZE false "$CFIP_REUSE_FALLBACK_REASON"
        cfip_reuse_write_event reuse-failure "$CFIP_REUSE_FALLBACK_REASON"
        declare -F cfip_operational_record_event >/dev/null 2>&1 && cfip_operational_record_event reuse-failure "$CFIP_REUSE_FALLBACK_REASON" validation_failure
        rm -f "$current" "$probe_output"; return 1
    fi
    saved_probes="$(cfip_report_cli reuse-saved-probes "$probe_output" 2>/dev/null || printf 0)"; saved_runtime="$(( $(date +%s)-start ))"
    cfip_reuse_record_decision REUSE_CURRENT false "validated_current_ip"
    cp "$probe_output" "$CFIP_OUTCOME_FILE"
    cfip_reuse_write_event reuse-success validated_current_ip "$saved_probes" "$saved_runtime"
    rm -f "$current" "$probe_output"
    CFIP_MEASUREMENT_DEADLINE=0
    return 0
}
