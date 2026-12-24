#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Self-contained parity/regression for the cfip-support ucode CLI (support.sh backend).
# Replaces the old support.sh jsonq calls. JSON is decoded with python3 only; jsonq is
# never invoked.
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

# args are passed as argv; stdin content is taken from $TMP/in.
run() {
	set +e
	"$BIN" "$LIB/cfip-support-cli.uc" "$@" <"$TMP/in" >"$TMP/out" 2>"$TMP/err"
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

SHA="$(python3 -c 'import hashlib;print(hashlib.sha256(b"x").hexdigest())')"

# metadata-json record.
run metadata-json 1.2.3 "https://example.com/feed" "$SHA" 123
[ "$(jget "d[\"version\"]")" = "1.2.3" ] && [ "$(jget "d[\"sha256\"]")" = "$SHA" ] && [ "$(jget "d[\"installedAt\"]")" = "123" ] && note metadata-json-shape || bad metadata-json-shape

# qualify: the sole usable record passes and is echoed back.
printf '%s\n' "{\"schemaVersion\":1,\"version\":\"1.2.3\",\"source\":\"https://example.com/feed/x\",\"sha256\":\"$SHA\"}" >"$TMP/in"
run qualify
[ "$(rc)" -eq 0 ] && [ "$(jget "d[\"version\"]")" = "1.2.3" ] && note qualify-accept || bad qualify-accept

# qualify rejects bad schema version.
printf '%s\n' "{\"schemaVersion\":2,\"version\":\"1.2.3\",\"source\":\"https://example.com/feed/x\",\"sha256\":\"$SHA\"}" >"$TMP/in"
run qualify
[ "$(rc)" -eq 1 ] && [ ! -s "$TMP/out" ] && note qualify-reject-schema || bad qualify-reject-schema

# reject non-https source.
printf '%s\n' "{\"schemaVersion\":1,\"version\":\"1.2.3\",\"source\":\"http://example.com/feed/x\",\"sha256\":\"$SHA\"}" >"$TMP/in"
run qualify
[ "$(rc)" -eq 1 ] && note qualify-reject-source || bad qualify-reject-source

# reject short / non-hex digest.
printf '%s\n' "{\"schemaVersion\":1,\"version\":\"1.2.3\",\"source\":\"https://example.com/feed/x\",\"sha256\":\"not-a-digest\"}" >"$TMP/in"
run qualify
[ "$(rc)" -eq 1 ] && note qualify-reject-digest || bad qualify-reject-digest

# reject a non-printable / ideographic-space version token.
printf '%s\n' "{\"schemaVersion\":1,\"version\":\"1.2.3　\",\"source\":\"https://example.com/feed/x\",\"sha256\":\"$SHA\"}" >"$TMP/in"
run qualify
[ "$(rc)" -eq 1 ] && note qualify-reject-ideographic-space || bad qualify-reject-ideographic-space

# release-tag projection.
printf '%s\n' '{"tag_name":"v1.2.3","name":"release"}' >"$TMP/in"
run release-tag
[ "$(cat "$TMP/out")" = "v1.2.3" ] && note release-tag || bad release-tag

# asset url and digest (sha256: prefix stripped).
printf '%s\n' '{"assets":[{"name":"tool.bin","browser_download_url":"https://example.com/tool.bin","digest":"sha256:deadbeef"}]}' >"$TMP/in"
run asset-url tool.bin
[ "$(cat "$TMP/out")" = "https://example.com/tool.bin" ] && note asset-url || bad asset-url
run asset-digest tool.bin
[ "$(cat "$TMP/out")" = "deadbeef" ] && note asset-digest-stripped || bad asset-digest-stripped

# get-str with default.
printf '%s\n' '{"key":"value"}' >"$TMP/in"
run get-str key "fallback"
[ "$(cat "$TMP/out")" = "value" ] && note get-str-value || bad get-str-value
run get-str missing "fallback"
[ "$(cat "$TMP/out")" = "fallback" ] && note get-str-default || bad get-str-default

# unknown command -> rc 2.
run no-such
[ "$(rc)" -eq 2 ] && note unknown-command-rc2 || bad unknown-command-rc2

if [ "$fails" -gt 0 ]; then
	printf '%s\n' "$fails failing check(s)"; exit 1
fi
echo "PASS cfip-support ucode CLI parity"
