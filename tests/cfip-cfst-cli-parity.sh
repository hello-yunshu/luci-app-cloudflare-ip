#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Self-contained parity/regression for the cfip-cfst ucode CLI (cfst.sh backend).
# Replaces the old cfst.sh jsonq calls. JSON is decoded with python3 only; jsonq is
# never invoked.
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

cli() {
	set +e
	"$BIN" "$LIB/cfip-cfst-cli.uc" "$@" >"$TMP/out" 2>"$TMP/err"
	printf '%s' "$?" >"$TMP/rc"
	set -e
}
stdin_cli() {
	set +e
	"$BIN" "$LIB/cfip-cfst-cli.uc" "$@" <"$TMP/in" >"$TMP/out" 2>"$TMP/err"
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

# executor descriptor: empty version/required serialize to null, flags bool.
cli executor stub /usr/bin stub-bin 1.2.3 1.2.0 true true
[ "$(jget "d[\"kind\"]")" = "stub" ] && [ "$(jget "d[\"installed\"]")" = "true" ] && note executor-installed || bad executor-installed
[ "$(jget "d[\"version\"]")" = "1.2.3" ] && [ "$(jget "d[\"compatible\"]")" = "true" ] && note executor-version-compatible || bad executor-version-compatible
cli executor stub /usr/bin stub-bin "" "" false false
[ "$(jget "d[\"version\"]")" = "" ] && [ "$(jget "d[\"requiredVersion\"]")" = "" ] && [ "$(jget "d[\"installed\"]")" = "false" ] && note executor-empty-null-flags || bad executor-empty-null-flags

# last-run: echo a bare object; non-object / bad JSON / empty -> null.
printf '%s\n' '{"ok":true,"count":3}' >"$TMP/in"
stdin_cli last-run
[ "$(jget "d[\"ok\"]")" = "true" ] && [ "$(jget "d[\"count\"]")" = "3" ] && note last-run-object || bad last-run-object
printf '%s\n' 'not-json' >"$TMP/in"
stdin_cli last-run
[ "$(cat "$TMP/out")" = "null" ] && note last-run-bad-json-null || bad last-run-bad-json-null
: >"$TMP/in"
stdin_cli last-run
[ "$(cat "$TMP/out")" = "null" ] && note last-run-empty-null || bad last-run-empty-null

# persisted run record: accepted only when rc==0 and reason empty.
cli record 0 "" false 2 '{"kind":"stub"}'
[ "$(jget "d[\"accepted\"]")" = "true" ] && [ "$(jget "d[\"candidateCount\"]")" = "2" ] && [ "$(jget "d[\"executor\"][\"kind\"]")" = "stub" ] && note record-accepted || bad record-accepted
cli record 1 download_failed true 0 '{"kind":"stub"}'
[ "$(jget "d[\"accepted\"]")" = "false" ] && [ "$(jget "d[\"reasonCode\"]")" = "download_failed" ] && [ "$(jget "d[\"partialCsvPresent\"]")" = "true" ] && note record-rejected || bad record-rejected
cli record 0 "" false 0 null
[ "$(jget "d[\"executor\"]")" = "" ] && note record-null-executor || bad record-null-executor

# unknown command -> rc 2.
cli no-such
[ "$(rc)" -eq 2 ] && note unknown-command-rc2 || bad unknown-command-rc2

if [ "$fails" -gt 0 ]; then
	printf '%s\n' "$fails failing check(s)"; exit 1
fi
echo "PASS cfip-cfst ucode CLI parity"
