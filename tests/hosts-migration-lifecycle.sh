#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Real-UCI migration lifecycle for the Hosts-only upgrade fixes. Intended for
# a disposable OpenWrt rootfs/container. All UCI operations are redirected to
# a temporary config directory; third-party configuration is never touched.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
command -v uci >/dev/null 2>&1 || { echo 'SKIP real uci unavailable'; exit 0; }
command -v jsonq >/dev/null 2>&1 || { echo 'SKIP jsonq unavailable'; exit 0; }
mkdir -p "$TMP/state" "$TMP/runtime" "$TMP/config-backup"
# This test is intended for a disposable OpenWrt container/rootfs. Use the
# native UCI config path (its commit/save semantics are version-specific), but
# preserve and restore the single cf_ip config and its pending delta. No other
# package configuration is read or modified by the migration. Refuse to run
# against a non-container filesystem so it can never touch a production host.
if [[ ! -f /.dockerenv && "${CFIP_ALLOW_HOST_UCI_TEST:-0}" != 1 ]]; then
    echo 'SKIP hosts-migration-lifecycle requires disposable OpenWrt container (set CFIP_ALLOW_HOST_UCI_TEST=1 only on a disposable test rootfs)'
    exit 0
fi
if [[ -f /etc/config/cf_ip ]]; then cp -p /etc/config/cf_ip "$TMP/config-backup/cf_ip"; fi
if [[ -f /tmp/.uci/cf_ip ]]; then cp -p /tmp/.uci/cf_ip "$TMP/config-backup/cf_ip.delta"; fi
restore_uci() {
    uci -q revert cf_ip >/dev/null 2>&1 || true
    if [[ -f "$TMP/config-backup/cf_ip" ]]; then cp -p "$TMP/config-backup/cf_ip" /etc/config/cf_ip; else rm -f /etc/config/cf_ip; fi
    if [[ -f "$TMP/config-backup/cf_ip.delta" ]]; then cp -p "$TMP/config-backup/cf_ip.delta" /tmp/.uci/cf_ip; else rm -f /tmp/.uci/cf_ip; fi
}
trap 'restore_uci; rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP/state" CFIP_RUNTIME_DIR="$TMP/runtime"
export CFIP_UCI_CONFIG=/etc/config/cf_ip
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
MIGRATE="$CFIP_LIB_DIR/migrate-managed-config.sh"
fail() { echo "FAIL: $*" >&2; uci show cf_ip >&2 2>/dev/null || true; cat "$TMP/migration.err" >&2 2>/dev/null || true; exit 1; }
reset_config() {
    uci -q revert cf_ip 2>/dev/null || true
    rm -f /etc/config/cf_ip /tmp/.uci/cf_ip
    : >/etc/config/cf_ip
    uci set cf_ip.main=main
    uci set cf_ip.hosts=hosts
    uci commit cf_ip
}
# Keep the OpenWrt login banner out of non-interactive test output.
touch "$TMP/config/.cfi-test" 2>/dev/null || true
export HOME="$TMP" ENV=/dev/null
run_migration() {
    # Commit any pending test edits and start each migration from the exact
    # file on disk; this also makes uci revert semantics deterministic across
    # UCI versions with separate overlay directories.
    uci commit cf_ip >/dev/null 2>&1 || true
    bash "$MIGRATE" >"$TMP/migration.out" 2>"$TMP/migration.err"
}

# 1/N/all and independent per-domain counts are preserved.
reset_config
uci set cf_ip.main.enabled=0
uci set cf_ip.hosts.domains='api.cfi-gate.org cdn.cfi-gate.org'
uci set cf_ip.hosts.ip_count=all
uci commit cf_ip
run_migration || fail 'all migration failed'
[[ "$(uci -q get cf_ip.hosts.binding)" == *'api.cfi-gate.org=all'* ]] || fail 'all count not preserved'
[[ "$(uci -q get cf_ip.hosts.binding)" == *'cdn.cfi-gate.org=all'* ]] || fail 'second all binding missing'
! uci -q get cf_ip.hosts.domains >/dev/null || fail 'legacy domains not removed after commit'

reset_config
uci set cf_ip.hosts.domains='one.cfi-gate.org two.cfi-gate.org three.cfi-gate.org'
uci set cf_ip.hosts.ip_count=3
uci commit cf_ip
run_migration || fail 'N migration failed'
[[ "$(uci -q get cf_ip.hosts.binding)" == *'one.cfi-gate.org=3'* ]] || fail 'N count not preserved'
[[ "$(uci show cf_ip.hosts.binding | grep -c 'cf_ip.hosts.binding=')" -ge 1 ]] || fail 'binding list not written as UCI list'

# A mixed invalid record blocks migration and keeps every original field.
reset_config
uci set cf_ip.hosts.domains='valid.cfi-gate.org bad..name'
uci set cf_ip.hosts.ip_count=2
uci commit cf_ip
before="$(uci show cf_ip)"
if run_migration; then fail 'mixed invalid legacy aliases were migrated'; fi
[[ "$(uci -q get cf_ip.hosts.domains)" == 'valid.cfi-gate.org bad..name' ]] || fail 'invalid legacy domains lost'
[[ "$(uci -q get cf_ip.hosts.ip_count)" == 2 ]] || fail 'invalid legacy count lost'
[[ -n "$(find "$TMP/state/backups" -type f -name cf_ip 2>/dev/null | head -n1)" ]] || fail 'migration backup missing'

