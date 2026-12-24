#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Self-contained parity/regression for the cfip-install ucode CLI.
# Replaces the old mark-install.sh jsonq calls. The assertion path decodes JSON
# with python3 only; jsonq is never invoked.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export CFIP_LIB_DIR="$LIB"
# shellcheck source=/dev/null
source "$LIB/common.sh"

if ! cfip_ucode_resolve >/dev/null 2>&1; then
	echo "UNAVAILABLE: ucode binary required (set CFIP_UCODE_BIN)"
	exit 77
fi
BIN="$(cfip_ucode_resolve)"

fails=0
note() { printf 'ok %s\n' "$1"; }
bad() { fails=$((fails + 1)); printf 'FAIL %s\n' "$1"; }

# cli <module> <command> [args...] -> stdout in $TMP/out, rc in $TMP/rc
cli() {
	local mod="$1"; shift
	set +e
	"$BIN" "$LIB/cfip-${mod}-cli.uc" "$@" >"$TMP/out" 2>"$TMP/err"
	printf '%s' "$?" >"$TMP/rc"
	set -e
}
rc() { cat "$TMP/rc"; }
# json_get <python expression that yields a value from d>
json_get() { python3 - "$TMP/out" "$1" <<'PYEOF'
import json,sys
d=json.load(open(sys.argv[1]))
v=eval(sys.argv[2], {"d": d})
if v is None: sys.stdout.write("")
elif isinstance(v, bool): sys.stdout.write("true" if v else "false")
elif isinstance(v, float) and v.is_integer(): sys.stdout.write(str(int(v)))
else: sys.stdout.write(str(v))
PYEOF
}
json_ok() { python3 - "$TMP/out" <<'PYEOF'
import json,sys
try:
	json.load(open(sys.argv[1]))
	print("yes")
except Exception:
	print("no")
PYEOF
}

# --- predicates ---
printf '%s\n' '{"taskId":"t1"}' >"$TMP/t.json"
cli install task-valid "$TMP/t.json"; [ "$(rc)" -eq 0 ] && note task-valid-ok || bad task-valid-ok
printf '%s\n' '{"phase":"queued"}' >"$TMP/t.json"
cli install task-valid "$TMP/t.json"; [ "$(rc)" -eq 1 ] && note task-valid-missing-id || bad task-valid-missing-id

printf '%s\n' '{"a":true,"b":false}' >"$TMP/v.json"
cli install is-true "$TMP/v.json" a; [ "$(rc)" -eq 0 ] && note is-true-true || bad is-true-true
cli install is-true "$TMP/v.json" b; [ "$(rc)" -eq 1 ] && note is-true-false || bad is-true-false

printf '%s\n' '{"a":"5"}' >"$TMP/v.json"
cli install eq "$TMP/v.json" a 5; [ "$(rc)" -eq 0 ] && note eq-match || bad eq-match
cli install eq "$TMP/v.json" a 6; [ "$(rc)" -eq 1 ] && note eq-mismatch || bad eq-mismatch

