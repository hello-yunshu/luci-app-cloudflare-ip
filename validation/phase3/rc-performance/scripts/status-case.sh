#!/usr/bin/env bash
# Run the real cf-ip-auto-v2 --status entry in a controlled host fixture.
set -Eeuo pipefail
ROOT="${CFIP_PERF_ROOT:?}"
BUDGET="${CFIP_PERF_BUDGET:-128}"
HISTORY="${CFIP_PERF_HISTORY:-empty}" # empty | full
WORK="${CFIP_PERF_WORK:?}"
mkdir -p "$WORK/status" "$WORK/runtime"
chmod 700 "$WORK" "$WORK/status" "$WORK/runtime"
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
export CFIP_STATUS_DIR="$WORK/status" CFIP_RUNTIME_DIR="$WORK/runtime"
export CFIP_DP_STATE_FILE="$WORK/runtime/measurement-path.json"
export CFIP_LOG_FILE="$WORK/runtime/cf-ip-auto.log"
export CFIP_MARK_RUNTIME_DIR="$WORK/runtime/mark-install"
export CFIP_MARK_KEY_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip"
export CFIP_DP_IDENTITY_ROOT="/tmp/cfi-perf-common/identity"
export CFIP_PROBE_EXEC="/tmp/cfi-perf-common/probe-exec"
export CFIP_DP_NFT_JSON_FIXTURE="$ROOT/tests/fixtures/measurement-direct-path/daddr_scope.json"
export CFIP_DP_DISABLE_LEGACY_BACKEND_PROBE=1
unset CFIP_RILL_RUNTIME_BIN
export PATH="/tmp/cfi-perf-bin:/usr/bin:/bin"
if [[ "$HISTORY" == full ]]; then
    cp "/tmp/cfi-perf-common/status-$BUDGET.json" "$WORK/status/status.json"
    cp "/tmp/cfi-perf-common/measurement-path-$BUDGET.json" "$WORK/runtime/measurement-path.json"
    cp "/tmp/cfi-perf-common/run-history.ndjson" "$WORK/status/run-history.ndjson"
fi
exec bash "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2" --status
