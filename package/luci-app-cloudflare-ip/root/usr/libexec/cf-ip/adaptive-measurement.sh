#!/usr/bin/env bash
# Native adaptive measurement. It schedules probes only and never creates a
# Runtime/Rill learner or partition.
# shellcheck shell=bash

CFIP_ADAPTIVE_SCHEDULER_VERSION="${CFIP_ADAPTIVE_SCHEDULER_VERSION:-3}"
CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION="${CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION:-1}"
CFIP_ADAPTIVE_STATE_FILE="$CFIP_STATUS_DIR/adaptive-measurement-state.json"
CFIP_ADAPTIVE_EVIDENCE_FILE="$CFIP_STATUS_DIR/adaptive-measurement-evidence.json"
CFIP_ADAPTIVE_EVIDENCE_LIMIT="${CFIP_ADAPTIVE_EVIDENCE_LIMIT:-100}"
CFIP_ADAPTIVE_EVIDENCE_MAX_BYTES="${CFIP_ADAPTIVE_EVIDENCE_MAX_BYTES:-524288}"
CFIP_ADAPTIVE_RUN_SEQUENCE=0
CFIP_ADAPTIVE_READONLY="${CFIP_ADAPTIVE_READONLY:-false}"

# Locate the ucode runtime for the adaptive runtime module. The script must be
# sourceable standalone, so the library directory is derived from BASH_SOURCE.
cfip_adaptive_runtime_cli() {
    local bin lib_dir _v
    if [[ -n "${CFIP_UCODE_BIN:-}" && -x "${CFIP_UCODE_BIN}" ]]; then
        bin="${CFIP_UCODE_BIN}"
    elif bin="$(command -v ucode 2>/dev/null)" && [[ -n "$bin" && -x "$bin" ]]; then
        :
    elif [[ -x /usr/bin/ucode ]]; then
        bin=/usr/bin/ucode
    else
        echo 'ucode is required for CFI JSON state operations' >&2
        return 1
    fi
    lib_dir="${CFIP_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
    if declare -F cfip_export_cfip_env >/dev/null 2>&1; then cfip_export_cfip_env; fi
    "$bin" "$lib_dir/cfip-adaptive-runtime-cli.uc" "$@"
}

# Bind qualification to the workload and probe policy. Mode, cadence and
# qualification thresholds do not change the plan being evaluated.
cfip_adaptive_context_fingerprint() {
    local payload digest
    payload="$(cfip_adaptive_runtime_cli fingerprint-payload)" || return 1
    digest="$(printf '%s' "$payload" | sha256sum)" || return 1
    digest="${digest%% *}"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s' "$digest"
}

# Rotate the skipped slots between blocks to cover different times of day.
cfip_adaptive_next_audit() {
    local count="$1" interval="${CFIP_ADAPTIVE_AUDIT_INTERVAL:-20}" quota="${CFIP_ADAPTIVE_AUDITS_PER_INTERVAL:-1}"
    local step index slot
    ((quota > interval)) && quota="$interval"
    if ((quota == 1)); then printf '%s' "$((interval-count%interval))"; return; fi
    for ((step=1; step<=2*interval; step++)); do
        index=$((count+step-1))
        slot=$(((index%interval+index/interval)%interval))
        if (( (slot+1)*quota/interval > slot*quota/interval )); then
            printf '%s' "$step"; return
        fi
    done
    return 1
}

cfip_adaptive_default_state_json() {
    cfip_adaptive_runtime_cli default-state
}

cfip_adaptive_state_json() {
    if [[ -s "$CFIP_ADAPTIVE_STATE_FILE" ]] && cfip_adaptive_runtime_cli validate-state "$CFIP_ADAPTIVE_STATE_FILE" >/dev/null 2>&1; then
        cat "$CFIP_ADAPTIVE_STATE_FILE"
    else
        cfip_adaptive_default_state_json
    fi
}

