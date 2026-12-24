#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Self-contained parity/regression for the cfip-probes ucode CLI (validation-probes.sh
# backend). Replaces the old probes jsonq calls. JSON is decoded with python3 only;
# jsonq is never invoked.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
: >"$TMP/in"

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

run() {
	set +e
	"$BIN" "$LIB/cfip-probes-cli.uc" "$@" <"$TMP/in" >"$TMP/out" 2>"$TMP/err"
	printf '%s' "$?" >"$TMP/rc"
	set -e
}
rc() { cat "$TMP/rc"; }
jget() { python3 - "$TMP/out" "$1" <<'PYEOF'
import json,sys
d=json.load(open(sys.argv[1]))
v=eval(sys.argv[2], {"d": d})
if v is None: sys.stdout.write("")
elif isinstance(v, bool): sys.stdout.write("true" if v else "false")
elif isinstance(v, float) and v.is_integer(): sys.stdout.write(str(int(v)))
else: sys.stdout.write(str(v))
PYEOF
}

# status-match: literal and range classes.
run status-match 200 '[200,201]'
[ "$(cat "$TMP/out")" = "true" ] && note status-match-literal || bad status-match-literal
run status-match 404 '["4xx"]'
[ "$(cat "$TMP/out")" = "true" ] && note status-match-class || bad status-match-class
run status-match 500 '[2xx]'
[ "$(cat "$TMP/out")" = "false" ] && note status-match-miss || bad status-match-miss

# record: 24 positional args keep their field names and types.
run record 104.16.1.1 ipv4 example.com t1 name1 https example.com 443 true none 0 200 12 34 56 78 104.16.1.1 104.16.1.1 connected-address false false "detail" HTTP/2 strict
[ "$(jget "d[\"ip\"]")" = "104.16.1.1" ] && [ "$(jget "d[\"port\"]")" = "443" ] && note record-scalar-fields || bad record-scalar-fields
[ "$(jget "d[\"success\"]")" = "true" ] && [ "$(jget "d[\"httpCode\"]")" = "200" ] && [ "$(jget "d[\"totalMs\"]")" = "78" ] && note record-types || bad record-types

# generic projections.
run get-str '{"name":"n1","host":"h1"}' name fallback
[ "$(cat "$TMP/out")" = "n1" ] && note get-str-name || bad get-str-name
run get-str '{"name":"n1"}' host fallback
[ "$(cat "$TMP/out")" = "fallback" ] && note get-str-host-fallback || bad get-str-host-fallback
run get-num '{"n":7}' n 0
[ "$(cat "$TMP/out")" = "7" ] && note get-num || bad get-num
run get-json '{"expectedStatus":[1,2]}' expectedStatus '[]'
[ "$(tr -d '\n' < "$TMP/out")" = "[1,2]" ] && note get-json-array || bad get-json-array
run get-json '{"e":null}' expectedStatus '[]'
[ "$(cat "$TMP/out")" = "[]" ] && note get-json-null-default || bad get-json-null-default

# count-enabled: non-array wraps to one element; enabled=false excluded.
run count-enabled '[{"enabled":true},{"enabled":false},{"enabled":true}]'
[ "$(cat "$TMP/out")" = "2" ] && note count-enabled-array || bad count-enabled-array
run count-enabled '{"enabled":true}'
[ "$(cat "$TMP/out")" = "1" ] && note count-enabled-scalar || bad count-enabled-scalar

# retry / success predicates.
run is-retry '{"success":false,"errorClass":"timeout"}'
[ "$(rc)" -eq 0 ] && note is-retry-yes || bad is-retry-yes
run is-retry '{"success":false,"errorClass":"dns"}'
[ "$(rc)" -eq 1 ] && note is-retry-no || bad is-retry-no
run is-success '{"success":true}'
[ "$(rc)" -eq 0 ] && note is-success-yes || bad is-success-yes

# order-targets: sorts by adapter cost then id; emits one compact JSON line per
# target and preserves a trailing newline so bash `while read` keeps the last.
run order-targets '[{"id":"b","adapter":"tcp"},{"id":"a","adapter":"grpc"},{"id":"c","adapter":"tcp","enabled":false}]'
order_first="$(head -1 "$TMP/out")"
[ "$(printf '%s' "$order_first" | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])')" = "b" ] && note order-first-cheapest || bad order-first-cheapest
[ "$(wc -l < "$TMP/out")" = "2" ] && note order-two-enabled || bad order-two-enabled
python3 - "$TMP/out" <<'PYEOF'
import sys
raw=open(sys.argv[1]).read()
assert raw.endswith("\n"), "trailing newline missing"
lines=[l for l in raw.splitlines() if l]
assert lines[0].endswith('"adapter":"tcp"}') or '"adapter":"tcp"' in lines[0]
PYEOF
[ "$?" -eq 0 ] && note order-trailing-newline || bad order-trailing-newline

# aggregate: successCount/probeCount and the rejected record.
run aggregate '[{"success":true},{"success":false,"errorClass":"http_or_transport","targetId":"x9"}]' 104.16.1.1 ipv4 2
[ "$(jget "d[\"successCount\"]")" = "1" ] && [ "$(jget "d[\"probeCount\"]")" = "2" ] && note aggregate-counts || bad aggregate-counts
[ "$(jget "d[\"errorClass\"]")" = "http_or_transport" ] && [ "$(jget "d[\"failingTargetId\"]")" = "x9" ] && note aggregate-failure || bad aggregate-failure

# empty-record defaults.
run empty-record 104.16.1.1 ipv4
[ "$(jget "d[\"errorClass\"]")" = "no_enabled_targets" ] && [ "$(jget "d[\"probeCount\"]")" = "0" ] && note empty-record-shape || bad empty-record-shape

# unknown command -> rc 2.
run no-such
[ "$(rc)" -eq 2 ] && note unknown-command-rc2 || bad unknown-command-rc2

if [ "$fails" -gt 0 ]; then
	printf '%s\n' "$fails failing check(s)"; exit 1
fi
echo "PASS cfip-probes ucode CLI parity"
