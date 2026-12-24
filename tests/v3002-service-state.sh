#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RPC="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/rpcd/cf_ip"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
# Extract the state predicates and action body; the full RPC dispatcher would
# execute its argument case and require rpcd's invocation shape.
sed -n '/^cfip_rpc_lib_dir()/,/^}/p;/^cfip_rpc_ucode()/,/^}/p;/^cfip_rpc_cli()/,/^}/p;/^service_running_state()/,/^}/p;/^service_stopped_state()/,/^}/p;/^service_action_unlocked()/,/^}/p;/^repair_schedule_unlocked()/,/^}/p;/^repair_schedule()/,/^}/p' "$RPC" >"$TMP/funcs"
# shellcheck disable=SC1090
source "$TMP/funcs"
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
uci() {
    if [[ "$*" == '-q get cf_ip.main.enabled' ]]; then printf '1\n'; return 0; fi
    return 1
}
CF_IP_AUTO_BIN="$TMP/auto"
cat >"$TMP/auto" <<'SH'
#!/bin/sh
cat "$CFIP_TEST_STATUS"
SH
chmod +x "$CF_IP_AUTO_BIN"
check() {
    local expected="$1" fn="$2"
    if "$fn"; then actual=0; else actual=1; fi
    [[ "$actual" == "$expected" ]] || { echo "FAIL $fn expected rc=$expected got $actual" >&2; exit 1; }
}
printf '%s\n' '{"enabled":true,"scheduleState":"scheduled","schedulingHealthy":true,"active_run":false}' >"$TMP/status"
CFIP_TEST_STATUS="$TMP/status" check 0 service_running_state
printf '%s\n' '{"enabled":true,"running":true,"scheduleState":"missing","schedulingHealthy":false,"active_run":false}' >"$TMP/status"
CFIP_TEST_STATUS="$TMP/status" check 1 service_running_state
printf '%s\n' '{"enabled":true,"scheduleState":"invalid","schedulingHealthy":false,"active_run":true}' >"$TMP/status"
# An active one-off run is observable even if the cron entry is missing.
CFIP_TEST_STATUS="$TMP/status" check 0 service_running_state
printf '%s\n' '{"enabled":false,"scheduleState":"disabled","active_run":true}' >"$TMP/status"
# Stop means scheduling disabled; don't wait for an already acknowledged task.
CFIP_TEST_STATUS="$TMP/status" check 0 service_stopped_state

# Verify cmd_status normalizes UCI 1/0 and keeps an unreadable schedule as
# unknown rather than declaring the service disabled. Isolate the CLI too:
# the RPC predicate's shell function is not exported to this child process.
printf '%s\n' '{"enabled":true,"running":false,"last_result":"success"}' >"$TMP/main-status.json"
mkdir -p "$TMP/statusdir" "$TMP/cli-bin"
cp "$TMP/main-status.json" "$TMP/statusdir/status.json"
cat >"$TMP/cli-bin/uci" <<'UCI'
#!/bin/sh
[ "${1:-}" = -q ] && shift
case "${1:-} ${2:-}" in
  'show cf_ip.main') printf 'cf_ip.main=main\n'; exit 0 ;;
  'show cf_ip')
    printf 'cf_ip.main=main\n'
    printf "cf_ip.main.validation_domains='%s'\n" "${CFIP_TEST_VALIDATION_DOMAINS-verify.cfi-gate.org}"
    printf 'cf_ip.rill=rill\n'
    printf "cf_ip.rill.state_file='/etc/cf_ip/rill-state.json'\n"
    exit 0 ;;
  'get cf_ip.main.enabled') printf '1\n'; exit 0 ;;
  'get cf_ip.main.cron_interval') printf '6h\n'; exit 0 ;;
  'get cf_ip.main.validation_domains') printf '%s\n' "${CFIP_TEST_VALIDATION_DOMAINS-verify.cfi-gate.org}"; exit 0 ;;
  'get cf_ip.hosts.enabled') printf '0\n'; exit 0 ;;
  'get cf_ip.rill.state_file') printf '/etc/cf_ip/rill-state.json\n'; exit 0 ;;
  *) exit 1 ;;
esac
UCI
chmod +x "$TMP/cli-bin/uci"
printf '%s\n' '0 */6 * * * /usr/bin/cf-ip-auto --run >/dev/null 2>&1 # cf_ip managed' >"$TMP/crontab"
printf '%s\n' '3,8,13,18,23,28,33,38,43,48,53,58 * * * * /usr/bin/cf-ip-auto --maintenance >/dev/null 2>&1 # cf_ip managed' >>"$TMP/crontab"
status_out="$(PATH="$TMP/cli-bin:$PATH" CFIP_CRONTAB_FILE="$TMP/crontab" \
    CFIP_TXN_RESULT_FILE="$TMP/no-txn" CFIP_TEST_VALIDATION_DOMAINS=verify.cfi-gate.org \
    CFIP_LOG_FILE="$TMP/log" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_STATUS_DIR="$TMP/statusdir" \
    CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip" \
    bash "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2" --status)"
