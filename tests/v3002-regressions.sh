#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Regression contract for the 3.0.0-2 real-router fixes. This uses isolated
# paths and command doubles; real dnsmasq/ujail verification is a separate
# device/container lane and must not be inferred from this script.
set -Eeuo pipefail
ROOT="${CFIP_TEST_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
PKG="$ROOT/package/luci-app-cloudflare-ip"
LIB="$PKG/root/usr/libexec/cf-ip"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP/state" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_LOG_FILE="$TMP/log"
export CFIP_HOSTS_TESTING=1 CFIP_HOSTS_FILE="$TMP/etc-hosts"
export CFIP_HOSTS_RESULT_FILE="$CFIP_STATUS_DIR/hosts-result.json"
export CFIP_HOSTS_STATUS_FILE="$CFIP_STATUS_DIR/hosts-status.json"
export CFIP_HOSTS_OWNERSHIP_FILE="$CFIP_STATUS_DIR/owner"
export CFIP_HOSTS_PREIMAGE_FILE="$CFIP_STATUS_DIR/preimage"
export CFIP_HOSTS_PREIMAGE_META_FILE="$CFIP_STATUS_DIR/preimage.meta"
export CFIP_HOSTS_PENDING_FILE="$CFIP_STATUS_DIR/pending"
export CFIP_HOSTS_REFRESH_FILE="$CFIP_STATUS_DIR/pending.refresh"
export CFIP_HOSTS_DNS_RESTART_REQUIRED_FILE="$CFIP_STATUS_DIR/dnsmasq-restart-required"
mkdir -p "$CFIP_STATUS_DIR" "$CFIP_RUNTIME_DIR" "$TMP/dns-conf" "$TMP/bin"
chmod 700 "$TMP" "$CFIP_STATUS_DIR" "$CFIP_RUNTIME_DIR"
fail() { echo "FAIL: $*" >&2; exit 1; }

# ---- UCI schedule reading: every preset, custom and invalid value. ----
cat >"$TMP/bin/uci" <<'UCI'
#!/bin/sh
[ "${1:-}" = -q ] && shift
case "${1:-}" in
  show)
    [ "${2:-}" = cf_ip ] || exit 1
    printf 'cf_ip.main=main\n'
    printf "cf_ip.main.enabled='0'\n"
    printf "cf_ip.main.cron_interval='%s'\n" "${CFIP_TEST_INTERVAL:-6h}"
    printf "cf_ip.main.cron_custom='%s'\n" "${CFIP_TEST_CUSTOM:-}"
    printf "cf_ip.main.validation_domains='verify.example'\n"
    printf 'cf_ip.hosts=hosts\n'
    printf "cf_ip.hosts.enabled='1'\n"
    exit 0 ;;
  get)
    key="$2"
    if [ "$key" = cf_ip.main.cron_interval ]; then printf '%s' "${CFIP_TEST_INTERVAL:-6h}"; exit 0; fi
    if [ "$key" = cf_ip.main.cron_custom ]; then printf '%s' "${CFIP_TEST_CUSTOM:-}"; exit 0; fi
    if [ "$key" = cf_ip.main.validation_domains ]; then printf '%s' 'verify.example'; exit 0; fi
    exit 1 ;;
esac
exit 1
UCI
chmod +x "$TMP/bin/uci"
export PATH="$TMP/bin:$PATH" CFIP_LIB_DIR="$LIB"
# shellcheck disable=SC1090
source "$PKG/root/usr/bin/cf-ip-auto-v2"
# Avoid runtime channel checks and unrelated source side effects in config load.
cfip_rill_runtime_allowed() { return 0; }
for pair in '15m=*/15 * * * *' '30m=*/30 * * * *' '1h=0 * * * *' '6h=0 */6 * * *' '12h=0 */12 * * *' '24h=0 */24 * * *' '0 3 * * *=0 3 * * *' '0 3,15 * * *=0 3,15 * * *' '0 */6 * * *=0 */6 * * *'; do
    interval="${pair%%=*}"; expected="${pair#*=}"
    CFIP_TEST_INTERVAL="$interval" CFIP_TEST_CUSTOM='' load_config save >/dev/null || fail "preset $interval rejected"
    [[ "$CFIP_CRON_INTERVAL" == "$interval" ]] || fail "preset $interval read as $CFIP_CRON_INTERVAL"
    [[ "$CFIP_CRON_EXPRESSION" == "$expected" ]] || fail "preset $interval expression $CFIP_CRON_EXPRESSION"
