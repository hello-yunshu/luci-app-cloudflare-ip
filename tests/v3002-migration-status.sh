#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Migration pause explanation and current-vs-history status contract.
set -Eeuo pipefail
ROOT="${CFIP_TEST_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
PKG="$ROOT/package/luci-app-cloudflare-ip"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP/state" CFIP_RUNTIME_DIR="$TMP/runtime"
unset CFIP_UCI_CONFIG CFIP_UCI_DELTA
export CFIP_LIB_DIR="$PKG/root/usr/libexec/cf-ip"
mkdir -p "$TMP/config" "$TMP/delta" "$CFIP_STATUS_DIR" "$CFIP_RUNTIME_DIR"
if [[ -n "${UCI_REAL_BIN:-}" && -x "${UCI_REAL_BIN}" ]]; then
    export PATH="$(cd "$(dirname "$UCI_REAL_BIN")" && pwd):$PATH"
fi
if ! command -v uci >/dev/null 2>&1; then
    if [[ "${CI:-}" == true || "${CI:-}" == 1 ]]; then
        echo 'FAIL: real uci required in CI (set UCI_REAL_BIN from tests/build-real-uci.sh)' >&2
        exit 1
    fi
    echo 'SKIP: real uci required locally; OpenWrt container lane executes this test'
    exit 0
fi
# Use -c/-t isolation whenever the real UCI supports it. An empty config
# directory makes `show` fail even when -c is supported, so probe with a real
# set/commit rather than treating that nonzero as "unsupported".
UCI_BIN="$(command -v uci)"
if "$UCI_BIN" -c "$TMP/config" -t "$TMP/delta" set cf_ip.__probe=probe >/dev/null 2>&1 \
    && "$UCI_BIN" -c "$TMP/config" -t "$TMP/delta" commit cf_ip >/dev/null 2>&1; then
    rm -f "$TMP/config/cf_ip" "$TMP/delta/cf_ip"
    UCI_CONFIG="$TMP/config/cf_ip"
    UCI_DELTA="$TMP/delta/cf_ip"
    export CFIP_UCI_CONFIG="$UCI_CONFIG" CFIP_UCI_DELTA="$UCI_DELTA"
    mkdir -p "$TMP/bin"
    cat >"$TMP/bin/uci" <<UCI
#!/usr/bin/env bash
exec "$UCI_BIN" -c "$TMP/config" -t "$TMP/delta" "\$@"
UCI
    chmod +x "$TMP/bin/uci"
    export PATH="$TMP/bin:$PATH"
else
    [[ -f /.dockerenv || "${CFIP_ALLOW_HOST_UCI_TEST:-0}" == 1 ]] || {
        echo 'SKIP: UCI -c/-t unavailable and traditional UCI requires a disposable container'
        exit 0
    }
    UCI_CONFIG=/etc/config/cf_ip
    UCI_DELTA=/tmp/.uci/cf_ip
    mkdir -p "$TMP/save"
    [[ ! -f /etc/config/cf_ip ]] || cp -p /etc/config/cf_ip "$TMP/save/cf_ip"
    [[ ! -f /tmp/.uci/cf_ip ]] || cp -p /tmp/.uci/cf_ip "$TMP/save/cf_ip.delta"
    restore_host_uci() {
        "$UCI_BIN" -q revert cf_ip >/dev/null 2>&1 || true
        if [[ -f "$TMP/save/cf_ip" ]]; then cp -p "$TMP/save/cf_ip" /etc/config/cf_ip; else rm -f /etc/config/cf_ip; fi
        if [[ -f "$TMP/save/cf_ip.delta" ]]; then cp -p "$TMP/save/cf_ip.delta" /tmp/.uci/cf_ip; else rm -f /tmp/.uci/cf_ip; fi
    }
    trap restore_host_uci EXIT
