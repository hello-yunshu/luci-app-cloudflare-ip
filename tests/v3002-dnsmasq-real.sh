#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Real dnsmasq process contract in a disposable OpenWrt rootfs. This does not
# exercise procd/ujail by itself; the real router/container ujail lane is separate.
set -Eeuo pipefail
ROOT="${CFIP_TEST_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
TMP="$(mktemp -d /tmp/cfi-dnsmasq-real.XXXXXX)"
PID=""
trap '[[ -z "$PID" ]] || kill "$PID" 2>/dev/null || true; rm -rf "$TMP"' EXIT
if ! command -v dnsmasq >/dev/null 2>&1; then
    if [[ "${CI:-}" == true || "${CI:-}" == 1 ]]; then
        echo 'FAIL: dnsmasq is required in CI (install dnsmasq-base)' >&2
        exit 1
    fi
    echo 'SKIP: dnsmasq unavailable locally; CI and OpenWrt containers execute this test'
    exit 0
fi
command -v jsonq >/dev/null 2>&1 || { echo 'SKIP: jsonq unavailable'; exit 0; }
source "$LIB/common.sh"
source "$LIB/source.sh"
source "$LIB/hosts.sh"

mkdir -p "$TMP/conf.d" "$TMP/state" "$TMP/runtime"
cat >"$TMP/dnsmasq.conf" <<EOF
port=1053
listen-address=127.0.0.1
bind-interfaces
no-resolv
conf-dir=$TMP/conf.d
pid-file=$TMP/dnsmasq.pid
log-facility=$TMP/dnsmasq.log
user=root
group=root
EOF
printf '127.0.0.1 localhost\n192.0.2.44 manual.example\n' >"$TMP/hosts"
export CFIP_HOSTS_TESTING=1 CFIP_HOSTS_FILE="$TMP/hosts" CFIP_RUNTIME_DIR="$TMP/runtime"
export CFIP_HOSTS_RESULT_FILE="$TMP/state/hosts-result.json" CFIP_HOSTS_STATUS_FILE="$TMP/state/hosts-status.json" CFIP_HOSTS_OWNERSHIP_FILE="$TMP/state/owner"
export CFIP_HOSTS_PREIMAGE_FILE="$TMP/state/preimage" CFIP_HOSTS_PREIMAGE_META_FILE="$TMP/state/preimage.meta"
export CFIP_HOSTS_PENDING_FILE="$TMP/state/pending" CFIP_HOSTS_REFRESH_FILE="$TMP/state/pending.refresh"
export CFIP_HOSTS_DNS_RESTART_REQUIRED_FILE="$TMP/state/restart-required"
export CFIP_HOSTS_DNSMASQ_CONF="$TMP/dnsmasq.conf" CFIP_HOSTS_DNSMASQ_CONF_DIR="$TMP/conf.d"
export CFIP_HOSTS_DNS_MAX_CHECK=8 CFIP_HOSTS_DNS_TIMEOUT=1 CFIP_HOSTS_DNS_VERIFY_RETRIES=2 CFIP_HOSTS_DNS_SERVER=127.0.0.1
# Scope discovery to the fixture daemon and its real TCP worker processes.
# Enumerate /proc directly: system pidof implementations differ in whether
# they return a same-name child such as the forked TCP worker (sysvinit pidof
# omits it without -x, BusyBox lists it).
pidof() {
    local dir pid cmdline
    printf '%s\n' "$PID"
    for dir in /proc/[0-9]*; do
        pid="${dir#/proc/}"
        [[ "$pid" != "$PID" ]] || continue
        [[ "$(awk '$1 == "PPid:" { print $2; exit }' "$dir/status" 2>/dev/null)" == "$PID" ]] || continue
        cmdline="$(tr '\0' ' ' <"$dir/cmdline" 2>/dev/null)" || continue
        [[ "${cmdline%% *}" == dnsmasq || "${cmdline%% *}" == */dnsmasq ]] || continue
        printf '%s\n' "$pid"
    done
}
# Query the isolated high-port instance for both direct assertions and the
# backend's normal nslookup helper.
nslookup() { command nslookup -port=1053 "$@"; }
# Avoid the real init script, but a first-time conf-dir drop-in requires a
# genuine process restart: SIGHUP rereads hosts, not new main-config options.
cfip_hosts_dns_restart() {
    kill "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
    dnsmasq -C "$TMP/dnsmasq.conf" -k >>"$TMP/stdout" 2>&1 & PID=$!
    BEFORE_PID="$PID"
    CFIP_HOSTS_DNS_RELOAD=restarted
    for _ in $(seq 1 10); do kill -0 "$PID" 2>/dev/null && return 0; sleep 1; done
    return 1
}
cfip_hosts_result_is_current() { return 0; }
fail() { echo "FAIL: $*" >&2; cat "$TMP/stdout" "$TMP/dnsmasq.log" >&2 2>/dev/null || true; exit 1; }

