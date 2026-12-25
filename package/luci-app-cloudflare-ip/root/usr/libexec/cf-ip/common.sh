#!/usr/bin/env bash
# shellcheck shell=bash

CFIP_INIT_DIR="${CFIP_INIT_DIR:-/etc/init.d}"

# JSON/state heavy lifting runs in ucode; these helpers keep the shell side
# thin and allow tests to point at a locally built binary.
CFIP_LIB_DIR="${CFIP_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)}"
cfip_ucode_resolve() {
    local candidate="${CFIP_UCODE_BIN:-}"
    if [[ -n "$candidate" && -x "$candidate" ]]; then printf '%s' "$candidate"; return 0; fi
    candidate="$(command -v ucode 2>/dev/null || true)"
    if [[ -n "$candidate" && -x "$candidate" ]]; then printf '%s' "$candidate"; return 0; fi
    if [[ -x /usr/bin/ucode ]]; then printf '/usr/bin/ucode'; return 0; fi
    return 1
}
# Explicit scalar allowlist for ucode child processes. Never use `compgen -v`
# here: big JSON documents (nft ruleset snapshots, candidate lists, status
# analysis) must travel through stdin or temporary files, not the environment.
CFIP_ENV_EXPORT_ALLOWLIST=(
    CFIP_ENABLED CFIP_IP_COUNT CFIP_IP_TYPE CFIP_BYPASS_PROXY CFIP_SPEEDTEST_PROTOCOL CFIP_SPEEDTEST_CFCOLO
    CFIP_SPEEDTEST_DN CFIP_SPEEDTEST_DT CFIP_SPEEDTEST_TLL CFIP_SPEEDTEST_TL CFIP_SPEEDTEST_THREADS CFIP_SPEEDTEST_PING_COUNT
    CFIP_STARTUP_DELAY CFIP_WORK_DIR CFIP_CRON_INTERVAL CFIP_CRON_CUSTOM CFIP_CRON_EXPRESSION CFIP_CRON_NORMALIZED
    CFIP_CANDIDATE_BUDGET CFIP_PROBE_TOP_COUNT CFIP_PROBE_CONCURRENCY CFIP_PROBE_TIMEOUT CFIP_MEASUREMENT_TIMEOUT CFIP_RECOVERY_TIMEOUT
    CFIP_PROBE_BATCH_SIZE CFIP_MAX_PROBE_COUNT CFIP_EARLY_STOP_ENABLED CFIP_ADAPTIVE_MEASUREMENT_ENABLED CFIP_ADAPTIVE_MEASUREMENT_MODE CFIP_ADAPTIVE_TARGET_RATIO_PERCENT
    CFIP_ADAPTIVE_MIN_PROBE_COUNT CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT CFIP_ADAPTIVE_MIN_EVIDENCE CFIP_ADAPTIVE_EVIDENCE_WINDOW CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS CFIP_ADAPTIVE_AUDIT_INTERVAL
    CFIP_ADAPTIVE_AUDITS_PER_INTERVAL CFIP_ADAPTIVE_MAX_PROBE_COUNT CFIP_ADAPTIVE_EXPANSION_BATCH_SIZE CFIP_ADAPTIVE_SCHEDULER_VERSION CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION CFIP_ADAPTIVE_NOW
    CFIP_ADAPTIVE_CONTEXT_FINGERPRINT CFIP_ADAPTIVE_EFFECTIVE_MODE CFIP_ADAPTIVE_AUDIT_DUE CFIP_ADAPTIVE_RUN_SEQUENCE CFIP_ADAPTIVE_STATE_FILE CFIP_ADAPTIVE_PLAN_FILE
    CFIP_ADAPTIVE_EVIDENCE_FILE CFIP_ADAPTIVE_EVIDENCE_LIMIT CFIP_ADAPTIVE_PROBE_DURATION_MS CFIP_ADAPTIVE_SCHEDULER_DURATION_MS CFIP_BUILTIN_SOURCES CFIP_SOURCE_POLICY
    CFIP_SOURCE_POLICY_EFFECTIVE CFIP_GITHUB_MIRROR CFIP_DOWNLOAD_RETRIES CFIP_DOWNLOAD_RETRY_DELAY CFIP_VERBOSE CFIP_VALIDATION_DOMAINS
    CFIP_VALIDATION_TARGETS CFIP_TARGET_DOMAINS CFIP_TARGETS_FINGERPRINT CFIP_DNS_RESOLVER CFIP_VALIDATION_MODE CFIP_VALIDATION_TARGETS_FINGERPRINT
    CFIP_VALIDATION_CONTEXT_KEY CFIP_VT_MAX_TARGETS CFIP_PUBLISH_ENABLED CFIP_PUBLISH_BIND CFIP_PUBLISH_PORT CFIP_HOSTS_ENABLED
    CFIP_HOSTS_FILE CFIP_HOSTS_STATUS_FILE CFIP_HOSTS_RESULT_FILE CFIP_HOSTS_RESULT_MAX_AGE CFIP_HOSTS_MANAGED_ALIASES CFIP_RILL_ENABLED
    CFIP_RILL_MODE CFIP_RILL_RUNTIME CFIP_RILL_STATE CFIP_RILL_SAFE_TOP_K CFIP_RILL_MIN_FEEDBACK_SAMPLES CFIP_RILL_EVALUATION_MAX_AGE_SECONDS
    CFIP_RILL_EVALUATION_STALE_SECONDS CFIP_RILL_TRAINING_MAX_AGE_SECONDS CFIP_RILL_DELAYED_FEEDBACK_SECONDS CFIP_RILL_DELAYED_PROBE_TIMEOUT CFIP_RILL_HISTORY_FILE CFIP_RILL_PREFIX_HISTORY_FILE
    CFIP_RILL_COLO_HISTORY_FILE CFIP_RILL_EVIDENCE_FILE CFIP_RILL_QUALIFICATION_FILE CFIP_RILL_STATE_META_FILE CFIP_REUSE_ENABLED CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL
    CFIP_REUSE_VALIDATION_TIMEOUT CFIP_REUSE_LOSS_LIMIT CFIP_REUSE_TTFB_LIMIT CFIP_REUSE_TOTAL_LIMIT CFIP_REUSE_STATE_FILE CFIP_REUSE_DECISION_FILE
    CFIP_REUSE_ATTEMPTED CFIP_REUSE_FALLBACK_REASON CFIP_CONTEXT_POLICY_ID CFIP_STATUS_DIR CFIP_STATUS_FILE CFIP_RUNTIME_DIR
    CFIP_INIT_DIR CFIP_LIB_DIR CFIP_LOG_FILE CFIP_CRONTAB_FILE CFIP_LOG_MAX_BYTES CFIP_DP_MODE
    CFIP_DP_REASON CFIP_DP_PROVEN CFIP_DP_UID CFIP_DP_GID CFIP_DP_MARK CFIP_DP_MASK
    CFIP_DP_MARK_DETECTED CFIP_DP_FINGERPRINT CFIP_DP_CHECKED_AT CFIP_DP_EVIDENCE CFIP_DP_SCOPE_ID CFIP_DP_SCOPE_COMPLETE
    CFIP_DP_SCOPE_KNOWN CFIP_DP_IDENTITY_KIND CFIP_DP_IDENTITY_DETAIL CFIP_DP_AUTHORITY CFIP_DP_STATE_FILE CFIP_DP_NO_WRITE
    CFIP_DP_PROBE_PROTO CFIP_DP_PROBE_PORT CFIP_DP_NFT_JSON_FIXTURE CFIP_DP_TARGET_MODE CFIP_DP_TARGET_REASON CFIP_DP_TARGET_PROVEN
    CFIP_DP_TARGET_UID CFIP_DP_TARGET_GID CFIP_DP_TARGET_MARK CFIP_DP_TARGET_MASK CFIP_DP_TARGET_ROUTE CFIP_DP_TARGET_ROUTE_EVIDENCE
    CFIP_DP_ROUTE_MARK CFIP_DP_ROUTE_MARK_EXACT CFIP_MEASUREMENT_PATH_MODE CFIP_MEASUREMENT_PATH_REASON CFIP_MEASUREMENT_PATH_FINGERPRINT CFIP_MEASUREMENT_CANDIDATES_FILE
    CFIP_MEASUREMENT_SCOPE_COMPLETE CFIP_MEASUREMENT_POOL_COMPLETE CFIP_MEASUREMENT_TOTAL_COUNT CFIP_MEASUREMENT_SCOPE_TOTAL CFIP_MEASUREMENT_SCOPE_ID CFIP_MEASUREMENT_SCOPE_CHECKED
    CFIP_MEASUREMENT_SCOPE_CHECKED_AT CFIP_MEASUREMENT_DURATION_MS CFIP_MEASUREMENT_STARTED_MS CFIP_MEASUREMENT_STARTED_AT CFIP_MEASUREMENT_DEADLINE CFIP_PROBE_GUARD
    CFIP_MARK_ABI CFIP_MARK_CFST_BIN CFIP_MARK_CFST_VERSION CFIP_MARK_CURL_BIN CFIP_MARK_RUNTIME_DIR CFIP_MARK_KEY_DIR
    CFIP_MARK_AUTO_BIN CFIP_MARK_INFO_TTL CFIP_OPKG_CONF CFIP_OPKG_CONF_DIR CFIP_OPKG_KEYS_DIR CFIP_MIGRATION_STATE_FILE
    CFIP_MIG_REASON CFIP_MIG_LEGACY CFIP_MIG_BACKUP CFIP_MIG_CARRIED CFIP_MODE CFIP_RUN_ID
    CFIP_LAST_RESULT CFIP_RUN_HISTORY CFIP_REPORT_INPUT_DIR CFIP_QUARANTINE_STAMP CFIP_OPERATIONAL_FINAL_EVENT CFIP_OPERATIONAL_FINAL_REASON
    CFIP_OPERATIONAL_HISTORY_FILE CFIP_OPERATIONAL_STATE_FILE CFIP_OPERATIONAL_HISTORY_LIMIT CFIP_OPERATIONAL_MIN_SAMPLES CFIP_OPERATIONAL_ROLLING_WINDOW CFIP_OP_CANDIDATES_FILE
    CFIP_OP_COMPLETED CFIP_OP_EVENT CFIP_OP_REASON CFIP_OP_RESULT CFIP_OP_REUSE_RESULT CFIP_OP_ROLLUP_STDIN
    CFIP_OP_VALIDATION_PROBES CFIP_OP_VALIDATION_RUNTIME CFIP_MW_CACHEERROR CFIP_MW_ERROR CFIP_MW_FROMCACHE CFIP_MW_HASH
    CFIP_MW_ID CFIP_MW_INTERVAL CFIP_MW_LASTSUCCESS CFIP_MW_PARSED CFIP_MW_REJECTED CFIP_MW_STALE
    CFIP_MW_SUCCESS CFIP_SHELL_CONFIG_PRESENT CFIP_SHELL_ENABLED CFIP_SHELL_SCHEDULE CFIP_SHELL_LOAD_ERROR CFIP_SHELL_SCRIPT_VERSION
    CFIP_SHELL_PACKAGE_RELEASE CFIP_SHELL_WORK_DIR CFIP_SHELL_WORK_DIR_SAFE CFIP_SHELL_CFST_INSTALLED CFIP_SHELL_CFST_VERSION CFIP_SHELL_TAR_FOUND
    CFIP_SHELL_RILL_OVERRIDE_SET CFIP_SHELL_RILL_OVERRIDE_SAFE CFIP_SHELL_RILL_STATE_SAFE CFIP_SHELL_RILL_CHANNEL CFIP_SHELL_RESOLVER_OK CFIP_SHELL_RESOLVER_NORM
    CFIP_SHELL_CRON_VALID CFIP_SHELL_HOSTS_ENABLED CFIP_SHELL_HOSTS_ENABLED_KNOWN CFIP_SHELL_HOSTS_DNS_INTEGRATION CFIP_SHELL_HOSTS_DNS_DROPIN_PRESENT CFIP_SHELL_HOSTS_DNS_PROJECTION_PRESENT
    CFIP_SHELL_HOSTS_DNS_JAIL_READBACK CFIP_SHELL_HOSTS_DNS_RUNTIME_STATE CFIP_SHELL_MARK_PLATFORM_OK CFIP_SHELL_MARK_FORMAT CFIP_SHELL_MARK_ARCH CFIP_SHELL_MARK_RELEASE
    CFIP_SHELL_MARK_VERSION CFIP_SHELL_MARK_CURL_OK CFIP_SHELL_MARK_CFST_OK CFIP_SHELL_MARK_CFST_INSTALLED CFIP_SHELL_MARK_CFST_VERSION CFIP_SHELL_STD_CFST_INSTALLED
    CFIP_SHELL_STD_CFST_VERSION CFIP_WS_ACTIVE_RUN CFIP_WS_PHASE CFIP_WS_RESULT CFIP_WS_ERROR CFIP_WS_ENABLED
    CFIP_WS_SPEEDTEST_COMPLETED CFIP_WS_RUN_ID CFIP_WS_REQUEST_ID CFIP_WS_IP_TYPE CFIP_WS_PROTOCOL CFIP_WS_VERSION
    CFIP_WS_PACKAGE_VERSION CFIP_WS_CFST_VERSION CFIP_WS_REQUESTED CFIP_WS_BUDGET CFIP_WS_TARGET_DOMAINS CFIP_WS_SCHEMA_VERSION
    CFIP_WS_TAR_OK CFIP_WS_CFST_OK CFIP_WS_WHY CFIP_WS_RECOVERY_REMAINING CFIP_WS_RECOVERY_ACTIVE CFIP_WS_RECOVERY_ERROR
    CFIP_WS_UPDATED_AT CFIP_WS_COMPLETED_AT CFIP_WS_STDOUT CFIP_WS_REUSE_PRESENT CFIP_WS_VALIDATION_PRESENT CFIP_SOURCE_CACHE_DIR
    CFIP_SOURCE_RUNTIME_DIR CFIP_SOURCE_MAX_BYTES CFIP_SOURCE_CACHE_MAX_AGE_SECONDS CFIP_SOURCE_MAX_LINES CFIP_SOURCE_CONNECT_TIMEOUT CFIP_SOURCE_TOTAL_TIMEOUT
    CFIP_SOURCE_MAX_COUNT CFIP_SOURCE_MAX_VALID_PER_SOURCE CFIP_SOURCE_CACHE_TOTAL_MAX_BYTES CFIP_SOURCE_MIN_VALID_REMOTE CFIP_HISTORY_MAX_AGE_SECONDS
    CFIP_ADAPTIVE_EVIDENCE_MAX_BYTES CFIP_CANDIDATES_FILE CFIP_HISTORY_OPERATIONAL CFIP_HOSTS_RESULT_SCHEMA
    CFIP_INPUT_POOL_FILE CFIP_NATIVE_FILE CFIP_SCOPE_CLOCK_SKEW CFIP_SCOPE_FRESHNESS_TTL CFIP_SCOPE_MAX_COUNT
    CFIP_SELECTED_FILE CFIP_SHA256_TOOL CFIP_TXN_RESULT_FILE
)
CFIP_ENV_NEVER_EXPORT=(
    CFIP_DP_SNAPSHOT_JSON CFIP_DP_MARK_ANALYSIS_JSON CFIP_DP_FAMILIES_JSON
    CFIP_DP_SCOPE_JSON CFIP_DP_MARK_CANDIDATE_LINES CFIP_MEASUREMENT_CANDIDATE_IPS
    CFIP_ANCHOR_COLOS_JSON CFIP_PROTECTED_CANDIDATES_JSON CFIP_VALIDATION_TARGETS_JSON
    CFIP_TARGETS_JSON CFIP_VALIDATE_CANDIDATE_JSON CFIP_GENERIC_PROTECTED_JSON
    CFIP_CANDIDATES_JSON
)
# The allowlists are arrays, which Bash cannot carry through `export -f`.
# Export a scalar mirror so functions copied into a child shell (for example a
# lifecycle test or a minimal worker) still export the same CFIP_* contract.
CFIP_ENV_EXPORT_ALLOWLIST_CSV="${CFIP_ENV_EXPORT_ALLOWLIST[*]}"
CFIP_ENV_NEVER_EXPORT_CSV="${CFIP_ENV_NEVER_EXPORT[*]}"
export CFIP_ENV_EXPORT_ALLOWLIST_CSV CFIP_ENV_NEVER_EXPORT_CSV
cfip_export_cfip_env() {
    local name names=()
    if [[ "$(declare -p CFIP_ENV_NEVER_EXPORT 2>/dev/null)" == "declare -a"* ]]; then
        names=("${CFIP_ENV_NEVER_EXPORT[@]}")
    elif [[ -n "${CFIP_ENV_NEVER_EXPORT_CSV:-}" ]]; then
        read -r -a names <<<"$CFIP_ENV_NEVER_EXPORT_CSV"
    fi
    for name in "${names[@]}"; do
        if [[ -n "${!name+x}" ]]; then export -n "$name" 2>/dev/null || true; fi
    done
    names=()
    if [[ "$(declare -p CFIP_ENV_EXPORT_ALLOWLIST 2>/dev/null)" == "declare -a"* ]]; then
        names=("${CFIP_ENV_EXPORT_ALLOWLIST[@]}")
    elif [[ -n "${CFIP_ENV_EXPORT_ALLOWLIST_CSV:-}" ]]; then
        read -r -a names <<<"$CFIP_ENV_EXPORT_ALLOWLIST_CSV"
    fi
    if ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4))); then
        for name in "${names[@]}"; do
            [[ -n "${!name+x}" ]] || continue
            # Re-running `export` on a variable that already carries the export
            # attribute pins a temporary `NAME=value function` prefix assignment
            # for the caller after the function returns. Skip those variables.
            # `${!name@a}` inspects the attribute in-process; a command
            # substitution here forks once per allowlisted variable and made
            # path-check pay tens of thousands of forks.
            [[ "${!name@a}" == *x* ]] || export "$name" 2>/dev/null || true
        done
    else
        for name in "${names[@]}"; do
            if [[ -n "${!name+x}" ]]; then
                case "$(declare -p "$name" 2>/dev/null)" in
                    "declare -x"*) ;;
                    *) export "$name" 2>/dev/null || true ;;
                esac
            fi
        done
    fi
}
cfip_common_self_dir() {
    cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd
}
# Resolve a runtime uc entry point. CFIP_LIB_DIR is overloaded as the installed
# component lookup directory in some flows; when it points somewhere that lacks
# the uc entry, fall back to this shell library's own directory instead of
# failing to open a missing uc file.
cfip_cli_uc() {
    local uc="$1" lib="${CFIP_LIB_DIR:-}" self
    self="$(cfip_common_self_dir)"
    if [ -n "$lib" ] && [ -f "$lib/$uc" ]; then printf '%s' "$lib/$uc"; else printf '%s' "$self/$uc"; fi
}
cfip_report_cli() {
    local bin
    bin="$(cfip_ucode_resolve)" || { echo 'ucode is required for CFI JSON state operations' >&2; return 1; }
    cfip_export_cfip_env
    "$bin" "$(cfip_cli_uc cfip-report-cli.uc)" "$@"
}
cfip_state_cli() {
    local bin
    bin="$(cfip_ucode_resolve)" || { echo 'ucode is required for CFI JSON state operations' >&2; return 1; }
    "$bin" "$(cfip_cli_uc cfip-state.uc)" "$@"
}
cfip_common_cli() {
    local bin
    bin="$(cfip_ucode_resolve)" || { echo 'ucode is required for CFI JSON state operations' >&2; return 1; }
    cfip_export_cfip_env
    "$bin" "$(cfip_cli_uc cfip-common-cli.uc)" "$@"
}