done
export CFIP_TEST_INTERVAL=custom CFIP_TEST_CUSTOM='40 7,18,23 * * *'
load_config save >/dev/null || fail 'custom schedule rejected'
[[ "$CFIP_CRON_INTERVAL" == custom ]] || fail "custom read as $CFIP_CRON_INTERVAL (missing separator regression)"
[[ "$CFIP_CRON_CUSTOM" == '40 7,18,23 * * *' ]] || fail 'custom expression not loaded'
[[ "$CFIP_CRON_EXPRESSION" == '40 7,18,23 * * *' ]] || fail 'custom expression changed'
# The staged RPC candidate uses the same parser, independently of UCI cache.
CFIP_VALIDATE_CANDIDATE_JSON='{"cf_ip.main.enabled":"1","cf_ip.main.cron_interval":"custom","cf_ip.main.cron_custom":"17 3 * * 1","cf_ip.main.validation_domains":["verify.example"]}' \
    load_config save >/dev/null || fail 'staged custom candidate rejected'
[[ "$CFIP_CRON_INTERVAL" == custom && "$CFIP_CRON_EXPRESSION" == '17 3 * * 1' ]] || fail 'staged custom candidate mismatch'
CFIP_VALIDATE_CANDIDATE_JSON='{"cf_ip.main.cron_interval":"custom","cf_ip.main.cron_custom":"61 * * * *"}' \
    load_config save >/dev/null 2>&1 && fail 'invalid custom cron accepted'
CFIP_VALIDATE_CANDIDATE_JSON='{"cf_ip.main.cron_interval":"custom","cf_ip.main.cron_custom":""}' \
    load_config save >/dev/null 2>&1 && fail 'empty custom cron silently fell back'
unset CFIP_VALIDATE_CANDIDATE_JSON

# ---- dnsmasq projection and transaction parity. ----
printf 'conf-dir=%s\n' "$TMP/dns-conf" >"$TMP/dnsmasq.conf"
export CFIP_HOSTS_DNSMASQ_CONF="$TMP/dnsmasq.conf" CFIP_HOSTS_DNSMASQ_CONF_DIR="$TMP/dns-conf"
printf '127.0.0.1 localhost\n192.0.2.44 manual.example\n' >"$CFIP_HOSTS_FILE"
printf '%s\n' '[{"domain":"a.cfi-gate.org","count":"1"},{"domain":"b.cfi-gate.org","count":"2"}]' >"$TMP/bindings.json"
printf '%s\n' '[{"ip":"104.16.1.1","family":"ipv4"},{"ip":"104.16.2.2","family":"ipv4"}]' >"$TMP/selected.json"
# Keep real discovery/drop-in generation, but never restart a host resolver.
cfip_hosts_dns_restart() { CFIP_HOSTS_DNS_RELOAD=restarted; :; }
cfip_hosts_dns_verify_with_retry() { CFIP_HOSTS_DNS_STATE=verified; return 0; }
# Separate Hosts snapshot lifetime from reuse full-optimize cadence. Call the
# real freshness predicate with only the context fingerprint fixed.
cfip_reuse_config_fingerprint() { printf 'test-fp'; }
now="$(date +%s)"
jsonq -n --argjson at "$((now-3600))" '{schemaVersion:2,runId:"run-test",contextFingerprint:"test-fp",createdAt:$at,targetDomains:["verify.example"],verified:true,ips:[{ip:"104.16.1.1",family:"ipv4"}]}' >"$CFIP_HOSTS_RESULT_FILE"
CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL=300 cfip_hosts_result_is_current || fail 'Hosts snapshot incorrectly tied to reuse interval'
jsonq -n --argjson at "$((now-604801))" '{schemaVersion:2,runId:"run-old",contextFingerprint:"test-fp",createdAt:$at,targetDomains:["verify.example"],verified:true,ips:[{ip:"104.16.1.1",family:"ipv4"}]}' >"$CFIP_HOSTS_RESULT_FILE"
if cfip_hosts_result_is_current; then fail 'expired Hosts snapshot accepted'; fi
for iteration in 1 2 3; do
    if ((iteration==2)); then
        printf '%s\n' '[{"ip":"104.16.9.9","family":"ipv4"},{"ip":"104.16.8.8","family":"ipv4"}]' >"$TMP/selected.json"
    fi
    jsonq -n --slurpfile selected "$TMP/selected.json" --argjson at "$(date +%s)" '{schemaVersion:2,runId:"run-test",contextFingerprint:"test-fp",createdAt:$at,targetDomains:["verify.example"],verified:true,ips:$selected[0]}' >"$CFIP_HOSTS_RESULT_FILE"
    cfip_hosts_apply_config "$TMP/bindings.json" true "$TMP/selected.json" "$TMP/out-bindings.json" "$TMP/out-selected.json" >/dev/null \
        || fail "Hosts update $iteration failed: $CFIP_HOSTS_ERROR"
    cmp -s "$CFIP_HOSTS_FILE" "$TMP/dns-conf/cf_ip-hosts/hosts" || fail "Hosts/DNS output differ at iteration $iteration"
    grep -Fq '192.0.2.44 manual.example' "$TMP/dns-conf/cf_ip-hosts/hosts" || fail 'non-CFI record lost from DNS projection'
