#!/usr/bin/env bash
# Directed managed-path regression test. Run inside a disposable OpenWrt
# rootfs (root-owned /usr/bin and /etc) or with an equivalent root environment.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CLI="$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"

mkdir -p "$TMP/bin" /etc/cf_ip
cat >"$TMP/bin/uci" <<'UCI'
#!/bin/sh
args="$*"
case "$args" in
  *"get cf_ip.main.enabled"*) printf '%s\n' "${CFIP_TEST_ENABLED:-0}" ;;
  *"get cf_ip.main.ip_count"*) echo 4 ;;
  *"get cf_ip.main.ip_type"*) echo ipv4 ;;
  *"get cf_ip.main.speedtest_protocol"*) echo tcp ;;
  *"get cf_ip.main.validation_domains"*) echo example.com ;;
  *"get cf_ip.rill.enabled"*) printf '%s\n' "${CFIP_TEST_RILL_ENABLED:-0}" ;;
  *"get cf_ip.rill.mode"*) echo shadow ;;
  *"get cf_ip.rill.runtime"*) printf '%s\n' "${CFIP_TEST_RUNTIME:-/usr/bin/rill-runtime}" ;;
  *"get cf_ip.rill.state_file"*) printf '%s\n' "${CFIP_TEST_STATE:-/etc/cf_ip/rill-state.json}" ;;
  *"get cf_ip.main.work_dir"*) printf '%s\n' "${CFIP_TEST_WORK_DIR:-/usr/bin}" ;;
  *"show cf_ip.main.builtin_sources"*) echo "cf_ip.main.builtin_sources='cloudflare-official-v4'" ;;
  *"get "*) echo "" ;;
  *"set "*) exit 0 ;;
  *"commit "*) exit 0 ;;
  *) exit 0 ;;
esac
UCI
chmod +x "$TMP/bin/uci"

run_cli() {
    PATH="$TMP/bin:$PATH" \
    CFIP_LIB_DIR="$LIB" CFIP_STATUS_DIR="/etc/cf_ip" CFIP_RUNTIME_DIR="$TMP/run" \
    CFIP_LOG_FILE="$TMP/log" CFIP_WORK_DIR="${CFIP_TEST_WORK_DIR:-/usr/bin}" \
    CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json" \
    "$CLI" "$@"
}

# Reproduce the original defect target: an arbitrary file must not be moved.
printf 'PROTECTED\n' >"$TMP/victim"
set +e
out="$(CFIP_TEST_STATE="$TMP/victim" run_cli --rill-reset 2>&1)"
rc=$?
set -e
[[ "$rc" -ne 0 ]]
[[ -f "$TMP/victim" ]]
grep -q 'state_file' <<<"$out"
echo 'PASS unsafe state_file rejected without moving the victim'

# A custom executable path in UCI must not be executed.
cat >"$TMP/evil" <<EVIL
#!/bin/sh
printf 'EVIL-RAN\n' >>"$TMP/evil-marker"
exit 1
EVIL
chmod +x "$TMP/evil"
out="$(CFIP_TEST_RILL_ENABLED=1 CFIP_TEST_RUNTIME="$TMP/evil" run_cli --rill-self-check 2>&1)"
[[ ! -e "$TMP/evil-marker" ]]
grep -q '"available":false' <<<"$out"
echo 'PASS unsafe rill.runtime never executed'

# Work directory and OpenClash config are confined to package-owned paths.
set +e
out="$(CFIP_TEST_WORK_DIR="$TMP/evilwork" run_cli --validate-config 2>&1)"
rc=$?
set -e
[[ "$rc" -ne 0 ]]
grep -q 'work_dir' <<<"$out"
echo 'PASS unsafe work_dir rejected'

# A symlink in the managed state path is rejected.
ln -sf "$TMP/victim" /etc/cf_ip/policy-link
set +e
out="$(CFIP_TEST_STATE=/etc/cf_ip/policy-link run_cli --rill-reset 2>&1)"
rc=$?
set -e
[[ "$rc" -ne 0 ]]
[[ -f "$TMP/victim" ]]
echo 'PASS symlinked state_file rejected'

# Default legacy values still validate.
CFIP_TEST_WORK_DIR=/usr/bin CFIP_TEST_STATE=/etc/cf_ip/rill-state.json run_cli --validate-config >/dev/null
echo 'PASS default managed paths validate'

# Migration regression (needs real uci): a valid custom cron expression and an
# explicit verification domain must survive the upgrade unchanged.
if command -v uci >/dev/null 2>&1 && [ -d /etc/config ] && [ -w /usr/bin ] \
   && [ ! -e /usr/bin/cf-ip-auto ]; then
    cp -p /etc/config/cf_ip "$TMP/cf_ip.before" 2>/dev/null || true
    cat >/etc/config/cf_ip <<CONFIG
config service 'main'
	option enabled '1'
	option cron_interval 'custom'
	option cron_custom '30 7,18,23 * * *'
	option validation_domains 'one.example two.example'
config openclash 'openclash'
	option config '$TMP/legacy.yaml'
