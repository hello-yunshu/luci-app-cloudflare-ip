#!/usr/bin/env bash
# Candidate-scope evidence shared by status writes and read-only RPC.
# A stored array is not automatically a complete pool. Complete current-run
# evidence must carry raw/valid counts and match the active IP type and budget.

cfip_scope_ucode_bin() {
    local candidate="${CFIP_UCODE_BIN:-}"
    if [[ -n "$candidate" && -x "$candidate" ]]; then printf '%s' "$candidate"; return 0; fi
    candidate="$(command -v ucode 2>/dev/null || true)"
    if [[ -n "$candidate" && -x "$candidate" ]]; then printf '%s' "$candidate"; return 0; fi
    if [[ -x /usr/bin/ucode ]]; then printf '/usr/bin/ucode'; return 0; fi
    return 1
}

cfip_scope_cli() {
    local bin lib_dir name
    bin="$(cfip_scope_ucode_bin)" || { echo 'ucode is required for CFI JSON state operations' >&2; return 1; }
    lib_dir="${CFIP_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
    if declare -F cfip_export_cfip_env >/dev/null 2>&1; then cfip_export_cfip_env; fi
    "$bin" "$lib_dir/cfip-scope-cli.uc" "$@"
}

cfip_candidate_scope_normalize() {
    local file="$1" ip_type="$2" budget="$3" mode="${4:-run_pool}"
    local ip canonical hex rows valid_count=0 invalid_count=0 raw_count=0 unique_count
    [[ -r "$file" ]] || return 1
    rows="$(mktemp "${TMPDIR:-/tmp}/cfip-scope.XXXXXX")" || return 1
    cfip_scope_cli is-array "$file" >/dev/null 2>&1 || { rm -f "$rows"; return 1; }
    raw_count="$(cfip_scope_cli length "$file" 2>/dev/null)" || { rm -f "$rows"; return 1; }
    while IFS= read -r ip; do
        # Candidate JSON may contain legacy leading-zero IPv4 text. Normalize
        # that textual form before applying the strict numeric validator; do
        # not change the resolver's acceptance rules for arbitrary literals.
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            ip="$(printf '%s' "$ip" | awk -F. '{printf "%d.%d.%d.%d",$1,$2,$3,$4}')" || ip=""
        fi
        if cfip_is_ipv4 "$ip"; then
            if [[ "$ip_type" == ipv6 ]]; then canonical=""; else canonical="$ip"; fi
        elif cfip_is_ipv6 "$ip"; then
            if [[ "$ip_type" == ipv4 ]]; then
                canonical=""
            else
                hex="$(cfip_expand_ipv6_hex "$ip" 2>/dev/null)" || hex=""
                canonical="$(cfip_ipv6_hex_to_full "$hex" 2>/dev/null)" || canonical=""
            fi
        else
            canonical=""
        fi
        if [ -n "$canonical" ]; then
            valid_count=$((valid_count+1))
            printf '%s\n' "$canonical" >>"$rows"
        else
            invalid_count=$((invalid_count+1))
        fi
    done < <(cfip_scope_cli extract-ips "$file" 2>/dev/null)
    sort -u "$rows" >"$rows.sorted" || { rm -f "$rows" "$rows.sorted"; return 1; }
    mv "$rows.sorted" "$rows" || { rm -f "$rows" "$rows.sorted"; return 1; }
    unique_count="$(wc -l <"$rows" | tr -d ' ')"
    cfip_scope_cli lines-array "$rows" >"$rows.json" || { rm -f "$rows" "$rows.json"; return 1; }
    cfip_scope_cli build-normalized "$raw_count" "$valid_count" "$invalid_count" "$unique_count" "$ip_type" "$budget" "$mode" "$rows.json"
    local rc=$?
    rm -f "$rows" "$rows.json"
    return "$rc"
}

# Merge run-pool evidence into the status object. The caller supplies the
# already normalized scope array and input count so large status files are not
# parsed twice by write_status.
cfip_candidate_scope_run_json() {
    local pool_file="$1" ip_type="$2" budget="$3" checked="${4:-false}" normalized
    normalized="$(cfip_candidate_scope_normalize "$pool_file" "$ip_type" "$budget" run_pool 2>/dev/null)" || {
        cfip_scope_cli invalid-pool "$ip_type" "$budget"
        return 0
    }
    cfip_scope_cli merge-run "$checked" <<<"$normalized"
}

# Read-side fragment for an existing status file. Only explicit, internally
# consistent current-run evidence is authoritative. Legacy arrays remain
# visible as limited history but can never unlock whole-scope installation.
cfip_status_candidate_scope_fragment() {
    local file="$1" ip_type="$2" budget="$3"
    cfip_scope_cli fragment "$file" "$ip_type" "$budget"
}

# One diagnostic-scope contract shared by status, mark-info, the confirmation
# token and the pre-transaction recheck.
#
# Selection order is deliberate: an explicit diagnostic record (mark-path.json,
# written by --path-check or a run that stopped for the missing component) wins
# over the last completed run's scope, and a rejected explicit record never
# silently falls back to older history. Otherwise status.json's validated
# current-run evidence is used. Best-IPs selections never become a complete
# scope.
#
# The selected range is evidence for the required Mark component and for
# describing the current condition. It never authorises measurement, learning
# or publishing; those still re-check the live pool.
CFIP_SCOPE_FRESHNESS_TTL="${CFIP_SCOPE_FRESHNESS_TTL:-86400}"
CFIP_SCOPE_MAX_COUNT="${CFIP_SCOPE_MAX_COUNT:-512}"
# A check time cannot be later than the clock that reads it. Allow only the
# small skew two readings of the same clock can produce.
CFIP_SCOPE_CLOCK_SKEW="${CFIP_SCOPE_CLOCK_SKEW:-300}"

cfip_scope_select() {
    local status_file="${1:-}" mark_file="${2:-}" ip_type="${3:-ipv4}" budget="${4:-128}" bypass="${5:-1}"
    [[ "$budget" =~ ^[0-9]+$ ]] || budget=128
    [[ "$ip_type" == ipv4 || "$ip_type" == ipv6 ]] || ip_type=both
    [[ "$bypass" =~ ^[0-9]+$ ]] || bypass=1
    CFIP_SCOPE_FRESHNESS_TTL="${CFIP_SCOPE_FRESHNESS_TTL:-86400}" \
    CFIP_SCOPE_MAX_COUNT="${CFIP_SCOPE_MAX_COUNT:-512}" \
    CFIP_SCOPE_CLOCK_SKEW="${CFIP_SCOPE_CLOCK_SKEW:-300}" \
        cfip_report_cli scope-select "$status_file" "$mark_file" "$ip_type" "$budget" "$bypass"
}

cfip_config_basis_matches() {
    local record="${1:-}" ip_type="${2:-ipv4}" budget="${3:-0}" bypass="${4:-1}"
    [[ "$budget" =~ ^[0-9]+$ ]] || return 1
    [[ "$bypass" =~ ^[0-9]+$ ]] || return 1
    [[ -n "$record" ]] || record='{}'
    printf '%s' "$record" | cfip_report_cli config-basis-matches "$ip_type" "$budget" "$bypass" >/dev/null
}