cfip_adaptive_evidence_json() {
    local bytes=0
    [[ -e "$CFIP_ADAPTIVE_EVIDENCE_FILE" ]] && bytes="$(wc -c <"$CFIP_ADAPTIVE_EVIDENCE_FILE" 2>/dev/null || printf 0)"
    if [[ -s "$CFIP_ADAPTIVE_EVIDENCE_FILE" ]] && ((bytes <= CFIP_ADAPTIVE_EVIDENCE_MAX_BYTES)) && \
       cfip_adaptive_runtime_cli validate-evidence "$CFIP_ADAPTIVE_EVIDENCE_FILE" >/dev/null 2>&1; then
        cat "$CFIP_ADAPTIVE_EVIDENCE_FILE"
    else
        [[ "${CFIP_ADAPTIVE_READONLY:-false}" == true ]] || {
            [[ -s "$CFIP_ADAPTIVE_EVIDENCE_FILE" ]] && mv "$CFIP_ADAPTIVE_EVIDENCE_FILE" "$CFIP_ADAPTIVE_EVIDENCE_FILE.quarantine.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
        }
        printf '[]\n'
    fi
}

cfip_adaptive_contract_json() {
    cfip_adaptive_runtime_cli contract
}

# Add the declared history/source names before the scheduler sees a candidate.
# Probe outcomes are deliberately not read here; the scheduler is pre-probe.
cfip_adaptive_enrich_preprobe() {
    local input="$1" output="$2" history='{}' prefix_history='{}' colo_history='{}' now
    [[ -s "$input" ]] || { printf '[]\n' | cfip_atomic_write "$output"; return 0; }
    declare -F cfip_rill_history_json >/dev/null 2>&1 && history="$(cfip_rill_history_json)"
    declare -F cfip_rill_prefix_history_json >/dev/null 2>&1 && prefix_history="$(cfip_rill_prefix_history_json)"
    declare -F cfip_rill_colo_history_json >/dev/null 2>&1 && colo_history="$(cfip_rill_colo_history_json)"
    now="$(date +%s)"
    cfip_adaptive_runtime_cli enrich "$input" "$history" "$prefix_history" "$colo_history" "$now" \
        | cfip_atomic_write "$output"
}

cfip_adaptive_orders_json() {
    local input="$1"
    [[ -s "$input" ]] || return 1
    cfip_adaptive_runtime_cli orders "$input"
}

cfip_adaptive_write_plan() {
    local input="$1" output="$2" plan
    plan="$(cfip_adaptive_runtime_cli build-plan "$input")" || return 1
    if [[ "$(printf '%s' "$plan" | cfip_adaptive_runtime_cli get success true)" != true ]]; then
        printf '%s\n' "$plan" | cfip_atomic_write "$output"
        return 1
    fi
    printf '%s\n' "$plan" | cfip_atomic_write "$output"
}

# Read the same bounded, fresh sample for qualification, execution and status.
cfip_adaptive_window() {
    CFIP_ADAPTIVE_CONTEXT_FINGERPRINT="$1" cfip_adaptive_runtime_cli window
}

cfip_adaptive_assessment() {
    cfip_adaptive_runtime_cli assessment
}

cfip_adaptive_qualification_is_usable() {
    local state fresh now max context qual
    state="$(cfip_adaptive_state_json)"
    qual="$(printf '%s' "$state" | cfip_adaptive_runtime_cli get qualificationState insufficient)"
    [[ "$qual" == qualified ]] || return 1
    fresh="$(printf '%s' "$state" | cfip_adaptive_runtime_cli get freshAt 0)"
    now="${CFIP_ADAPTIVE_NOW:-$(date +%s)}"; max="${CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS:-604800}"
    [[ "$fresh" =~ ^[0-9]+$ && "$max" =~ ^[1-9][0-9]*$ ]] || return 1; ((fresh <= now && now-fresh <= max)) || return 1
    context="${CFIP_ADAPTIVE_CONTEXT_FINGERPRINT:-}"
    [[ -n "$context" && "$context" == "$(printf '%s' "$state" | cfip_adaptive_runtime_cli get contextFingerprint '')" ]] || return 1
    [[ "$(printf '%s' "$state" | cfip_adaptive_runtime_cli get schedulerVersion 0)" == "$CFIP_ADAPTIVE_SCHEDULER_VERSION" && \
       "$(printf '%s' "$state" | cfip_adaptive_runtime_cli get featureContractVersion 0)" == "$CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION" ]] || return 1
    cfip_adaptive_evidence_json | cfip_adaptive_window "$context" | cfip_adaptive_assessment |
        cfip_adaptive_runtime_cli get qualificationState "" | grep -qx qualified
}