cfip_log() {
    local msg="$*" ts max_bytes current_bytes
    ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date)"
    mkdir -p "${CFIP_LOG_FILE%/*}" 2>/dev/null || true
    max_bytes="${CFIP_LOG_MAX_BYTES:-1048576}"
    [[ "$max_bytes" =~ ^[1-9][0-9]*$ ]] || max_bytes=1048576
    if [[ -f "$CFIP_LOG_FILE" ]]; then
        current_bytes="$(wc -c <"$CFIP_LOG_FILE" 2>/dev/null || printf 0)"
        if [[ "$current_bytes" =~ ^[0-9]+$ ]] && ((current_bytes >= max_bytes)); then
            mv -f "$CFIP_LOG_FILE" "${CFIP_LOG_FILE}.1" 2>/dev/null || rm -f "$CFIP_LOG_FILE" 2>/dev/null || true
        fi
    fi
    printf '[%s] %s\n' "$ts" "$msg" >>"$CFIP_LOG_FILE" 2>/dev/null || true
    [[ "${CFIP_VERBOSE:-false}" == true ]] && printf '[cloudflare-ip] %s\n' "$msg" >&2 || true
}

cfip_json_error() {
    cfip_common_cli json-error "$1"
}

# Summarize captured command stderr into one bounded, log-safe line.
# Sub-command stderr used to be appended to the app log verbatim (see
# cfip_rill_run_captured); a `bash -x` run turned that into 1,164 trace lines
# that buried the real history. Keep the first meaningful line, clamped, and
# count the rest.
cfip_stderr_summary() {
    local file="$1" limit="${2:-240}" first="" lines=0
    [[ -f "$file" ]] || return 0
    lines="$(wc -l <"$file" 2>/dev/null || printf 0)"
    [[ "$lines" =~ ^[0-9]+$ ]] || lines=0
    # Skip `bash -x` trace lines: they are the noisiest and least meaningful
    # part of a dumped stderr, and they are what used to flood the log.
    first="$(sed -n -e '/^[[:space:]]*+\{1,\} /d' -e '/[^[:space:]]/{p;q;}' "$file" 2>/dev/null || true)"
    first="${first//$'\t'/ }"
    # Clamp to a hard byte/char budget. The suffix is ASCII because OpenWrt has
    # no UTF-8 locale: there `…` counts as three bytes, so the previous clamp
    # silently exceeded `limit` by two and broke the "one bounded line" promise.
    if ((${#first} > limit)); then
        ((limit > 3)) || limit=3
        first="${first:0:limit-3}..."
    fi
    [[ -n "$first" ]] || return 0
    if ((lines > 1)); then
        printf '%s (+%d more line(s))' "$first" "$((lines - 1))"
    else
        printf '%s' "$first"
    fi
}

cfip_log_once() {
    local key="$1" sig="$2" msg="$3" dir state_file
    dir="${CFIP_RUNTIME_DIR:-/tmp/cf_ip}/log_state"
    state_file="$dir/$key"
    mkdir -p "$dir" 2>/dev/null || true
    if [[ -f "$state_file" ]] && [[ "$(cat "$state_file" 2>/dev/null)" == "$sig" ]]; then
        return 0
    fi
    printf '%s' "$sig" >"$state_file" 2>/dev/null || true
    cfip_log "$msg"
}

cfip_log_reset() {
    rm -f "${CFIP_RUNTIME_DIR:-/tmp/cf_ip}/log_state/$1" 2>/dev/null || true
}

cfip_bool() {
    case "${1:-}" in 1|on|true|yes|enabled) printf true ;; *) printf false ;; esac
}

# Single schedule parser shared by migration and the CLI. Prints the cron
# expression; returns non-zero without substituting a default for bad input.
cfip_schedule_expression() {
    local interval="${1:-}" custom="${2:-}" value minutes hours
    [[ "$interval" == custom ]] && interval="$custom"
    [[ -n "$interval" ]] || return 1
    case "$interval" in
        15m) printf '*/15 * * * *\n'; return 0 ;;
        30m) printf '*/30 * * * *\n'; return 0 ;;
        1h) printf '0 * * * *\n'; return 0 ;;
        6h) printf '0 */6 * * *\n'; return 0 ;;
    esac
    if [[ "$interval" =~ ^([1-9][0-9]*)m$ ]]; then
        minutes="${BASH_REMATCH[1]}"
        ((minutes <= 60 && 60 % minutes == 0)) || return 1
        printf '*/%s * * * *\n' "$minutes"; return 0
    fi
    if [[ "$interval" =~ ^([1-9][0-9]*)h$ ]]; then
        hours="${BASH_REMATCH[1]}"
        ((hours <= 24 && 24 % hours == 0)) || return 1
        printf '0 */%s * * *\n' "$hours"; return 0
    fi
    cfip_valid_cron "$interval" || return 1
    printf '%s\n' "$interval"
}

