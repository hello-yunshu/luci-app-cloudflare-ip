#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Focused F2/F3/F5 regressions: strict saved bindings, unknown live mappings,
# explicit empty deletion, and snapshot-saved vs Hosts-apply-failed semantics.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_HOSTS_TESTING=1 CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_STATUS_DIR="$TMP/status"
export CFIP_HOSTS_FILE="$TMP/hosts" CFIP_HOSTS_RESULT_FILE="$TMP/status/hosts-result.json"
export CFIP_HOSTS_STATUS_FILE="$TMP/status/hosts-status.json" CFIP_HOSTS_OWNERSHIP_FILE="$TMP/status/owner"
export CFIP_HOSTS_PREIMAGE_FILE="$TMP/status/preimage" CFIP_HOSTS_PREIMAGE_META_FILE="$TMP/status/preimage.meta"
export CFIP_HOSTS_PENDING_FILE="$TMP/status/pending" CFIP_HOSTS_REFRESH_FILE="$TMP/status/pending.refresh"
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR" "$TMP/bin" "$TMP/uci-config"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/source.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/hosts.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }
printf '127.0.0.1 localhost\n# BEGIN CFI MANAGED HOSTS\n104.16.12.8 api.cfi-gate.org\n# END CFI MANAGED HOSTS\n' >"$CFIP_HOSTS_FILE"
block_before="$(sed -n '/BEGIN CFI/,/END CFI/p' "$CFIP_HOSTS_FILE" | sha256sum | awk '{print $1}')"

# The real UCI CLI is preferred. Its -c option is injected through a small
# wrapper so the test never touches /etc/config on the host.
if command -v uci >/dev/null 2>&1; then
    uci_real() { command uci -c "$TMP/uci-config" "$@"; }
    uci() { uci_real "$@"; }
    : >"$TMP/uci-config/cf_ip"
    uci_real set cf_ip.hosts=hosts
    uci_real commit cf_ip
    UCI_KIND=real
else
    # Deterministic snapshot/failure double for Mac hosts without UCI. This is
    # not claimed as real-UCI evidence; the real UCI branch is exercised in CI.
    UCI_KIND=fixture
    UCI_SNAPSHOT="$TMP/uci-show"
    cat >"$TMP/bin/uci" <<'UCI'
#!/usr/bin/env bash
[[ "$1" == -q ]] && shift
case "$1" in
  show) cat "$UCI_SNAPSHOT" ;;
  get)
    key="$2"
    if [[ -f "$UCI_SNAPSHOT" ]]; then
      sed -n "s/^${key//./\\.}=//p" "$UCI_SNAPSHOT" | head -n1 | sed "s/^'//;s/'$//;s/' '/ /g"
    fi ;;
  *) exit 0 ;;
esac
UCI
    chmod +x "$TMP/bin/uci"
    export UCI_SNAPSHOT PATH="$TMP/bin:$PATH"
    printf "cf_ip.hosts=hosts\n" >"$UCI_SNAPSHOT"
fi

write_binding() {
    local entry="$1"
    if [[ "$UCI_KIND" == real ]]; then
        uci_real delete cf_ip.hosts.binding 2>/dev/null || true
        uci_real add_list "cf_ip.hosts.binding=$entry"
        uci_real commit cf_ip
    else
        printf "cf_ip.hosts=hosts\ncf_ip.hosts.binding='%s'\n" "$entry" >"$UCI_SNAPSHOT"
    fi
}

# Empty new field means no explicit records only when the option is absent.
cfip_hosts_read_configured_bindings "$TMP/read.json" || fail 'absent binding list was not an empty config'
jsonq -e '.==[]' "$TMP/read.json" >/dev/null || fail 'absent binding list decoded incorrectly'

write_binding 'api.cfi-gate.org=1'
cfip_hosts_read_configured_bindings "$TMP/read.json" || fail 'valid binding rejected'
jsonq -e '.==[{"domain":"api.cfi-gate.org","count":"1"}]' "$TMP/read.json" >/dev/null || fail 'valid binding changed'

for bad in 'api.cfi-gate.org=1 broken-token' 'api.cfi-gate.org=0' 'api.cfi-gate.org=999999999999999999999999999999'; do
    write_binding "$bad"
    if cfip_hosts_read_configured_bindings "$TMP/read-bad.json"; then
        fail "invalid saved binding accepted: $bad"
    fi
done
# Every invalid read leaves the live owned block byte-identical.
[[ "$(sed -n '/BEGIN CFI/,/END CFI/p' "$CFIP_HOSTS_FILE" | sha256sum | awk '{print $1}')" == "$block_before" ]] || fail 'invalid read changed hosts block'

# A historical over-capacity value is retained, not truncated or expanded.
write_binding 'legacy.cfi-gate.org=123'
cfip_hosts_read_configured_bindings "$TMP/read-legacy.json" || fail 'historical count rejected'
jsonq -e '.[0].count=="123"' "$TMP/read-legacy.json" >/dev/null || fail 'historical count was rewritten'
printf '%s\n' '[{"domain":"legacy.cfi-gate.org","count":"123"}]' >"$TMP/legacy-pool.json"
printf '%s\n' '[{"ip":"104.16.12.8","family":"ipv4"}]' >"$TMP/pool.json"
cfip_hosts_plan_from_pool "$TMP/legacy-pool.json" "$TMP/pool.json" "$TMP/legacy-plan.json"
jsonq -e 'length==1 and .[0].ip=="104.16.12.8"' "$TMP/legacy-plan.json" >/dev/null || fail 'historical count did not clamp to actual pool'