fi
fail() { echo "FAIL: $*" >&2; exit 1; }
reset() {
    uci -q revert cf_ip >/dev/null 2>&1 || true
    # Each scenario starts without a previous upgrade acknowledgement. The
    # production migration deliberately does not clear this file itself.
    rm -f "$CFIP_STATUS_DIR/migration.json"
    rm -f "${CFIP_UCI_CONFIG:-/etc/config/cf_ip}" "${CFIP_UCI_DELTA:-/tmp/.uci/cf_ip}"
    : >"${CFIP_UCI_CONFIG:-/etc/config/cf_ip}"
    uci set cf_ip.main=main
    uci set cf_ip.hosts=hosts
    uci set cf_ip.rill=rill
    uci commit cf_ip
}
reset
uci set cf_ip.main.enabled=1
uci set cf_ip.main.mode=openclash
uci set cf_ip.openclash=openclash
uci set cf_ip.openclash.target_domain='connect.example,verify.example'
uci set cf_ip.openclash.secret='must-not-be-copied'
uci set cf_ip.main.cron_interval=custom
uci set cf_ip.main.cron_custom='40 7,18,23 * * *'
uci set cf_ip.hosts.enabled=1
uci add_list cf_ip.hosts.binding='alias.cfi-gate.org=2'
uci set cf_ip.rill.enabled=1
uci set cf_ip.rill.mode=shadow
uci commit cf_ip
bash ${CFIP_TEST_TRACE:+-x} "$CFIP_LIB_DIR/migrate-managed-config.sh" >"$TMP/migration.out" 2>"$TMP/migration.err" || { cat "$TMP/migration.err" >&2; uci show cf_ip >&2 || true; fail 'first migration failed'; }
[[ "$(uci -q get cf_ip.main.enabled)" == 0 ]] || fail 'legacy proxy mode was not paused'
[[ "$(uci -q get cf_ip.main.cron_interval)" == custom ]] || fail 'schedule not preserved'
[[ "$(uci -q get cf_ip.main.cron_custom)" == '40 7,18,23 * * *' ]] || fail 'custom expression not preserved'
[[ "$(uci -q get cf_ip.hosts.enabled)" == 1 ]] || fail 'Hosts setting not preserved'
[[ "$(uci -q get cf_ip.rill.mode)" == shadow ]] || fail 'Rill setting not preserved'
[[ "$(uci -q get cf_ip.main.validation_domains)" == *'verify.example'* ]] || fail 'targets not carried'
[[ -f "$CFIP_STATUS_DIR/migration.json" ]] || fail 'migration pause state missing'
jsonq -e '.state=="paused" and .reason=="legacy_proxy_mode_retired" and .legacyMode=="openclash" and .targetsCarried==true and .automaticResume==false and (.backup|type)=="string"' "$CFIP_STATUS_DIR/migration.json" >/dev/null || fail 'bad migration state'
! grep -Rq 'must-not-be-copied' "$CFIP_STATUS_DIR/migration.json" || fail 'sensitive legacy value copied into migration state'
backup="$(jsonq -r '.backup' "$CFIP_STATUS_DIR/migration.json")"
[[ -f "$backup/cf_ip" && -s "$backup/cf_ip" ]] || fail 'pre-upgrade config backup missing'
# Repeated migration must not create a second pause or change explicit enable.
uci set cf_ip.main.enabled=1
uci commit cf_ip
before="$(uci show cf_ip)"
bash "$CFIP_LIB_DIR/migrate-managed-config.sh" >/dev/null 2>&1 || fail 'second migration failed'
[[ "$(uci -q get cf_ip.main.enabled)" == 1 ]] || fail 'repeat migration paused explicit recovery'
[[ "$(uci show cf_ip)" == "$before" ]] || fail 'idempotent migration changed recovered config'
# Seeing enabled=1 during an upgrade is not proof that the explicit recovery
# start succeeded. Only init's post-validation/cron/status path may clear it.
[[ -f "$CFIP_STATUS_DIR/migration.json" ]] || fail 'repeat migration cleared pause before successful start'
jsonq -e '.state=="paused" and .reason=="legacy_proxy_mode_retired"' "$CFIP_STATUS_DIR/migration.json" >/dev/null || fail 'pause notice changed on repeat migration'

