#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# A/P0: the signed-feed download client and the Mark measurement client are two
# different programs.
#
# mark-install.sh used to export CFIP_MARK_CURL_BIN=curl. Because it is sourced
# last, that bare value replaced the packaged `cfip-mark-curl` default read by
# direct-path.sh and observe.sh, so probe-exec rejected the client and the
# resolver reported socket_mark_not_enforceable even with the component
# installed. This test sources the complete production entry point, injects no
# client path, and checks the client actually used for measurement, for the
# preflight and for the download.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
libdir="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
fixtures="$root/tests/fixtures/measurement-direct-path"

# The packaged component layout: every CFI library plus the two executables that
# cloudflare-ip-mark-exec installs into /usr/libexec/cf-ip.
mkdir -p "$tmp/lib" "$tmp/rt" "$tmp/st" "$tmp/bin"
cp "$libdir"/* "$tmp/lib"/
cp "$root/package/cloudflare-ip-mark/src/mark-exec-compat.json" "$tmp/lib/mark-exec-compat.json"
chmod +x "$tmp/lib/probe-exec"
cat >"$tmp/lib/cfip-mark-curl" <<'SH'
#!/usr/bin/env bash
printf 'curl-client:%s\n' "$*" >>"$CFIP_TEST_CLIENT_LOG"
[[ "${1:-}" == --cfip-preflight ]] && exit "${CFIP_TEST_CURL_PREFLIGHT_RC:-0}"
exit 0
SH
cat >"$tmp/lib/cfst-mark" <<'SH'
#!/usr/bin/env bash
printf 'cfst-client:%s\n' "$*" >>"$CFIP_TEST_CLIENT_LOG"
[[ "${1:-}" == --version ]] && { printf '%s\n' 'v2.3.5-cfi-mark'; exit 0; }
[[ "${1:-}" == -so-mark ]] || exit 0
exit "${CFIP_TEST_CFST_RC:-0}"
SH
cat >"$tmp/bin/download-curl" <<'SH'
#!/usr/bin/env bash
printf 'download-client:%s\n' "$*" >>"$CFIP_TEST_DOWNLOAD_LOG"
out=''
while (($#)); do [[ "$1" == --output ]] && { shift; out="$1"; }; shift; done
[[ -n "$out" ]] && printf 'signed-index\n' >"$out"
exit 0
SH
chmod +x "$tmp/lib/cfip-mark-curl" "$tmp/lib/cfst-mark" "$tmp/bin/download-curl"
export CFIP_TEST_CLIENT_LOG="$tmp/clients" CFIP_TEST_DOWNLOAD_LOG="$tmp/downloads"
: >"$CFIP_TEST_CLIENT_LOG"; : >"$CFIP_TEST_DOWNLOAD_LOG"

export CFIP_LIB_DIR="$tmp/lib" CFIP_RUNTIME_DIR="$tmp/rt" CFIP_STATUS_DIR="$tmp/st"
export CFIP_LOG_FILE="$tmp/rt/log"
export CFIP_DP_NFT_JSON_FIXTURE="$fixtures/mark_only.json"
export CFIP_MEASUREMENT_CANDIDATE_IPS=104.16.1.1
export CFIP_MEASUREMENT_SCOPE_COMPLETE=true CFIP_MEASUREMENT_POOL_COMPLETE=true CFIP_MEASUREMENT_TOTAL_COUNT=1
export CFIP_IP_TYPE=ipv4 CFIP_BYPASS_PROXY=1
# The product default must work without any client override.
unset CFIP_MARK_CURL_BIN CFIP_MARK_CFST_BIN CFIP_MARK_DOWNLOAD_CURL_BIN

ip() {
    case "$2 $3" in
        "-o addr") printf '6: wan inet6 240e::1/64 scope global\n' ;;
        "rule show") printf '0: from all lookup local\n32766: from all lookup main\n' ;;
        "route get") printf '%s via 192.168.1.1 dev eth0 src 192.168.1.2\n' "${4:-1.1.1.1}" ;;
        *) : ;;
    esac
}
uci() { echo 0; }
nft() { return 1; }
iptables-save() { return 127; }
ip6tables-save() { return 127; }
iptables-legacy-save() { return 127; }
ip6tables-legacy-save() { return 127; }

# shellcheck source=/dev/null
source "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"

fail=0
check() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then printf 'ok %s\n' "$name"
    else printf 'FAIL %s expected=<%s> actual=<%s>\n' "$name" "$expected" "$actual"; fail=$((fail+1)); fi
}

# 1. Sourcing the complete entry (which sources mark-install.sh last) must not
#    define the measurement client variable.
check mark-install-did-not-set-measurement-var "" "${CFIP_MARK_CURL_BIN:-}"
check download-client-variable-is-separate curl "${CFIP_MARK_DOWNLOAD_CURL_BIN:-}"
# 2. The resolver therefore finds the packaged absolute client.
check measurement-client-resolution "$tmp/lib/cfip-mark-curl" "$(cfip_mark_curl_bin)"
check cfst-client-resolution "$tmp/lib/cfst-mark" "$(cfip_mark_cfst_bin)"
check download-client-resolution curl "$(cfip_mark_download_curl_bin)"

# 3. The authoritative resolver selects Mark and proves it with the packaged
#    client (probe-exec enforces the exact basename before exec).
cfip_dp_capture authoritative
check mark-mode mark "$CFIP_DP_MODE"
check mark-proven true "$CFIP_DP_PROVEN"
check mark-reason socket_mark_exempt "$CFIP_DP_REASON"
check mark-value 354 "$CFIP_DP_MARK"
grep -q '^curl-client:--cfip-preflight$' "$CFIP_TEST_CLIENT_LOG" &&
    printf 'ok mark-preflight-used-packaged-client\n' ||
    { printf 'FAIL mark preflight did not use the packaged client\n'; fail=$((fail+1)); }
check https-executor-ready 0 "$(CFIP_DP_MODE=mark CFIP_DP_MARK=354 CFIP_DP_MASK=4294967295 cfip_https_executor_ready; echo $?)"

# 4. Counterexample: the value mark-install.sh used to export. The bare name is
#    not a Mark client; the resolver must stay conservative instead of claiming
#    proof or silently measuring with the ordinary curl.
: >"$CFIP_TEST_CLIENT_LOG"
CFIP_MARK_CURL_BIN=curl cfip_dp_capture authoritative
check conflict-mode unsupported "$CFIP_DP_MODE"
check conflict-proven false "$CFIP_DP_PROVEN"
check conflict-reason socket_mark_not_enforceable "$CFIP_DP_REASON"
check conflict-no-measurement "" "$(cat "$CFIP_TEST_CLIENT_LOG")"
check conflict-https-executor-not-ready 1 "$(CFIP_DP_MODE=mark CFIP_DP_MARK=354 CFIP_MARK_CURL_BIN=curl cfip_https_executor_ready; echo $?)"
unset CFIP_MARK_CURL_BIN

# 5. The signed metadata/package download uses only the ordinary client and does
#    not touch the measurement client.
: >"$CFIP_TEST_CLIENT_LOG"; : >"$CFIP_TEST_DOWNLOAD_LOG"
CFIP_MARK_DOWNLOAD_CURL_BIN="$tmp/bin/download-curl" cfip_mark_http_fetch https://example.invalid/Packages.gz "$tmp/Packages.gz"
check download-used-download-client 1 "$(grep -c '^download-client:' "$CFIP_TEST_DOWNLOAD_LOG" || true)"
check download-did-not-use-measurement-client "" "$(cat "$CFIP_TEST_CLIENT_LOG")"
check download-bytes "signed-index" "$(cat "$tmp/Packages.gz")"

# 6. Component detection follows the same resolvers: an installed package with
#    both executables is usable, a bare curl override makes it incomplete.
cfip_mark_installed_version() { printf '3.1.0-r1'; }
check component-state installed "$(cfip_mark_component_json 3.1.0-r1 | jsonq -r '.state')"
check component-state-with-bare-curl incomplete \
    "$(CFIP_MARK_CURL_BIN=curl cfip_mark_component_json 3.1.0-r1 | jsonq -r '.state')"
unset CFIP_MARK_CURL_BIN

if ((fail > 0)); then
    printf 'FAIL mark client separation (%d failures)\n' "$fail"
    exit 1
fi
printf 'PASS mark download client and Mark measurement client are separated\n'
