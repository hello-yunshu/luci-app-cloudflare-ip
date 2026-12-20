#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INIT="${CFIP_TEST_INIT:-$ROOT/package/luci-app-cloudflare-ip/root/etc/init.d/cf_ip}"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
. "$INIT"
CRONTAB_FILE="$TMP/root"
cf_ip_cron_ensure(){ :; }
cf_ip_cron_reload(){ :; }
logger(){ :; }
cat >"$TMP/user" <<'CRON'
# user note: cf-ip-auto --run should stay documented
# a b c d /usr/bin/cf-ip-auto --run >/dev/null 2>&1
17 3 * * * /usr/bin/printf 'cf-ip-auto --run'
19 3 * * * /usr/bin/cf-ip-auto --run --custom > /tmp/user.log
20 3 * * * /usr/bin/cf-ip-auto --run >/dev/null 2>&1 # user-owned
21 3 * * * /usr/bin/printf 'cf-ip-auto --sync'
CRON
cp "$TMP/user" "$CRONTAB_FILE"
printf '0 */6 * * * /usr/bin/cf-ip-auto --run >/dev/null 2>&1\n0 * * * * /usr/bin/cf-ip-auto --sync >/dev/null 2>&1\n' >>"$CRONTAB_FILE"
cf_ip_cron_remove
cmp "$TMP/user" "$CRONTAB_FILE"
echo 'PASS removal preserves comments and custom user commands; removes exact historical run/sync entries'
printf '%s\n' '3,8,13,18,23,28,33,38,43,48,53,58 * * * * /usr/bin/cf-ip-auto --rill-feedback >/dev/null 2>&1 # cf_ip managed' >>"$CRONTAB_FILE"
printf '%s\n' '45 0,6,12,18 * * * /usr/bin/cf-ip-auto --source-scheduled >/dev/null 2>&1 # cf_ip managed' >>"$CRONTAB_FILE"
cf_ip_cron_add '0 */6 * * *'
cf_ip_cron_add '0 */6 * * *'
cp "$TMP/user" "$TMP/expected"
printf '0 */6 * * * /usr/bin/cf-ip-auto --run >/dev/null 2>&1 # cf_ip managed\n' >>"$TMP/expected"
printf '%s\n' '3,8,13,18,23,28,33,38,43,48,53,58 * * * * /usr/bin/cf-ip-auto --maintenance >/dev/null 2>&1 # cf_ip managed' >>"$TMP/expected"
cmp "$TMP/expected" "$CRONTAB_FILE"
echo 'PASS duplicate scheduling leaves exactly one managed entry and preserves user lines'
cf_ip_cron_remove
cmp "$TMP/user" "$CRONTAB_FILE"
echo 'PASS managed removal preserves user tasks'
cp "$CRONTAB_FILE" "$TMP/before"
mv(){ return 23; }
if cf_ip_cron_add '0 */6 * * *'; then echo 'failed cron publication reported success' >&2;exit 1;fi
cmp "$TMP/before" "$CRONTAB_FILE"
unset -f mv
echo 'PASS failed cron rename preserves old crontab and returns failure'
for fault in cp awk; do
    eval "$fault(){ return 23; }"
    if cf_ip_cron_add '0 */6 * * *'; then echo "failed $fault reported success" >&2;exit 1;fi
    cmp "$TMP/before" "$CRONTAB_FILE"
    unset -f "$fault"
