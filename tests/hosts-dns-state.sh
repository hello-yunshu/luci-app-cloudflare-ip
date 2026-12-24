#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/package/luci-app-cloudflare-ip"
source "$PKG/root/usr/libexec/cf-ip/hosts.sh"
source "$PKG/root/usr/libexec/cf-ip/common.sh"

TMP="$(mktemp -d)"
DNSMASQ_TEST_PID=""
WRAPPER_TEST_PID=""
trap '[[ -z "$DNSMASQ_TEST_PID" ]] || command kill "$DNSMASQ_TEST_PID" 2>/dev/null || true; [[ -z "$WRAPPER_TEST_PID" ]] || command kill "$WRAPPER_TEST_PID" 2>/dev/null || true; rm -rf "$TMP"' EXIT

bash -c 'exec -a "dnsmasq $0" /bin/bash -c "while :; do sleep 60; done"' "--conf-file=$TMP/dnsmasq.conf" &
DNSMASQ_TEST_PID=$!
printf '\n' >"$TMP/dnsmasq.conf"
# Expectations now come from the live managed block, so the fixture carries the
# mappings a double-stack binding would have written.
cat >"$TMP/dns-hosts" <<'EOF'
127.0.0.1 localhost
# BEGIN CFI MANAGED HOSTS
104.16.12.8 api.example.org
2606:4700::1111 api.example.org
104.16.12.8 alt.example.org
# END CFI MANAGED HOSTS
EOF
export CFIP_HOSTS_FILE="$TMP/dns-hosts"
printf '%s\n' '[{"domain":"api.example.org","count":"2"}]' >"$TMP/bindings.json"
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
if [[ "${DNS_TEST_MODE:-match}" == timeout-first && "$*" == *api.example.org* ]]; then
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
cfip_hosts_dns_refresh "$TMP/bindings.json" '[]' || fail 'DNS match probe failed'
[[ "$CFIP_HOSTS_DNS_STATE" == verified ]] || fail "double-stack match was $CFIP_HOSTS_DNS_STATE"
[[ "$CFIP_HOSTS_DNS_CHECKED" == 1 && "$CFIP_HOSTS_DNS_TOTAL" == 1 && -n "$CFIP_HOSTS_DNS_CHECKED_AT" ]] || fail 'DNS scope not recorded'

# A direct caller under errexit must survive rows whose last address belongs to
# the other family. An `|| fail` wrapper suppresses errexit inside the callee
# and can hide the filter pipeline's non-zero status.
cfip_hosts_dns_verify "$TMP/bindings.json" '[]'
[[ "$CFIP_HOSTS_DNS_STATE" == verified ]] || fail "direct double-stack verify was $CFIP_HOSTS_DNS_STATE"

DNS_TEST_A='203.0.113.9'
export DNS_TEST_A
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/bindings.json" '[]' || fail 'DNS mismatch probe failed'
[[ "$CFIP_HOSTS_DNS_STATE" == mismatch ]] || fail "mismatch report was $CFIP_HOSTS_DNS_STATE"
unset DNS_TEST_A

DNS_TEST_MODE=timeout
export DNS_TEST_MODE
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/bindings.json" '[]' || fail 'DNS timeout probe failed'
[[ "$CFIP_HOSTS_DNS_STATE" == unverified ]] || fail "timeout was reported as $CFIP_HOSTS_DNS_STATE"
unset DNS_TEST_MODE

# A timeout on the first domain must not hide a real mismatch on the second.
printf '%s\n' '[{"domain":"api.example.org","count":"2"},{"domain":"alt.example.org","count":"1"}]' >"$TMP/two-bindings.json"
DNS_TEST_MODE=timeout-first DNS_TEST_A='203.0.113.9'
export DNS_TEST_MODE DNS_TEST_A
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/two-bindings.json" '[]' || fail 'DNS two-domain probe failed'
[[ "$CFIP_HOSTS_DNS_STATE" == mismatch ]] || fail "first-domain timeout masked the second mismatch: $CFIP_HOSTS_DNS_STATE"
unset DNS_TEST_MODE DNS_TEST_A

