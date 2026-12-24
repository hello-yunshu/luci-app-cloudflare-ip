#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Source ACL policy + actual refresh cache write; not a native rpcd session test.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
BINARY_NAME=cfst
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/support.sh"
CFIP_STATUS_DIR="$TMP/status"; ENV_CACHE_FILE="$CFIP_STATUS_DIR/env_cache.json"; CFIP_WORK_DIR="$TMP/bin"
mkdir -p "$TMP/bin"
cfip_refresh_env >"$TMP/response"
test -s "$ENV_CACHE_FILE"
cmp "$ENV_CACHE_FILE" "$TMP/response"
jsonq -e '.success==true' "$ENV_CACHE_FILE" >/dev/null
ACL="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/rpcd/acl.d/luci-app-cloudflare-ip.json"
jsonq -e '.["luci-app-cloudflare-ip"] | (.read.ubus.cf_ip | index("refresh-env"))==null and (.write.ubus.cf_ip | index("refresh-env"))!=null' "$ACL" >/dev/null || { echo 'FAIL cache-mutating refresh-env granted to read-only session policy'; exit 1; }
python3 - "$ACL" "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/rpcd/cf_ip" <<'PY'
import json,subprocess,sys
acl=json.load(open(sys.argv[1]))['luci-app-cloudflare-ip']
read=set(acl['read']['ubus']['cf_ip']);write=set(acl['write']['ubus']['cf_ip'])
methods=set(json.loads(subprocess.check_output(['sh',sys.argv[2],'list'])))
mutations={'run','clear-log','refresh-env','self-update','download-cfst','mark-install','mark-cancel','source-refresh','adaptive-status','rill-self-check','rill-diagnostics','start','stop','restart','repair-schedule','rill-reset'}
assert mutations <= write and not mutations & read,(read,write)
assert read | write == methods and not read & write,(methods,read,write)
PY
# Router-side Rill update-check cache: readable from the read ACL, written
# only through the write ACL, and persisted as one atomic JSON record.
RPC="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/rpcd/cf_ip"
jsonq -e '.["luci-app-cloudflare-ip"] | (.read.ubus.cf_ip | index("rill-runtime-check"))!=null and (.write.ubus.cf_ip | index("rill-runtime-check-save"))!=null' "$ACL" >/dev/null || { echo 'FAIL Rill check cache RPC ACL missing'; exit 1; }
CACHE_DIR="$TMP/rill-check-cache"
[ "$(CFIP_STATUS_DIR="$CACHE_DIR" sh "$RPC" call rill-runtime-check </dev/null)" = '{"success":true,"record":null}' ] || { echo 'FAIL empty cache read'; exit 1; }
SAVED="$(printf '{"record":{"hasUpdate":true}}' | CFIP_STATUS_DIR="$CACHE_DIR" sh "$RPC" call rill-runtime-check-save)"
printf '%s
' "$SAVED" | jsonq -e '.success==true and .record.hasUpdate==true and (.record.at|type)=="number"' >/dev/null || { echo "FAIL cache save: $SAVED"; exit 1; }
[ "$(CFIP_STATUS_DIR="$CACHE_DIR" sh "$RPC" call rill-runtime-check </dev/null)" = "$SAVED" ] || { echo 'FAIL cache did not persist across calls'; exit 1; }
printf '{"record":{"hasUpdate":false,"at":1700000000}}' | CFIP_STATUS_DIR="$CACHE_DIR" sh "$RPC" call rill-runtime-check-save | jsonq -e '.success==true and .record.hasUpdate==false and .record.at==1700000000' >/dev/null || { echo 'FAIL cache retire keeps original time'; exit 1; }
printf '{"record":{"clear":true}}' | CFIP_STATUS_DIR="$CACHE_DIR" sh "$RPC" call rill-runtime-check-save | jsonq -e '.success==true and .record==null' >/dev/null || { echo 'FAIL cache clear'; exit 1; }
[ "$(CFIP_STATUS_DIR="$CACHE_DIR" sh "$RPC" call rill-runtime-check </dev/null)" = '{"success":true,"record":null}' ] || { echo 'FAIL cache file survived clear'; exit 1; }
printf '{"record":{"hasUpdate":"bad"}}' | CFIP_STATUS_DIR="$CACHE_DIR" sh "$RPC" call rill-runtime-check-save | jsonq -e '.success==false' >/dev/null || { echo 'FAIL invalid record accepted'; exit 1; }
echo 'PASS actual environment refresh writes cache; mutating methods require write ACL and all RPC methods have one policy class'
