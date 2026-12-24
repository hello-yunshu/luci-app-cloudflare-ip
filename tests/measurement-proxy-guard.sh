#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Measurement activation contract: one executor for every probe, a fail-closed
# identity switch, and a guard that refuses to publish when the path changed.
# The rule-analysis matrix lives in tests/measurement-direct-path.sh.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
libdir="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
fixtures="$root/tests/fixtures/measurement-direct-path"
export CFIP_LIB_DIR="$libdir" CFIP_RUNTIME_DIR="$tmp/rt" CFIP_STATUS_DIR="$tmp/st"
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR"
source "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"

ip() {
    case "$2 $3" in
        "-o addr") echo "6: wan inet6 240e::1/64 scope global" ;;
        "route get") echo "1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.2" ;;
        *) : ;;
    esac
}
uci() { echo 0; }
iptables-save() { return 127; }
nft() { return 1; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# A start-stop-daemon stand-in that records the requested identity.
cat >"$tmp/dropper" <<'SH'
#!/bin/sh
while [ "$#" -gt 0 ]; do
    [ "$1" = "--" ] && break
    if [ "$1" = "-c" ]; then shift; printf 'identity=%s\n' "$1"; fi
    shift
done
exit 0
SH
chmod +x "$tmp/dropper"

# Every inherited proxy variable must be gone before the client starts.
out="$(http_proxy=bad https_proxy=bad HTTP_PROXY=bad HTTPS_PROXY=bad ALL_PROXY=bad all_proxy=bad \
    ftp_proxy=bad NO_PROXY=bad "$libdir/probe-exec" sh -c 'printf "%s" "${http_proxy-}${https_proxy-}${HTTP_PROXY-}${HTTPS_PROXY-}${ALL_PROXY-}${all_proxy-}${ftp_proxy-}${NO_PROXY-}"')"
[[ -z "$out" ]] || fail "proxy environment leaked: $out"

# Identity is applied only when the resolver asked for it.
out="$(CFIP_DP_DROPPER="$tmp/dropper" CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID=65534 \
    "$libdir/probe-exec" true)"
[[ "$out" == "identity=0:65534" ]] || fail "identity not applied: $out"
out="$(CFIP_DP_DROPPER="$tmp/dropper" CFIP_PROBE_GUARD=openclash "$libdir/probe-exec" true)"
[[ "$out" == "identity=0:65534" ]] || fail "legacy guard value ignored: $out"
out="$(CFIP_DP_DROPPER="$tmp/dropper" CFIP_DP_MODE=native "$libdir/probe-exec" printf native)"
[[ "$out" == "native" ]] || fail "native mode dropped privileges: $out"

# A malformed identity never reaches the dropper.
set +e
CFIP_DP_DROPPER="$tmp/dropper" CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID='65 34' \
    "$libdir/probe-exec" true >/dev/null 2>&1
rc=$?
set -e
[[ "$rc" == 125 ]] || fail "malformed identity returned $rc, expected 125"

# A dropper that fails must fail the probe, not silently measure as root.
cat >"$tmp/dropper-fail" <<'SH'
#!/bin/sh
exit 125
SH
chmod +x "$tmp/dropper-fail"
set +e
CFIP_DP_DROPPER="$tmp/dropper-fail" CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID=65534 \
    "$libdir/probe-exec" true >/dev/null 2>&1
rc=$?
set -e
[[ "$rc" == 125 ]] || fail "failed identity drop returned $rc, expected 125"

# Mark mode is restricted to the two measurement clients and never execs a
# shell, even though the wrapper itself runs as root.
cat >"$tmp/cfst-mark" <<'SH'
#!/bin/sh
printf '%s\n' "$@" >"${CFIP_TEST_ARGV:?}"
exit 0
SH
cp "$tmp/cfst-mark" "$tmp/cfip-mark-curl"
chmod +x "$tmp/cfst-mark" "$tmp/cfip-mark-curl"
set +e
CFIP_DP_MODE=mark CFIP_DP_MARK=42 "$libdir/probe-exec" sh -c 'exit 0' >/dev/null 2>&1
rc=$?
set -e
[[ "$rc" == 125 ]] || fail "mark mode allowed an arbitrary shell (rc=$rc)"
set +e
CFIP_DP_MODE=mark CFIP_DP_MARK=0 "$libdir/probe-exec" "$tmp/cfst-mark" >/dev/null 2>&1
rc=$?
set -e
[[ "$rc" == 125 ]] || fail "mark mode accepted zero mark"
CFIP_TEST_ARGV="$tmp/cfst.argv" CFIP_DP_MODE=mark CFIP_DP_MARK=42 \
    "$libdir/probe-exec" "$tmp/cfst-mark" -f input -o out
grep -Fx -- '-so-mark' "$tmp/cfst.argv" >/dev/null && grep -Fx '42' "$tmp/cfst.argv" >/dev/null ||
    fail "CFST did not receive the numeric SO_MARK flag"
CFIP_TEST_ARGV="$tmp/curl.argv" CFIP_DP_MODE=mark CFIP_DP_MARK=42 \
    "$libdir/probe-exec" "$tmp/cfip-mark-curl" --cfip-preflight
[[ "$(cat "$tmp/curl.argv")" == --cfip-preflight ]] || fail "curl adapter arguments changed"

# The enforcement probe the resolver uses rejects a dropper that lies.
if CFIP_DP_DROPPER="$tmp/dropper-fail" CFIP_PROBE_EXEC="$libdir/probe-exec" cfip_dp_enforcement_ready 0 65534; then
    fail "enforcement check accepted a failed drop"
fi

# Guard: a run whose resolved mechanism no longer matches refuses to publish.
CFIP_MEASUREMENT_PATH_MODE=unsupported
CFIP_PROBE_GUARD=openclash
CFIP_TXN_RESULT_FILE="$tmp/txn.json"
fail_run() { return 1; }
if cfip_check_probe_guard >/dev/null 2>&1; then fail "guard accepted an unsupported path"; fi
jsonq -e '.snapshotSaved==false and .hostsApplyState=="not_attempted"
       and .reason=="measurement_path_rule_intervention"' "$CFIP_TXN_RESULT_FILE" >/dev/null ||
    fail "guard transaction does not describe the blocked run"

# Guard: same mechanism, different ruleset -> fail closed with a distinct reason.
CFIP_DP_NFT_JSON_FIXTURE="$fixtures/native.json" CFIP_BYPASS_PROXY=1 CFIP_IP_TYPE=ipv4 \
    cfip_dp_capture authoritative
[[ "$CFIP_PROBE_GUARD" == standard ]] || fail "native fixture did not resolve to standard"
CFIP_DP_NFT_JSON_FIXTURE="$fixtures/unrelated.json" CFIP_IP_TYPE=ipv4 cfip_dp_check || rc=$?
[[ "${rc:-0}" == 2 ]] || fail "ruleset change not detected (rc=${rc:-0})"
set +e
cfip_check_probe_guard >/dev/null 2>&1
rc=$?
set -e
[[ "$rc" != 0 ]] || fail "guard accepted a changed ruleset"
jsonq -e '.reason=="measurement_path_changed"' "$CFIP_TXN_RESULT_FILE" >/dev/null ||
    fail "changed-ruleset transaction used the wrong reason"

echo 'PASS measurement executor: env scrub, identity switch, fail-closed drop, guard mismatch and ruleset change'