jsonq -e '.enabled==true and .scheduleState=="scheduled" and .configValid==true and .schedulingHealthy==true' <<<"$status_out" >/dev/null || { echo "$status_out"; exit 1; }
invalid_out="$(PATH="$TMP/cli-bin:$PATH" CFIP_CRONTAB_FILE="$TMP/crontab" \
    CFIP_TXN_RESULT_FILE="$TMP/no-txn" CFIP_TEST_VALIDATION_DOMAINS='' \
    CFIP_LOG_FILE="$TMP/log" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_STATUS_DIR="$TMP/statusdir" \
    CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip" \
    bash "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2" --status)"
jsonq -e '.scheduleState=="scheduled" and .configValid==false and .schedulingHealthy==false' <<<"$invalid_out" >/dev/null || { echo "$invalid_out"; exit 1; }

# Explicit start must persist enabled=1 before invoking init and confirm via
# the scheduled contract. This is the migration pause recovery path.
cat >"$TMP/init" <<'INIT'
#!/bin/sh
printf '%s\n' "$1" >>"$CFIP_TEST_INIT_CALLS"
exit 0
INIT
chmod +x "$TMP/init"
INIT_SCRIPT="$TMP/init"
export CFIP_TEST_INIT_CALLS="$TMP/init-calls"
: >"$CFIP_TEST_INIT_CALLS"
uci() {
    printf '%s\n' "$*" >>"$TMP/uci-calls"
    case "$1" in
        set|commit) return 0 ;;
        *) if [[ "$*" == '-q get cf_ip.main.enabled' ]]; then printf '1\n'; return 0; fi; return 1 ;;
    esac
}
printf '%s\n' '{"enabled":true,"scheduleState":"scheduled","schedulingHealthy":true,"active_run":false}' >"$TMP/status"
CFIP_TEST_STATUS="$TMP/status" service_action_unlocked start >"$TMP/start-result.json"
jsonq -e '.success==true and .running==true' "$TMP/start-result.json" >/dev/null || { cat "$TMP/start-result.json"; exit 1; }
grep -Fqx 'set cf_ip.main.enabled=1' "$TMP/uci-calls" || { cat "$TMP/uci-calls"; exit 1; }
grep -Fqx 'commit cf_ip' "$TMP/uci-calls" || exit 1
grep -Fxq enable "$CFIP_TEST_INIT_CALLS" && grep -Fxq start "$CFIP_TEST_INIT_CALLS" || { cat "$CFIP_TEST_INIT_CALLS"; exit 1; }
printf '%s\n' '{"enabled":false,"scheduleState":"disabled","active_run":false}' >"$TMP/status"
CFIP_TEST_STATUS="$TMP/status" service_action_unlocked stop >"$TMP/stop-result.json"
jsonq -e '.success==true and .running==false' "$TMP/stop-result.json" >/dev/null || { cat "$TMP/stop-result.json"; exit 1; }
grep -Fqx 'set cf_ip.main.enabled=0' "$TMP/uci-calls" || exit 1
# Schedule repair validates the committed configuration, then uses the real
# init start reconciler under the writer lock. It must not touch UCI itself.
uci() {
    case "$1" in
        set|commit) echo "UNEXPECTED UCI $*" >&2; return 1 ;;
    esac
    if [[ "$*" == *'get cf_ip.main.enabled'* ]]; then printf '%s
' "${CFIP_TEST_ENABLED:-1}"; return 0; fi
    return 1
}
sleep() { :; }
CF_IP_AUTO_BIN="$TMP/repair-auto"
cat >"$TMP/repair-auto" <<'SH'
#!/bin/sh
case "$1" in
    --validate-config) cat "$CFIP_TEST_VALIDATION" ;;
    --status) cat "$CFIP_TEST_STATUS" ;;
    *) exit 1 ;;