# 3.0.0-r1 -> r2: no legacy mode, existing bindings and custom schedule are
# already authoritative. Migration must not pause or rewrite them.
reset
uci set cf_ip.main.enabled=1
uci set cf_ip.main.validation_domains='verify.example'
uci set cf_ip.main.cron_interval=custom
uci set cf_ip.main.cron_custom='40 7,18,23 * * *'
uci set cf_ip.hosts.enabled=1
uci add_list cf_ip.hosts.binding='existing.cfi-gate.org=2'
uci set cf_ip.rill.enabled=0
uci commit cf_ip
bash "$CFIP_LIB_DIR/migrate-managed-config.sh" >/dev/null 2>&1 || fail 'r1 -> r2 migration failed'
[[ "$(uci -q get cf_ip.main.enabled)" == 1 ]] || fail 'r1 -> r2 paused an already migrated schedule'
[[ "$(uci -q get cf_ip.main.cron_custom)" == '40 7,18,23 * * *' ]] || fail 'r1 -> r2 custom cron lost'
[[ "$(uci -q get cf_ip.hosts.binding)" == 'existing.cfi-gate.org=2' ]] || fail 'r1 -> r2 bindings lost'
[[ ! -f "$CFIP_STATUS_DIR/migration.json" ]] || fail 'r1 -> r2 created a legacy pause notice'

# Upgrade backups are bounded to the newest entries; unrelated files survive.
reset
rm -rf "$CFIP_STATUS_DIR/backups"
mkdir -p "$CFIP_STATUS_DIR/backups"
for n in 1 2 3 4 5; do
    mkdir -p "$CFIP_STATUS_DIR/backups/pre-upgrade-2026010100000${n}.10${n}"
    printf 'old-%s\n' "$n" >"$CFIP_STATUS_DIR/backups/pre-upgrade-2026010100000${n}.10${n}/cf_ip"
