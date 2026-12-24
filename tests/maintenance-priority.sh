#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Real Linux PID files and locks, isolated from UCI, network, and system cron.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
if [[ ! -d /proc/self/fd ]] || ! command -v flock >/dev/null; then
    echo 'SKIP maintenance priority needs Linux procfs and flock'
    exit 0
fi
if [[ -z "${1:-}" ]]; then
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    export CFIP_RUNTIME_DIR="$tmp/runtime" CFIP_STATUS_DIR="$tmp/status" CFIP_LOG_FILE="$tmp/log"
    export CFIP_LIB_DIR="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
fi
source "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
if [[ "${1:-}" == --maintenance ]]; then
    acquire_lock
    trap release_lock EXIT
    CFIP_MAINTENANCE_ACTIVE=1
    touch "$CFIP_RUNTIME_DIR/started"
    if [[ "${CFIP_TEST_MANUAL:-0}" == 1 ]]; then
        sleep 5
        exit 0
    fi
    sleep "${CFIP_TEST_SLOW_SECONDS:-1}"
    for ((i=0;i<10;i++)); do
        if cfip_maintenance_should_yield; then
            touch "$CFIP_RUNTIME_DIR/yielded"
            exit 0
        fi
        sleep 1
    done
    exit 1
fi
bash "$0" --maintenance &
worker=$!
for ((i=0;i<10;i++)); do
    [[ -f "$CFIP_RUNTIME_DIR/started" ]] && break
    sleep 1
done
test -f "$CFIP_RUNTIME_DIR/started"
cfip_acquire_run_lock
wait "$worker"
test -f "$CFIP_RUNTIME_DIR/yielded"
test "$(cat "$CFIP_LOCK_DIR/pid")" = "$$"
if cfip_acquire_run_lock; then echo 'duplicate writer admitted'; exit 1; fi
release_lock
echo 'PASS maintenance yields to a run without concurrent writers'

# A slow indivisible step must return a busy response within the manual
# startup window. No late worker may start after the RPC has returned.
rm -f "$CFIP_RUNTIME_DIR/started"
CFIP_TEST_MANUAL=1 bash "$0" --maintenance &
worker=$!
for ((i=0;i<10;i++)); do
    [[ -f "$CFIP_RUNTIME_DIR/started" ]] && break
    sleep 1
done
test -f "$CFIP_RUNTIME_DIR/started"
if CFIP_RUN_ACK_FD=3 cfip_acquire_run_lock; then echo 'late manual start'; exit 1; fi
test "$CF_IP_WRITER_LOCK_ERROR" = lock_busy
wait "$worker"
test ! -e "$CFIP_LOCK_DIR"
echo 'PASS manual start returns busy without a delayed duplicate'

# Keep all unprocessed items exactly once, including previously deferred ones.
CFIP_MAINTENANCE_ACTIVE=1
checks=0
cfip_maintenance_should_yield(){ checks=$((checks+1)); ((checks >= 2)); }
cfip_rill_lineage_id(){ :; }
cfip_rill_context_fingerprint(){ :; }
cfip_rill_feedback_ledger_status(){ :; }
mkdir -p "$CFIP_STATUS_DIR"
jsonq -n '[range(0;4)|{decision:{},outcome:{},decisionId:tostring,dueAt:(if .==0 then 9999999999 else 1 end)}]' >"$CFIP_RILL_PENDING_FILE"
cfip_rill_process_pending_feedback
jsonq -e 'map(.decisionId)==["0","1","2","3"]' "$CFIP_RILL_PENDING_FILE" >/dev/null
echo 'PASS queue handoff preserves deferred and untouched feedback in order'

# Do not replace the aggregate with a partial list when a measurement arrives.
checks=0
CFIP_IP_TYPE=ipv4
CFIP_BUILTIN_SOURCES="ipdb-bestcf-v4 dustinwin-bestcf-ctcc"
CFIP_SOURCE_CACHE_DIR="$tmp/cache"
CFIP_SOURCE_RUNTIME_DIR="$tmp/sources"
uci(){ return 1; }
cfip_source_download(){
    echo fetch >>"$CFIP_RUNTIME_DIR/fetches"
    printf '104.18.1.1\n104.18.1.2\n' >"$2"
}
echo '[{"id":"previous"}]' >"$tmp/status-list"
cfip_collect_enabled_sources "$tmp/pool" "$tmp/status-list"
test "$(wc -l <"$CFIP_RUNTIME_DIR/fetches")" -eq 1
jsonq -e '.[0].id=="previous"' "$tmp/status-list" >/dev/null
CFIP_MAINTENANCE_ACTIVE=0
CFIP_SOURCE_PREFER_CACHE=1 cfip_collect_enabled_sources "$tmp/pool" "$tmp/status-list"
test "$(wc -l <"$CFIP_RUNTIME_DIR/fetches")" -eq 2
jsonq -e 'length==2 and all(.[];.success)' "$tmp/status-list" >/dev/null
echo 'PASS partial source refresh leaves prior status and resumes from cache'