# Explicit [] is a deletion instruction; a non-empty array of blank rows is not.
printf '%s\n' '[]' >"$TMP/empty.json"
cfip_hosts_normalize_bindings "$TMP/empty.json" "$TMP/empty.norm.json" || fail 'explicit empty list rejected'
printf '%s\n' '[{"domain":"   ","count":"1"}]' >"$TMP/blank.json"
if cfip_hosts_normalize_bindings "$TMP/blank.json" "$TMP/blank.norm.json"; then fail 'all-blank submission became empty list'; fi
[[ "$CFIP_HOSTS_ERROR" == empty_binding_list ]] || fail "wrong blank error: $CFIP_HOSTS_ERROR"

# Unreadable/malformed live state is unknown, never a known empty block.
printf '# BEGIN CFI MANAGED HOSTS\n104.16.12.8 api.cfi-gate.org\n' >"$TMP/malformed-hosts"
CFIP_HOSTS_FILE="$TMP/malformed-hosts" cfip_hosts_status_json >"$TMP/unknown-status.json"
jsonq -e '.mappedKnown==false and (.mappings|length)==0 and (.actualIpCount==null)' "$TMP/unknown-status.json" >/dev/null || fail 'malformed block reported known empty state'

# Permission-denied is a real negative only as a non-root reader. Root can
# bypass chmod 000, so skip that exact case when this test is run as root.
if [[ "$(id -u)" != 0 ]]; then
    printf '127.0.0.1 localhost\n# BEGIN CFI MANAGED HOSTS\n104.16.12.8 api.cfi-gate.org\n# END CFI MANAGED HOSTS\n' >"$TMP/unreadable-hosts"
    chmod 000 "$TMP/unreadable-hosts"
    if CFIP_HOSTS_FILE="$TMP/unreadable-hosts" cfip_hosts_block_mappings >"$TMP/unreadable.json"; then
        fail 'unreadable block reported success'
    fi
    [[ "$CFIP_HOSTS_MAPPINGS_KNOWN" == false ]] || fail 'unreadable block was known'
fi

# Snapshot persistence succeeds while Hosts application failure is separately
# observable and never converted into a snapshot-write failure.
write_binding 'api.cfi-gate.org=1'
cfip_reuse_config_fingerprint() { printf 'fp\n'; }
CFIP_HOSTS_ENABLED=true
cfip_hosts_apply_config() { CFIP_HOSTS_ERROR=managed_block_edited; CFIP_HOSTS_FILE_ROLLED_BACK=false; return 1; }
printf '%s\n' '[{"ip":"104.16.12.8","family":"ipv4"}]' >"$TMP/selected.json"
cfip_hosts_publish_final "$TMP/selected.json" run-snapshot fp 'api.cfi-gate.org' || fail 'Hosts apply failure was conflated with snapshot failure'
[[ "$CFIP_HOSTS_SNAPSHOT_SAVED" == true && "$CFIP_HOSTS_APPLY_RC" == 1 ]] || fail 'snapshot/apply outcomes not separated'
jsonq -e '.verified==true and .runId=="run-snapshot"' "$CFIP_HOSTS_RESULT_FILE" >/dev/null || fail 'trusted snapshot was not retained'

# R4: command substitution must preserve each validator's specific error in
# the parent, and a later success must clear the previous failure.
normalize_error() {
    local domain="$1" expected_rc="$2" expected_error="$3" rc=0 output
    output="$(cfip_hosts_normalize_one "$domain")" || rc=$?
    [[ "$rc" == "$expected_rc" ]] || fail "normalize rc=$rc expected $expected_rc for $domain"
    if ((expected_rc==0)); then
        [[ "$output" == "$expected_error" ]] || fail "normalize output=$output expected $expected_error"
    else
        [[ "$output" == "$expected_error" ]] || fail "error output '$output' expected $expected_error for $domain"
    fi
}
normalize_error 'API.CFI-GATE.ORG.' 0 'api.cfi-gate.org'
normalize_error '' 2 ''
normalize_error '   ' 2 ''
normalize_error 'bad name.cfi-gate.org' 1 domain_syntax
normalize_error 'localhost' 1 reserved_domain
normalize_error '104.16.132.229' 1 ip_literal_not_domain
normalize_error 'x.local' 1 reserved_domain
normalize_error 'printer.home.arpa' 0 'printer.home.arpa'
long_domain="$(printf 'a%.0s' $(seq 1 470)).cfi-gate.org"
normalize_error "$long_domain" 1 domain_length
printf '%s\n' '[{"domain":"api.cfi-gate.org","count":"1"},{"domain":"API.CFI-GATE.ORG.","count":"2"}]' >"$TMP/duplicate.json"
if cfip_hosts_normalize_bindings "$TMP/duplicate.json" "$TMP/duplicate.norm.json"; then fail 'conflicting duplicate accepted'; fi
[[ "$CFIP_HOSTS_ERROR" == duplicate_domain ]] || fail "duplicate error lost: $CFIP_HOSTS_ERROR"
printf '%s\n' '[{"domain":"api.cfi-gate.org","count":"1"}]' >"$TMP/valid-after-error.json"
cfip_hosts_normalize_bindings "$TMP/valid-after-error.json" "$TMP/valid-after-error.norm.json" || fail 'valid normalization after error failed'
[[ -z "$CFIP_HOSTS_ERROR" ]] || fail "successful normalization retained old error: $CFIP_HOSTS_ERROR"

echo "PASS Hosts config safety ($UCI_KIND UCI), strict negatives, validator errors, historical count, unknown mappings and snapshot/apply separation"