# --- scalar reads ---
printf '%s\n' '{"a":{"b":"hi"},"n":7}' >"$TMP/v.json"
cli install get "$TMP/v.json" a.b; [ "$(cat "$TMP/out")" = "hi" ] && note get-nested || bad get-nested
cli install get "$TMP/v.json" missing ""; [ "$(cat "$TMP/out")" = "" ] && note get-missing-default || bad get-missing-default
cli install get-obj "$TMP/v.json" a; [ "$(json_get "d[\"b\"]")" = "hi" ] && note get-obj-shape || bad get-obj-shape
printf '%s\n' '{"x":["a","b",3]}' >"$TMP/v.json"
cli install join "$TMP/v.json" x ","; [ "$(cat "$TMP/out")" = "a,b,3" ] && note join-array || bad join-array

# --- record transforms ---
printf '%s\n' '{"keep":1,"drop":2}' >"$TMP/v.json"
cli install del "$TMP/v.json" drop; [ "$(json_get "list(d.keys())")" = "['keep']" ] && note del-removes || bad del-removes
printf '%s\n' '{"base":true}' >"$TMP/base.json"
cli install merge "$TMP/base.json" 'k={"n":1}'; [ "$(json_get "d[\"k\"][\"n\"]")" = "1" ] && note merge-object || bad merge-object
cli install merge "$TMP/base.json" 'r=raw'; [ "$(json_get "d[\"r\"]")" = "raw" ] && note merge-bare-string || bad merge-bare-string

# --- component ---
cli install component present 1.2.3 amd64 v3; [ "$(json_get "d[\"state\"]")" = "present" ] && note component-state || bad component-state
[ "$(json_get "d[\"installedVersion\"]")" = "1.2.3" ] && note component-version || bad component-version
cli install component absent; [ "$(json_get "d[\"installedVersion\"]")" = "" ] && [ "$(json_get "d[\"executorAbi\"]")" = "" ] && note component-empty-nulls || bad component-empty-nulls

# --- apk info ---
printf '%s\n' '[{"name":"pkg","version":"1.0","installed-size":123,"provides":["a","b"]}]' >"$TMP/apk.json"
cli install apk-info "$TMP/apk.json" pkg; [ "$(rc)" -eq 0 ] && [ "$(cat "$TMP/out")" = $'1.0\t123\ta,b' ] && note apk-info-ok || bad apk-info-ok

# --- token object (info_json is an inline JSON string on the shell side) ---
INFO='{"package":{"architecture":"amd64","format":"ipk","version":"2.0","sha256":"ab","filename":"f.ipk","sourceBase":"base"},"pathFingerprint":"fp","scopeId":"s9","scopeCheckedAt":12}'
cli install token-object abc 1000 "$INFO"
[ "$(json_get "d[\"tokenHash\"]")" = "abc" ] && [ "$(json_get "d[\"architecture\"]")" = "amd64" ] && note token-object-shape || bad token-object-shape

# --- info object ---
cli install info-object 500 ipk amd64 22.03 1.4 f.ipk sha 200 provides "" base fp s9 12 host
[ "$(json_get "d[\"package\"][\"version\"]")" = "1.4" ] && [ "$(json_get "d[\"trusted\"]")" = "true" ] && note info-object-shape || bad info-object-shape

# --- task assembly / transforms ---
cli install task-assemble t1 hash 10 boot '{"version":"1.0"}'
[ "$(json_get "d[\"phase\"]")" = "queued" ] && [ "$(json_get "d[\"confirmed\"][\"version\"]")" = "1.0" ] && note task-assemble-shape || bad task-assemble-shape
printf '%s\n' '{"taskId":"t1","cancelRequested":true}' >"$TMP/t.json"
cli install is-cancel "$TMP/t.json" t1; [ "$(rc)" -eq 0 ] && note is-cancel-yes || bad is-cancel-yes
cli install is-cancel "$TMP/t.json" t9; [ "$(rc)" -eq 1 ] && note is-cancel-id-mismatch || bad is-cancel-id-mismatch

# --- status envelopes (task and capability are inline JSON on the shell side) ---
cli install status-envelope '{"x":1}' '{"y":2}'
[ "$(json_get "d[\"task\"][\"x\"]")" = "1" ] && [ "$(json_get "d[\"markCapability\"][\"y\"]")" = "2" ] && note status-envelope || bad status-envelope
cli install status-envelope '{"x":1}' null; [ "$(json_get "d[\"markCapability\"]")" = "" ] && note status-envelope-null-cap || bad status-envelope-null-cap

cli install extra-installed 2.0 true true; [ "$(json_get "d[\"installed\"]")" = "true" ] && [ "$(json_get "d[\"alreadyInstalled\"]")" = "true" ] && note extra-installed || bad extra-installed
cli install failure code1 true false; [ "$(json_get "d[\"success\"]")" = "false" ] && [ "$(json_get "d[\"accepted\"]")" = "true" ] && note failure-obj || bad failure-obj
cli install start-success t1; [ "$(json_get "d[\"accepted\"]")" = "true" ] && note start-success || bad start-success
cli install manager-rc 12 true; [ "$(json_get "d[\"managerRc\"]")" = "12" ] && [ "$(json_get "d[\"retryable\"]")" = "true" ] && note manager-rc || bad manager-rc

# --- dispatch unknown command -> rc 2 ---
cli install no-such-command
[ "$(rc)" -eq 2 ] && note unknown-command-rc2 || bad unknown-command-rc2

if [ "$fails" -gt 0 ]; then
	printf '%s\n' "$fails failing check(s)"; exit 1
fi
echo "PASS cfip-install ucode CLI parity"
