#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"

CFIP_VALIDATION_DOMAINS=example.com
CFIP_CRON_INTERVAL=custom
uci_get() {
    if [[ "$1" == cf_ip.main.cron_custom ]]; then
        printf '%s' '*/15 * * * *'
    else
        printf '%s' "${2:-}"
    fi
}
validate_config

uci_get() {
    if [[ "$1" == cf_ip.main.cron_custom ]]; then
        printf '%s' '61m'
    else
        printf '%s' "${2:-}"
    fi
}
if validate_config; then
    echo 'invalid custom cron was accepted' >&2
    exit 1
fi

# A run without any real target domain cannot validate a candidate.
uci_get() { printf '%s' "${2:-}"; }
CFIP_CRON_INTERVAL=6h
CFIP_VALIDATION_DOMAINS=''
CFIP_TARGET_DOMAINS=''
if validate_config run; then
    echo 'run without a verification domain was accepted' >&2
    exit 1
fi
[[ "$CFIP_TARGET_DOMAINS" == '' ]]
# Saving with the service disabled still allows an empty target list.
validate_config save || { echo 'save without a verification domain was rejected' >&2; exit 1; }
CFIP_VALIDATION_DOMAINS='  example.com  '
validate_config run || { echo 'a valid verification domain was rejected' >&2; exit 1; }
[[ "$CFIP_TARGET_DOMAINS" == example.com ]]

echo 'semantic configuration validation contract passed'
