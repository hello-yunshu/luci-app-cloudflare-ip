#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_HOSTS_TESTING=1 CFIP_HOSTS_FILE="$TMP/hosts" CFIP_RUNTIME_DIR="$TMP/runtime"
export CFIP_STATUS_DIR="$TMP/status" CFIP_HOSTS_RESULT_FILE="$TMP/status/hosts-result.json"
export CFIP_HOSTS_STATUS_FILE="$TMP/status/hosts-status.json"
export CFIP_HOSTS_OWNERSHIP_FILE="$TMP/status/hosts-block.sha256"
export CFIP_HOSTS_PREIMAGE_FILE="$TMP/status/hosts-preimage" CFIP_HOSTS_PREIMAGE_META_FILE="$TMP/status/hosts-preimage.meta"
export CFIP_HOSTS_DNSMASQ_CONF="$TMP/missing-dnsmasq.conf" CFIP_HOSTS_DNSMASQ_CONF_DIR="$TMP/missing-dnsmasq.d"
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR" "$TMP/bin"
pidof() { :; }
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/source.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/hosts.sh"

cat >"$CFIP_HOSTS_FILE" <<'HOSTS'
127.0.0.1 localhost
HOSTS
cat >"$TMP/bin/uci" <<'UCI'
#!/bin/sh
case "$*" in
  '-q show cf_ip') printf '%s\n' 'cf_ip.hosts=hosts' ;;
  '-q get cf_ip.hosts.binding') printf '%s\n' 'api.cfi-gate.org=1 cdn.cfi-gate.org=1' ;;
  *) exit 1 ;;
esac
UCI
chmod +x "$TMP/bin/uci"
export PATH="$TMP/bin:$PATH"
printf '%s\n' '[{"domain":"api.cfi-gate.org","count":"1"},{"domain":"cdn.cfi-gate.org","count":"1"}]' >"$TMP/bindings.json"
printf '%s\n' '[{"ip":"104.16.12.8","family":"ipv4"},{"ip":"2606:4700::6810:c08","family":"ipv6"}]' >"$TMP/selected.json"

CFIP_HOSTS_ENABLED=true
TEST_FINGERPRINT=trusted-context
TARGETS='api.cfi-gate.org,cdn.cfi-gate.org'
cfip_reuse_config_fingerprint() { printf '%s\n' "$TEST_FINGERPRINT"; }
cfip_hosts_publish_final "$TMP/selected.json" run-trusted "$TEST_FINGERPRINT" "$TARGETS"
jsonq -e '.schemaVersion==2 and .verified==true and .runId=="run-trusted" and .contextFingerprint=="trusted-context" and (.ips|length)==2 and .targetDomains==["api.cfi-gate.org","cdn.cfi-gate.org"]' "$CFIP_HOSTS_RESULT_FILE" >/dev/null
[[ "$(ls -ldn "$CFIP_HOSTS_RESULT_FILE" | awk '{print $1}')" == -rw------- ]]
grep -Fqx '104.16.12.8 api.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '104.16.12.8 cdn.cfi-gate.org' "$CFIP_HOSTS_FILE"
[[ "$(jsonq -r '.state' "$CFIP_HOSTS_STATUS_FILE")" == synced ]]
first="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')"
cfip_hosts_publish_final "$TMP/selected.json" run-identical "$TEST_FINGERPRINT" "$TARGETS"
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$first" ]]
[[ "$(jsonq -r '.fileChanged' "$CFIP_HOSTS_STATUS_FILE")" == false ]]

TEST_FINGERPRINT=changed-context
cfip_hosts_apply_config "$TMP/bindings.json" true "$TMP/selected.json" "$TMP/apply-bindings.json" "$TMP/apply-selected.json"
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$first" ]]
jsonq -e '.state=="waiting" and .mappingStale==true and (.mappings|length)==2' "$CFIP_HOSTS_STATUS_FILE" >/dev/null

echo 'PASS trusted final result publication, idempotent no-write, and stale-context preservation'
