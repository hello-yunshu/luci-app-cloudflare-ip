#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# B/P0: a first installation must be able to establish the candidate scope the
# install gate requires.
#
# The startup guard used to reject a Mark-only network before the candidate pool
# existed, so `cfip_prepare_candidate_pool` and the authoritative analysis were
# never reached and no user could ever obtain the install eligibility that
# requires a complete checked scope. This test drives the production entry with
# no status file, no history and no component, and asserts that:
#   * the startup pass is deferred, not failed, for pending scope / missing Mark
#   * a genuinely unknown rule inventory still fails fast
#   * the "needs component" diagnostic persists the complete checked scope,
#     configuration basis, fingerprint and time, and records no measurement
#   * the read-only status/context surfaces expose that scope and eligibility
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fixtures="$root/tests/fixtures/measurement-direct-path"
mkdir -p "$tmp/lib" "$tmp/rt" "$tmp/st" "$tmp/run"
cp "$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"/* "$tmp/lib"/
chmod +x "$tmp/lib/probe-exec"
# A component that is NOT installed: the packaged executables are absent.
export CFIP_LIB_DIR="$tmp/lib" CFIP_RUNTIME_DIR="$tmp/rt" CFIP_STATUS_DIR="$tmp/st"
export CFIP_LOG_FILE="$tmp/rt/log"
export CFIP_MARK_RUNTIME_DIR="$tmp/rt/mark-install"
export CFIP_IP_TYPE=ipv4 CFIP_CANDIDATE_BUDGET=128 CFIP_BYPASS_PROXY=1
unset CFIP_MARK_CURL_BIN CFIP_MARK_CFST_BIN

ip() {
    case "$2 $3" in
        "-o addr") printf '6: wan inet6 240e::1/64 scope global\n' ;;
        "rule show") printf '0: from all lookup local\n32766: from all lookup main\n' ;;
        "route get") printf '%s via 192.168.1.1 dev eth0 src 192.168.1.2\n' "${4:-1.1.1.1}" ;;
        *) : ;;
    esac
}
uci() {
    case "$*" in
        "-q get cf_ip.main.bypass_proxy") printf '1\n' ;;
        "-q get cf_ip.main.ip_type") printf 'ipv4\n' ;;
        "-q get cf_ip.main.candidate_budget") printf '128\n' ;;
        "-q get "*) return 1 ;;
        *) printf '0\n' ;;
    esac
}
nft() { return 1; }
iptables-save() { return 127; }
ip6tables-save() { return 127; }
iptables-legacy-save() { return 127; }
ip6tables-legacy-save() { return 127; }

# shellcheck source=/dev/null
source "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"

# Package-platform seam used by tests/mark-install-security.sh as well: the
# platform fields are what a real router reports.
cfip_mark_platform() {
    CFIP_MARK_FORMAT=ipk; CFIP_MARK_ARCH=x86_64; CFIP_MARK_RELEASE=24.10.8
    CFIP_MARK_FEED_BASE="$CFIP_MARK_FEED_ROOT/24.10.8/x86_64"
    return 0
}
cfip_mark_installed_version() { printf '%s' "${FAKE_INSTALLED_VERSION:-}"; }
cfip_mark_pending_config() { return 0; }
load_config() { return 0; }

fail=0
check() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then printf 'ok %s\n' "$name"
    else printf 'FAIL %s expected=<%s> actual=<%s>\n' "$name" "$expected" "$actual"; fail=$((fail+1)); fi
}

# 1. Startup classification: a Mark-only network without a scope or component is
#    deferrable; an unreadable/unmodelled rule inventory is not.
CFIP_MEASUREMENT_CANDIDATE_IPS=""
CFIP_MEASUREMENT_SCOPE_COMPLETE=false
CFIP_DP_NFT_JSON_FIXTURE="$fixtures/mark_only.json" cfip_dp_capture
check mark-only-startup-mode unsupported "$CFIP_DP_MODE"
check mark-only-startup-reason socket_mark_not_enforceable "$CFIP_DP_REASON"
check mark-only-startup-deferred 0 "$(cfip_startup_path_deferrable; echo $?)"
CFIP_DP_NFT_JSON_FIXTURE="$fixtures/native.json" cfip_dp_capture
check native-startup-reason candidate_scope_pending "$CFIP_DP_REASON"
check native-startup-deferred 0 "$(cfip_startup_path_deferrable; echo $?)"
CFIP_DP_NFT_JSON_FIXTURE="$fixtures/unknown_jump.json" cfip_dp_capture
check unknown-rule-startup-reason local_output_interception_unresolved "$CFIP_DP_REASON"
check unknown-rule-not-deferred 1 "$(cfip_startup_path_deferrable; echo $?)"

# 2. The diagnostic itself: static Mark applicability for the complete checked
#    scope, no component installed.
export CFIP_DP_NFT_JSON_FIXTURE="$fixtures/mark_only.json"
export CFIP_MEASUREMENT_CANDIDATE_IPS=104.16.1.1,104.17.2.2
export CFIP_MEASUREMENT_SCOPE_COMPLETE=true CFIP_MEASUREMENT_POOL_COMPLETE=true CFIP_MEASUREMENT_TOTAL_COUNT=2
cfip_dp_capture authoritative
check checked-scope-complete true "$CFIP_DP_SCOPE_COMPLETE"
check static-applicability candidate_verified "$(jsonq -r '.applicability' <<<"$CFIP_DP_MARK_ANALYSIS_JSON")"
CFIP_TERMINAL_STATUS_PUBLISHED=false
check needs-component-written 0 "$(cfip_stop_needs_component false >/dev/null; echo $?)"
check state-file-state needs_component "$(jsonq -r '.state' "$CFIP_STATUS_DIR/mark-path.json")"
check state-file-scope-complete true "$(jsonq -r '.scopeComplete' "$CFIP_STATUS_DIR/mark-path.json")"
check state-file-total 2 "$(jsonq -r '.totalCount' "$CFIP_STATUS_DIR/mark-path.json")"
check state-file-addresses "104.16.1.1,104.17.2.2" "$(jsonq -r '.addresses | join(",")' "$CFIP_STATUS_DIR/mark-path.json")"
check state-file-config "ipv4/128" "$(jsonq -r '.config.ipType + "/" + (.config.budget|tostring)' "$CFIP_STATUS_DIR/mark-path.json")"
check state-file-no-measurement "false/false/false" \
    "$(jsonq -r '"\(.measured)/\(.learningCommitted)/\(.published)"' "$CFIP_STATUS_DIR/mark-path.json")"
check state-file-fingerprint-match true \
    "$(jsonq -r --arg fp "$CFIP_DP_FINGERPRINT" '.path.fingerprint==$fp' "$CFIP_STATUS_DIR/mark-path.json")"
check state-file-checked-at number "$(jsonq -r '.checkedAt|type' "$CFIP_STATUS_DIR/mark-path.json")"
# publish_status=false must not fabricate a completed run.
check no-run-status-written absent "$([[ -e "$CFIP_STATUS_FILE" ]] && echo present || echo absent)"

# 3. It must not fire for the other three situations.
export FAKE_INSTALLED_VERSION=3.1.0-r1
check installed-component-not-needs 1 "$(cfip_stop_needs_component false >/dev/null; echo $?)"
unset FAKE_INSTALLED_VERSION
CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"pending_scope","checkedCount":0,"totalCount":0,"scopeComplete":false}'
check pending-applicability-not-needs 1 "$(cfip_stop_needs_component false >/dev/null; echo $?)"
cfip_dp_capture authoritative
saved_scope_complete="$CFIP_DP_SCOPE_COMPLETE"
CFIP_DP_SCOPE_COMPLETE=false
check incomplete-scope-not-needs 1 "$(cfip_stop_needs_component false >/dev/null; echo $?)"
CFIP_DP_SCOPE_COMPLETE="$saved_scope_complete"

# 4. A real run publishes the terminal diagnostic instead of a generic failure.
CFIP_RUN_ID="scope-check-fixture"; CFIP_ENABLED=true; CFIP_IP_COUNT=1
CFIP_INPUT_POOL_FILE="$tmp/run/input.json"
printf '%s\n' '[{"ip":"104.16.1.1"},{"ip":"104.17.2.2"}]' >"$CFIP_INPUT_POOL_FILE"
cfip_rill_status_json(){ printf '{"available":false,"state":"disabled"}\n'; }
cfip_publisher_status_json(){ printf '{"success":true,"state":"disabled"}\n'; }
# The authoritative pass in run_v2 records that the complete pool was checked.
CFIP_MEASUREMENT_SCOPE_CHECKED=true
cfip_stop_needs_component true >/dev/null
check run-status-result needs_component "$(jsonq -r '.last_result' "$CFIP_STATUS_FILE")"
check run-status-scope-complete true "$(jsonq -r '.measurementScopeComplete' "$CFIP_STATUS_FILE")"
check run-status-no-selection 0 "$(jsonq -r '.best_ips|length' "$CFIP_STATUS_FILE")"
check run-status-no-speedtest false "$(jsonq -r '.speedtestCompleted' "$CFIP_STATUS_FILE")"

# 5. Read-side: the checked scope authorises installation information, and the
#    status surface exposes the diagnostic without pretending a measurement ran.
mkdir -p "$CFIP_MARK_RUNTIME_DIR"
# Package information is bound to the checked range it was fetched for.
scope_id="$(cfip_scope_select "$CFIP_STATUS_FILE" "$CFIP_STATUS_DIR/mark-path.json" ipv4 128 1 | jsonq -r '.measurementScopeId')"
[ -n "$scope_id" ] || { echo "FAIL scope-identity expected a selected scope"; fail=$((fail+1)); }
jsonq -c '. + {pathFingerprint:$fp,scopeId:$sid,trusted:true,compatible:true,packageAvailability:"available",
    package:{name:"cloudflare-ip-mark-exec",version:"3.1.0-r1",format:"ipk",architecture:"x86_64",
    filename:"cloudflare-ip-mark-exec_3.1.0-r1_x86_64.ipk",sha256:("a"*64),sizeBytes:2900000,
    sourceBase:"https://hello-yunshu.github.io/yun-openwrt-packages/24.10.8/x86_64"}}' \
    --arg fp "$CFIP_DP_FINGERPRINT" --arg sid "$scope_id" <<<'{"checkedAt":0}' >"$tmp/info.base"
jsonq --argjson now "$(date +%s)" '.checkedAt=$now' "$tmp/info.base" >"$CFIP_MARK_RUNTIME_DIR/info.json"
status_out="$(cmd_status 2>/dev/null)"
check status-mark-path-state needs_component "$(jsonq -r '.markPath.state' <<<"$status_out")"
check status-install-eligible true "$(jsonq -r '.markCapability.installEligible' <<<"$status_out")"
check status-checked-scope-total 2 "$(jsonq -r '.markCapability.checkedScope.totalCount' <<<"$status_out")"
check status-package-version 3.1.0-r1 "$(jsonq -r '.markCapability.package.version' <<<"$status_out")"

# The install-side context must accept the same checked scope.
CFIP_STATUS_FILE="$tmp/st/no-status.json"
cfip_mark_context
check context-scope-complete true "$CFIP_MEASUREMENT_SCOPE_COMPLETE"
check context-scope-total 2 "$CFIP_MEASUREMENT_TOTAL_COUNT"
check context-scope-addresses "104.16.1.1,104.17.2.2" "${CFIP_MEASUREMENT_CANDIDATE_IPS}"

# 6. The engine wiring must keep the deferral and the diagnostic on the run
#    path (guards the two lines this fix depends on).
entry="$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
check startup-defers-before-pool yes "$(grep -q 'if cfip_startup_path_deferrable; then' "$entry" && echo yes || echo no)"
check run-stops-as-needs-component 1 "$(grep -c 'if cfip_stop_needs_component; then' "$entry" || true)"
check path-check-action-wired 1 "$(grep -c 'path-check) cmd_path_check' "$entry" || true)"

if ((fail > 0)); then
    printf 'FAIL candidate scope before installation (%d failures)\n' "$fail"
    exit 1
fi
printf 'PASS first installation can establish the scope and request the component\n'