cfip_adaptive_effective_mode() {
    [[ "${CFIP_ADAPTIVE_MEASUREMENT_ENABLED:-false}" == true && "${CFIP_ADAPTIVE_MEASUREMENT_MODE:-off}" != off ]] || { printf off; return; }
    if [[ "$CFIP_ADAPTIVE_MEASUREMENT_MODE" == guarded ]]; then
        if cfip_adaptive_qualification_is_usable; then printf guarded; return; fi
        local state fresh now max qual
        state="$(cfip_adaptive_state_json)"; fresh="$(printf '%s' "$state" | cfip_adaptive_runtime_cli get freshAt 0)"
        now="${CFIP_ADAPTIVE_NOW:-$(date +%s)}"; max="${CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS:-604800}"
        qual="$(printf '%s' "$state" | cfip_adaptive_runtime_cli get qualificationState '')"
        if [[ "$qual" == qualified && "$fresh" =~ ^[0-9]+$ && "$max" =~ ^[1-9][0-9]*$ ]] && ((now-fresh > max)); then
            [[ "${CFIP_ADAPTIVE_READONLY:-false}" == true ]] || \
                printf '%s' "$state" | cfip_adaptive_runtime_cli stale-patch "$now" | cfip_atomic_write "$CFIP_ADAPTIVE_STATE_FILE" object
        fi
    fi
    printf shadow
}

# The plan contains only pre-probe features. Join its IPs back to the
# authoritative input so CFST loss, throughput and provenance survive.
cfip_adaptive_probe_rows() {
    cfip_adaptive_runtime_cli probe-rows "$2" <"$1"
}

cfip_adaptive_prepare_probe_input() {
    local input="$1" output="$2" plan="$3" enriched merged effective protected="${CFIP_PROTECTED_CANDIDATES_JSON:-[]}"
    effective="$(cfip_adaptive_effective_mode)"; CFIP_ADAPTIVE_EFFECTIVE_MODE="$effective"
    [[ "$protected" =~ ^\[.*\]$ ]] || protected='[]'
    merged="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-merged.XXXXXX")" || return 1
    enriched="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-merged.XXXXXX")" || { rm -f "$merged"; return 1; }
    if (( $(printf '%s' "$protected" | cfip_adaptive_runtime_cli length) > 0 )); then
        if ! printf '%s' "$input" | cfip_adaptive_runtime_cli merge-protected "$protected" >"$merged" 2>/dev/null; then
            rm -f "$merged" "$enriched"; return 1
        fi
    elif ! cp "$input" "$merged"; then
        rm -f "$merged" "$enriched"; return 1
    fi
    if ! cfip_adaptive_enrich_preprobe "$merged" "$enriched"; then rm -f "$merged" "$enriched"; return 1; fi
    if ! cfip_adaptive_write_plan "$enriched" "$plan"; then rm -f "$merged" "$enriched"; return 1; fi
    rm -f "$enriched"
    if [[ "$effective" != guarded ]]; then cfip_atomic_write "$output" array <"$merged"; local rc=$?; rm -f "$merged"; return "$rc"; fi
    local rows
    rows="$(cfip_adaptive_probe_rows "$merged" "$plan")" || { rm -f "$merged"; return 1; }
    printf '%s' "$rows" | cfip_adaptive_runtime_cli get selected null | cfip_atomic_write "$output"
    rm -f "$merged"
}

cfip_adaptive_note_run() {
    local state count due now context last_context
    state="$(cfip_adaptive_state_json)"; count="$(printf '%s' "$state" | cfip_adaptive_runtime_cli get runCount 0)"
    now="${CFIP_ADAPTIVE_NOW:-$(date +%s)}"; context="${CFIP_ADAPTIVE_CONTEXT_FINGERPRINT:-}"
    last_context="$(printf '%s' "$state" | cfip_adaptive_runtime_cli get lastContextFingerprint '')"
    [[ -n "${context//[[:space:]]/}" ]] || return 1
    if [[ "$last_context" != "$context" ]]; then count=0; state="$(cfip_adaptive_default_state_json)"; fi
    [[ "$count" =~ ^[0-9]+$ ]] || count=0
    due=false; [[ "$(cfip_adaptive_next_audit "$count")" == 1 ]] && due=true
    count=$((count+1)); CFIP_ADAPTIVE_RUN_SEQUENCE="$count"
    printf '%s' "$state" | cfip_adaptive_runtime_cli note-run "$count" "${CFIP_RUN_ID:-}" "$context" "$due" "$now" \
        | cfip_atomic_write "$CFIP_ADAPTIVE_STATE_FILE" object
    [[ "$due" == true ]]
}

