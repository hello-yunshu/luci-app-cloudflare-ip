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
mkdir -p "$TMP/bin" "$TMP/status"
cat >"$TMP/bin/uci" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == -q ]] && shift
if [[ "${UCI_READ_FAIL:-0}" == 1 ]]; then exit 2; fi
case "$1" in
  get) printf '%s\n' "${UCI_HOSTS_ENABLED:-0}" ;;
  show) exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$TMP/bin/uci"
export PATH="$TMP/bin:$PATH"
export CFIP_HOSTS_FILE="$TMP/hosts" CFIP_HOSTS_STATUS_FILE="$TMP/status/hosts-status.json"
printf '127.0.0.1 localhost\n' >"$CFIP_HOSTS_FILE"
printf '%s\n' '{"success":true,"state":"disabled","mappedKnown":true,"mappings":[],"dnsIntegration":"unmanaged","dnsCleanupState":"not_applicable"}' >"$CFIP_HOSTS_STATUS_FILE"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/hosts.sh"
cfip_hosts_dns_observe_runtime() {
  CFIP_HOSTS_DNS_INTEGRATION="$DNS_INTEGRATION"
  CFIP_HOSTS_DNS_DROPIN_PRESENT="$DNS_DROPIN"
  CFIP_HOSTS_DNS_PROJECTION_PRESENT="$DNS_PROJECTION"
  CFIP_HOSTS_DNS_JAIL_READBACK="$DNS_JAIL"
  CFIP_HOSTS_DNS_RUNTIME_STATE="$DNS_RUNTIME"
}

export UCI_HOSTS_ENABLED=0 DNS_INTEGRATION=unmanaged DNS_DROPIN=false DNS_PROJECTION=false DNS_JAIL=unknown DNS_RUNTIME=unavailable
cfip_hosts_status_json >"$TMP/clean.json"
jsonq -e '.hostsEnabled==false and .hostsEnabledKnown==true and .managedMappingCount==0 and .dnsCleanupState=="not_applicable"' "$TMP/clean.json" >/dev/null

export UCI_READ_FAIL=1
cfip_hosts_status_json >"$TMP/uci-unknown.json"
jsonq -e '.hostsEnabled==null and .hostsEnabledKnown==false and .canSync==false' "$TMP/uci-unknown.json" >/dev/null
export UCI_READ_FAIL=0

printf '# BEGIN CFI MANAGED HOSTS\n104.16.12.8 api.cfi-gate.org\n# END CFI MANAGED HOSTS\n' >"$CFIP_HOSTS_FILE"
cfip_hosts_status_json >"$TMP/count.json"
jsonq -e '.mappedKnown==true and .managedMappingCount==1 and (.mappings|length)==1' "$TMP/count.json" >/dev/null

printf '127.0.0.1 localhost\n' >"$CFIP_HOSTS_FILE"
export DNS_INTEGRATION=managed DNS_DROPIN=true DNS_PROJECTION=false DNS_JAIL=unknown DNS_RUNTIME=missing
cfip_hosts_status_json >"$TMP/residual.json"
jsonq -e '.managedMappingCount==0 and .dnsCleanupState=="residual"' "$TMP/residual.json" >/dev/null

printf '# BEGIN CFI MANAGED HOSTS\nbroken\n' >"$CFIP_HOSTS_FILE"
cfip_hosts_status_json >"$TMP/unknown.json"
jsonq -e '.mappedKnown==false and .managedMappingCount==null and (.mappings|length)==0' "$TMP/unknown.json" >/dev/null

echo 'PASS phase3 Hosts UCI readback, managed count, DNS residual and unknown mapping contracts'
