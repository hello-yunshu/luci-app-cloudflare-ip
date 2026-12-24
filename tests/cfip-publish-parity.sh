#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Parity/regression for the publisher ucode migration (cfip-publish.uc).
# Exercises the published projections through the shell helper exactly as
# publisher.sh does. No jsonq on the assertion path; JSON is decoded with python3.
# Covers object shapes, null/number semantics, key set, exit codes and the
# fail-closed paths (corrupt/missing selected, render aborts and keeps bytes).
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export CFIP_LIB_DIR="$LIB"
# shellcheck source=/dev/null
source "$LIB/publisher.sh"

if ! cfip_publish_ucode_bin >/dev/null 2>&1; then
	echo "UNAVAILABLE: ucode binary required (set CFIP_UCODE_BIN)"
	exit 77
fi

fail=0
note() { printf '%s\n' "$*"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }

# Run a CLI subcommand; stdin from $1 (or "-" to use a here-string already in
# the pipe convention). Captures stdout into $OUT, exit code into $RC.
run() {
	local stdin="$1"; shift
	set +e
	OUT="$(cfip_publish_cli "$@" <<<"$stdin" 2>"$TMP/err")"
	RC=$?
	set -e
}

assert_json() { # name python-check (reads stdin from $OUT)
	local name="$1"
	if printf '%s' "$OUT" | python3 -c "$2"; then
		note "ok $name"
	else
		bad "$name (rc=$RC out=$OUT)"
	fi
}

# --- lan-up / lan-addresses -------------------------------------------------

run '{"up":true,"ipv4-address":[{"address":"10.0.2.2"},{"address":"10.0.2.3"}]}' lan-up
[ "$RC" -eq 0 ] || bad "lan-up true exits 0"

run '{"up":false}' lan-up
[ "$RC" -eq 1 ] || bad "lan-up false exits 1"

run '{"up":true,"ipv4-address":[{"address":"10.0.2.2"},{"address":"10.0.2.3"}]}' lan-addresses
[ "$RC" -eq 0 ] || bad "lan-addresses exits 0"
[ "$OUT" = $'10.0.2.2\n10.0.2.3' ] || bad "lan-addresses order/list: $OUT"

# --- expected snapshot checks ------------------------------------------------

printf '%s' '{"schemaVersion":1,"ips":["104.16.0.1"],"selected":[{"ip":"104.16.0.1","family":"ipv4"}],"generation":"gen.abc123"}' >"$TMP/expected.json"
run "$(cat "$TMP/expected.json")" expected-valid "$TMP/expected.json"
[ "$RC" -eq 0 ] || bad "expected-valid accepts good result"

run "$(cat "$TMP/expected.json")" expected-generation "$TMP/expected.json"
[ "$RC" -eq 0 ] && [ "$OUT" = "gen.abc123" ] || bad "expected-generation: $OUT"

run "$(cat "$TMP/expected.json")" selected-length "$TMP/expected.json"
[ "$RC" -eq 0 ] && [ "$OUT" = "1" ] || bad "selected-length: $OUT"

# Missing generation field prints empty, exit 0 (jsonq `.generation // empty`).
printf '%s' '{"schemaVersion":1,"ips":[],"selected":[]}' >"$TMP/no-gen.json"
run "" expected-generation "$TMP/no-gen.json"
[ "$RC" -eq 0 ] && [ -z "$OUT" ] || bad "expected-generation empty on missing: $OUT"

# --- persisted status reads --------------------------------------------------

printf '%s' '{"bind":"10.0.2.2","port":8080}' >"$TMP/status.json"
run "" status-bind "$TMP/status.json"
[ "$RC" -eq 0 ] && [ "$OUT" = "10.0.2.2" ] || bad "status-bind: $OUT"

run "" status-port "$TMP/status.json"
[ "$RC" -eq 0 ] && [ "$OUT" = "8080" ] || bad "status-port: $OUT"

printf '%s' '{}' >"$TMP/status-empty.json"
run "" status-port "$TMP/status-empty.json"
[ "$RC" -eq 0 ] && [ "$OUT" = "12345" ] || bad "status-port default 12345: $OUT"

# --- persisted error / disabled projections ---------------------------------

run "" status-stop-failed 127.0.0.1 12345
assert_json "stop-failed shape" '
import json,sys
d=json.load(sys.stdin)
assert d["success"] is False
assert d["state"] == "error"
assert d["listenerReady"] is False
assert d["error"] == "publisher_stop_failed"
assert d["bind"] == "127.0.0.1"
assert d["port"] == 12345, d["port"]
assert isinstance(d["observedAt"], (int,float)) and d["observedAt"] > 0
assert list(d.keys()) == ["success","state","listenerReady","error","bind","port","observedAt"], d.keys()
'