CONFIG
    ln -sf "$CLI" /usr/bin/cf-ip-auto
    CFIP_LIB_DIR="$LIB" CFIP_STATUS_DIR="$TMP/status" \
      bash "$LIB/migrate-managed-config.sh" >/dev/null
    [[ "$(uci -q get cf_ip.main.cron_interval)" = custom ]]
    [[ "$(uci -q get cf_ip.main.validation_domains)" = 'one.example two.example' ]]
    # The retired proxy section is gone after migration.
    ! uci -q get cf_ip.openclash.config >/dev/null 2>&1
    echo 'PASS migration keeps custom cron and verification domains and drops the retired proxy section'
    if [ -f "$TMP/cf_ip.before" ]; then
        cp -p "$TMP/cf_ip.before" /etc/config/cf_ip
    else
        rm -f /etc/config/cf_ip
    fi

    # A legacy proxy install stored its verification targets in the proxy
    # section. Carrying them forward must produce a UCI list - one domain per
    # entry - because the LuCI field is a DynamicList. Invalid legacy aliases
    # now abort the whole migration and restore the original UCI snapshot.
    cat >/etc/config/cf_ip <<CONFIG
config service 'main'
	option enabled '1'
	option mode 'passwall'
	option ip_count '4'
config passwall 'passwall'
	option target_domain 'api.cf-gate.dev,cdn.cf-gate.dev'
config hosts 'hosts'
	option enabled '1'
	option domains 'one.example two.example'
	option ip_count '3'
CONFIG
    cp -p /etc/config/cf_ip "$TMP/invalid-before"
    if CFIP_LIB_DIR="$LIB" CFIP_STATUS_DIR="$TMP/status" \
      bash "$LIB/migrate-managed-config.sh" >/dev/null 2>&1; then
        echo 'invalid legacy Hosts list unexpectedly migrated' >&2
        exit 1
    fi
    cmp -s "$TMP/invalid-before" /etc/config/cf_ip || {
        echo 'failed migration did not restore the original UCI file' >&2
        exit 1
    }
    [[ "$(uci -q get cf_ip.main.mode)" = passwall ]]
    [[ "$(uci -q get cf_ip.main.enabled)" = 1 ]]
    [[ "$(uci -q get cf_ip.hosts.domains)" = 'one.example two.example' ]]
    [[ "$(uci -q get cf_ip.hosts.ip_count)" = 3 ]]
    ! uci -q get cf_ip.hosts.binding >/dev/null 2>&1
    echo 'PASS invalid legacy aliases abort and restore the complete original config'

    # Correcting only the aliases allows a retry; the valid proxy targets are
    # carried forward and the old proxy mode is paused exactly once.
    sed -i 's/one.example two.example/api.cf-gate.dev cdn.cf-gate.dev/' /etc/config/cf_ip
    CFIP_LIB_DIR="$LIB" CFIP_STATUS_DIR="$TMP/status" \
      bash "$LIB/migrate-managed-config.sh" >/dev/null
    [[ "$(uci -q get cf_ip.main.validation_domains)" = 'api.cf-gate.dev cdn.cf-gate.dev' ]]
    uci show cf_ip.main.validation_domains | grep -qF "='api.cf-gate.dev' 'cdn.cf-gate.dev'"
    ! uci -q get cf_ip.main.mode >/dev/null 2>&1
    [[ "$(uci -q get cf_ip.main.enabled)" = 0 ]]
    [[ "$(uci -q get cf_ip.hosts.binding)" = 'api.cf-gate.dev=3 cdn.cf-gate.dev=3' ]]
    ! uci -q get cf_ip.hosts.domains >/dev/null 2>&1
    # Explicit re-enable followed by package reinstall/migration stays enabled.
    uci set cf_ip.main.enabled=1; uci commit cf_ip
    CFIP_LIB_DIR="$LIB" CFIP_STATUS_DIR="$TMP/status" \
      bash "$LIB/migrate-managed-config.sh" >/dev/null
    [[ "$(uci -q get cf_ip.main.enabled)" = 1 ]]
    echo 'PASS migration carries targets, pauses old proxy mode once and retries after correction'

    # The same list, with aliases the validator accepts, becomes one binding per
    # domain carrying the legacy count, and the retired fields are removed.
    cat >/etc/config/cf_ip <<CONFIG
config service 'main'
	option enabled '1'
config hosts 'hosts'
	option enabled '1'
	option domains 'api.cf-gate.dev cdn.cf-gate.dev'
	option ip_count '2'
CONFIG
    CFIP_LIB_DIR="$LIB" CFIP_STATUS_DIR="$TMP/status" \
      bash "$LIB/migrate-managed-config.sh" >/dev/null
    [[ "$(uci -q get cf_ip.hosts.binding)" = 'api.cf-gate.dev=2 cdn.cf-gate.dev=2' ]]
    ! uci -q get cf_ip.hosts.domains >/dev/null 2>&1
    ! uci -q get cf_ip.hosts.ip_count >/dev/null 2>&1
    echo 'PASS migration maps a legacy alias list onto per-domain bindings'

    rm -f /usr/bin/cf-ip-auto
    if [ -f "$TMP/cf_ip.before" ]; then
        cp -p "$TMP/cf_ip.before" /etc/config/cf_ip
    else
        rm -f /etc/config/cf_ip
    fi
fi
