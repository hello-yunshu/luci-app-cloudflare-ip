#!/usr/bin/env bash
# CFST process boundary: one task, one input, one invocation.

# ucode backend resolution (kept private to this file; mirrors common.sh).
cfip_cfst_lib_dir() {
    printf '%s' "${CFIP_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)}"
}
cfip_cfst_self_dir() {
    cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd
}
cfip_cfst_cli_path() {
    local lib self
    lib="$(cfip_cfst_lib_dir)"; self="$(cfip_cfst_self_dir)"
    if [ -f "$lib/cfip-cfst-cli.uc" ]; then printf '%s' "$lib/cfip-cfst-cli.uc"
    else printf '%s' "$self/cfip-cfst-cli.uc"; fi
}
cfip_cfst_export_env() {
    if declare -F cfip_export_cfip_env >/dev/null 2>&1; then cfip_export_cfip_env; fi
}
cfip_cfst_cli() {
    local bin
    bin="${CFIP_UCODE_BIN:-$(command -v ucode 2>/dev/null || true)}"
    [[ -n "$bin" && -x "$bin" ]] || bin=/usr/bin/ucode
    [[ -x "$bin" ]] || { echo 'ucode is required for CFI JSON operations' >&2; return 1; }
    cfip_cfst_export_env
    "$bin" "$(cfip_cfst_cli_path)" "$@"
}

cfip_cfst_version() {
    local binary="${1:-${CFIP_WORK_DIR:-/usr/bin}/cfst/cfst}" version_file output version
    version_file="${binary}_version.txt"
    if [[ -s "$version_file" ]]; then
        version="$(head -n 1 "$version_file" | tr -d '\r')"
        [[ "$version" =~ ^v?[0-9]+([.][0-9]+)+([.-][A-Za-z0-9._-]+)?$ ]] && { printf '%s' "$version"; return 0; }
    fi
    [[ -x "$binary" ]] || return 1
    output="$(cfip_run_with_timeout 3 "$binary" --version 2>&1 || true)"
    version="$(printf '%s\n' "$output" | grep -Eo 'v?[0-9]+([.][0-9]+)+' | head -n 1 || true)"
    [[ -n "$version" ]] || return 1
    printf '%s' "$version"
}

cfip_cfst_invocation_record() {
    CFIP_CFST_INVOCATION_COUNT=$(( ${CFIP_CFST_INVOCATION_COUNT:-0} + 1 ))
}

# The legacy cfst_* fields describe the standard download at
# $CFIP_WORK_DIR/cfst/cfst. Mark mode has a separately packaged, version-pinned
# binary and must never inherit that version or download state.
cfip_cfst_executor_json() {
    local mode="${1:-${CFIP_DP_MODE:-native}}" kind path binary required version='' installed=false compatible=false
    if [[ "$mode" == mark ]]; then
        kind=cfst-mark; path=mark; required=v2.3.5-cfi-mark
        binary="${CFIP_MARK_CFST_BIN:-${CFIP_LIB_DIR:-/usr/libexec/cf-ip}/cfst-mark}"
    else
        kind=standard; path=standard; required=''
        binary="${CFIP_WORK_DIR:-/usr/bin}/cfst/cfst"
    fi
    if [[ -x "$binary" ]]; then
        installed=true
        version="$(cfip_cfst_version "$binary" 2>/dev/null || true)"
        if [[ "$mode" != mark || "$version" == "$required" ]]; then compatible=true; fi
    fi
    cfip_cfst_cli executor "$kind" "$path" "$binary" "$version" "$required" "$installed" "$compatible"
}

cfip_cfst_run_record_json() {
    [[ -n "${CFIP_CFST_LAST_RUN_JSON:-}" ]] || { printf 'null'; return 0; }
    printf '%s' "$CFIP_CFST_LAST_RUN_JSON" | cfip_cfst_cli last-run
}

cfip_cfst_record_run() {
    local rc="$1" reason="$2" partial_csv="${3:-false}" candidate_count="${4:-0}" executor
    executor="$(cfip_cfst_executor_json "${CFIP_DP_MODE:-native}" 2>/dev/null || printf 'null')"
    [[ "$partial_csv" == true ]] || partial_csv=false
    CFIP_CFST_LAST_RC="$rc"
    CFIP_CFST_LAST_REASON_CODE="$reason"
    CFIP_CFST_LAST_RUN_JSON="$(cfip_cfst_cli record "$rc" "$reason" "$partial_csv" "$candidate_count" "$executor")"
}

cfip_cfst_failure_reason_code() {
    local rc="${1:-}"
    if [[ -n "${CFIP_CFST_LAST_REASON_CODE:-}" && "${CFIP_CFST_LAST_RC:-}" == "$rc" ]]; then
        printf '%s' "$CFIP_CFST_LAST_REASON_CODE"; return 0
    fi
    case "$rc" in
        124) printf '%s' measurement_timeout ;;
        125) printf '%s' executor_preflight_failed ;;
        126) printf '%s' executor_permission_denied ;;
        127) printf '%s' executor_missing ;;
        1) printf '%s' cfst_not_runnable_or_input_empty ;;
        3) printf '%s' output_parse_failed ;;
        2) printf '%s' no_valid_candidates ;;
        *) printf '%s' cfst_process_failed ;;
    esac
}

# Translate run_cfst exit codes into the operator-facing failure reason.
# Keep the historical "no valid ... candidates" wording for rc=2 so existing
# UI/docs greps stay valid, but never mask a more specific cause behind it.
cfip_cfst_failure_message() {
    local rc="${1:-}" code
    code="$(cfip_cfst_failure_reason_code "$rc")"
    case "$code" in
        measurement_timeout) printf '%s' "measurement timeout during CloudflareSpeedTest" ;;
        partial_csv_rejected) printf '%s' "CloudflareSpeedTest failed (rc=$rc); partial CSV output was not accepted" ;;
        executor_permission_or_mark_failure) printf '%s' "CloudflareSpeedTest failed to configure execution permissions or SO_MARK; partial CSV output was not accepted" ;;
        executor_permission_denied) printf '%s' "CloudflareSpeedTest executor is not executable (permission denied)" ;;
        executor_missing) printf '%s' "CloudflareSpeedTest executor or its runtime loader is missing" ;;
        executor_preflight_failed)
            if [[ "${CFIP_DP_MODE:-}" == mark ]]; then
                printf '%s' "cfst-mark failed executor/SO_MARK preflight; refusing to fall back to standard CFST"
            else
                printf '%s' "CloudflareSpeedTest executor preflight or identity activation failed"
            fi ;;
        cfst_not_runnable_or_input_empty) printf '%s' "CloudflareSpeedTest is not runnable: the binary is missing or the candidate input is empty" ;;
        output_parse_failed) printf '%s' "CloudflareSpeedTest output could not be parsed into candidate observations" ;;
        no_valid_candidates) printf '%s' "no valid CloudflareSpeedTest candidates (no candidate IP passed the latency filter)" ;;
        *) printf '%s' "CloudflareSpeedTest failed (rc=$rc)" ;;
    esac
}