cfip_adaptive_unique_json() {
    cfip_adaptive_runtime_cli unique
}

cfip_adaptive_make_audit_record() {
    local plan="$1" native="$2" full="$3" output="$4" probe_rc="${5:-0}"
    local candidate_count actual_count unique_count audit_complete audit_censored censor_reason
    local candidate_ips probed_ips metrics='{}'
    [[ -s "$plan" ]] || return 1
    if [[ -s "$full" ]] && ! cfip_adaptive_runtime_cli is-array <"$full" >/dev/null 2>&1; then probe_rc=1; fi
    candidate_count="$(cfip_adaptive_runtime_cli get candidateCount 0 <"$plan")"
    actual_count="$(cfip_adaptive_runtime_cli length <"$full" 2>/dev/null || printf 0)"
    candidate_ips="$(cfip_adaptive_runtime_cli candidate-ips "$plan")"
    probed_ips="$(cfip_adaptive_runtime_cli probed-ips <"$full" 2>/dev/null || printf '[]')"
    unique_count="$(printf '%s' "$probed_ips" | cfip_adaptive_runtime_cli length)"
    audit_complete=false; censor_reason=""
    [[ "$probe_rc" == 0 ]] || censor_reason="probe_infrastructure"
    [[ "$candidate_count" =~ ^[1-9][0-9]*$ && "$actual_count" == "$candidate_count" && "$unique_count" == "$candidate_count" && "$candidate_ips" == "$probed_ips" ]] || censor_reason="${censor_reason:-missing_or_duplicate_candidate_result}"
    if [[ -z "$censor_reason" ]] && ! cfip_adaptive_runtime_cli validate-full <"$full" >/dev/null 2>&1; then censor_reason="incomplete_probe_result"; fi
    [[ -z "$censor_reason" ]] && audit_complete=true; audit_censored=true; [[ "$audit_complete" == true ]] && audit_censored=false
    [[ -s "${CFIP_PROBE_METRICS_FILE:-}" ]] && metrics="$(<"$CFIP_PROBE_METRICS_FILE" 2>/dev/null || printf '{}')"
    cfip_adaptive_runtime_cli audit-record "$plan" "$full" "$native" "$metrics" "$censor_reason" "$audit_complete" "$audit_censored" \
        | cfip_atomic_write "$output"
}

cfip_adaptive_safe_count() {
    cfip_adaptive_runtime_cli safe-count
}

cfip_adaptive_update_runtime() {
    local reason="$1" selected="$2" expansion="$3" state
    state="$(cfip_adaptive_state_json)"
    printf '%s' "$state" | cfip_adaptive_runtime_cli runtime-patch "$reason" "$selected" "$expansion" \
        | cfip_atomic_write "$CFIP_ADAPTIVE_STATE_FILE" object
}

cfip_adaptive_record_run_metrics() {
    local plan="$1" probed="$2" output="${3:-${CFIP_PROBE_METRICS_FILE:-}}" current='{}' actual=0 full=0 planned=0 expansion=0 fallback=false
    [[ -n "$output" ]] || return 0
    [[ -s "$output" ]] && current="$(<"$output" 2>/dev/null || printf '{}')"
    [[ -s "$probed" ]] && actual="$(cfip_adaptive_runtime_cli probed-ips <"$probed" | cfip_adaptive_runtime_cli length)"
    [[ -s "${CFIP_INPUT_POOL_FILE:-}" ]] && full="$(cfip_adaptive_runtime_cli length <"$CFIP_INPUT_POOL_FILE" 2>/dev/null || printf 0)"
    [[ -s "$plan" ]] && planned="$(cfip_adaptive_runtime_cli get selectedK 0 <"$plan" 2>/dev/null || printf 0)"
    expansion="$(printf '%s' "$current" | cfip_adaptive_runtime_cli get expansionCount 0)"
    fallback="$(printf '%s' "$current" | cfip_adaptive_runtime_cli get adaptiveFallback false)"
    cfip_adaptive_runtime_cli metrics-record "$plan" "$probed" "$current" "$actual" "$full" "$planned" "$expansion" "$fallback" \
        | cfip_atomic_write "$output"
}