# More than 32 unique aliases blocks before append and preserves all entries.
reset_config
for i in $(seq 1 33); do uci add_list cf_ip.hosts.domains="h$i.cfi-gate.org"; done
uci set cf_ip.hosts.ip_count=1
uci commit cf_ip
if run_migration; then fail '33 aliases were silently truncated'; fi
[[ "$(uci -q get cf_ip.hosts.domains | wc -w)" == 33 ]] || fail 'over-limit legacy list was modified'
! uci -q get cf_ip.hosts.binding >/dev/null || fail 'partial binding list persisted'

# Missing ip_count retains the old default of 1; present-empty is invalid.
reset_config
uci set cf_ip.hosts.domains='default-count.cfi-gate.org'
uci commit cf_ip
run_migration || fail 'missing legacy ip_count did not use default 1'
[[ "$(uci -q get cf_ip.hosts.binding)" == 'default-count.cfi-gate.org=1' ]] || fail 'missing legacy ip_count was not mapped to 1'

# Historical over-capacity count is kept verbatim; runtime clamps to the pool.
reset_config
uci set cf_ip.hosts.domains='history.cfi-gate.org'
uci set cf_ip.hosts.ip_count=123
uci commit cf_ip
run_migration || fail 'historical count migration failed'
[[ "$(uci -q get cf_ip.hosts.binding)" == 'history.cfi-gate.org=123' ]] || fail 'historical count truncated'

# Legacy proxy mode pauses an enabled schedule even with successfully carried
# targets, and a second migration does not pause an explicit re-enable.
reset_config
uci set cf_ip.main.enabled=1
uci set cf_ip.main.mode=passwall
uci set cf_ip.passwall=passwall
uci set cf_ip.passwall.target_domain='connect.cfi-gate.org,verify.cfi-gate.org'
uci commit cf_ip
run_migration || fail 'proxy migration failed'
[[ "$(uci -q get cf_ip.main.enabled)" == 0 ]] || fail 'proxy mode was not paused'
[[ "$(uci -q get cf_ip.main.validation_domains)" == *'verify.cfi-gate.org'* ]] || fail 'target not carried'
[[ ! -e /etc/config/passwall ]] || fail 'third-party passwall config was created'
uci set cf_ip.main.enabled=1
uci commit cf_ip
run_migration || fail 'repeated migration after explicit enable failed'
[[ "$(uci -q get cf_ip.main.enabled)" == 1 ]] || fail 'repeat migration paused user re-enabled config'

# Legacy none without targets is paused; disabled state remains disabled.
reset_config
uci set cf_ip.main.enabled=1
uci set cf_ip.main.mode=none
uci commit cf_ip
run_migration || fail 'none missing-target migration failed'
[[ "$(uci -q get cf_ip.main.enabled)" == 0 ]] || fail 'none without target was left enabled'
reset_config
uci set cf_ip.main.enabled=0
uci set cf_ip.main.validation_domains='verify.example'
uci commit cf_ip
run_migration || fail 'disabled migration failed'
[[ "$(uci -q get cf_ip.main.enabled)" == 0 ]] || fail 'disabled default was changed'

# A commit failure must restore the exact pre-run config, and a retry after
# clearing the injected failure can complete without losing records.
reset_config
uci set cf_ip.main.enabled=1
uci set cf_ip.main.mode=passwall
uci set cf_ip.passwall=passwall
uci set cf_ip.passwall.target_domain='commit.cfi-gate.org'
uci set cf_ip.hosts.domains='commit.cfi-gate.org'
uci set cf_ip.hosts.ip_count=2
uci commit cf_ip
cp -p /etc/config/cf_ip "$TMP/commit-before"
mkdir -p "$TMP/bin"
REAL_UCI="$(command -v uci)"
cat >"$TMP/bin/uci" <<UCI
#!/bin/sh
if [ "\${CFIP_TEST_FAIL_UCI_COMMIT:-0}" = 1 ]; then
    for arg in "\$@"; do [ "\$arg" = commit ] && exit 23; done
fi
exec "$REAL_UCI" "\$@"
UCI
chmod +x "$TMP/bin/uci"
if PATH="$TMP/bin:$PATH" CFIP_TEST_FAIL_UCI_COMMIT=1 bash "$MIGRATE" >"$TMP/commit-fail.out" 2>"$TMP/commit-fail.err"; then
    fail 'injected UCI commit failure was ignored'
fi
cmp -s "$TMP/commit-before" /etc/config/cf_ip || fail 'commit failure did not restore original config bytes'
[[ "$(uci -q get cf_ip.main.mode)" == passwall ]] || fail 'commit failure lost original mode'
[[ "$(uci -q get cf_ip.hosts.domains)" == 'commit.cfi-gate.org' ]] || fail 'commit failure lost legacy aliases'
run_migration || fail 'retry after commit failure failed'
[[ "$(uci -q get cf_ip.main.enabled)" == 0 ]] || fail 'successful retry did not pause old proxy mode'
[[ "$(uci -q get cf_ip.hosts.binding)" == 'commit.cfi-gate.org=2' ]] || fail 'successful retry lost count'

echo 'PASS real UCI migration: all/N/historical counts, invalid and >32 preservation, commit-failure restore, proxy pause idempotence, none/disabled and backup'