# A binding that only asks for IPv4 must not claim IPv6 verification either.
printf '%s\n' '[{"domain":"alt.example.org","count":"1"}]' >"$TMP/v4-bindings.json"
DNS_TEST_MODE=nomatch4
export DNS_TEST_MODE
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/v4-bindings.json" '[]' || fail 'DNS single-family probe failed'
[[ "$CFIP_HOSTS_DNS_STATE" == verified ]] || fail "IPv4-only binding was $CFIP_HOSTS_DNS_STATE"
[[ "$CFIP_HOSTS_DNS_CHECKED" == 1 ]] || fail 'IPv4-only binding was not checked'
unset DNS_TEST_MODE

# A configured domain with no actual managed address is not counted as a
# sampled domain and cannot inflate the checked/total coverage.
printf '%s\n' '[{"domain":"api.example.org","count":"2"},{"domain":"new.example.org","count":"1"}]' >"$TMP/unmapped-bindings.json"
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_verify "$TMP/unmapped-bindings.json" '[]' || fail 'DNS unmapped-case probe failed'
[[ "$CFIP_HOSTS_DNS_CHECKED" == 1 && "$CFIP_HOSTS_DNS_TOTAL" == 1 && "$CFIP_HOSTS_DNS_UNMAPPED" == 1 ]] || fail "unmapped domain inflated DNS coverage: checked=$CFIP_HOSTS_DNS_CHECKED total=$CFIP_HOSTS_DNS_TOTAL unmapped=$CFIP_HOSTS_DNS_UNMAPPED"
[[ "$CFIP_HOSTS_DNS_STATE" == verified ]] || fail "mapped subset was not verified: $CFIP_HOSTS_DNS_STATE"

# A conflicting domain is reported but never claimed as verified.
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/bindings.json" '["api.example.org"]' || fail 'DNS conflict probe failed'
[[ "$CFIP_HOSTS_DNS_CHECKED" == 0 && "$CFIP_HOSTS_DNS_TOTAL" == 0 ]] || fail 'conflicting domain was sampled'
[[ "$CFIP_HOSTS_DNS_STATE" == unverified ]] || fail "conflicting domain was $CFIP_HOSTS_DNS_STATE"

printf '%s\n' 'no-hosts' >"$TMP/dnsmasq.conf"
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/bindings.json" '[]' || fail 'dnsmasq no-hosts probe failed'
[[ "$CFIP_HOSTS_DNS_STATE" == unverified ]] || fail 'no-hosts was not unverified'
printf '\n' >"$TMP/dnsmasq.conf"

# Re-verification alone (unchanged file) must not send another SIGHUP.
: >"$TMP/kill-calls"
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_verify "$TMP/bindings.json" '[]' || fail 'verify-only probe failed'
[[ "$CFIP_HOSTS_DNS_STATE" == verified ]] || fail 'verify-only did not verify'
[[ ! -s "$TMP/kill-calls" ]] || fail 'verify-only sent SIGHUP'

# F05: a failed refresh whose rollback succeeded must report failure.
printf '127.0.0.1 localhost\n' >"$TMP/cleanup-hosts"
CFIP_HOSTS_FILE="$TMP/cleanup-hosts"
CFIP_HOSTS_OWNERSHIP_FILE="$TMP/cleanup.owner"
CFIP_HOSTS_PREIMAGE_FILE="$TMP/cleanup.preimage"
CFIP_HOSTS_PREIMAGE_META_FILE="$TMP/cleanup.preimage.meta"
CFIP_HOSTS_PENDING_FILE="$TMP/cleanup.pending"
CFIP_HOSTS_REFRESH_FILE="$TMP/cleanup.refresh"
CFIP_HOSTS_STATUS_FILE="$TMP/cleanup-status.json"
export CFIP_HOSTS_TESTING=1 CFIP_RUNTIME_DIR="$TMP/runtime"
mkdir -p "$CFIP_RUNTIME_DIR"
printf '%s\n' '[{"domain":"api.example.org","count":"1"}]' >"$TMP/cleanup-bindings.json"
printf '%s\n' '[{"ip":"104.16.12.8","family":"ipv4"}]' >"$TMP/cleanup-selected.json"
cfip_hosts_update_file "$TMP/cleanup-bindings.json" "$TMP/cleanup-selected.json" \
    || fail 'cleanup setup failed'
