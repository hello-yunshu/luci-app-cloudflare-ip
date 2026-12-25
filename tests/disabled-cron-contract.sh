#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INIT="$ROOT/package/luci-app-cloudflare-ip/root/etc/init.d/cf_ip"
awk '/if \[ "\$enabled" -eq 0 \]; then/{seen=1} seen && /cf_ip_cron_remove/{found=1} seen && /return 0/{exit(found ? 0 : 1)} END{if (!seen) exit 1}' "$INIT"
grep -Fq 'sleep 20; "$CF_IP_AUTO_BIN" --hosts-sync' "$INIT" || { echo 'missing one delayed boot Hosts recovery' >&2; exit 1; }
[[ "$(grep -c 'sleep 20; "\$CF_IP_AUTO_BIN" --hosts-sync' "$INIT")" == 1 ]] || { echo 'boot recovery retry must be bounded to one' >&2; exit 1; }
grep -Fq 'cfip_init_rpc_cli dns-retry' "$INIT" || { echo 'boot retry must ask the rpc CLI whether dnsmasq conf-dir is missing' >&2; exit 1; }
RPC_CLI="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/cfip-rpc-cli.uc"
UCODE_BIN="${CFIP_UCODE_BIN:-$(command -v ucode || true)}"
[[ -n "$UCODE_BIN" && -x "$UCODE_BIN" ]] || { echo 'ucode is required to verify the dns-retry contract' >&2; exit 1; }
printf '{"dnsRetryRequired":true}\n' | "$UCODE_BIN" "$RPC_CLI" dns-retry >/dev/null || {
    echo 'dns-retry must report a missing dnsmasq conf-dir as retryable' >&2; exit 1;
}
if printf '{"dnsRetryRequired":false}\n' | "$UCODE_BIN" "$RPC_CLI" dns-retry >/dev/null; then
    echo 'dns-retry must not retry when the dnsmasq conf-dir is already present' >&2; exit 1;
fi
[[ "$(grep -c 'migration.json' "$INIT")" == 1 ]] || { echo 'init must own exactly one post-start migration notice cleanup' >&2; exit 1; }
write_line="$(grep -n '"\$CF_IP_AUTO_BIN" --write-status-held' "$INIT" | head -n1 | cut -d: -f1)"
clear_line="$(grep -n 'rm -f "\$CF_IP_STATUS_DIR/migration.json"' "$INIT" | head -n1 | cut -d: -f1)"
[[ -n "$write_line" && -n "$clear_line" && "$clear_line" -gt "$write_line" ]] || { echo 'migration notice cleared before successful start/status write' >&2; exit 1; }
echo 'Disabled configuration removes stale cron entries, bounded boot Hosts recovery and post-start migration acknowledgement contract passed'
