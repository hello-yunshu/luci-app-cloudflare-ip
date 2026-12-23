#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/_helpers.sh"
RPC="$PKG/root/usr/libexec/rpcd/cf_ip"
for method in status check-env refresh-env run speedtest-status version read-log clear-log ip-history download-cfst self-update start stop restart repair-schedule hosts-status hosts-sync hosts-configure hosts-enable; do grep -q "\"$method\"" "$RPC" || fail "missing RPC $method"; done
grep -q 'CF_IP_AUTO_BIN=' "$RPC"
echo 'RPC surface keeps the documented command set'
