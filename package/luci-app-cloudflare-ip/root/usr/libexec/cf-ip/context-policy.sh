#!/usr/bin/env bash
# Deterministic 2.4 context-policy framework.  The shipped policy is
# deliberately conservative until complete Docker evidence justifies a
# context-specific table; it never changes Native eligibility or transaction
# thresholds.

CFIP_CONTEXT_POLICY_ID="${CFIP_CONTEXT_POLICY_ID:-conservative-default}"

cfip_context_policy_cli() {
    local bin lib_dir _name
    if [[ -n "${CFIP_UCODE_BIN:-}" && -x "${CFIP_UCODE_BIN}" ]]; then
        bin="${CFIP_UCODE_BIN}"
    elif bin="$(command -v ucode 2>/dev/null)" && [[ -n "$bin" && -x "$bin" ]]; then
        :
    elif [[ -x /usr/bin/ucode ]]; then
        bin=/usr/bin/ucode
    else
        echo 'ucode is required for CFI JSON policy operations' >&2
        return 1
    fi
    lib_dir="${CFIP_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
    if declare -F cfip_export_cfip_env >/dev/null 2>&1; then cfip_export_cfip_env; fi
    "$bin" "$lib_dir/cfip-context-cli.uc" "$@"
}

cfip_context_pool_bucket() {
    local size="${1:-0}"
    [[ "$size" =~ ^[0-9]+$ ]] || size=0
    if ((size <= 16)); then printf small
    elif ((size <= 64)); then printf medium
    else printf large
    fi
}

cfip_context_policy_json() {
    cfip_context_policy_cli policy
}

cfip_context_policy_id() {
    cfip_context_policy_cli policy-id
}
