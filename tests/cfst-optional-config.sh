#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-legacy"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
uci() { return 1; }
load_uci_config
STATUS_DIR="$tmp"
CFST_DIR="$tmp"
touch "$tmp/$BINARY_NAME"
chmod +x "$tmp/$BINARY_NAME"
cfst_update_check_due
if cfst_update_check_due; then echo "Repeated check within 24h"; exit 1; fi
echo 1 >"$tmp/cfst-last-update-check"
cfst_update_check_due