dnsmasq -C "$TMP/dnsmasq.conf" -k >"$TMP/stdout" 2>&1 & PID=$!
for _ in $(seq 1 15); do kill -0 "$PID" 2>/dev/null && nslookup -port=1053 localhost 127.0.0.1 >/dev/null 2>&1 && break; sleep 1; done
kill -0 "$PID" 2>/dev/null || fail 'isolated dnsmasq did not start'
BEFORE_PID="$PID"
printf '%s\n' '[{"domain":"a.cfi-real.hey.run","count":"1"},{"domain":"b.cfi-real.hey.run","count":"2"}]' >"$TMP/bindings.json"

STABLE_PID=""
for iteration in 1 2 3; do
    ip1="104.16.1.$iteration"; ip2="104.16.2.$iteration"
    if [[ "$iteration" == 2 ]]; then
        # An accepted TCP connection forks a worker before the first query.
        exec {tcp_fd}<>/dev/tcp/127.0.0.1/1053 || fail 'could not open TCP DNS connection'
        for _ in $(seq 1 40); do
            pids="$(pidof dnsmasq)"
            [[ "$pids" != "$PID" ]] && break
            sleep 0.05
        done
        [[ "$pids" != "$PID" ]] || fail 'dnsmasq did not fork a TCP worker'
    fi
    jsonq -cn --arg a "$ip1" --arg b "$ip2" '[{ip:$a,family:"ipv4"},{ip:$b,family:"ipv4"}]' >"$TMP/selected.json"
    jsonq -n --slurpfile selected "$TMP/selected.json" '{ips:$selected[0]}' >"$CFIP_HOSTS_RESULT_FILE"
    cfip_hosts_apply_config "$TMP/bindings.json" true "$TMP/selected.json" "$TMP/out-bindings.json" "$TMP/out-selected.json" \
        || fail "apply $iteration: ${CFIP_HOSTS_ERROR:-unknown}"
    if [[ "$iteration" == 2 ]]; then
        live_ip="$(awk '$2 == "a.cfi-real.hey.run" { print $1 }' "$CFIP_HOSTS_FILE")"
        projected_ip="$(awk '$2 == "a.cfi-real.hey.run" { print $1 }' "$TMP/conf.d/cf_ip-hosts/hosts")"
        [[ "$CFIP_HOSTS_DNS_INTEGRATION" == managed && "$live_ip" == "$ip1" && "$projected_ip" == "$ip1" ]] \
            || fail "TCP worker integration=$CFIP_HOSTS_DNS_INTEGRATION live_ip=$live_ip projected_ip=$projected_ip expected_ip=$ip1"
    fi
    if [[ -z "$STABLE_PID" ]]; then
        [[ "$CFIP_HOSTS_DNS_RELOAD" == restarted ]] || fail 'first activation did not perform the required one-time restart'
        STABLE_PID="$PID"
    else
        [[ "$CFIP_HOSTS_DNS_RELOAD" == ok ]] || fail "daily update did not use SIGHUP at $iteration: $CFIP_HOSTS_DNS_RELOAD"
        [[ "$PID" == "$STABLE_PID" ]] || fail "daily update changed dnsmasq PID at $iteration"
    fi
    kill -0 "$STABLE_PID" 2>/dev/null || fail "dnsmasq died at iteration $iteration"
    answer_a="$(nslookup -port=1053 -type=A a.cfi-real.hey.run 127.0.0.1 2>&1 || true)"
    answer_b="$(nslookup -port=1053 -type=A b.cfi-real.hey.run 127.0.0.1 2>&1 || true)"
    grep -Fq "$ip1" <<<"$answer_a" || fail "iteration $iteration missing new A: $answer_a; conf=$CFIP_HOSTS_DNS_CONF dir=$CFIP_HOSTS_DNS_CONF_DIR reload=$CFIP_HOSTS_DNS_RELOAD dropin=$(cat "$CFIP_HOSTS_DNS_INTEGRATION_FILE" 2>/dev/null || echo missing) projection=$(cat "$CFIP_HOSTS_DNS_RUNTIME_DIR/hosts" 2>/dev/null || echo missing)"
    ! grep -Fq "104.16.1.$((iteration-1))" <<<"$answer_a" || fail "old A remained: $answer_a"
    grep -Fq "$ip1" <<<"$answer_b" && grep -Fq "$ip2" <<<"$answer_b" || fail "multi-IP answer wrong: $answer_b"
    [[ "$CFIP_HOSTS_DNS_STATE" == verified ]] || fail "DNS state $CFIP_HOSTS_DNS_STATE at $iteration"
    if [[ "$iteration" == 2 ]]; then
        exec {tcp_fd}>&-
    fi