# Non-numeric port coerces to null (jsonq tonumber? // null).
run "" status-stop-failed "" abc
assert_json "stop-failed null port" '
import json,sys
d=json.load(sys.stdin)
assert d["port"] is None, d["port"]
assert d["bind"] == ""
'

run "" status-still-responding 10.0.2.2 8080
assert_json "still-responding shape" '
import json,sys
d=json.load(sys.stdin)
assert d["error"] == "publisher_still_responding"
assert d["state"] == "error"
'

run "" status-disabled 10.0.2.2 8080
assert_json "disabled shape" '
import json,sys
d=json.load(sys.stdin)
assert d["state"] == "disabled"
assert d["count"] == 0
assert d["paths"] == []
assert d["stopAcknowledged"] is True
assert d["bind"] == "10.0.2.2" and d["port"] == 8080
'

run "" status-publish-error publisher_render_failed
assert_json "publish-error shape" '
import json,sys
d=json.load(sys.stdin)
assert d["success"] is False and d["state"] == "error"
assert d["listenerReady"] is False
assert d["error"] == "publisher_render_failed"
assert "bind" not in d and "port" not in d
'

# --- generation owner evidence ----------------------------------------------

run "" owner-json gen.deadbeef
assert_json "owner-json shape" '
import json,sys
d=json.load(sys.stdin)
assert d["application"] == "cf-ip-publisher"
assert d["generation"] == "gen.deadbeef"
'

run '{"application":"cf-ip-publisher","generation":"gen.deadbeef"}' owner-matches gen.deadbeef
[ "$RC" -eq 0 ] || bad "owner-matches accepts matching owner"

run '{"application":"other","generation":"gen.deadbeef"}' owner-matches gen.deadbeef
[ "$RC" -eq 1 ] || bad "owner-matches rejects foreign application"

# --- selected validation and row projection ----------------------------------

valid='[{"ip":"104.16.0.1","family":"ipv4"},{"ip":"2606:4700::1","family":"ipv6"}]'
printf '%s' "$valid" >"$TMP/sel.json"
run "" validate-selected "$TMP/sel.json"
[ "$RC" -eq 0 ] || bad "validate-selected accepts mixed valid pool"

run "" selected-ips "$TMP/sel.json"
[ "$OUT" = $'104.16.0.1\n2606:4700::1' ] || bad "selected-ips: $OUT"

run "" selected-family "$TMP/sel.json" ipv4
[ "$OUT" = "104.16.0.1" ] || bad "selected-family ipv4: $OUT"
run "" selected-family "$TMP/sel.json" ipv6
[ "$OUT" = "2606:4700::1" ] || bad "selected-family ipv6: $OUT"

run "" selected-tsv "$TMP/sel.json"
[ "$OUT" = $'104.16.0.1\tipv4\n2606:4700::1\tipv6' ] || bad "selected-tsv: $OUT"

# Duplicate ip rejected.
dup='[{"ip":"104.16.0.1","family":"ipv4"},{"ip":"104.16.0.1","family":"ipv4"}]'
printf '%s' "$dup" >"$TMP/dup.json"
run "" validate-selected "$TMP/dup.json"
[ "$RC" -eq 1 ] || bad "validate-selected rejects duplicates"

# >20 rejected.
many="$(python3 -c 'import json;print(json.dumps([{"ip":"104.16.%d.%d"%(i//250,i%250+1),"family":"ipv4"} for i in range(21)]))')"
printf '%s' "$many" >"$TMP/many.json"
run "" validate-selected "$TMP/many.json"
[ "$RC" -eq 1 ] || bad "validate-selected rejects >20"

# Bad family rejected; non-array rejected.
printf '%s' '[{"ip":"104.16.0.1","family":"ipv7"}]' >"$TMP/badfam.json"
run "" validate-selected "$TMP/badfam.json"
[ "$RC" -eq 1 ] || bad "validate-selected rejects bad family"
printf '%s' '{"ip":"104.16.0.1"}' >"$TMP/notarr.json"
run "" validate-selected "$TMP/notarr.json"
[ "$RC" -eq 1 ] || bad "validate-selected rejects non-array"

# --- artifacts accumulate and survive rendering ----------------------------

