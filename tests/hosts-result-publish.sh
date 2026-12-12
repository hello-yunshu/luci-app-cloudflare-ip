#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_HOSTS_TESTING=1 CFIP_HOSTS_FILE="$TMP/hosts" CFIP_RUNTIME_DIR="$TMP/runtime"
export CFIP_STATUS_DIR="$TMP/status" CFIP_HOSTS_RESULT_FILE="$TMP/status/hosts-result.json"
export CFIP_HOSTS_STATUS_FILE="$TMP/status/hosts-status.json"
export CFIP_HOSTS_OWNERSHIP_FILE="$TMP/status/hosts-block.sha256"
export CFIP_HOSTS_PREIMAGE_FILE="$TMP/status/hosts-preimage" CFIP_HOSTS_PREIMAGE_META_FILE="$TMP/status/hosts-preimage.meta"
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR" "$TMP/bin"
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
  '-q get cf_ip.hosts.domains') printf '%s\n' 'api.cfi-gate.org' 'cdn.cfi-gate.org' ;;
  *) exit 1 ;;
esac
UCI
chmod +x "$TMP/bin/uci"
export PATH="$TMP/bin:$PATH"
printf '%s\n' '["api.cfi-gate.org","cdn.cfi-gate.org"]' >"$TMP/domains.json"
printf '%s\n' '[{"ip":"104.16.12.8","family":"ipv4"},{"ip":"2606:4700::6810:c08","family":"ipv6"}]' >"$TMP/selected.json"

CFIP_HOSTS_ENABLED=true
CFIP_HOSTS_IP_COUNT=1
TEST_FINGERPRINT=trusted-context
cfip_reuse_config_fingerprint() { printf '%s\n' "$TEST_FINGERPRINT"; }
cfip_hosts_publish_final "$TMP/selected.json" run-trusted "$TEST_FINGERPRINT"
jq -e '.runId=="run-trusted" and .contextFingerprint=="trusted-context" and (.ips|length)==2' "$CFIP_HOSTS_RESULT_FILE" >/dev/null
[[ "$(ls -ldn "$CFIP_HOSTS_RESULT_FILE" | awk '{print $1}')" == -rw------- ]]
grep -Fqx '104.16.12.8 api.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '104.16.12.8 cdn.cfi-gate.org' "$CFIP_HOSTS_FILE"
[[ "$(jq -r '.state' "$CFIP_HOSTS_STATUS_FILE")" == synced ]]
first="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')"
cfip_hosts_publish_final "$TMP/selected.json" run-identical "$TEST_FINGERPRINT"
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$first" ]]
[[ "$(jq -r '.fileChanged' "$CFIP_HOSTS_STATUS_FILE")" == false ]]

TEST_FINGERPRINT=changed-context
cfip_hosts_apply_config "$TMP/domains.json" 1 true "$TMP/empty.json" "$TMP/apply-domains.json" "$TMP/apply-selected.json"
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$first" ]]
jq -e '.state=="waiting" and .mappingStale==true and (.mappings|length)==2' "$CFIP_HOSTS_STATUS_FILE" >/dev/null

echo 'PASS trusted final result publication, idempotent no-write, and stale-context preservation'
