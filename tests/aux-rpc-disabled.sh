#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Auxiliary/read-only RPCs must work before anything is configured.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/state"
cat >"$TMP/bin/uci" <<'UCI'
#!/bin/sh
args="$*"
case "$args" in
  *"get cf_ip.main.enabled"*) echo 0 ;;
  *"get cf_ip.main.validation_domains"*) echo "" ;;
  *"get cf_ip.main.ip_count"*) echo 4 ;;
  *"get cf_ip.main.ip_type"*) echo ipv4 ;;
  *"get cf_ip.main.speedtest_protocol"*) echo tcp ;;
  *"get cf_ip.main.work_dir"*) echo /usr/bin ;;
  *"get cf_ip.rill.enabled"*) echo 0 ;;
  *"get cf_ip.rill.state_file"*) echo /etc/cf_ip/rill-state.json ;;
  *"show cf_ip.main.builtin_sources"*) echo "cf_ip.main.builtin_sources=cloudflare-official-v4" ;;
  *"get "*) echo "" ;;
  *) exit 0 ;;
esac
UCI
chmod +x "$TMP/bin/uci"

run_cli() {
    PATH="$TMP/bin:$PATH" \
    CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip" \
    CFIP_STATUS_DIR="$TMP/state" CFIP_RUNTIME_DIR="$TMP/run" CFIP_LOG_FILE="$TMP/log" \
    CFIP_WORK_DIR=/usr/bin \
    CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json" \
    "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2" "$@"
}

run_cli --publisher-status | jsonq -e 'has("state")' >/dev/null
run_cli --adaptive-status | jsonq -e '.success==true' >/dev/null
run_cli --rill-diagnostics | jsonq -e '.success==true and .runtime.state=="disabled" and .runtime.protocolChannel==null and (.runtime.packageChannel|type=="string")' >/dev/null
run_cli --rill-self-check | jsonq -e '.success==false and .status.state=="disabled" and .status.protocolChannel==null and (.status.packageChannel|type=="string")' >/dev/null
# Hosts-backed auxiliary RPCs must answer too, even before any run happened.
run_cli --hosts-status | jsonq -e '.success==true and .state=="disabled" and .canSync==false' >/dev/null
echo 'PASS auxiliary RPCs work with the engine disabled and no verification domain configured'