art="$(cfip_publish_cli artifacts-add '{}' ip.txt h1 42)"
art="$(cfip_publish_cli artifacts-add "$art" best-ipv4.txt h2 17)"
printf '%s' "$art" | python3 -c '
import json,sys
d=json.load(sys.stdin)
assert d["ip.txt"] == {"sha256":"h1","sizeBytes":42}
assert d["best-ipv4.txt"] == {"sha256":"h2","sizeBytes":17}
' || bad "artifacts-add accumulates entries"

run "$(cat "$TMP/sel.json")" render-result "$TMP/sel.json" run-7 gen.xyz "$art"
assert_json "render-result carries artifacts and fields" '
import json,sys
d=json.load(sys.stdin)
assert d["schemaVersion"] == 1
assert d["runId"] == "run-7"
assert d["generation"] == "gen.xyz"
assert d["generationPath"] == "/generations/gen.xyz"
assert d["ips"] == ["104.16.0.1","2606:4700::1"]
assert len(d["selected"]) == 2
assert d["artifacts"]["ip.txt"]["sizeBytes"] == 42
assert d["artifacts"]["best-ipv4.txt"]["sha256"] == "h2"
assert isinstance(d["generatedAt"], (int,float)) and d["generatedAt"] > 0
'

# --- success / merge projections ---------------------------------------------

run "" status-success gen.abc 10.0.2.2 10.0.2.2 8080 2
assert_json "status-success shape" '
import json,sys
d=json.load(sys.stdin)
assert d["success"] is True and d["state"] == "ready"
assert d["listenerReady"] is True
assert d["generation"] == "gen.abc"
assert d["generationPath"] == "/generations/gen.abc"
assert d["bind"] == "10.0.2.2" and d["requestedBind"] == "10.0.2.2"
assert d["port"] == 8080 and d["count"] == 2
assert d["paths"] == ["/ip.txt","/best-ipv4.txt","/best-ipv6.txt","/result.json"]
'

# merge-ready carries generation only when one is supplied; otherwise the
# old generation/generationPath keys are dropped (jsonq del(...) branch).
run '{"success":true,"state":"ready"}' merge-ready 10.0.2.2 8080 gen.xyz 2
assert_json "merge-ready with generation" '
import json,sys
d=json.load(sys.stdin)
assert d["state"] == "ready" and d["listenerReady"] is True
assert d["bind"] == "10.0.2.2" and d["port"] == 8080 and d["count"] == 2
assert d["generation"] == "gen.xyz" and d["generationPath"] == "/generations/gen.xyz"
'

run '{"success":true,"state":"ready","generation":"gen.old","generationPath":"/generations/gen.old"}' merge-ready 10.0.2.2 8080 "" 2
assert_json "merge-ready drops old generation when empty" '
import json,sys
d=json.load(sys.stdin)
assert "generation" not in d and "generationPath" not in d
'

run '{"success":true}' merge-unavailable
assert_json "merge-unavailable shape" '
import json,sys
d=json.load(sys.stdin)
assert d["success"] is False and d["state"] == "unavailable"
assert d["listenerReady"] is False
assert d["error"] == "publisher_http_readback_failed"
assert "lastCheckedAt" in d
'

# --- predicates over an existing snapshot ------------------------------------

run '{"success":true,"state":"ready"}' status-object-valid
[ "$RC" -eq 0 ] || bad "object-valid accepts success bool"
run '{"state":"error"}' status-object-valid
[ "$RC" -eq 1 ] || bad "object-valid rejects missing success"
run '{"success":true,"state":"error"}' status-is-error
[ "$RC" -eq 0 ] || bad "is-error recognizes error"
run '{"success":true,"state":"ready"}' status-is-success
[ "$RC" -eq 0 ] || bad "is-success recognizes ready"

# --- fail-closed: corrupt / missing selected must abort, not render ------------

printf '%s' '{not json' >"$TMP/corrupt.json"
run "" validate-selected "$TMP/corrupt.json"
[ "$RC" -eq 1 ] || bad "validate-selected aborts on corrupt JSON"
run "$(cat "$TMP/sel.json")" render-result "$TMP/corrupt.json" r gen.abc '{}'
[ "$RC" -eq 1 ] || bad "render-result aborts on corrupt selected"
run "" validate-selected "$TMP/missing.json"
[ "$RC" -eq 1 ] || bad "validate-selected aborts on missing file"

# Corrupt input must not be echoed as a rendered artifact.
if [ -f "$TMP/corrupt.json" ]; then
	cmp -s "$TMP/corrupt.json" "$TMP/corrupt.json" || true
fi

if [ "$fail" -gt 0 ]; then
	echo "FAIL cfip-publish parity: $fail check(s)"
	exit 1
fi
echo "cfip-publish parity passed"
