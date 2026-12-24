#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Real UCI list decoding for the Hosts domain option. Runs only where the
# OpenWrt `uci` CLI is available; otherwise reports SKIP without claiming a pass.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
if ! command -v uci >/dev/null 2>&1; then
    echo 'SKIP real uci CLI is not available in this environment'
    exit 0
fi
export CFIP_HOSTS_TESTING=1 CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_STATUS_DIR="$TMP/status"
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR" "$TMP/config"
: >"$TMP/config/cf_ip"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/hosts.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }
uci_real() { command uci -c "$TMP/config" "$@"; }
uci() { uci_real "$@"; }

uci_real set cf_ip.hosts=hosts
uci_real set cf_ip.hosts.enabled=1

# No option: an empty list, not a read failure.
cfip_hosts_read_configured_bindings "$TMP/none.json" || fail 'missing option treated as read failure'
jsonq -e '.==[]' "$TMP/none.json" >/dev/null || fail 'missing option was not empty'

# One domain.
uci_real add_list cf_ip.hosts.domains=api.cfi-gate.org
uci_real commit cf_ip
cfip_hosts_read_configured_bindings "$TMP/one.json" || fail 'single domain read failed'
jsonq -e '.==[{"domain":"api.cfi-gate.org","count":"1"}]' "$TMP/one.json" >/dev/null || fail 'single domain mismatch'

# Multiple domains are stored on one `uci show` line and `uci get` may return
# them whitespace-separated; they must not be decoded as one name.
uci_real add_list cf_ip.hosts.domains=cdn.cfi-gate.org
uci_real commit cf_ip
cfip_hosts_read_configured_bindings "$TMP/many.json" || fail 'multi-domain read failed'
jsonq -e 'map(.domain)==["api.cfi-gate.org","cdn.cfi-gate.org"] and all(.count=="1")' "$TMP/many.json" >/dev/null || fail 'multi-domain list was mangled'

# The authoritative per-domain list preserves normalisation and historical
# over-capacity counts without rewriting them during a read.
uci_real delete cf_ip.hosts.domains 2>/dev/null || true
uci_real delete cf_ip.hosts.ip_count 2>/dev/null || true
uci_real delete cf_ip.hosts.binding 2>/dev/null || true
uci_real add_list cf_ip.hosts.binding='Mixed.CFI-GATE.ORG=123'
uci_real add_list cf_ip.hosts.binding='two.cfi-gate.org=all'
uci_real commit cf_ip
cfip_hosts_read_configured_bindings "$TMP/bindings.json" || fail 'new binding list read failed'
jsonq -e 'length==2 and .[0]=={"domain":"mixed.cfi-gate.org","count":"123"} and .[1]=={"domain":"two.cfi-gate.org","count":"all"}' "$TMP/bindings.json" >/dev/null || fail 'new binding list was normalised incorrectly'

# A broken UCI read must not clear an existing output file.
printf '%s\n' '["sentinel.cfi-gate.org"]' >"$TMP/keep.json"
uci() { return 1; }
if cfip_hosts_read_configured_bindings "$TMP/keep.json"; then fail 'read failure reported success'; fi
[[ "$(cat "$TMP/keep.json")" == '["sentinel.cfi-gate.org"]' ]] || fail 'read failure cleared the list'
uci() { uci_real "$@"; }

echo 'PASS real UCI single/multi-domain decoding and read-failure handling'
