#!/usr/bin/env bash
# Deterministic long-running operational guardrails.  This module may lower
# effective modes, shorten reuse, or force audits; it never grants a mode that
# its qualification gate did not already authorize.
#
# JSON reads, merging, rolling statistics, classification and atomic writes are
# performed by cfip-report.uc in one ucode process per operation.

CFIP_OPERATIONAL_STATE_FILE="${CFIP_OPERATIONAL_STATE_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/operational-health.json}"
CFIP_OPERATIONAL_HISTORY_FILE="${CFIP_OPERATIONAL_HISTORY_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/operational-history.json}"
CFIP_OPERATIONAL_HISTORY_LIMIT=100
CFIP_OPERATIONAL_ROLLING_WINDOW=20
CFIP_OPERATIONAL_MIN_SAMPLES=5
CFIP_OPERATIONAL_GUARDRAIL_APPLIED=false

# Collect the raw JSON inputs once so the ucode command can read, validate and
# derive everything in one process.  Existing shell hooks are kept as inputs
# for tests and optional modules (adaptive / Rill qualification providers).
cfip_operational_collect_inputs() {
    local dir="$1" metrics='{}' adaptive='{}' qualification='{}' decision='{}' transaction='{}' audit='{}' meta='{}' reuse_decision='{}'
    mkdir -p "$dir" || return 1
    if [[ -s "${CFIP_PROBE_METRICS_FILE:-}" ]]; then metrics="$(cat "$CFIP_PROBE_METRICS_FILE" 2>/dev/null || printf '{}')"; fi
    if declare -F cfip_adaptive_state_json >/dev/null 2>&1; then adaptive="$(cfip_adaptive_state_json 2>/dev/null || printf '{}')"; fi
    if declare -F cfip_rill_qualification_json >/dev/null 2>&1; then qualification="$(cfip_rill_qualification_json 2>/dev/null || printf '{}')"; fi
    if [[ -s "${CFIP_DECISION_FILE:-}" ]]; then decision="$(cat "$CFIP_DECISION_FILE" 2>/dev/null || printf '{}')"; fi
    if [[ -s "${CFIP_TXN_RESULT_FILE:-}" ]]; then transaction="$(cat "$CFIP_TXN_RESULT_FILE" 2>/dev/null || printf '{}')"; fi
    if [[ -s "${CFIP_ADAPTIVE_AUDIT_FILE:-}" ]]; then audit="$(cat "$CFIP_ADAPTIVE_AUDIT_FILE" 2>/dev/null || printf '{}')"; fi
    if [[ -s "${CFIP_RILL_STATE_META_FILE:-}" ]]; then meta="$(cat "$CFIP_RILL_STATE_META_FILE" 2>/dev/null || printf '{}')"; fi
    if [[ -s "${CFIP_REUSE_DECISION_FILE:-}" ]]; then reuse_decision="$(cat "$CFIP_REUSE_DECISION_FILE" 2>/dev/null || printf '{}')"; fi
    printf '%s\n' "$metrics" >"$dir/metrics.json" || return 1
    printf '%s\n' "$adaptive" >"$dir/adaptive.json" || return 1
    printf '%s\n' "$qualification" >"$dir/qualification.json" || return 1
    printf '%s\n' "$decision" >"$dir/decision.json" || return 1
    printf '%s\n' "$transaction" >"$dir/transaction.json" || return 1
    printf '%s\n' "$audit" >"$dir/audit.json" || return 1
    printf '%s\n' "$meta" >"$dir/meta.json" || return 1
    printf '%s\n' "$reuse_decision" >"$dir/reuse_decision.json" || return 1
}

cfip_operational_history_json() {
    cfip_report_cli operational-history
}

cfip_operational_upsert_record() {
    printf '%s\n' "$1" | cfip_report_cli operational-upsert
}