done
test -z "$(find "$TMP" -name 'root.cf_ip.*' -print)"
echo 'PASS failed preimage copy/render preserves old file and cleans staging'
chmod 600 "$CRONTAB_FILE"
cf_ip_cron_add '0 */6 * * *'
python3 - "$CRONTAB_FILE" <<'PYMODE'
import stat,sys
from pathlib import Path
p=Path(sys.argv[1]);assert stat.S_IMODE(p.stat().st_mode)==0o600
assert p.read_bytes().endswith(b'\n') and b'\\n' not in p.read_bytes()
PYMODE
echo 'PASS cron publication preserves private file mode and terminates the command line'
cf_ip_with_shared_lock(){ return 23; }
rc=0; start_service || rc=$?; test "$rc" -eq 23
rc=0; service_started || rc=$?; test "$rc" -eq 23
rc=0; stop_service || rc=$?; test "$rc" -eq 23
rc=0; service_stopped || rc=$?; test "$rc" -eq 23
cf_ip_with_shared_lock(){ return 0; }
start_service; service_started; stop_service; service_stopped
echo 'PASS rc.common final callbacks retain lifecycle failure or success'


# One maintenance tick per five minutes. Avoid the requested minute whenever possible.
for spec in '0 */6 * * *' '3,8,58 * * * *' '1-59/5 1,2 * * *' '*/15 * * * *' '* * * * *'; do
    cf_ip_cron_add "$spec"
    grep -Fxq "$spec /usr/bin/cf-ip-auto --run >/dev/null 2>&1 # cf_ip managed" "$CRONTAB_FILE"
    python3 - "$CRONTAB_FILE" "$spec" <<'PYCHECK'
from pathlib import Path
import sys
[tick] = [r for r in Path(sys.argv[1]).read_text().splitlines() if ' --maintenance ' in r]
minutes = list(map(int,tick.split()[0].split(',')))
assert minutes == list(range(minutes[0],60,5)) and len(minutes)==12
field=sys.argv[2].split()[0]
excluded={'0':[0],'3,8,58':[3,8,58],'1-59/5':range(1,60,5),'*/15':range(0,60,15),'*':[]}
assert not set(minutes).intersection(excluded[field])
PYCHECK
done
cf_ip_cron_remove
cmp "$TMP/user" "$CRONTAB_FILE"
echo 'PASS maintenance phase adapts to fixed, list, step, range and dense schedules'

# Check the CLI against an actual generated crontab, not a second schedule string.
(
    CLI="$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
    eval "$(sed -n '/^cfip_service_schedule_state() {/,/^}/p; /^cfip_maintenance_phase(){/,/^}/p; /^cfip_source_due(){/,/^}/p; /^cfip_source_config_changed(){/,/^}/p' "$CLI")"
    CFIP_CRONTAB_FILE="$CRONTAB_FILE"
    cf_ip_cron_add '0 */6 * * *'
    test "$(cfip_service_schedule_state '0 */6 * * *')" = scheduled
    cp "$CRONTAB_FILE" "$TMP/saved"
    grep -v -- --maintenance "$TMP/saved" >"$CRONTAB_FILE"
    test "$(cfip_service_schedule_state '0 */6 * * *')" = missing || { echo 'FAIL missing maintenance accepted'; exit 1; }
    sed 's/3,8,13,18,23,28,33,38,43,48,53,58/3/' "$TMP/saved" >"$CRONTAB_FILE"
    test "$(cfip_service_schedule_state '0 */6 * * *')" = missing
    cat "$TMP/saved" "$TMP/saved" >"$CRONTAB_FILE"
    test "$(cfip_service_schedule_state '0 */6 * * *')" = missing
    CFIP_RUNTIME_DIR="$TMP"
    CFIP_CONFIG_FILE="$TMP/config"
    echo '[]' >"$TMP/source-status.json"
    echo 'config source' >"$CFIP_CONFIG_FILE"
    cfip_source_due || { echo 'FAIL new config ignored after empty source list'; exit 1; }
    sha256sum "$CFIP_CONFIG_FILE" >"$TMP/source-config.sha256"
    if cfip_source_due; then echo 'FAIL unchanged empty set keeps refreshing'; exit 1; fi
    echo 'option enabled 1' >>"$CFIP_CONFIG_FILE"
    cfip_source_due
    echo 'PASS maintenance validation and source configuration invalidation'
)
