#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/package/luci-app-cloudflare-ip"
source "$PKG/root/usr/libexec/cf-ip/hosts.sh"
source "$PKG/root/usr/libexec/cf-ip/common.sh"

TMP="$(mktemp -d)"
DNSMASQ_TEST_PID=""
EXPECTED_DNS="104.16.12.8"
trap '[[ -z "$DNSMASQ_TEST_PID" ]] || command kill "$DNSMASQ_TEST_PID" 2>/dev/null || true; rm -rf "$TMP"' EXIT

bash -c 'exec -a "dnsmasq $0" /bin/bash -c "while :; do sleep 60; done"' "--conf-file=$TMP/dnsmasq.conf" &
DNSMASQ_TEST_PID=$!
printf '\n' >"$TMP/dnsmasq.conf"
printf '%s\n' '["api.example.org"]' >"$TMP/domains.json"
CFIP_HOSTS_APPLIED_IPS='["104.16.12.8"]'
mkdir -p "$TMP/bin"
cat >"$TMP/bin/nslookup" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *-type=A* ]]; then
	printf 'Server: 127.0.0.1\nAddress: 127.0.0.1:53\n\nName: api.example.org\nAddress 1: %s\n' "$DNS_TEST_RESPONSE"
else
	printf 'Server: 127.0.0.1\nAddress: 127.0.0.1:53\n'
fi
EOF
chmod +x "$TMP/bin/nslookup"
PATH="$TMP/bin:$PATH"
export PATH
DNS_TEST_RESPONSE="$EXPECTED_DNS"
export DNS_TEST_RESPONSE

pidof() { printf '%s\n' "$DNSMASQ_TEST_PID"; }
kill() { [[ "$1" == -HUP && "$2" == "$DNSMASQ_TEST_PID" ]]; }
awk() {
	if [[ "${1:-}" == *nameserver* ]]; then printf '%s\n' 127.0.0.1
	else command awk "$@"; fi
}
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/domains.json" '[]' || { echo 'DNS match probe failed' >&2; exit 1; }
[[ "$CFIP_HOSTS_DNS_STATE" == verified ]]

EXPECTED_DNS='203.0.113.9'
DNS_TEST_RESPONSE="$EXPECTED_DNS"
export DNS_TEST_RESPONSE
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/domains.json" '[]' || { echo 'DNS mismatch probe failed' >&2; exit 1; }
[[ "$CFIP_HOSTS_DNS_STATE" == mismatch ]]

printf '%s\n' 'no-hosts' >"$TMP/dnsmasq.conf"
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/domains.json" '[]' || { echo 'dnsmasq no-hosts probe failed' >&2; exit 1; }
[[ "$CFIP_HOSTS_DNS_STATE" == unverified ]]

echo 'PASS DNS state distinguishes a controlled match, mismatch, and dnsmasq no-hosts configuration'