export KILL_FAIL=1
if cfip_hosts_apply_config "$TMP/cleanup-bindings.json" false \
    "$TMP/cleanup-selected.json" "$TMP/cleanup-out-bindings.json" "$TMP/cleanup-out-selected.json"; then
    fail 'disable reported success after a failed DNS refresh'
fi
[[ "$(jsonq -r '.state' "$CFIP_HOSTS_STATUS_FILE")" == failed ]] || fail 'failed cleanup state not written'
grep -Fqx '104.16.12.8 api.example.org' "$CFIP_HOSTS_FILE" || fail 'rollback did not restore the block'
unset KILL_FAIL

# F01: a commit that landed without its DNS reload refreshes exactly once on the
# next normal entry, and a normal re-run afterwards does not HUP again.
printf '127.0.0.1 localhost\n' >"$TMP/f01-hosts"
CFIP_HOSTS_FILE="$TMP/f01-hosts"
CFIP_HOSTS_OWNERSHIP_FILE="$TMP/f01.owner"
CFIP_HOSTS_PREIMAGE_FILE="$TMP/f01.preimage"
CFIP_HOSTS_PREIMAGE_META_FILE="$TMP/f01.preimage.meta"
CFIP_HOSTS_PENDING_FILE="$TMP/f01.pending"
CFIP_HOSTS_REFRESH_FILE="$TMP/f01.refresh"
CFIP_HOSTS_STATUS_FILE="$TMP/f01-status.json"
export CFIP_HOSTS_FILE CFIP_HOSTS_OWNERSHIP_FILE CFIP_HOSTS_PREIMAGE_FILE \
    CFIP_HOSTS_PREIMAGE_META_FILE CFIP_HOSTS_PENDING_FILE CFIP_HOSTS_REFRESH_FILE CFIP_HOSTS_STATUS_FILE
printf '%s\n' '[{"domain":"api.cfi-gate.org","count":"1"}]' >"$TMP/f01-bindings.json"
printf '%s\n' '[{"ip":"104.16.12.8","family":"ipv4"}]' >"$TMP/f01-selected.json"
cfip_hosts_update_file "$TMP/f01-bindings.json" "$TMP/f01-selected.json" || fail 'F01 commit setup failed'
[[ -f "$CFIP_HOSTS_REFRESH_FILE" && ! -e "$CFIP_HOSTS_PENDING_FILE" ]] || fail 'F01 did not record a pending refresh'
cfip_hosts_result_is_current() { return 1; }
: >"$TMP/kill-calls"
cfip_hosts_apply_config "$TMP/f01-bindings.json" true \
    "$TMP/f01-selected.json" "$TMP/f01-out-bindings.json" "$TMP/f01-out-selected.json" || fail 'F01 recovery sync failed'
hups="$(wc -l <"$TMP/kill-calls" | tr -d ' ')"
[[ "$hups" == 1 ]] || fail "F01 expected one HUP, got $hups"
[[ ! -e "$CFIP_HOSTS_REFRESH_FILE" ]] || fail 'F01 marker survived the refresh'
: >"$TMP/kill-calls"
cfip_hosts_apply_config "$TMP/f01-bindings.json" true \
    "$TMP/f01-selected.json" "$TMP/f01-out-bindings.json" "$TMP/f01-out-selected.json" || fail 'F01 second sync failed'
[[ ! -s "$TMP/kill-calls" ]] || fail 'F01 repeated the refresh on a normal sync'

