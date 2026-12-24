#!/usr/bin/env bash
# One resolver capture sample. Source setup is outside the measured interval;
# GNU time still measures the whole process and is labelled accordingly.
set -Eeuo pipefail
ROOT="${CFIP_PERF_ROOT:?}"
CASE="${CFIP_PERF_CASE:?}"
BUDGET="${CFIP_PERF_BUDGET:-128}"
FIXTURES="${CFIP_PERF_FIXTURES:?}"
WORK="${CFIP_PERF_WORK:?}"
ACTION="${CFIP_PERF_ACTION:-capture}"
COMMON="/tmp/cfi-perf-common"
mkdir -p "$WORK/runtime" "$WORK/status"
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
export CFIP_RUNTIME_DIR="$WORK/runtime" CFIP_STATUS_DIR="$WORK/status"
export CFIP_DP_STATE_FILE="$WORK/runtime/measurement-path.json"
export CFIP_LOG_FILE="$WORK/runtime/cf-ip-auto.log"
export CFIP_MARK_RUNTIME_DIR="$WORK/runtime/mark-install"
export CFIP_DP_IDENTITY_ROOT="$COMMON/identity"
export CFIP_PROBE_EXEC="$COMMON/probe-exec"
export CFIP_MARK_CURL_BIN="$COMMON/mark-bin/cfip-mark-curl"
export CFIP_MARK_CFST_BIN="$COMMON/mark-bin/cfst-mark"
export CFIP_DP_NFT_JSON_FIXTURE="$FIXTURES/$CASE.json"
export CFIP_IP_TYPE=ipv4 CFIP_BYPASS_PROXY=1
export CFIP_MEASUREMENT_CANDIDATES_FILE="/tmp/cfi-perf-common/pool-$BUDGET.json"
export CFIP_INPUT_POOL_FILE="/tmp/cfi-perf-common/pool-$BUDGET.json"
export CFIP_MEASUREMENT_POOL_COMPLETE=true
export CFIP_MEASUREMENT_TOTAL_COUNT="$BUDGET"
export CFIP_MEASUREMENT_PATH_SCOPE_KNOWN=false
export CFIP_MEASUREMENT_PATH_SCOPE_COMPLETE=false
export CFIP_MEASUREMENT_SCOPE_CHECKED=true
export CFIP_DP_DISABLE_LEGACY_BACKEND_PROBE=1
export PATH="/tmp/cfi-perf-bin:/usr/bin:/bin"
# shellcheck disable=SC1091
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"

ns() { date +%s%N; }
ms() { awk -v a="$1" -v b="$2" 'BEGIN {printf "%.3f", (b-a)/1000000}'; }

if [[ "$ACTION" == capture ]]; then
    start="$(ns)"
    cfip_dp_capture authoritative
    end="$(ns)"
    elapsed="$(ms "$start" "$end")"
    analysis="${CFIP_DP_MARK_ANALYSIS_JSON:-}"
    if [[ -z "$analysis" ]]; then
        analysis='{"applicability":"not_present_in_baseline","reasonCode":"field_absent","candidates":[],"checkedCount":0,"totalCount":0,"scopeComplete":false}'
    fi
    SCOPE_COUNT="$(printf '%s' "${CFIP_DP_SCOPE_JSON:-[]}" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"
    ROOT="$ROOT" CASE="$CASE" BUDGET="$BUDGET" MODE="$CFIP_DP_MODE" REASON="$CFIP_DP_REASON" \
      PROVEN="$CFIP_DP_PROVEN" ELAPSED="$elapsed" ROLE="${CFIP_DP_IDENTITY_DETAIL:-}" \
      MARK="${CFIP_DP_MARK:-}" MASK="${CFIP_DP_MASK:-}" ANALYSIS="$analysis" \
      SCOPE_COUNT="$SCOPE_COUNT" ROUTE_CHECKED="${CFIP_DP_ROUTE_CHECKED:-0}" \
      ROUTE_RC="${CFIP_DP_ROUTE_RC:-99}" SCOPE_COMPLETE="${CFIP_DP_SCOPE_COMPLETE:-false}" \
      python3 - <<'PY'
import json, os
env = os.environ
def raw(name, default):
    value = env.get(name)
    return json.loads(value) if value not in (None, "") else default
out = {
    "root": env["ROOT"], "case": env["CASE"], "budget": int(env["BUDGET"]),
    "mode": env["MODE"], "reason": env["REASON"], "proven": raw("PROVEN", False),
    "role": env.get("ROLE", ""), "mark": env.get("MARK", ""), "mask": env.get("MASK", ""),
    "captureMs": float(env["ELAPSED"]), "scopeCount": int(env["SCOPE_COUNT"]),
    "routeChecked": int(env.get("ROUTE_CHECKED", "0") or 0),
    "routeRc": int(env.get("ROUTE_RC", "99") or 99),
    "scopeComplete": raw("SCOPE_COMPLETE", False),
    "markAnalysis": json.loads(env.get("ANALYSIS") or "null"),
}
print(json.dumps(out, separators=(",", ":")))
PY
    exit 0
fi

# Optional phase breakdown, used only for a small number of diagnostic samples.
scope_start="$(ns)"; scope_json="$(cfip_dp_scope_json)"; scope_end="$(ns)"
cfip_dp_snapshot >/dev/null
json="$CFIP_DP_SNAPSHOT_JSON"
compile_start="$(ns)"; compiled="$(cfip_dp_compile "$json" "$scope_json" true)"; compile_end="$(ns)"
start="$(ns)"; cfip_dp_capture authoritative; end="$(ns)"
capture_ms="$(ms "$start" "$end")"
check_start="$(ns)"; check_rc=0; cfip_dp_check >/dev/null || check_rc=$?; check_end="$(ns)"
check_ms="$(ms "$check_start" "$check_end")"
analysis_ms="null"
analysis_json="null"
if declare -F cfip_dp_mark_analysis_json >/dev/null; then
    analysis_start="$(ns)"
    analysis_json="$(cfip_dp_mark_analysis_json "$compiled" "$scope_json" true 4)"
    analysis_end="$(ns)"
    analysis_ms="$(ms "$analysis_start" "$analysis_end")"
fi
CASE="$CASE" BUDGET="$BUDGET" CAPTURE="$capture_ms" \
  COMPILE="$(ms "$compile_start" "$compile_end")" SCOPE="$(ms "$scope_start" "$scope_end")" \
  CHECK="$check_ms" CHECK_RC="$check_rc" ANALYSIS_MS="$analysis_ms" \
  ANALYSIS_JSON="${analysis_json:-null}" ROUTE_CHECKED="${CFIP_DP_ROUTE_CHECKED:-0}" \
  python3 - <<'PY'
import json, os
env = os.environ
analysis = env.get("ANALYSIS_MS", "null")
out = {
    "case": env["CASE"], "budget": int(env["BUDGET"]),
    "phases": {
        "scopeMs": float(env["SCOPE"]), "compileMs": float(env["COMPILE"]),
        "captureMs": float(env["CAPTURE"]), "checkMs": float(env["CHECK"]),
        "markAnalysisMs": None if analysis == "null" else float(analysis),
    },
    "checkRc": int(env["CHECK_RC"]),
    "routeCheckedAfterLastOperation": int(env.get("ROUTE_CHECKED", "0") or 0),
    "lastMarkAnalysis": json.loads(env.get("ANALYSIS_JSON") or "null"),
}
print(json.dumps(out, separators=(",", ":")))
PY