cfip_adaptive_patch_final_selection() {
    local audit="$1" selected="$2" decision="$3" applied="${4:-false}" selected_json='[]' mode='native' authority='native'
    [[ -s "$audit" && -s "$selected" ]] || return 1
    selected_json="$(cfip_adaptive_runtime_cli unique <"$selected" 2>/dev/null || printf '[]')"
    if [[ -s "$decision" ]]; then
        mode="$(cfip_adaptive_runtime_cli get effectiveMode native <"$decision" 2>/dev/null || printf native)"
        [[ "$mode" == assisted ]] && authority=rill
    fi
    printf '%s' "$(cat "$audit")" | cfip_adaptive_runtime_cli patch-final "$selected_json" "$applied" "$mode" "$authority" \
        | cfip_atomic_write "$audit"
}

cfip_adaptive_probe() {
    local input="$1" output="$2" domains="$3" timeout="$4" required="$5" batch_size="$6" max_count="$7" plan="$8" metrics="$9" effective="${10}"
    local selected remaining batch result merged probed='[]' selected_count=0 take fallback=false expansion_count=0
    if [[ "$effective" != guarded ]]; then
        cfip_probe_candidates_batched "$input" "$output" "$domains" "$timeout" "$required" "$batch_size" "${CFIP_MAX_PROBE_COUNT:-$max_count}"
        return $?
    fi
    local rows
    if [[ -s "$plan" ]] && rows="$(cfip_adaptive_probe_rows "$input" "$plan")"; then
        selected="$(printf '%s' "$rows" | cfip_adaptive_runtime_cli get selected null)"
        remaining="$(printf '%s' "$rows" | cfip_adaptive_runtime_cli get remaining null)"
        result="$(mktemp /tmp/cfip-adaptive-probed.XXXXXX)" || return 1
        printf '%s\n' "$selected" | cfip_probe_candidates - "$result" "$domains" "$timeout" 2>/dev/null || fallback=true
        [[ "$fallback" == true ]] || probed="$(cfip_adaptive_unique_json <"$result")"
        rm -f "$result"; selected_count="$(printf '%s' "$probed" | cfip_adaptive_runtime_cli length)"
        while [[ "$fallback" == false ]] && (( $(printf '%s\n' "$probed" | cfip_adaptive_safe_count) < required )) && ((selected_count < max_count)); do
            (( $(printf '%s' "$remaining" | cfip_adaptive_runtime_cli length) > 0 )) || break
            take="$batch_size"; ((selected_count+take > max_count)) && take=$((max_count-selected_count)); ((take > 0)) || break
            batch="$(printf '%s' "$remaining" | cfip_adaptive_runtime_cli slice 0 "$take")"
            remaining="$(printf '%s' "$remaining" | cfip_adaptive_runtime_cli slice "$take" 1000000)"
            result="$(mktemp /tmp/cfip-adaptive-expand.XXXXXX)" || { fallback=true; break; }
            printf '%s\n' "$batch" | cfip_probe_candidates - "$result" "$domains" "$timeout" 2>/dev/null || fallback=true
            if [[ "$fallback" == false ]]; then
                if merged="$(printf '%s' "$probed" | cfip_adaptive_runtime_cli aggregate-concat "$result")"; then
                    probed="$(cfip_adaptive_unique_json <<<"$merged")" || fallback=true
                else
                    fallback=true
                fi
            fi
            rm -f "$result"; selected_count="$(printf '%s' "$probed" | cfip_adaptive_runtime_cli length)"; expansion_count=$((expansion_count+1))
        done
        (( $(printf '%s\n' "$probed" | cfip_adaptive_safe_count) >= required )) || fallback=true
    else
        fallback=true
    fi
    if [[ "$fallback" == true ]]; then
        cfip_probe_candidates_batched "$input" "$output" "$domains" "$timeout" "$required" "$batch_size" "$max_count" || return $?
        cfip_adaptive_update_runtime "unqualified_or_probe_error" 0 "$expansion_count"
        [[ -n "$metrics" ]] && cfip_adaptive_runtime_cli fallback-metrics "unqualified_or_probe_error" "$expansion_count" | cfip_atomic_write "$metrics"
        return 0
    fi
    printf '%s\n' "$probed" | cfip_atomic_write "$output"
    cfip_adaptive_update_runtime "" "$(cfip_adaptive_runtime_cli get selectedK 0 <"$plan")" "$expansion_count"
    [[ -n "$metrics" ]] && cfip_adaptive_runtime_cli probe-metrics "$(cfip_adaptive_runtime_cli get selectedK 0 <"$plan")" "$selected_count" "$expansion_count" false | cfip_atomic_write "$metrics"
}

