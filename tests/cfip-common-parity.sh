#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Parity/regression for the cfip-common ucode migration (json-error, read-logs).
# Self-contained: no jsonq on the assertion path; JSON is decoded with python3.
# Covers byte-level escaping, empty/null, trailing-newline preservation and exit
# codes that the old jsonq -cn / -Rsc implementations produced.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export CFIP_LIB_DIR="$LIB"
# shellcheck source=/dev/null
source "$LIB/common.sh"

# Gate: a runnable ucode binary is required.
if ! cfip_ucode_resolve >/dev/null 2>&1; then
	echo "UNAVAILABLE: ucode binary required (set CFIP_UCODE_BIN)"
	exit 77
fi

fail=0
check() { # name expected actual
	if [ "$2" = "$3" ]; then
		printf 'ok %s\n' "$1"
	else
		fail=$((fail + 1))
		printf 'FAIL %s expected=<%s> actual=<%s>\n' "$1" "$2" "$3"
	fi
}

# --- cfip_json_error: jsonq -cn --arg error "$1" '{success:false,error:$error}' ---

out="$(cfip_json_error "plain message")"
printf '%s' "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin)
assert d["success"] is False, d
assert d["error"] == "plain message", d
'
check "json-error plain" 0 "$?"

out="$(cfip_json_error "")"
printf '%s' "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin)
assert d["error"] == "", repr(d["error"])
'
check "json-error empty" 0 "$?"

# Escaping: double quote, backslash, control and non-ASCII must survive the
# JSON round trip exactly as jsonq --arg / jsonq's serializer emitted them.
out="$(cfip_json_error 'he said "hi", a\b line, ü €')"
escaped="$(printf '%s' "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin)
assert d["error"] == "he said \"hi\", a\\b line, ü €", repr(d["error"])
print("decoded")
')"
check "json-error escaping round-trip" "decoded" "$escaped"

# Byte contract: single compact object, trailing newline, no extra fields.
cfip_common_cli json-error bytes >"$TMP/err.json"
python3 -c '
import json
raw=open("'$TMP'/err.json","rb").read()
d=json.loads(raw)
assert list(d.keys()) == ["success","error"], d.keys()
assert raw.endswith(b"\n"), "trailing newline"
assert raw.count(b"\n") == 1, "no embedded newline"
'
check "json-error byte/key contract" 0 "$?"

# --- cfip_read_log_json: printf '%s' "$content" | jsonq -Rsc '{success:true,logs:.}' ---

# The shell wrapper reads the log via $(tail ...), which strips the trailing
# newline before the CLI; internal newlines are preserved. This mirrors the
# original jsonq path byte-for-byte.
printf 'line one\nline two\n' >"$TMP/log-with-newline"
export CFIP_LOG_FILE="$TMP/log-with-newline"
out="$(cfip_read_log_json)"
printf '%s' "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin)
assert d["success"] is True, d
assert d["logs"] == "line one\nline two", repr(d["logs"])
'
check "read-logs preserves internal newlines" 0 "$?"

printf 'line one\nline two' >"$TMP/log-no-newline"
export CFIP_LOG_FILE="$TMP/log-no-newline"
out="$(cfip_read_log_json)"
printf '%s' "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin)
assert d["logs"] == "line one\nline two", repr(d["logs"])
'
check "read-logs no trailing newline" 0 "$?"

: >"$TMP/log-empty"
export CFIP_LOG_FILE="$TMP/log-empty"
out="$(cfip_read_log_json)"
printf '%s' "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin)
assert d["logs"] == "", repr(d["logs"])
'
check "read-logs empty" 0 "$?"

# Missing log file must still yield an empty logs string, not a fault.
unset CFIP_LOG_FILE || true
export CFIP_LOG_FILE="$TMP/does-not-exist"
out="$(cfip_read_log_json)"
printf '%s' "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin)
assert d["success"] is True and d["logs"] == "", d
'
check "read-logs missing file" 0 "$?"

if [ "$fail" -gt 0 ]; then
	echo "FAIL cfip-common parity: $fail check(s)"
	exit 1
fi
echo "cfip-common parity passed"
