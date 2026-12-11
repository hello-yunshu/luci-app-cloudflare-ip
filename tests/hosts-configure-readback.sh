#!/usr/bin/env bash
# R3 T4: a committed UCI transaction plus a failed configuration readback must
# still produce valid JSON with committedBindings=null in both apply branches.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/runtime" "$TMP/status" "$TMP/uci-config" "$TMP/uci-save" "$TMP/bin"
export CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_STATUS_DIR="$TMP/status" CFIP_LOG_FILE="$TMP/log"
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
export CFIP_UCI_CONFIG="$TMP/uci-config/cf_ip" CFIP_UCI_DELTA="$TMP/uci-save/cf_ip"
export CFIP_HOSTS_ENABLED=false CFIP_HOSTS_FILE="$TMP/hosts"
export CFIP_HOSTS_STATUS_FILE="$TMP/status/hosts-status.json"
printf '127.0.0.1 localhost\n' >"$CFIP_HOSTS_FILE"

cat >"$TMP/bin/uci" <<'UCI'
#!/usr/bin/env bash
args=()
if [[ "${1:-}" == -q ]]; then args+=(-q); shift; fi
exec /sbin/uci "${args[@]}" -c "$CFIP_TEST_UCI_CONFIG" -t "$CFIP_TEST_UCI_SAVE" "$@"
UCI
chmod +x "$TMP/bin/uci"
export PATH="$TMP/bin:$PATH" CFIP_TEST_UCI_CONFIG="$TMP/uci-config" CFIP_TEST_UCI_SAVE="$TMP/uci-save"
: >"$TMP/uci-config/cf_ip"
uci -q delete cf_ip.main 2>/dev/null || true
uci set cf_ip.main=main
uci -q delete cf_ip.hosts 2>/dev/null || true
uci set cf_ip.hosts=hosts
uci set cf_ip.hosts.enabled=0
uci commit cf_ip

# ENGINE sources common/hosts and defines cmd_hosts_configure without running
# its CLI dispatcher when sourced by this test.
# shellcheck source=../root/usr/bin/cf-ip-auto-v2
source "${CFIP_ENGINE_UNDER_TEST:-$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2}"
load_config() { return 0; }
cfip_hosts_status_json() {
    jq -cn '{success:true,state:"waiting",mappedKnown:true,mappings:[],bindings:[{domain:"stale.cfi-gate.org",count:"9"}],canSync:false}'
}
cfip_hosts_apply_config() {
    if [[ "${APPLY_MODE:-success}" == failure ]]; then
        CFIP_HOSTS_ERROR=managed_block_malformed
        return 1
    fi
    return 0
}

input="$TMP/input.json"
printf '%s\n' '{"domains":[{"domain":"Committed.CFI-GATE.ORG","count":"2"}]}' >"$input"

# The real read function is replaced only for its failure result; UCI commit in
# cfip_hosts_configure remains real and uses the isolated config/delta dirs.
cfip_hosts_read_configured_bindings() {
    READBACK_OUTPUT="$1"
    return 1
}

for mode in success failure; do
    export APPLY_MODE="$mode"
    out="$TMP/out-$mode.json"
    if [[ "$mode" == success ]]; then
        cmd_hosts_configure "$input" >"$out"
    else
        # Apply failure takes the saved+configurationError branch; the RPC
        # still acknowledges the successful UCI commit.
        cmd_hosts_configure "$input" >"$out"
    fi
    jq -e '.success==true and (.configurationSaved // true)==true and .configReadback=="failed" and .committedBindings==null' "$out" >/dev/null \
        || { echo "invalid readback JSON for $mode: $(cat "$out")" >&2; exit 1; }
    jq -e '(.bindings // []) | length==1 and .[0].domain=="stale.cfi-gate.org"' "$out" >/dev/null \
        || { echo "status bindings were fabricated as committed for $mode" >&2; exit 1; }
    if [[ "$mode" == failure ]]; then
        jq -e '.configurationError=="managed_block_malformed"' "$out" >/dev/null || exit 1
    fi
    test "$(uci -q get cf_ip.hosts.binding)" = 'committed.cfi-gate.org=2'
    test -c /dev/null
    echo "PASS configure readback failure with apply=$mode returns valid JSON/null and retains committed UCI"
done

# No successful commit: the ordinary error path remains an error and does not
# claim configurationSaved.
cfip_hosts_configure() { CFIP_HOSTS_CONFIG_SAVED=false; CFIP_HOSTS_ERROR=config_commit_failed; return 1; }
set +e
cmd_hosts_configure "$input" >"$TMP/out-no-commit.json" 2>"$TMP/no-commit.err"
rc=$?
set -e
test "$rc" -ne 0
jq -e '.success==false and .error=="config_commit_failed"' "$TMP/out-no-commit.json" >/dev/null
echo 'PASS configure without a successful commit remains an error'