# UCI list rendering differs across implementations: `uci get` may return a
# newline-separated list while `uci show` wraps each item in single quotes.
# Normalize both before the source engine matches registry ids.
cfip_configured_builtin_sources() {
    local value list
    value="$(uci -q get cf_ip.main.builtin_sources 2>/dev/null || true)"
    list="$(uci -q show cf_ip.main.builtin_sources 2>/dev/null | sed -n 's/^cf_ip\.main\.builtin_sources=//p' | tr -d "'" | tr '\n' ' ')"
    [[ -n "${list// /}" ]] && value="$list"
    value="${value//$'\n'/ }"
    value="${value#"${value%%[! ]*}"}"
    value="${value%"${value##*[! ]}"}"
    printf '%s' "$value"
}

cfip_atomic_write() {
    local output="$1" expected_json_type="${2:-}" tmp
    mkdir -p "${output%/*}" 2>/dev/null || true
    if [[ -n "$expected_json_type" ]]; then
        # Typed JSON state writes go through the shared ucode JSON layer:
        # parse, type-check, chmod 0600 temp file, verify and rename atomically.
        cfip_state_cli write "$output" --type "$expected_json_type" --raw <&0 >/dev/null
        return $?
    fi
    # Raw stream writes (non-JSON byte streams and legacy callers) remain in
    # the shell so stream/rename fault injection and arbitrary payloads work.
    tmp="$(mktemp "${output}.tmp.XXXXXX")" || return 1
    cat >"$tmp" || { rm -f "$tmp"; return 1; }
    chmod 600 "$tmp" 2>/dev/null || true
    mv "$tmp" "$output" || { rm -f "$tmp"; return 1; }
}

# Managed paths are root-owned package state. Refuse traversal, symlink
# components and group/world-writable targets before using them as root.
cfip_path_absolute_safe() {
    local path="${1:-}"
    [[ "$path" == /* ]] || return 1
    [[ "$path" != *"//"* ]] || return 1
    [[ "$path" != *"/../"* && "$path" != *"/.." ]] || return 1
    [[ "$path" != *"/./"* && "$path" != *"/." ]] || return 1
    [[ "$path" != *".."* ]] || return 1
    return 0
}

cfip_path_symlink_component() {
    local path="${1:-}" cur="" component
    local -a components=()
    [[ "$path" == /* ]] || return 0
    IFS=/ read -r -a components <<<"$path"
    for component in "${components[@]}"; do
        [[ -n "$component" ]] || continue
        cur="$cur/$component"
        [[ -L "$cur" ]] && return 0
    done
    return 1
}

cfip_path_mode_private() {
    local path="${1:-}" mode
    mode="$(ls -ld "$path" 2>/dev/null | awk 'NR==1{print $1}')" || return 1
    [[ "$mode" =~ ^[bcddlps-][rwxstST-]{9}$ ]] || return 1
    [[ "${mode:5:1}${mode:8:1}" != *w* ]] || return 1
    return 0
}

# Production runs as root, so only root-owned paths are accepted. Test and
# qualification processes may run unprivileged, where -O is false for /usr/bin
# and /etc even though the path is root-owned; accept UID 0 explicitly.
cfip_path_owner_trusted() {
    local path="${1:-}" uid
    [[ -O "$path" ]] && return 0
    uid="$(stat -c '%u' "$path" 2>/dev/null || stat -f '%u' "$path" 2>/dev/null)" || return 1
    [[ "$uid" == 0 ]]
}

cfip_path_regular_root_safe() {
    local path="${1:-}"
    [[ -f "$path" && ! -L "$path" ]] || return 1
    cfip_path_owner_trusted "$path" || return 1
    cfip_path_mode_private "$path" || return 1
    return 0
}

cfip_path_directory_root_safe() {
    local path="${1:-}"
    [[ -d "$path" && ! -L "$path" ]] || return 1
    cfip_path_owner_trusted "$path" || return 1
    cfip_path_mode_private "$path" || return 1
    return 0
}

cfip_path_under() {
    local prefix="${1:-}" path="${2:-}"
    [[ "$path" == "$prefix" || "$path" == "$prefix"/* ]]
}

# Rill state is package-owned; custom filenames under /etc/cf_ip are allowed,
# but the path may never escape into system configuration.
cfip_managed_rill_state_safe() {
    local path="${1:-}" parent prefix="${CFIP_STATUS_DIR:-/etc/cf_ip}"
    [[ "$prefix" == /* ]] || return 1
    cfip_path_absolute_safe "$prefix" || return 1
    cfip_path_absolute_safe "$path" || return 1
    # Production uses /etc/cf_ip for both. Tests may redirect CFIP_STATUS_DIR,
    # so accept either package-owned prefix; anything else stays rejected.
    if ! cfip_path_under /etc/cf_ip "$path" && ! cfip_path_under "$prefix" "$path"; then
        return 1
    fi
    cfip_path_symlink_component "$path" && return 1
    if [[ -e "$path" || -L "$path" ]]; then
        cfip_path_regular_root_safe "$path" || return 1
    else
        parent="${path%/*}"
        [[ -n "$parent" ]] || return 1
        if [[ -e "$parent" || -L "$parent" ]]; then
            cfip_path_directory_root_safe "$parent" || return 1
        fi
    fi
    return 0
}

# CFST is a root-executed downloaded binary. Keep its directory inside the
# package-owned locations and require root-owned, non-symlink targets.
cfip_managed_work_dir_safe() {
    local path="${1:-}" cfst_dir binary
    [[ "$path" == /usr/bin || "$path" == /usr/share/cf-ip || "$path" == /usr/share/cf-ip/* ]] || return 1
    cfip_path_absolute_safe "$path" || return 1
    cfip_path_symlink_component "$path" && return 1
    cfip_path_directory_root_safe "$path" || return 1
    cfst_dir="$path/cfst"
    binary="$cfst_dir/cfst"
    if [[ -e "$cfst_dir" || -L "$cfst_dir" ]]; then
        cfip_path_directory_root_safe "$cfst_dir" || return 1
    fi
    if [[ -e "$binary" || -L "$binary" ]]; then
        cfip_path_regular_root_safe "$binary" || return 1
    fi
    return 0
}

# Runtime packages share /usr/bin/rill-runtime. CFI accepts only the
# package-managed Stable runtime; the former Preview package is legacy and
# must be explicitly removed before Stable can be installed.
cfip_rill_runtime_channel() {
    local marker="${CFIP_RILL_CHANNEL_FILE:-/usr/share/rill/runtime-channel}" value=""
    local apk_db="${CFIP_APK_PACKAGE_DB_DIR:-/lib/apk/packages}"
    local opkg_info="${CFIP_OPKG_INFO_DIR:-/usr/lib/opkg/info}"
    # Package ownership takes precedence over a shared channel marker when
    # both package records exist: never treat the legacy conflicting package
    # as Stable just because a different package wrote the marker.
    if [[ -f "$apk_db/rill-runtime-preview.list" || -f "$opkg_info/rill-runtime-preview.list" ]]; then
        printf legacy-preview; return 0
    fi
    if [[ -f "$marker" && ! -L "$marker" && -O "$marker" ]]; then
        # BusyBox tr treats '[:space:]' as literal characters; use sed.
        value="$(head -n 1 "$marker" 2>/dev/null | sed 's/[[:space:]]//g')"
        case "$value" in
            stable) printf stable; return 0 ;;
            preview) printf legacy-preview; return 0 ;;
        esac
    fi
    # Package DB files avoid invoking the package manager while an install
    # transaction is still holding its lock.
    if [[ -f "$apk_db/rill-runtime.list" || -f "$opkg_info/rill-runtime.list" ]]; then
        printf stable; return 0
    fi
    if command -v apk >/dev/null 2>&1; then
        if apk info -e rill-runtime-preview >/dev/null 2>&1; then printf legacy-preview; return 0; fi
        if apk info -e rill-runtime >/dev/null 2>&1; then printf stable; return 0; fi
    fi
    if command -v opkg >/dev/null 2>&1; then
        if opkg list-installed 2>/dev/null | grep -q '^rill-runtime-preview '; then printf legacy-preview; return 0; fi
        if opkg list-installed 2>/dev/null | grep -q '^rill-runtime '; then printf stable; return 0; fi
    fi
    printf unknown
}

cfip_rill_runtime_allowed() {
    [[ "$(cfip_rill_runtime_channel)" == stable ]]
}

cfip_managed_runtime_path_safe() {
    local path="${1:-}" parent
    [[ "$path" == /usr/bin/rill-runtime ]] || return 1
    cfip_path_absolute_safe "$path" || return 1
    cfip_path_symlink_component "$path" && return 1
    if [[ -e "$path" || -L "$path" ]]; then
        cfip_path_regular_root_safe "$path" || return 1
    else
        parent="${path%/*}"
        cfip_path_directory_root_safe "$parent" || return 1
    fi
    return 0
}

cfip_generate_run_id() {
    local now rand
    now="$(date +%s 2>/dev/null || printf 0)"
    rand="${RANDOM:-0}"
    printf '%s-%s-%s' "$now" "$$" "$rand"
}

# Epoch milliseconds. EPOCHREALTIME (bash 5 builtin) avoids forking and keeps
# sub-second precision. BusyBox `date` ignores the nanosecond field, so `%s%3N`
# silently degrades to plain seconds; only a millisecond-width value is trusted
# as-is, otherwise the seconds are scaled so durations never come out 1000x small.
cfip_now_millis() {
    local value now
    now="${EPOCHREALTIME:-}"
    if [[ -n "$now" ]]; then
        now="${now//[.,]/}"
        if [[ "$now" =~ ^[0-9]+$ ]]; then
            printf '%s' "$(( now / 1000 ))"
            return 0
        fi
    fi
    value="$(date +%s%3N 2>/dev/null || true)"
    if [[ "$value" =~ ^[0-9]{13,}$ ]]; then
        printf '%s' "$value"
    elif [[ "$value" =~ ^[0-9]+$ ]]; then
        printf '%s000' "$value"
    else
        printf '%s000' "$(date +%s)"
    fi
}

cfip_is_ipv4() {
    local ip="$1" IFS=. octets i
    [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    read -r -a octets <<<"$ip"
    ((${#octets[@]} == 4)) || return 1
    for i in "${octets[@]}"; do [[ "$i" =~ ^[0-9]+$ ]] && ((10#$i <= 255)) || return 1; done
}

cfip_is_ipv6() {
    local ip="$1"
    [[ "$ip" == *:* && "$ip" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    declare -F cfip_expand_ipv6_hex >/dev/null 2>&1 || return 1
    cfip_expand_ipv6_hex "$ip" >/dev/null 2>&1
}

cfip_ip_family() {
    cfip_is_ipv4 "$1" && { printf ipv4; return 0; }
    cfip_is_ipv6 "$1" && { printf ipv6; return 0; }
    return 1
}

# Return the canonical aggregate key used by Prefix Intelligence.  IPv4 is
# grouped by /24 and IPv6 by /64; IPv6 is normalized through the same parser
# used by the address safety checks, so textual compression does not create
# duplicate groups.
cfip_prefix_key() {
    local ip="$1" family hex out i a b c _
    if cfip_is_ipv4 "$ip"; then
        IFS=. read -r a b c _ <<<"$ip"
        printf '%s.%s.%s.0/24' "$((10#$a))" "$((10#$b))" "$((10#$c))"
        return 0
    fi
    family="$(cfip_ip_family "$ip" 2>/dev/null || true)"
    [[ "$family" == ipv6 ]] || return 1
    declare -F cfip_expand_ipv6_hex >/dev/null 2>&1 || return 1
    hex="$(cfip_expand_ipv6_hex "$ip")" || return 1
    out=""
    for ((i=0; i<16; i+=4)); do
        [[ -n "$out" ]] && out+=:
        out+="${hex:i:4}"
    done
    printf '%s/64' "$out"
}

cfip_ipv6_in_prefix() {
    local ip="$1" cidr="$2" network prefix ip_hex network_hex fixed rem mask ip_nibble network_nibble
    [[ "$cidr" == */* ]] || return 1
    network="${cidr%/*}"; prefix="${cidr##*/}"
    [[ "$prefix" =~ ^[0-9]+$ ]] && ((prefix <= 128)) || return 1
    ip_hex="$(cfip_expand_ipv6_hex "$ip")" || return 1
    network_hex="$(cfip_expand_ipv6_hex "$network")" || return 1
    fixed=$((prefix / 4)); rem=$((prefix % 4))
    if ((fixed > 0)) && [[ "${ip_hex:0:fixed}" != "${network_hex:0:fixed}" ]]; then
        return 1
    fi
    if ((rem > 0)); then
        mask=$((0xF << (4 - rem)))
        ip_nibble=$((16#${ip_hex:fixed:1}))
        network_nibble=$((16#${network_hex:fixed:1}))
        (( (ip_nibble & mask) == (network_nibble & mask) )) || return 1
    fi
    return 0
}

cfip_is_public_candidate() {
    local ip="$1" first second third fourth special_prefix
    if cfip_is_ipv4 "$ip"; then
        IFS=. read -r first second third fourth <<<"$ip"
        ((first >= 1 && first <= 223)) || return 1
        ((first == 10)) && return 1
        ((first == 100 && second >= 64 && second <= 127)) && return 1
        ((first == 127 || first == 169 && second == 254)) && return 1
        ((first == 172 && second >= 16 && second <= 31)) && return 1
        ((first == 192 && second == 168)) && return 1
        ((first == 192 && second == 0 && third == 0)) && return 1
        ((first == 192 && second == 0 && third == 2)) && return 1
        ((first == 192 && second == 31 && third == 196)) && return 1
        ((first == 192 && second == 52 && third == 193)) && return 1
        ((first == 192 && second == 88 && third == 99)) && return 1
        ((first == 192 && second == 175 && third == 48)) && return 1
        ((first == 198 && second == 18 || first == 198 && second == 19)) && return 1
        ((first == 198 && second == 51 && third == 100)) && return 1
        ((first == 203 && second == 0 && third == 113)) && return 1
        ((first >= 224)) && return 1
        return 0
    fi
    cfip_is_ipv6 "$ip" || return 1
    for special_prefix in \
        ::/128 \
        ::1/128 \
        ::ffff:0:0/96 \
        64:ff9b::/96 \
        64:ff9b:1::/48 \
        100::/64 \
        100:0:0:1::/64 \
        2001:0::/32 \
        2001:1::/32 \
        2001:2::/32 \
        2001:3::/32 \
        2001:4:112::/48 \
        2001:10::/28 \
        2001:20::/28 \
        2001:30::/28 \
        2001:db8::/32 \
        2002::/16 \
        fc00::/7 \
        fe80::/10 \
        ff00::/8 \
        3ffe::/16 \
        3fff::/16 \
        5f00::/16 \
        2620:4f:8000::/48; do
        cfip_ipv6_in_prefix "$ip" "$special_prefix" && return 1
    done
    return 0
}

cfip_normalize_domain_list() {
    local input="$1" out=() raw d
    # UCI lists are returned either as comma text or whitespace-separated
    # values depending on the reader/version. Accept both separators; domain
    # validation below remains unchanged.
    input="${input//,/ }"
    read -r -a raw <<<"$input"
    for d in "${raw[@]}"; do
        d="${d#${d%%[![:space:]]*}}"; d="${d%${d##*[![:space:]]}}"
        [[ -n "$d" && ${#d} -le 253 && "$d" =~ ^[A-Za-z0-9._-]+$ && "$d" == *.* ]] || continue
        out+=("$d")
    done
    ((${#out[@]} > 0)) || return 1
    local IFS=,
    printf '%s' "${out[*]}"
}

cfip_https_url_or_empty() {
    [[ -z "${1:-}" || "$1" =~ ^https://[^[:space:][:cntrl:]]+$ ]]
}

cfip_valid_cron() {
    local expr="$1" f1 f2 f3 f4 f5
    [[ -n "$expr" && "$expr" != *$'\n'* && "$expr" != *$'\r'* ]] || return 1
    [[ "$expr" =~ ^([^[:space:]]+)[[:space:]]+([^[:space:]]+)[[:space:]]+([^[:space:]]+)[[:space:]]+([^[:space:]]+)[[:space:]]+([^[:space:]]+)$ ]] || return 1
    f1="${BASH_REMATCH[1]}"; f2="${BASH_REMATCH[2]}"; f3="${BASH_REMATCH[3]}"; f4="${BASH_REMATCH[4]}"; f5="${BASH_REMATCH[5]}"
    cfip_valid_cron_field "$f1" 0 59 || return 1
    cfip_valid_cron_field "$f2" 0 23 || return 1
    cfip_valid_cron_field "$f3" 1 31 || return 1
    cfip_valid_cron_field "$f4" 1 12 || return 1
    cfip_valid_cron_field "$f5" 0 7 || return 1
}

cfip_valid_cron_field() {
    local field="$1" minimum="$2" maximum="$3" term base step left right value
    local -a terms=()
    IFS=',' read -r -a terms <<<"$field"
    ((${#terms[@]} > 0)) || return 1
    for term in "${terms[@]}"; do
        [[ -n "$term" && "$term" != *'?'* ]] || return 1
        step=1; base="$term"
        if [[ "$term" == */* ]]; then
            [[ "$term" != */*/* ]] || return 1
            base="${term%%/*}"; step="${term#*/}"
            [[ "$step" =~ ^[1-9][0-9]*$ ]] || return 1
            ((step <= maximum - minimum + 1)) || return 1
            [[ "$base" == '*' || "$base" =~ ^[0-9]+-[0-9]+$ ]] || return 1
        fi
        if [[ "$base" == '*' ]]; then
            continue
        elif [[ "$base" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            left="${BASH_REMATCH[1]}"; right="${BASH_REMATCH[2]}"
            ((left >= minimum && right <= maximum && left <= right)) || return 1
        elif [[ "$base" =~ ^[0-9]+$ ]]; then
            value="$base"; ((value >= minimum && value <= maximum)) || return 1
            [[ "$step" == 1 ]] || return 1
        else
            return 1
        fi
    done
}

cfip_read_log_json() {
    local content=""
    [[ -f "$CFIP_LOG_FILE" ]] && content="$(tail -n 500 "$CFIP_LOG_FILE" 2>/dev/null || true)"
    printf '%s' "$content" | cfip_common_cli read-logs
}

cfip_now_epoch() { date +%s 2>/dev/null || printf 0; }

# Runtime budgets must use Linux's monotonic uptime clock.  The injectable
# file/value hooks make clock-jump behavior testable without changing the
# production wall-clock history contract.
cfip_monotonic_seconds() {
    if [[ "${CFIP_MONOTONIC_SECONDS:-}" =~ ^[0-9]+$ ]]; then
        printf '%s' "$CFIP_MONOTONIC_SECONDS"
    elif [[ -r "${CFIP_MONOTONIC_FILE:-/proc/uptime}" ]]; then
        awk '{print int($1); exit}' "${CFIP_MONOTONIC_FILE:-/proc/uptime}"
    elif [[ "${CFIP_MONOTONIC_FALLBACK:-}" =~ ^[0-9]+$ ]]; then
        printf '%s' "$CFIP_MONOTONIC_FALLBACK"
    else
        # Non-Linux development hosts may lack /proc/uptime.  OpenWrt/Linux
        # always takes the monotonic branch; this explicit last-resort keeps
        # host contracts runnable without pretending wall time is monotonic.
        date +%s 2>/dev/null || return 1
    fi
}

cfip_measurement_remaining() {
    local deadline="${CFIP_MEASUREMENT_DEADLINE:-0}" now
    ((deadline>0)) || { printf 86400; return 0; }
    now="$(cfip_monotonic_seconds)" || return 1
    ((deadline>now)) && printf '%s' "$((deadline-now))" || printf 0
}

cfip_recovery_remaining() {
    local deadline="${CFIP_RECOVERY_DEADLINE:-0}" now
    ((deadline>0)) || { printf 86400; return 0; }
    now="$(cfip_monotonic_seconds)" || return 1
    ((deadline>now)) && printf '%s' "$((deadline-now))" || printf 0
}

# Compatibility name for measurement callers. Recovery must use its own clock.
cfip_deadline_remaining() { cfip_measurement_remaining; }

cfip_begin_recovery() {
    local now timeout="${CFIP_RECOVERY_TIMEOUT:-30}"
    [[ "${CFIP_RECOVERY_ACTIVE:-false}" == true ]] && return 0
    now="$(cfip_monotonic_seconds)" || return 1
    CFIP_RECOVERY_STARTED_AT="$now"
    CFIP_RECOVERY_DEADLINE=$((now + timeout))
    CFIP_RECOVERY_ACTIVE=true
    CFIP_RECOVERY_ERROR=""
}

# Stop an operation process group where possible, with a Linux /proc child-tree
# fallback for BusyBox environments without a usable setsid.
cfip_process_children() {
    local pid="$1" children="" child
    [[ -r "/proc/$pid/task/$pid/children" ]] || return 0
    read -r children <"/proc/$pid/task/$pid/children" 2>/dev/null || true
    for child in $children; do
        cfip_process_children "$child"
        printf '%s\n' "$child"
    done
}

cfip_kill_operation_tree() {
    local pid="${1:-}" pgid="${2:-}" signal="${3:-TERM}" child
    [[ "$pid" =~ ^[0-9]+$ ]] || return 0
    if [[ "$pgid" =~ ^[0-9]+$ && "$pgid" != 0 ]]; then
        kill -"$signal" -- "-$pgid" 2>/dev/null || true
        return 0
    fi
    while IFS= read -r child; do kill -"$signal" "$child" 2>/dev/null || true; done < <(cfip_process_children "$pid")
    kill -"$signal" "$pid" 2>/dev/null || true
}

cfip_cancel_active_operation() {
    local pid="${1:-${CFIP_ACTIVE_PID:-}}" pgid="${2:-${CFIP_ACTIVE_PGID:-}}" grace="${CFIP_TIMEOUT_GRACE_SECONDS:-1}"
    local watcher="${CFIP_ACTIVE_WATCHER_PID:-}" watcher_pgid="${CFIP_ACTIVE_WATCHER_PGID:-}"
    if [[ "$pid" =~ ^[0-9]+$ ]]; then
        cfip_kill_operation_tree "$pid" "$pgid" TERM
        [[ "$grace" =~ ^[0-9]+$ ]] && ((grace > 0)) && sleep "$grace"
        kill -0 "$pid" 2>/dev/null && cfip_kill_operation_tree "$pid" "$pgid" KILL
        wait "$pid" 2>/dev/null || true
    fi
    if [[ "$watcher" =~ ^[0-9]+$ ]] && kill -0 "$watcher" 2>/dev/null; then
        cfip_kill_operation_tree "$watcher" "$watcher_pgid" TERM
        kill -0 "$watcher" 2>/dev/null && cfip_kill_operation_tree "$watcher" "$watcher_pgid" KILL
    fi
    [[ "$watcher" =~ ^[0-9]+$ ]] && wait "$watcher" 2>/dev/null || true
    CFIP_ACTIVE_PID=""
    CFIP_ACTIVE_PGID=""
    CFIP_ACTIVE_WATCHER_PID=""
    CFIP_ACTIVE_WATCHER_PGID=""
}

# How the operation watchdog waits between child liveness checks.  Every tick is
# time the caller spends waiting for an operation that may already be done, so
# the tick bounds the per-call latency floor: a Rill Runtime handshake answers in
# 11 ms, but a coarse tick kept the LuCI page waiting a whole second for it.
#
#   sleep  - `sleep 0.1` works (coreutils, or BusyBox with FEATURE_FANCY_SLEEP)
#   fifo   - BusyBox without fancy sleep rejects fractions, so wait on a FIFO
#            opened read-write: it never reaches EOF and carries no data, so
#            `read -t` blocks for exactly the requested slice and reads nothing
#   second - last resort: 1 s granularity (no mkfifo, or no fractional read -t)
#
# Reading /dev/zero is deliberately not used.  `read -t 0.1 < /dev/zero` does
# return after 0.1 s, but it churns NULs the whole time: 30 ticks cost 3.0 s of
# CPU on an x86_64 host, which is untenable on a router.

# Milliseconds, accurate enough to verify a 20 ms wait.  EPOCHREALTIME is a bash
# builtin (5.0+); /proc/uptime covers older shells without forking a clock.
cfip_watchdog_ms() {
    if [[ -n "${EPOCHREALTIME:-}" ]]; then
        local now="${EPOCHREALTIME//[.,]/}"
        [[ "$now" =~ ^[0-9]+$ ]] && printf '%s' "$(( now / 1000 ))"
    elif [[ -r /proc/uptime ]]; then
        awk '{ printf "%d", $1 * 1000 }' /proc/uptime
    fi
}

cfip_watchdog_tick_init() {
    local dir before after
    case "${CFIP_WATCHDOG_TICK:-}" in
        sleep|second) return 0 ;;
        fifo) [[ -n "${CFIP_WATCHDOG_FD:-}" ]] && return 0 ;;
    esac
    CFIP_WATCHDOG_FD=""
    CFIP_WATCHDOG_TICK=second
    if [[ "${CFIP_SLEEP_FRACTIONAL:-}" == 1 ]]; then
        CFIP_WATCHDOG_TICK=sleep
        return 0
    fi
    if [[ "${CFIP_SLEEP_FRACTIONAL:-}" != 0 ]] && sleep 0.02 2>/dev/null; then
        # Publish the probe result: a Rill runtime call runs inside $(...), so
        # a subshell-local cache would repeat this 100 ms capability test on
        # every single call.
        CFIP_SLEEP_FRACTIONAL=1
        export CFIP_SLEEP_FRACTIONAL
        CFIP_WATCHDOG_TICK=sleep
        return 0
    fi
    CFIP_SLEEP_FRACTIONAL=0
    export CFIP_SLEEP_FRACTIONAL
    dir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-tick.XXXXXX" 2>/dev/null)" || return 0
    if mkfifo "$dir/p" 2>/dev/null; then
        # Allocate a free descriptor instead of assuming fd 19 is unused.
        # rpcd's bash plugin process can already have fd 19 open; the group
        # redirection below then restores that inherited descriptor and the
        # timed read silently falls back to one-second polling.
        if { exec {CFIP_WATCHDOG_FD}<>"$dir/p"; } 2>/dev/null; then
            # Only accept the FIFO tick if this interpreter really waits on it:
            # a bash without fractional read -t returns at once, which would
            # turn the watchdog loop into a busy poll.
            before="$(cfip_watchdog_ms)"
            if [[ -n "$before" ]]; then
                read -r -t 0.02 -u "$CFIP_WATCHDOG_FD" _cfip_watchdog_sink 2>/dev/null || true
                after="$(cfip_watchdog_ms)"
                if [[ -n "$after" ]] && (( after - before >= 10 )); then
                    CFIP_WATCHDOG_TICK=fifo
                fi
            fi
            if [[ "$CFIP_WATCHDOG_TICK" != fifo ]]; then
                exec {CFIP_WATCHDOG_FD}>&-
                CFIP_WATCHDOG_FD=""
            fi
        fi
    fi
    rm -rf "$dir"
    return 0
}

# $1 is the slice in seconds.  The first slice of a wait is short: supervised
# operations such as a Rill handshake finish in milliseconds, so a coarse first
# slice is pure added latency.  Later slices stay at 0.1 s to keep the wakeup
# count low for long-running work.
cfip_watchdog_tick() {
    local slice="${1:-0.1}"
    case "${CFIP_WATCHDOG_TICK:-second}" in
        sleep) sleep "$slice" ;;
        fifo) read -r -t "$slice" -u "$CFIP_WATCHDOG_FD" _cfip_watchdog_sink 2>/dev/null || true ;;
        *) sleep 1 ;;
    esac
}

# Portable watchdog for OpenWrt/Bash; does not require coreutils timeout.
# Returns 124 when the watchdog expires and terminates the complete operation.
cfip_run_with_timeout() {
    local limit="$1" marker pid watcher pgid watcher_pgid rc timed_out=false slice=0.02
    shift
    [[ "$limit" =~ ^[1-9][0-9]*$ ]] || return 2
    marker="$(mktemp "${TMPDIR:-/tmp}/cfip-timeout.XXXXXX")" || return 2
    rm -f "$marker"
    if command -v setsid >/dev/null 2>&1 && [[ "${CFIP_DISABLE_SETSID:-false}" != true ]]; then
        setsid "$@" & pid=$!
        pgid="$pid"
    else
        "$@" & pid=$!
        pgid=""
    fi
    CFIP_ACTIVE_PID="$pid"
    CFIP_ACTIVE_PGID="$pgid"
    # The timer is the direct child, so it has no shell-owned sleep child that
    # can outlive the watcher. The parent polls both children and performs the
    # timeout action itself, which also keeps signal cleanup in one shell.
    sleep "$limit" & watcher=$!
    watcher_pgid=""
    CFIP_ACTIVE_WATCHER_PID="$watcher"
    CFIP_ACTIVE_WATCHER_PGID="$watcher_pgid"
    while kill -0 "$pid" 2>/dev/null && kill -0 "$watcher" 2>/dev/null; do
        cfip_watchdog_tick_init
        cfip_watchdog_tick "$slice"
        slice=0.1
    done
    if kill -0 "$pid" 2>/dev/null && ! kill -0 "$watcher" 2>/dev/null; then
        : >"$marker"
        timed_out=true
        cfip_cancel_active_operation "$pid" "$pgid"
    else
        rc=0; wait "$pid" 2>/dev/null || rc=$?
    fi
    if kill -0 "$watcher" 2>/dev/null; then
        cfip_kill_operation_tree "$watcher" "$watcher_pgid" TERM
        kill -0 "$watcher" 2>/dev/null && cfip_kill_operation_tree "$watcher" "$watcher_pgid" KILL
    fi
    wait "$watcher" 2>/dev/null || true
    if [[ -n "${CFIP_WATCHDOG_FD:-}" ]]; then
        exec {CFIP_WATCHDOG_FD}>&-
        CFIP_WATCHDOG_FD=""
    fi
    [[ "$CFIP_ACTIVE_PID" == "$pid" ]] && { CFIP_ACTIVE_PID=""; CFIP_ACTIVE_PGID=""; }
    [[ "$CFIP_ACTIVE_WATCHER_PID" == "$watcher" ]] && { CFIP_ACTIVE_WATCHER_PID=""; CFIP_ACTIVE_WATCHER_PGID=""; }
    if [[ "$timed_out" == true || -f "$marker" ]]; then rm -f "$marker"; return 124; fi
    rm -f "$marker"
    return "$rc"
}

# --- Mark measurement clients -------------------------------------------------
# The required Mark dependency ships two purpose-built executables. Downloading the
# signed feed index and the package itself is a separate concern that uses the
# ordinary system curl (CFIP_MARK_DOWNLOAD_CURL_BIN). These three resolvers are
# the only place that decides which binary a measurement may use, so the
# installer can never override the measurement client again.
#
# A value inherited from the environment is accepted only when it is an
# absolute, executable file with the exact packaged name. A bare `curl` from
# PATH is not a Mark-capable client and must be refused instead of being handed
# to probe-exec (which rejects it and used to be reported as a firewall
# problem).
cfip_mark_client_path() {
    local bin="$1" name="$2"
    [[ "$bin" == /* ]] || return 1
    [[ "${bin##*/}" == "$name" ]] || return 1
    [[ -f "$bin" && -x "$bin" ]] || return 1
    printf '%s' "$bin"
}

# Mark-aware HTTPS client used for measurement probes only.
cfip_mark_curl_bin() {
    cfip_mark_client_path "${CFIP_MARK_CURL_BIN:-${CFIP_LIB_DIR:-/usr/libexec/cf-ip}/cfip-mark-curl}" cfip-mark-curl
}

# Mark-aware CFST used for the full speed test only.
cfip_mark_cfst_bin() {
    cfip_mark_client_path "${CFIP_MARK_CFST_BIN:-${CFIP_LIB_DIR:-/usr/libexec/cf-ip}/cfst-mark}" cfst-mark
}

# Ordinary client for signed metadata/package downloads. It is never allowed to
# perform a measurement, and it deliberately ignores CFIP_MARK_CURL_BIN.
cfip_mark_download_curl_bin() {
    local bin="${CFIP_MARK_DOWNLOAD_CURL_BIN:-curl}"
    command -v "$bin" >/dev/null 2>&1 || return 1
    printf '%s' "$bin"
}

# Quarantine and backup names use a second-resolution stamp. Two rotations in
# the same second (same pid, same stamp) used to reuse the destination, and the
# `.$$` fallback did not help: `mv` then overwrote the older quarantine instead
# of preserving it, which silently destroyed the evidence the quarantine exists
# to keep. Always hand out a name that is free right now.
cfip_unique_path() {
    local base="$1" candidate="$1" index=0
    while [[ -e "$candidate" || -L "$candidate" ]]; do
        index=$((index + 1))
        candidate="${base}.${index}"
    done
    printf '%s' "$candidate"
}
