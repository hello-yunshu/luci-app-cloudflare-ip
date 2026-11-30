#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/package/luci-app-cloudflare-ip"
source "$PKG/root/usr/libexec/cf-ip/hosts.sh"
source "$PKG/root/usr/libexec/cf-ip/common.sh"

TMP="$(mktemp -d)"
DNSMASQ_TEST_PID=""
trap '[[ -z "$DNSMASQ_TEST_PID" ]] || command kill "$DNSMASQ_TEST_PID" 2>/dev/null || true; rm -rf "$TMP"' EXIT

bash -c 'exec -a "dnsmasq $0" /bin/bash -c "while :; do sleep 60; done"' "--conf-file=$TMP/dnsmasq.conf" &
DNSMASQ_TEST_PID=$!
printf '\n' >"$TMP/dnsmasq.conf"
printf '%s\n' '["api.example.org"]' >"$TMP/domains.json"
CFIP_HOSTS_APPLIED_IPS='["104.16.12.8","2606:4700::1111"]'
: >"$TMP/kill-calls"
mkdir -p "$TMP/bin"
cat >"$TMP/bin/nslookup" <<'EOF'
#!/usr/bin/env bash
family=
case " $* " in *" -type=AAAA "*) family=AAAA ;; *" -type=A "*) family=A ;; esac
if [[ "${DNS_TEST_MODE:-match}" == timeout ]]; then
    echo ';; connection timed out; no servers could be reached'
    exit 1
fi
if [[ "$family" == AAAA && "${DNS_TEST_MODE:-match}" == nomatch4 ]]; then
    printf 'Server: 127.0.0.1\nAddress: 127.0.0.1:53\n'
    exit 0
fi
printf 'Server: 127.0.0.1\nAddress: 127.0.0.1:53\n\nName: api.example.org\n'
if [[ "$family" == AAAA ]]; then
    # Compressed elsewhere, expanded here: set comparison must normalise.
    printf 'Address 1: %s\n' "${DNS_TEST_AAAA:-2606:4700:0:0:0:0:0:1111}"
else
    printf 'Address 1: %s\n' "${DNS_TEST_A:-104.16.12.8}"
fi
EOF
chmod +x "$TMP/bin/nslookup"
PATH="$TMP/bin:$PATH"
export PATH

pidof() { printf '%s\n' "$DNSMASQ_TEST_PID"; }
kill() {
    if [[ "$1" == -HUP && "$2" == "$DNSMASQ_TEST_PID" ]]; then
        printf '%s\n' hup >>"$TMP/kill-calls"
        [[ "${KILL_FAIL:-0}" == 1 ]] && return 1
        return 0
    fi
    return 0
}
awk() {
    if [[ "${1:-}" == *nameserver* ]]; then printf '%s\n' 127.0.0.1
    else command awk "$@"; fi
}
fail() { echo "FAIL: $*" >&2; exit 1; }

# Parser must ignore the resolver's own Address line and keep real IPv6 answers.
printf 'Server:\t127.0.0.1\nAddress:\t127.0.0.1:53\n\nName:\tapi.example.org\nAddress 1: 2606:4700::1111\nAddress 2: 104.16.12.8\n' \
    | cfip_hosts_parse_nslookup_addresses >"$TMP/parsed"
grep -Fqx '2606:4700::1111' "$TMP/parsed" || fail 'IPv6 answer truncated'
grep -Fqx '104.16.12.8' "$TMP/parsed" || fail 'IPv4 answer lost'
! grep -Fqx '127.0.0.1:53' "$TMP/parsed" || fail 'resolver address treated as an answer'

CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/domains.json" '[]' || fail 'DNS match probe failed'
[[ "$CFIP_HOSTS_DNS_STATE" == verified ]] || fail "double-stack match was $CFIP_HOSTS_DNS_STATE"
[[ "$CFIP_HOSTS_DNS_CHECKED" == 1 && "$CFIP_HOSTS_DNS_TOTAL" == 1 && -n "$CFIP_HOSTS_DNS_CHECKED_AT" ]] || fail 'DNS scope not recorded'

DNS_TEST_A='203.0.113.9'
export DNS_TEST_A
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/domains.json" '[]' || fail 'DNS mismatch probe failed'
[[ "$CFIP_HOSTS_DNS_STATE" == mismatch ]] || fail "mismatch report was $CFIP_HOSTS_DNS_STATE"
unset DNS_TEST_A

DNS_TEST_MODE=timeout
export DNS_TEST_MODE
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/domains.json" '[]' || fail 'DNS timeout probe failed'
[[ "$CFIP_HOSTS_DNS_STATE" == unverified ]] || fail "timeout was reported as $CFIP_HOSTS_DNS_STATE"
unset DNS_TEST_MODE

printf '%s\n' 'no-hosts' >"$TMP/dnsmasq.conf"
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/domains.json" '[]' || fail 'dnsmasq no-hosts probe failed'
[[ "$CFIP_HOSTS_DNS_STATE" == unverified ]] || fail 'no-hosts was not unverified'
printf '\n' >"$TMP/dnsmasq.conf"

# Re-verification alone (unchanged file) must not send another SIGHUP.
: >"$TMP/kill-calls"
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_verify "$TMP/domains.json" '[]' || fail 'verify-only probe failed'
[[ "$CFIP_HOSTS_DNS_STATE" == verified ]] || fail 'verify-only did not verify'
[[ ! -s "$TMP/kill-calls" ]] || fail 'verify-only sent SIGHUP'

# F05: a failed refresh whose rollback succeeded must report failure.
printf '127.0.0.1 localhost\n' >"$TMP/cleanup-hosts"
CFIP_HOSTS_FILE="$TMP/cleanup-hosts"
CFIP_HOSTS_OWNERSHIP_FILE="$TMP/cleanup.owner"
CFIP_HOSTS_PREIMAGE_FILE="$TMP/cleanup.preimage"
CFIP_HOSTS_PREIMAGE_META_FILE="$TMP/cleanup.preimage.meta"
CFIP_HOSTS_PENDING_FILE="$TMP/cleanup.pending"
CFIP_HOSTS_STATUS_FILE="$TMP/cleanup-status.json"
export CFIP_HOSTS_TESTING=1 CFIP_RUNTIME_DIR="$TMP/runtime"
mkdir -p "$CFIP_RUNTIME_DIR"
printf '%s\n' '["api.example.org"]' >"$TMP/cleanup-domains.json"
printf '%s\n' '[{"ip":"104.16.12.8","family":"ipv4"}]' >"$TMP/cleanup-selected.json"
cfip_hosts_update_file "$TMP/cleanup-domains.json" "$TMP/cleanup-selected.json" 1 \
    || fail 'cleanup setup failed'
export KILL_FAIL=1
if CFIP_HOSTS_APPLIED_IPS='[]' cfip_hosts_apply_config "$TMP/cleanup-domains.json" 1 false \
    "$TMP/cleanup-selected.json" "$TMP/cleanup-out-domains.json" "$TMP/cleanup-out-selected.json"; then
    fail 'disable reported success after a failed DNS refresh'
fi
[[ "$(jq -r '.state' "$CFIP_HOSTS_STATUS_FILE")" == failed ]] || fail 'failed cleanup state not written'
grep -Fqx '104.16.12.8 api.example.org' "$CFIP_HOSTS_FILE" || fail 'rollback did not restore the block'
unset KILL_FAIL

echo 'PASS DNS parsing, double-stack match, mismatch, timeout, no-hosts, verify-only and honest cleanup failure'
