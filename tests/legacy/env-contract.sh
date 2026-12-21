#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/_helpers.sh"
grep -q 'tar_ok' "$PKG/root/usr/bin/cf-ip-auto-v2"
! grep -q 'CFIP_LEGACY_BIN' "$PKG/root/usr/bin/cf-ip-auto-v2"
grep -q 'cfip_env_inventory_json' "$PKG/root/usr/bin/cf-ip-auto-v2"
grep -q 'cfip_env_inventory_json' "$PKG/root/usr/libexec/cf-ip/support.sh"
echo 'legacy environment contract passed'