done
# An idempotent apply must retain the DNS fingerprint/sample together with
# the previous conclusion; otherwise the next read marks the same mapping
# unverified and drops its sampled counts.
fp_now="$(jsonq -r '.mappingFingerprint' "$CFIP_HOSTS_STATUS_FILE")"
jsonq --arg fp "$fp_now" '.dnsState="verified" | .dnsMappingFingerprint=$fp | .dnsCheckedDomains=3 | .dnsCompletedDomains=3 | .dnsTotalDomains=3' \
    "$CFIP_HOSTS_STATUS_FILE" >"$TMP/status-with-dns.json"
mv "$TMP/status-with-dns.json" "$CFIP_HOSTS_STATUS_FILE"
cfip_hosts_apply_config "$TMP/bindings.json" true "$TMP/selected.json" "$TMP/out-bindings.json" "$TMP/out-selected.json" >/dev/null \
    || fail 'idempotent Hosts apply failed'
jsonq -e --arg fp "$fp_now" '.dnsMappingFingerprint==$fp and .dnsState=="verified" and .dnsCheckedDomains==3 and .dnsCompletedDomains==3' \
    "$CFIP_HOSTS_STATUS_FILE" >/dev/null || fail 'idempotent apply lost DNS fingerprint/sample'
[[ -f "$TMP/dns-conf/50-cf_ip-hosts-only.conf" ]] || fail 'CFI dnsmasq drop-in missing'
grep -Fqx 'no-hosts' "$TMP/dns-conf/50-cf_ip-hosts-only.conf" || fail 'direct /etc/hosts not detached'
grep -Fqx "addn-hosts=$TMP/dns-conf/cf_ip-hosts/hosts" "$TMP/dns-conf/50-cf_ip-hosts-only.conf" || fail 'addn-hosts path missing'
old_count="$(grep -c '104.16.1.1 a.cfi-gate.org' "$TMP/dns-conf/cf_ip-hosts/hosts" || true)"
[[ "$old_count" == 0 ]] || fail 'old address remained after update'
rm -rf "$TMP/dns-conf/cf_ip-hosts"
cfip_hosts_sync_restore() { cfip_hosts_update_file "$TMP/bindings.json" "$TMP/selected.json"; }
cfip_hosts_sync_restore || fail 'runtime directory recovery failed'
[[ -f "$TMP/dns-conf/cf_ip-hosts/hosts" ]] || fail 'runtime directory was not recreated'
cmp -s "$CFIP_HOSTS_FILE" "$TMP/dns-conf/cf_ip-hosts/hosts" || fail 'recovered projection differs'

