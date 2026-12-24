#!/usr/bin/env bash
# Status serialization is owned by the orchestrator so it can include the
# complete legacy compatibility surface and all run-phase fields.

_cfip_rt_lib_dir() {
    local src="${BASH_SOURCE[0]}"
    (cd "$(dirname "$src")" && pwd)
}

_cfip_rt_resolve() {
    local candidate="${CFIP_UCODE_BIN:-}"
    if [[ -n "$candidate" && -x "$candidate" ]]; then printf '%s' "$candidate"; return 0; fi
    candidate="$(command -v ucode 2>/dev/null || true)"
    if [[ -n "$candidate" && -x "$candidate" ]]; then printf '%s' "$candidate"; return 0; fi
    if [[ -x /usr/bin/ucode ]]; then printf '/usr/bin/ucode'; return 0; fi
    return 1
}

_cfip_rt_cli() {
    local bin
    bin="$(_cfip_rt_resolve)" || { echo 'ucode is required for CFI JSON state operations' >&2; return 1; }
    if declare -F cfip_export_cfip_env >/dev/null 2>&1; then cfip_export_cfip_env; fi
    "$bin" "$(_cfip_rt_lib_dir)/cfip-runtime-cli.uc" "$@"
}

cfip_status_is_v2() {
    local f="${CFIP_STATUS_FILE:-/etc/cf_ip/status.json}"
    [[ -s "$f" ]] || return 1
    _cfip_rt_cli pred eq "$f" schemaVersion 2 num
}