esac
SH
chmod +x "$CF_IP_AUTO_BIN"
INIT_SCRIPT="$TMP/repair-init"
cat >"$INIT_SCRIPT" <<'INIT'
#!/bin/sh
printf '%s
' "$1" >>"$CFIP_TEST_REPAIR_CALLS"
exit "${CFIP_TEST_INIT_RC:-0}"
INIT
chmod +x "$INIT_SCRIPT"
export CFIP_TEST_REPAIR_CALLS="$TMP/repair-calls"
export CFIP_TEST_VALIDATION="$TMP/validation"
export CFIP_TEST_STATUS="$TMP/repair-status"
CFIP_TEST_LOCK_STATE="$TMP/lock-state"
cf_ip_rpc_lock_acquire() {
    printf 'acquire:' >>"$CFIP_TEST_LOCK_STATE"
    if [[ "${CFIP_TEST_LOCK_RC:-0}" -ne 0 ]]; then CF_IP_WRITER_LOCK_ERROR=busy; CF_IP_WRITER_LOCK_RC=1; return 1; fi
    return 0
}
cf_ip_rpc_lock_release() { printf 'release:' >>"$CFIP_TEST_LOCK_STATE"; return 0; }
printf '%s
' '{"success":true,"valid":true}' >"$CFIP_TEST_VALIDATION"
printf '%s
' '{"enabled":true,"scheduleState":"scheduled","schedulingHealthy":true,"active_run":false}' >"$CFIP_TEST_STATUS"
: >"$CFIP_TEST_REPAIR_CALLS"; : >"$CFIP_TEST_LOCK_STATE"
CFIP_TEST_ENABLED=1 repair_schedule >"$TMP/repair-ok.json"
jsonq -e '.success==true and .action=="repair-schedule" and .running==true' "$TMP/repair-ok.json" >/dev/null || { cat "$TMP/repair-ok.json"; exit 1; }
grep -Fqx start "$CFIP_TEST_REPAIR_CALLS" || { cat "$CFIP_TEST_REPAIR_CALLS"; exit 1; }
[ "$(cat "$CFIP_TEST_LOCK_STATE")" = 'acquire:release:' ] || { cat "$CFIP_TEST_LOCK_STATE"; exit 1; }

: >"$CFIP_TEST_REPAIR_CALLS"; : >"$CFIP_TEST_LOCK_STATE"
printf '%s
' '{"success":true,"valid":false,"error":"invalid schedule"}' >"$CFIP_TEST_VALIDATION"
CFIP_TEST_ENABLED=1 repair_schedule >"$TMP/repair-invalid.json"
jsonq -e '.success==false and .error=="invalid_configuration" and .configError=="invalid schedule"' "$TMP/repair-invalid.json" >/dev/null || { cat "$TMP/repair-invalid.json"; exit 1; }
[ ! -s "$CFIP_TEST_REPAIR_CALLS" ] || { echo 'invalid configuration reached init' >&2; exit 1; }

: >"$CFIP_TEST_REPAIR_CALLS"; : >"$CFIP_TEST_LOCK_STATE"
printf '%s
' '{"success":true,"valid":true}' >"$CFIP_TEST_VALIDATION"
CFIP_TEST_ENABLED=0 repair_schedule >"$TMP/repair-disabled.json"
jsonq -e '.success==false and .error=="service_disabled"' "$TMP/repair-disabled.json" >/dev/null || { cat "$TMP/repair-disabled.json"; exit 1; }
[ ! -s "$CFIP_TEST_REPAIR_CALLS" ] || { echo 'disabled service reached init' >&2; exit 1; }

: >"$CFIP_TEST_REPAIR_CALLS"; : >"$CFIP_TEST_LOCK_STATE"
CFIP_TEST_ENABLED=1 CFIP_TEST_LOCK_RC=1 repair_schedule >"$TMP/repair-busy.json"
jsonq -e '.success==false and .error=="busy"' "$TMP/repair-busy.json" >/dev/null || { cat "$TMP/repair-busy.json"; exit 1; }
[ ! -s "$CFIP_TEST_REPAIR_CALLS" ] || { echo 'busy repair reached init' >&2; exit 1; }

: >"$CFIP_TEST_REPAIR_CALLS"; : >"$CFIP_TEST_LOCK_STATE"
CFIP_TEST_ENABLED=1 CFIP_TEST_INIT_RC=1 repair_schedule >"$TMP/repair-init-fail.json"
jsonq -e '.success==false and .error=="init_action_failed" and .rc==1' "$TMP/repair-init-fail.json" >/dev/null || { cat "$TMP/repair-init-fail.json"; exit 1; }

: >"$CFIP_TEST_REPAIR_CALLS"; : >"$CFIP_TEST_LOCK_STATE"
printf '%s
' '{"enabled":true,"scheduleState":"missing","schedulingHealthy":false,"active_run":false}' >"$CFIP_TEST_STATUS"
CFIP_TEST_ENABLED=1 repair_schedule >"$TMP/repair-missing.json"
jsonq -e '.success==false and .error=="schedule_not_repaired"' "$TMP/repair-missing.json" >/dev/null || { cat "$TMP/repair-missing.json"; exit 1; }
echo 'PASS v3.0.0-2 RPC start/stop state, explicit UCI switch, normalized current status and schedule repair'