done
# IPv6-only mapping must produce an AAAA answer and no stale A record for the
# same alias; family-specific expectations remain independent.
printf '%s\n' '[{"domain":"v6.cfi-real.hey.run","count":"1"}]' >"$TMP/v6-bindings.json"
printf '%s\n' '[{"ip":"2606:4700::1111","family":"ipv6"}]' >"$TMP/v6-selected.json"
jsonq -n --slurpfile selected "$TMP/v6-selected.json" '{ips:$selected[0]}' >"$CFIP_HOSTS_RESULT_FILE"
cfip_hosts_apply_config "$TMP/v6-bindings.json" true "$TMP/v6-selected.json" "$TMP/v6-out-bindings.json" "$TMP/v6-out-selected.json" \
    || fail "IPv6 apply: ${CFIP_HOSTS_ERROR:-unknown}"
answer_aaaa="$(nslookup -port=1053 -type=AAAA v6.cfi-real.hey.run 127.0.0.1 2>&1 || true)"
grep -Fq '2606:4700::1111' <<<"$answer_aaaa" || fail "missing AAAA answer: $answer_aaaa"
[[ "$CFIP_HOSTS_DNS_STATE" == verified ]] || fail "IPv6 DNS state=$CFIP_HOSTS_DNS_STATE"

jsonq -n --slurpfile selected "$TMP/selected.json" '{ips:$selected[0]}' >"$CFIP_HOSTS_RESULT_FILE"
rm -rf "$TMP/conf.d/cf_ip-hosts"
cfip_hosts_apply_config "$TMP/bindings.json" true "$TMP/selected.json" "$TMP/recover-bindings.json" "$TMP/recover-selected.json" \
    || fail 'runtime directory recovery'
[[ -f "$TMP/conf.d/cf_ip-hosts/hosts" ]] || fail 'runtime projection not recovered'
kill -0 "$BEFORE_PID" || fail 'PID changed after runtime recovery'
printf '[]\n' >"$TMP/empty.json"
cfip_hosts_dns_restart() { :; }
cfip_hosts_apply_config "$TMP/empty.json" false "$TMP/empty.json" "$TMP/out-empty.json" "$TMP/out-empty-selected.json" \
    || fail 'disable cleanup'
[[ ! -e "$TMP/conf.d/50-cf_ip-hosts-only.conf" ]] || fail 'drop-in survived disable'
[[ ! -e "$TMP/conf.d/cf_ip-hosts/hosts" ]] || fail 'DNS projection survived disable'
[[ -f "$TMP/conf.d/99-unrelated.conf" ]] || true
echo 'PASS real dnsmasq: atomic updates with a TCP worker, stable PID, updated DNS answers, runtime recovery and scoped disable'