done
mkdir -p "$CFIP_STATUS_DIR/backups/keep-unrelated"
: >"$CFIP_STATUS_DIR/backups/note.txt"
uci set cf_ip.main.enabled=0
uci set cf_ip.main.candidate_budget=5
uci commit cf_ip
CFIP_MIGRATION_BACKUP_KEEP=3 bash "$CFIP_LIB_DIR/migrate-managed-config.sh" >/dev/null 2>&1 || fail 'retention migration failed'
[[ "$(uci -q get cf_ip.main.candidate_budget)" == 100 ]] || fail 'retention scenario did not migrate'
[[ "$(find "$CFIP_STATUS_DIR/backups" -maxdepth 1 -type d -name 'pre-upgrade-*' | wc -l)" -eq 3 ]] || fail 'upgrade backups were not bounded'
[[ -d "$CFIP_STATUS_DIR/backups/pre-upgrade-20260101000004.104" && -d "$CFIP_STATUS_DIR/backups/pre-upgrade-20260101000005.105" ]] || fail 'newest backups not retained'
[[ ! -e "$CFIP_STATUS_DIR/backups/pre-upgrade-20260101000001.101" ]] || fail 'old backup not pruned'
[[ -d "$CFIP_STATUS_DIR/backups/keep-unrelated" && -f "$CFIP_STATUS_DIR/backups/note.txt" ]] || fail 'unrelated backup directory content pruned'
new_backup="$(ls -d "$CFIP_STATUS_DIR/backups"/pre-upgrade-* | grep -v '2026010100000' | head -n 1)"
[[ -n "$new_backup" && -f "$new_backup/cf_ip" ]] || fail 'current run backup missing after pruning'
# Invalid retention settings fall back to three instead of deleting everything.
uci set cf_ip.main.candidate_budget=5
uci commit cf_ip
CFIP_MIGRATION_BACKUP_KEEP=0 bash "$CFIP_LIB_DIR/migrate-managed-config.sh" >/dev/null 2>&1 || fail 'fallback retention migration failed'
[[ "$(find "$CFIP_STATUS_DIR/backups" -maxdepth 1 -type d -name 'pre-upgrade-*' | wc -l)" -eq 3 ]] || fail 'invalid retention policy deleted too many backups'
# Default retention keeps three as well when the override is not set.
uci set cf_ip.main.candidate_budget=5
uci commit cf_ip
env -u CFIP_MIGRATION_BACKUP_KEEP bash "$CFIP_LIB_DIR/migrate-managed-config.sh" >/dev/null 2>&1 || fail 'default retention migration failed'
[[ "$(find "$CFIP_STATUS_DIR/backups" -maxdepth 1 -type d -name 'pre-upgrade-*' | wc -l)" -eq 3 ]] || fail 'default retention policy did not keep three backups'
# A run without configuration changes still prunes old leftovers.
for n in 6 7; do mkdir -p "$CFIP_STATUS_DIR/backups/pre-upgrade-2026010100000${n}.10${n}"; done
[[ "$(find "$CFIP_STATUS_DIR/backups" -maxdepth 1 -type d -name 'pre-upgrade-*' | wc -l)" -eq 5 ]] || fail 'no-change prune setup failed'
bash "$CFIP_LIB_DIR/migrate-managed-config.sh" >/dev/null 2>&1 || fail 'no-change migration failed'
[[ "$(find "$CFIP_STATUS_DIR/backups" -maxdepth 1 -type d -name 'pre-upgrade-*' | wc -l)" -eq 3 ]] || fail 'no-change migration did not prune old backups'
[[ ! -e "$CFIP_STATUS_DIR/backups/pre-upgrade-20260101000006.106" ]] || fail 'no-change pruning retained oldest backup'
# A failed migration must not create a backup or prune existing ones.
for n in 8 9; do mkdir -p "$CFIP_STATUS_DIR/backups/pre-upgrade-2026010100000${n}.10${n}"; done
printf 'old-keep\n' >"$CFIP_STATUS_DIR/backups/pre-upgrade-20260101000008.108/cf_ip"
uci set cf_ip.hosts.domains='valid.cfi-gate.org bad..name'
uci commit cf_ip
if bash "$CFIP_LIB_DIR/migrate-managed-config.sh" >/dev/null 2>&1; then fail 'invalid legacy hosts alias was not rejected'; fi
[[ "$(find "$CFIP_STATUS_DIR/backups" -maxdepth 1 -type d -name 'pre-upgrade-*' | wc -l)" -eq 5 ]] || fail 'failed migration pruned existing backups'
[[ -f "$CFIP_STATUS_DIR/backups/pre-upgrade-20260101000008.108/cf_ip" ]] || fail 'failed migration lost old backup content'
reset