cfip_operational_rollup_json() {
    if [[ $# -gt 0 && -n "${1:-}" ]]; then
        printf '%s' "$1" | CFIP_OP_ROLLUP_STDIN=true cfip_report_cli operational-rollup
    else
        cfip_report_cli operational-rollup
    fi
}

cfip_operational_record_item() {
    local completed="${1:-true}" result="${2:-}" reuse_result="${3:-}" dir rc
    dir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-operational.XXXXXX")" || return 1
    cfip_operational_collect_inputs "$dir" || { rm -rf "$dir"; return 1; }
    CFIP_REPORT_INPUT_DIR="$dir" CFIP_OP_COMPLETED="$completed" CFIP_OP_RESULT="$result" CFIP_OP_REUSE_RESULT="$reuse_result" \
        cfip_report_cli operational-record-item
    rc=$?
    rm -rf "$dir"
    return "$rc"
}

cfip_operational_record_event() {
    local event="${1:-}" result="${2:-}" reuse_result="${3:-}" dir rc
    [[ -n "${CFIP_RUN_ID:-}" ]] || return 0
    dir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-operational.XXXXXX")" || return 1
    cfip_operational_collect_inputs "$dir" || { rm -rf "$dir"; return 1; }
    CFIP_REPORT_INPUT_DIR="$dir" CFIP_OP_EVENT="$event" CFIP_OP_RESULT="$result" CFIP_OP_REUSE_RESULT="$reuse_result" \
        cfip_report_cli operational-record-event
    rc=$?
    rm -rf "$dir"
    return "$rc"
}

cfip_operational_record_run() {
    local result="${CFIP_LAST_RESULT:-}" event="${1:-completed-run}" reason dir rc
    reason="${2:-$result}"
    dir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-operational.XXXXXX")" || return 1
    cfip_operational_collect_inputs "$dir" || { rm -rf "$dir"; return 1; }
    CFIP_REPORT_INPUT_DIR="$dir" CFIP_OP_EVENT="$event" CFIP_OP_REASON="$reason" \
        cfip_report_cli operational-record-run
    rc=$?
    rm -rf "$dir"
    return "$rc"
}

cfip_operational_default_json() {
    cfip_report_cli operational-default
}

cfip_operational_classify() {
    local rolling="$1" reasons="$2"
    printf '{"rolling":%s,"reasons":%s}\n' "$rolling" "$reasons" | cfip_report_cli operational-classify
}

cfip_operational_state_json() {
    cfip_report_cli operational-state
}

cfip_operational_reason_codes() {
    local event="${1:-}" dir rc
    dir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-operational.XXXXXX")" || return 1
    cfip_operational_collect_inputs "$dir" || { rm -rf "$dir"; return 1; }
    CFIP_REPORT_INPUT_DIR="$dir" CFIP_OP_EVENT="$event" cfip_report_cli operational-reason-codes
    rc=$?
    rm -rf "$dir"
    return "$rc"
}

cfip_operational_apply_guardrails() {
    local state
    state="$(cfip_report_cli operational-state-name 2>/dev/null || printf healthy)"
    CFIP_OPERATIONAL_GUARDRAIL_APPLIED=false
    case "$state" in
        warning)
            if (( ${CFIP_ADAPTIVE_AUDIT_INTERVAL:-20} > 10 )); then CFIP_ADAPTIVE_AUDIT_INTERVAL=10; fi
            CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL=3600
            CFIP_OPERATIONAL_GUARDRAIL_APPLIED=true
            ;;
        degraded)
            CFIP_ADAPTIVE_MEASUREMENT_MODE=shadow
            CFIP_ADAPTIVE_AUDIT_INTERVAL=1
            CFIP_RILL_MODE=shadow
            CFIP_REUSE_ENABLED=false
            CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL=300
            CFIP_OPERATIONAL_GUARDRAIL_APPLIED=true
            ;;
    esac
}

cfip_operational_update() {
    local event="${1:-run}" reason="${2:-}" dir rc
    dir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-operational.XXXXXX")" || return 1
    cfip_operational_collect_inputs "$dir" || { rm -rf "$dir"; return 1; }
    CFIP_REPORT_INPUT_DIR="$dir" CFIP_OP_EVENT="$event" CFIP_OP_REASON="$reason" \
        cfip_report_cli operational-update
    rc=$?
    rm -rf "$dir"
    return "$rc"
}

cfip_operational_why_run() {
    local policy_id=''
    if [[ "${CFIP_ADAPTIVE_EFFECTIVE_MODE:-off}" == guarded ]]; then
        policy_id="$(cfip_context_policy_id 2>/dev/null || printf conservative-default)"
    fi
    CFIP_CONTEXT_POLICY_ID="$policy_id" cfip_report_cli operational-why
}
