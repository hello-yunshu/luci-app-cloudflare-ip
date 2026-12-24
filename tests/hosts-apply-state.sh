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
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_HOSTS_TESTING=1 CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_STATUS_DIR="$TMP/status"
export CFIP_HOSTS_FILE="$TMP/hosts" CFIP_HOSTS_RESULT_FILE="$CFIP_STATUS_DIR/hosts-result.json"
export CFIP_HOSTS_STATUS_FILE="$CFIP_STATUS_DIR/hosts-status.json"
export CFIP_HOSTS_OWNERSHIP_FILE="$CFIP_STATUS_DIR/owner"
export CFIP_HOSTS_PREIMAGE_FILE="$CFIP_STATUS_DIR/preimage"
export CFIP_HOSTS_PREIMAGE_META_FILE="$CFIP_STATUS_DIR/preimage.meta"
export CFIP_HOSTS_PENDING_FILE="$CFIP_STATUS_DIR/pending"
export CFIP_HOSTS_REFRESH_FILE="$CFIP_STATUS_DIR/pending.refresh"
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR"
source "$PKG/root/usr/libexec/cf-ip/common.sh"
source "$PKG/root/usr/libexec/cf-ip/source.sh"
source "$PKG/root/usr/libexec/cf-ip/hosts.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }
printf '127.0.0.1 localhost\n' >"$CFIP_HOSTS_FILE"
printf '%s\n' '[{"domain":"api.cfi-gate.org","count":"1"}]' >"$TMP/bindings.json"
printf '%s\n' '[{"ip":"104.16.12.8","family":"ipv4"}]' >"$TMP/selected.json"
cfip_reuse_config_fingerprint() { printf fp; }
cfip_hosts_read_configured_bindings() { cp "$TMP/bindings.json" "$1"; }
cfip_hosts_result_is_current() { return 0; }
cfip_hosts_dns_reload() { CFIP_HOSTS_DNS_RELOAD=skipped; CFIP_HOSTS_DNS_STATE="$TEST_DNS_STATE"; return 0; }
cfip_hosts_dns_verify() { CFIP_HOSTS_DNS_STATE="$TEST_DNS_STATE"; return 0; }

publish() {
    local expected_state="$1" expected_dns="$2" expected_warning="$3"
    TEST_DNS_STATE="$expected_dns"
    CFIP_HOSTS_ENABLED=true
    cfip_hosts_publish_final "$TMP/selected.json" run-state fp 'api.cfi-gate.org' || fail 'publish failed'
    [[ "$CFIP_HOSTS_SNAPSHOT_SAVED" == true && "$CFIP_HOSTS_APPLY_RC" == 0 ]] || fail 'snapshot/apply result conflated'
    cfip_hosts_classify_apply_state "$CFIP_HOSTS_ENABLED" "$CFIP_HOSTS_OPERATION_STATE" "$CFIP_HOSTS_APPLY_RC"
    [[ "$CFIP_HOSTS_APPLY_STATE" == "$expected_state" ]] || fail "applyState=$CFIP_HOSTS_APPLY_STATE expected $expected_state"
    [[ "$CFIP_HOSTS_DNS_STATE" == "$expected_dns" ]] || fail "dnsState=$CFIP_HOSTS_DNS_STATE expected $expected_dns"
    if [[ -n "$expected_warning" ]]; then
        [[ "$CFIP_HOSTS_APPLY_WARNING" == "$expected_warning" ]] || fail "warning=$CFIP_HOSTS_APPLY_WARNING expected $expected_warning"
    else
        [[ -z "$CFIP_HOSTS_APPLY_WARNING" ]] || fail "unexpected warning $CFIP_HOSTS_APPLY_WARNING"
    fi
    jsonq -e --arg state "$expected_state" --arg dns "$expected_dns" \
        '.applyState==$state and (.state=="dns_mismatch" or .state=="verified" or .state=="synced")
         and .dnsState==$dns and .success==true' \
        "$CFIP_HOSTS_STATUS_FILE" >/dev/null || fail "status JSON mismatch: $(cat "$CFIP_HOSTS_STATUS_FILE")"
}

publish applied mismatch dns_mismatch
# Force a real content change before the unverified-DNS case; an unchanged
# idempotent block retains the previous DNS conclusion and adds no new warning.
printf '127.0.0.1 localhost\n192.0.2.44 outside.cfi-gate.org\n' >"$CFIP_HOSTS_FILE"
rm -f "$CFIP_HOSTS_OWNERSHIP_FILE"
publish applied unverified dns_unverified

# An unchanged, already-correct block is still an effective application, but
# must not claim a new file write or a fresh DNS conclusion without rechecking.
before="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')"
publish applied unverified ''
CFIP_HOSTS_FORCE_DNS_VERIFY=true
publish applied verified ''
CFIP_HOSTS_FORCE_DNS_VERIFY=false
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$before" ]] || fail 'idempotent publish rewrote hosts'
[[ "$CFIP_HOSTS_FILE_CHANGED" == false ]] || fail 'idempotent publish reported a write'

# External conflicts are partitioned from writable targets. One remaining
# target is partial; no allowed target is a real conflict, not a partial write.
printf '127.0.0.1 localhost\n192.0.2.44 api.cfi-gate.org\n' >"$CFIP_HOSTS_FILE"
rm -f "$CFIP_HOSTS_OWNERSHIP_FILE"
cfip_hosts_publish_final "$TMP/selected.json" run-conflict fp 'api.cfi-gate.org' || fail 'conflict publish failed'
cfip_hosts_classify_apply_state "$CFIP_HOSTS_ENABLED" "$CFIP_HOSTS_OPERATION_STATE" "$CFIP_HOSTS_APPLY_RC"
[[ "$CFIP_HOSTS_APPLY_STATE" == conflict ]] || fail "all-conflict state=$CFIP_HOSTS_APPLY_STATE"
jsonq -e '.applyState=="conflict" and .state=="conflict" and (.conflicts|length)==1' "$CFIP_HOSTS_STATUS_FILE" >/dev/null \
    || fail 'all-conflict status was not preserved'

echo 'PASS Hosts apply state: real publish DNS mismatch/unverified/idempotence and all-conflict semantics'