# Current hosts health must invalidate an old mismatch fingerprint.
printf '127.0.0.1 localhost\n# BEGIN CFI MANAGED HOSTS\n104.16.1.1 alias.cfi-gate.org\n# END CFI MANAGED HOSTS\n' >"$TMP/hosts"
export CFIP_HOSTS_FILE="$TMP/hosts"
# shellcheck disable=SC1091
source "$CFIP_LIB_DIR/common.sh"
# shellcheck disable=SC1091
source "$CFIP_LIB_DIR/hosts.sh"
# Isolate DNS discovery before the first status serialization. Otherwise a
# real dnsmasq in a disposable OpenWrt rootfs can make this pure mapping test
# depend on an unrelated system instance and its runtime directory.
mkdir -p "$TMP/dns-conf"
printf 'conf-dir=%s\n' "$TMP/dns-conf" >"$TMP/dnsmasq.conf"
pidof() { :; }
export -f pidof 2>/dev/null || true
export CFIP_HOSTS_DNSMASQ_CONF="$TMP/dnsmasq.conf" CFIP_HOSTS_DNSMASQ_CONF_DIR="$TMP/dns-conf"
mkdir -p "$TMP/dns-conf/cf_ip-hosts"
cp "$TMP/hosts" "$TMP/dns-conf/cf_ip-hosts/hosts"
printf '# active test drop-in\n' >"$TMP/dns-conf/50-cf_ip-hosts-only.conf"
mappings="$(cfip_hosts_block_mappings)"
fp="$(cfip_hosts_mappings_fingerprint "$mappings")"
jsonq -cn --arg fp old-fingerprint '{mappedKnown:true,mappingFingerprint:$fp,dnsState:"mismatch",applyState:"applied",state:"dns_mismatch",error:"dns_mismatch"}' >"$CFIP_STATUS_DIR/hosts-status.json"
# Source only status helpers without executing CLI entrypoint.
CFIP_STATUS_DIR="$CFIP_STATUS_DIR"
eval "$(sed -n '/^cfip_current_hosts_health_json()/,/^cmd_status(){/p' "$PKG/root/usr/bin/cf-ip-auto-v2" | sed '$d')"
health="$(cfip_current_hosts_health_json)"
jsonq -e '.current==false and .dnsState=="unverified" and .lastOperationState=="dns_mismatch"' <<<"$health" >/dev/null || fail 'old mismatch shown as current health'
jsonq -cn --arg fp "$fp" '{mappedKnown:true,mappingFingerprint:$fp,dnsMappingFingerprint:$fp,dnsState:"verified",applyState:"applied",state:"verified",error:null}' >"$CFIP_STATUS_DIR/hosts-status.json"
health="$(cfip_current_hosts_health_json)"
jsonq -e '.current==true and .dnsCurrent==true and .dnsState=="verified"' <<<"$health" >/dev/null || fail 'current verified health not reported'
# A later successful synchronization must replace the current mismatch while
# leaving the previous run's warning untouched in the main status record.
printf '{"schemaVersion":2,"enabled":true,"running":false,"last_result":"warning","error":"Hosts: dns_mismatch"}' >"$CFIP_STATUS_DIR/status.json"
printf '%s\n' '[{"domain":"alias.cfi-gate.org","count":"1"}]' >"$TMP/bindings.json"
CFIP_HOSTS_DNS_STATE=verified
CFIP_HOSTS_DNS_MAPPING_FINGERPRINT="$fp"
CFIP_HOSTS_DNS_CHECKED=1 CFIP_HOSTS_DNS_COMPLETED=1 CFIP_HOSTS_DNS_TOTAL=1 CFIP_HOSTS_DNS_CHECKED_AT="$(date +%s)"
cfip_hosts_render_status verified '' '[]' "$TMP/bindings.json" >/dev/null
cfip_hosts_status_json >"$TMP/hosts-status.out"
jsonq -e '.dnsState=="verified" and .state=="verified" and .error==null' "$TMP/hosts-status.out" >/dev/null || { cat "$TMP/hosts-status.out" >&2; fail 'manual sync did not clear current mismatch'; }
# An inactive drop-in invalidates the old DNS pass without rewriting the last
# successful operation record. Discovery is already isolated above.
rm -f "$TMP/dns-conf/50-cf_ip-hosts-only.conf"
CFIP_HOSTS_ENABLED=true cfip_hosts_status_json >"$TMP/hosts-missing.out"
jsonq -e '.dnsState=="unverified" and .dnsRuntimeState=="inactive" and .state=="verified"' "$TMP/hosts-missing.out" >/dev/null || { cat "$TMP/hosts-missing.out" >&2; fail 'inactive DNS projection retained verified state'; }
printf '# test\n' >"$TMP/dns-conf/50-cf_ip-hosts-only.conf"
rm -f "$TMP/dns-conf/cf_ip-hosts/hosts"
CFIP_HOSTS_ENABLED=true cfip_hosts_status_json >"$TMP/hosts-projection-missing.out"
jsonq -e '.dnsState=="failed" and .dnsRuntimeState=="missing" and .state=="verified"' "$TMP/hosts-projection-missing.out" >/dev/null || { cat "$TMP/hosts-projection-missing.out" >&2; fail 'missing DNS projection retained verified state'; }

echo 'PASS migration preservation/idempotence/safe pause metadata/backup retention and current-vs-history Hosts health'
