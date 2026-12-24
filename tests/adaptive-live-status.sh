#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip" CFIP_STATUS_DIR="$TMP/status" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_LOG_FILE="$TMP/log" CFIP_INIT_DIR="$TMP/init"
mkdir -p "$CFIP_STATUS_DIR" "$CFIP_RUNTIME_DIR"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
uci() {
 case "$*" in
 '-q get cf_ip.main.enabled') echo 1 ;;
 '-q get cf_ip.main.validation_domains') echo "${domain:-one.example}" ;;
 '-q get cf_ip.main.adaptive_measurement_mode') echo guarded ;;
 '-q get cf_ip.rill.state_file') echo "$TMP/status/learner/state.json" ;;
 '-q show cf_ip.main') echo cf_ip.main=service ;;
 *) return 1 ;;
 esac
}
echo '{"schemaVersion":2,"adaptiveMeasurement":{"effectiveMode":"guarded"}}' >"$CFIP_STATUS_FILE"
cmd_adaptive_status >"$TMP/one"
cmd_status >"$TMP/general"
jsonq -e --slurpfile dedicated "$TMP/one" '
    .configValid==true and .adaptiveMeasurement.effectiveMode=="shadow" and
    (.adaptiveMeasurement.contextFingerprint|length)==64 and
    .adaptiveMeasurement.contextFingerprint==$dedicated[0].adaptiveMeasurement.contextFingerprint' "$TMP/general" >/dev/null
domain=two.example
cmd_status >"$TMP/new"
cmd_adaptive_status >"$TMP/new-dedicated"
jsonq -e --slurpfile old "$TMP/general" --slurpfile current "$TMP/new-dedicated" '
    .adaptiveMeasurement.contextFingerprint!=$old[0].adaptiveMeasurement.contextFingerprint and
    .adaptiveMeasurement.contextFingerprint==$current[0].adaptiveMeasurement.contextFingerprint' "$TMP/new" >/dev/null
jsonq -e '.adaptiveMeasurement.effectiveMode=="guarded"' "$CFIP_STATUS_FILE" >/dev/null
echo 'General and adaptive status reflect live configuration without mutating the snapshot'