# F01: an interrupted disable cleanup also refreshes once, then stays quiet.
printf '127.0.0.1 localhost\n' >"$TMP/f01d-hosts"
CFIP_HOSTS_FILE="$TMP/f01d-hosts"
CFIP_HOSTS_OWNERSHIP_FILE="$TMP/f01d.owner"
CFIP_HOSTS_PREIMAGE_FILE="$TMP/f01d.preimage"
CFIP_HOSTS_PREIMAGE_META_FILE="$TMP/f01d.preimage.meta"
CFIP_HOSTS_PENDING_FILE="$TMP/f01d.pending"
CFIP_HOSTS_REFRESH_FILE="$TMP/f01d.refresh"
CFIP_HOSTS_STATUS_FILE="$TMP/f01d-status.json"
export CFIP_HOSTS_FILE CFIP_HOSTS_OWNERSHIP_FILE CFIP_HOSTS_PREIMAGE_FILE \
    CFIP_HOSTS_PREIMAGE_META_FILE CFIP_HOSTS_PENDING_FILE CFIP_HOSTS_REFRESH_FILE CFIP_HOSTS_STATUS_FILE
cfip_hosts_update_file "$TMP/f01-bindings.json" "$TMP/f01-selected.json" || fail 'disable setup failed'
printf '[]\n' >"$TMP/f01d-empty.json"
cfip_hosts_update_file "$TMP/f01d-empty.json" "$TMP/f01d-empty.json" || fail 'disable cleanup setup failed'
: >"$TMP/kill-calls"
cfip_hosts_apply_config "$TMP/f01d-empty.json" false \
    "$TMP/f01d-empty.json" "$TMP/f01d-out-bindings.json" "$TMP/f01d-out-selected.json" || fail 'disable recovery failed'
hups="$(wc -l <"$TMP/kill-calls" | tr -d ' ')"
[[ "$hups" == 1 ]] || fail "disable recovery expected one HUP, got $hups"
[[ ! -e "$CFIP_HOSTS_REFRESH_FILE" ]] || fail 'disable marker survived the refresh'
: >"$TMP/kill-calls"
cfip_hosts_apply_config "$TMP/f01d-empty.json" false \
    "$TMP/f01d-empty.json" "$TMP/f01d-out-bindings.json" "$TMP/f01d-out-selected.json" || fail 'second disable sync failed'
[[ ! -s "$TMP/kill-calls" ]] || fail 'disable cleanup refreshed twice'
! grep -Fq 'CFI MANAGED HOSTS' "$TMP/f01d-hosts" || fail 'disable cleanup left the managed block'

# OpenWrt 25.12 runs dnsmasq inside a ujail sandbox, so pidof lists the wrapper as
# well. The wrapper must not be counted as a second instance, and the HUP must still
# reach the daemon when the wrapper is listed first.
bash -c 'exec -a "/sbin/ujail -n dnsmasq -- /usr/sbin/dnsmasq" /bin/bash -c "while :; do sleep 60; done"' &
WRAPPER_TEST_PID=$!
pidof() { printf '%s %s\n' "$WRAPPER_TEST_PID" "$DNSMASQ_TEST_PID"; }
printf '\n' >"$TMP/dnsmasq.conf"
CFIP_HOSTS_FILE="$TMP/dns-hosts"
: >"$TMP/kill-calls"
CFIP_HOSTS_DNS_STATE=""
cfip_hosts_dns_refresh "$TMP/bindings.json" '[]' || fail 'ujail wrapper probe failed'
[[ "$CFIP_HOSTS_DNS_STATE" == verified ]] || fail "ujail wrapper was reported as $CFIP_HOSTS_DNS_STATE"
hups="$(wc -l <"$TMP/kill-calls" | tr -d ' ')"
[[ "$hups" == 1 ]] || fail "ujail wrapper expected one HUP to the daemon, got $hups"

echo 'PASS DNS parsing, double-stack match, mismatch, timeout, single-family, conflict skip, no-hosts, verify-only, honest cleanup failure, per-domain failure isolation and one-shot refresh recovery'