cfip_adaptive_status_json() {
    local state evidence current assessment effective context context_policy='{}' next_due
    state="$(cfip_adaptive_state_json)"; evidence="$(cfip_adaptive_evidence_json)"
    context="${CFIP_ADAPTIVE_CONTEXT_FINGERPRINT:-}"
    if [[ -z "$context" || "$context" != "$(printf '%s' "$state" | cfip_adaptive_runtime_cli get lastContextFingerprint '')" ]]; then
        state="$(cfip_adaptive_default_state_json)"
    fi
    current="$(cfip_adaptive_window "$context" <<<"$evidence")" || return 1
    effective="$(CFIP_ADAPTIVE_CONTEXT_FINGERPRINT="$context" CFIP_ADAPTIVE_READONLY=true cfip_adaptive_effective_mode)"
    assessment="$(cfip_adaptive_assessment <<<"$current")" || return 1
    declare -F cfip_context_policy_json >/dev/null 2>&1 && context_policy="$(cfip_context_policy_json 2>/dev/null || printf '{}')"
    cfip_adaptive_runtime_cli status <(printf '%s' "$state") <(printf '%s' "$evidence") "$effective" "$context_policy"
}

cfip_adaptive_write_evidence() {
    local input="$1" max_bytes="$CFIP_ADAPTIVE_EVIDENCE_MAX_BYTES" tmp next bytes count
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-evidence.XXXXXX")" || return 1
    cat "$input" >"$tmp" || { rm -f "$tmp"; return 1; }
    while :; do
        bytes="$(wc -c <"$tmp" 2>/dev/null || printf 0)"; ((bytes <= max_bytes)) && break
        count="$(cfip_adaptive_runtime_cli length <"$tmp" 2>/dev/null || printf 0)"
        ((count > 1)) || { rm -f "$tmp"; return 1; }
        next="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-evidence-next.XXXXXX")" || { rm -f "$tmp"; return 1; }
        cfip_adaptive_runtime_cli drop-first <"$tmp" >"$next" || { rm -f "$tmp" "$next"; return 1; }; mv "$next" "$tmp"
    done
    cat "$tmp" | cfip_atomic_write "$CFIP_ADAPTIVE_EVIDENCE_FILE" array; local rc=$?; rm -f "$tmp"; return "$rc"
}

cfip_adaptive_record_audit() {
    local record="$1" current next persisted state context now assessment
    context="${CFIP_ADAPTIVE_CONTEXT_FINGERPRINT:-}"
    [[ -n "${context//[[:space:]]/}" ]] || return 1
    now="${CFIP_ADAPTIVE_NOW:-$(date +%s)}"
    local item
    item="$(cfip_adaptive_runtime_cli record-item <"$record")" || return 1
    current="$(cfip_adaptive_evidence_json)"
    # A retried finalization is idempotent and cannot refresh the original timestamp.
    if printf '%s' "$current" | cfip_adaptive_runtime_cli audit-has "$item" >/dev/null; then return 0; fi
    next="$(printf '%s' "$current" | cfip_adaptive_runtime_cli audit-append "$item" "$CFIP_ADAPTIVE_EVIDENCE_LIMIT")" || return 1
    printf '%s\n' "$next" >"${record}.next"; cfip_adaptive_write_evidence "${record}.next" || { rm -f "${record}.next"; return 1; }; rm -f "${record}.next"
    persisted="$(cfip_adaptive_evidence_json)"
    assessment="$(cfip_adaptive_window "$context" <<<"$persisted" | cfip_adaptive_assessment)" || return 1
    state="$(cfip_adaptive_state_json)"
    printf '%s' "$state" | cfip_adaptive_runtime_cli record-audit "$assessment" "$context" "$now" \
        | cfip_atomic_write "$CFIP_ADAPTIVE_STATE_FILE" object
}
