#!/usr/bin/env bash
# OpenWrt-only supplemental resolver timing. Uses /tmp fixtures; no package
# installation, UCI changes, firewall changes, real routes or network access.
set -Eeuo pipefail
ROOT="${CFIP_PERF_ROOT:?}"
CASE="${CFIP_PERF_CASE:?}"
BUDGET="${CFIP_PERF_BUDGET:-128}"
WORK="${CFIP_PERF_WORK:?}"
COMMON=/tmp/cfi-perf-openwrt/common
mkdir -p "$WORK/runtime" "$WORK/status"
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
export CFIP_RUNTIME_DIR="$WORK/runtime" CFIP_STATUS_DIR="$WORK/status"
export CFIP_DP_STATE_FILE="$WORK/runtime/measurement-path.json"
export CFIP_LOG_FILE="$WORK/runtime/cf-ip-auto.log"
export CFIP_MARK_RUNTIME_DIR="$WORK/runtime/mark-install"
export CFIP_DP_IDENTITY_ROOT="$COMMON/identity" CFIP_PROBE_EXEC="$COMMON/probe-exec"
export CFIP_MARK_CURL_BIN="$COMMON/mark-bin/cfip-mark-curl"
export CFIP_MARK_CFST_BIN="$COMMON/mark-bin/cfst-mark"
export CFIP_DP_NFT_JSON_FIXTURE="$COMMON/$CASE.json"
export CFIP_IP_TYPE=ipv4 CFIP_BYPASS_PROXY=1
export CFIP_MEASUREMENT_CANDIDATES_FILE="$COMMON/pool-$BUDGET.json"
export CFIP_INPUT_POOL_FILE="$COMMON/pool-$BUDGET.json"
export CFIP_MEASUREMENT_POOL_COMPLETE=true CFIP_MEASUREMENT_TOTAL_COUNT="$BUDGET"
export CFIP_DP_DISABLE_LEGACY_BACKEND_PROBE=1
export CFIP_PERF_IP_LOG="$WORK/ip-calls.txt" CFIP_PERF_COUNT_IP=1
export PATH="/tmp/cfi-perf-openwrt/bin:/usr/bin:/bin"
: >"$CFIP_PERF_IP_LOG"
# shellcheck disable=SC1091
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
start="$(awk '{printf "%.0f", $1 * 1000}' /proc/uptime)"
cfip_dp_capture authoritative
end="$(awk '{printf "%.0f", $1 * 1000}' /proc/uptime)"
ms="$((end-start)).000"
routes="$(grep -c ' route get ' "$CFIP_PERF_IP_LOG" || true)"
VERSION="$(basename "$ROOT")" CASE="$CASE" BUDGET="$BUDGET" MS="$ms" \
  MODE="$CFIP_DP_MODE" REASON="$CFIP_DP_REASON" PROVEN="$CFIP_DP_PROVEN" \
  ROUTES="$routes" ANALYSIS="${CFIP_DP_MARK_ANALYSIS_JSON:-null}" python3 - <<'PY'
import json, os
env = os.environ
out = {
    "version": env["VERSION"], "case": env["CASE"], "budget": int(env["BUDGET"]),
    "captureMs": float(env["MS"]), "mode": env["MODE"], "reason": env["REASON"],
    "proven": json.loads(env.get("PROVEN") or "false"), "routeGet": int(env["ROUTES"]),
    "markAnalysis": json.loads(env.get("ANALYSIS") or "null"),
}
print(json.dumps(out, separators=(",", ":")))
PY