# A projection write failure must fail the operation and restore /etc/hosts.
before="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')"
printf '%s\n' '[{"ip":"104.16.7.7","family":"ipv4"},{"ip":"104.16.6.6","family":"ipv4"}]' >"$TMP/selected.json"
jsonq -n --slurpfile selected "$TMP/selected.json" --argjson at "$(date +%s)" '{schemaVersion:2,runId:"run-test",contextFingerprint:"test-fp",createdAt:$at,targetDomains:["verify.example"],verified:true,ips:$selected[0]}' >"$CFIP_HOSTS_RESULT_FILE"
mkdir -p "$TMP/failure-bin"
cat >"$TMP/failure-bin/mv" <<'MV'
#!/bin/sh
case "$*" in *cf_ip-hosts/.hosts.*) exit 74 ;; esac
exec /bin/mv "$@"
MV
chmod +x "$TMP/failure-bin/mv"
PATH="$TMP/failure-bin:$PATH" cfip_hosts_update_file "$TMP/bindings.json" "$TMP/selected.json" >/dev/null 2>&1 \
    && fail 'projection failure was reported as success'
PATH="${PATH#"$TMP/failure-bin:"}"
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$before" ]] || fail '/etc/hosts not rolled back after projection failure'

# Disabling removes only CFI integration. It does not touch other conf files.
printf '# unrelated user configuration marker\n' >"$TMP/dns-conf/99-user.conf"
# Even if tmpfs already lost the drop-in, disable must clean the projection
# without treating this as first activation and recreating the drop-in.
rm -f "$TMP/dns-conf/50-cf_ip-hosts-only.conf"
: >"$TMP/dns-restarts"
cfip_hosts_dns_restart() { printf 'restart\n' >>"$TMP/dns-restarts"; }
printf '[]\n' >"$TMP/empty.json"
cfip_hosts_apply_config "$TMP/empty.json" false "$TMP/empty.json" "$TMP/out-empty.json" "$TMP/out-empty-selected.json" >/dev/null \
    || fail "disable cleanup failed: ${CFIP_HOSTS_ERROR:-?} ${CFIP_HOSTS_DNS_TEST_OUTPUT:-}"
[[ ! -e "$TMP/dns-conf/50-cf_ip-hosts-only.conf" ]] || fail 'CFI drop-in survived disable'
[[ ! -e "$TMP/dns-conf/cf_ip-hosts/hosts" ]] || fail 'CFI DNS projection survived disable'
[[ ! -s "$TMP/dns-restarts" ]] || fail 'drop-in-less disable restarted or reactivated dnsmasq'
[[ -f "$TMP/dns-conf/99-user.conf" ]] || fail 'unrelated dnsmasq conf removed'
# A missing conf-dir is retryable at boot even though status itself is readable.
mkdir -p "$TMP/missing-conf-parent"
printf 'conf-dir=%s\n' "$TMP/missing-conf-parent/not-ready" >"$TMP/dnsmasq-missing-confdir.conf"
CFIP_HOSTS_DNSMASQ_CONF="$TMP/dnsmasq-missing-confdir.conf" \
CFIP_HOSTS_DNSMASQ_CONF_DIR="$TMP/missing-conf-parent/not-ready" \
    cfip_hosts_dns_observe_runtime
[[ "$CFIP_HOSTS_DNS_INTEGRATION" == confdir_missing ]] || fail 'missing conf-dir classification changed'
grep -Fq '192.0.2.44 manual.example' "$CFIP_HOSTS_FILE" || fail 'user Hosts record removed on disable'

echo 'PASS v3.0.0-2 schedule presets/custom/staged validation, Hosts parity, repeated updates, runtime recovery, projection rollback and scoped disable'
