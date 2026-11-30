#!/usr/bin/env bash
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
cfip_hosts_read_configured_domains "$TMP/none.json" || fail 'missing option treated as read failure'
jq -e '.==[]' "$TMP/none.json" >/dev/null || fail 'missing option was not empty'

# One domain.
uci_real add_list cf_ip.hosts.domains=api.example.org
uci_real commit cf_ip
cfip_hosts_read_configured_domains "$TMP/one.json" || fail 'single domain read failed'
jq -e '.==["api.example.org"]' "$TMP/one.json" >/dev/null || fail 'single domain mismatch'

# Multiple domains are stored on one `uci show` line and `uci get` may return
# them whitespace-separated; they must not be decoded as one name.
uci_real add_list cf_ip.hosts.domains=cdn.example.org
uci_real commit cf_ip
cfip_hosts_read_configured_domains "$TMP/many.json" || fail 'multi-domain read failed'
jq -e '.==["api.example.org","cdn.example.org"]' "$TMP/many.json" >/dev/null || fail 'multi-domain list was mangled'

# A broken UCI read must not clear an existing output file.
printf '%s\n' '["sentinel.example.org"]' >"$TMP/keep.json"
uci() { return 1; }
if cfip_hosts_read_configured_domains "$TMP/keep.json"; then fail 'read failure reported success'; fi
[[ "$(cat "$TMP/keep.json")" == '["sentinel.example.org"]' ]] || fail 'read failure cleared the list'
uci() { uci_real "$@"; }

echo 'PASS real UCI single/multi-domain decoding and read-failure handling'
