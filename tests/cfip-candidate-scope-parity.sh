#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Parity/regression for the candidate-scope ucode migration (cfip-scope.uc).
# Exercises normalize, run-pool merge and read-side fragment through the shell
# helper exactly as candidate-scope.sh does. No jsonq on the assertion path;
# JSON is decoded with python3. Covers counts, nulls, reason codes, array/object
# tolerance and the legacy/complete/config-mismatch fragment branches.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export CFIP_LIB_DIR="$LIB"
# shellcheck source=/dev/null
source "$LIB/candidate-scope.sh"

if ! cfip_scope_ucode_bin >/dev/null 2>&1; then
	echo "UNAVAILABLE: ucode binary required (set CFIP_UCODE_BIN)"
	exit 77
fi

fail=0
note() { printf '%s\n' "$*"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }

run() { # stdin... cli-args
	local stdin="$1"; shift
	set +e
	OUT="$(cfip_scope_cli "$@" <<<"$stdin" 2>"$TMP/err")"
	RC=$?
	set -e
}

assert_json() {
	local name="$1"
	if printf '%s' "$OUT" | python3 -c "$2"; then
		note "ok $name"
	else
		bad "$name (rc=$RC out=$OUT)"
	fi
}

# --- structural predicates ---------------------------------------------------

printf '%s' '["104.16.0.1","104.16.0.2"]' >"$TMP/arr.json"
run "" is-array "$TMP/arr.json"
[ "$RC" -eq 0 ] || bad "is-array accepts array"

printf '%s' '{"a":1}' >"$TMP/obj.json"
run "" is-array "$TMP/obj.json"
[ "$RC" -eq 1 ] || bad "is-array rejects object"

printf '%s' '{bad' >"$TMP/bad.json"
run "" is-array "$TMP/bad.json"
[ "$RC" -eq 1 ] || bad "is-array aborts on corrupt JSON"

# jsonq length: array/object/string use length, number passes through, else 0.
printf '%s' '["a","b","c"]' >"$TMP/lens.json"
run "" length "$TMP/lens.json"
[ "$OUT" = "3" ] || bad "length array: $OUT"
printf '%s' '"hello"' >"$TMP/lenstr.json"
run "" length "$TMP/lenstr.json"
[ "$OUT" = "5" ] || bad "length string: $OUT"
printf '%s' '42' >"$TMP/lennum.json"
run "" length "$TMP/lennum.json"
[ "$OUT" = "42" ] || bad "length number passthrough: $OUT"

# extract-ips: strings and objects.
printf '%s' '["104.16.0.1",{"ip":"104.16.0.2"}]' >"$TMP/ext.json"
run "" extract-ips "$TMP/ext.json"
[ "$OUT" = $'104.16.0.1\n104.16.0.2' ] || bad "extract-ips rows: $OUT"

# lines-array: non-empty lines only; empty file yields [].
printf '104.16.0.1\n104.16.0.2\n' >"$TMP/rows.txt"
run "" lines-array "$TMP/rows.txt"
assert_json "lines-array splits non-empty" '
import json,sys
d=json.load(sys.stdin)
assert d == ["104.16.0.1","104.16.0.2"], d
'
: >"$TMP/rows-empty.txt"
run "" lines-array "$TMP/rows-empty.txt"
assert_json "lines-array empty" '
import json,sys
assert json.load(sys.stdin) == []
'

# --- build-normalized --------------------------------------------------------

printf '%s' '["104.16.0.1","104.16.0.2"]' >"$TMP/uniq.json"
run "" build-normalized 4 4 0 2 ipv4 128 run_pool "$TMP/uniq.json"
assert_json "build-normalized complete pool" '
import json,sys
d=json.load(sys.stdin)
assert d["schemaVersion"] == 1
assert d["source"] == "run_pool"
assert d["rawCount"] == 4 and d["validCount"] == 4 and d["invalidCount"] == 0
assert d["duplicateCount"] == 2 and d["totalCount"] == 2
assert d["reportedTotalCount"] == 4
assert d["overflow"] is False and d["poolComplete"] is True
assert d["scopeComplete"] is False and d["historyOnly"] is False and d["checkedCount"] == 0
assert d["normalizedIps"] == ["104.16.0.1","104.16.0.2"]
assert d["authoritativeIps"] == []
assert d["config"] == {"ipType":"ipv4","budget":128}
assert d["reasonCode"] is None
'

# Over budget: total exceeds budget -> overflow and not pool complete.
run "" build-normalized 130 130 0 130 ipv4 128 run_pool "$TMP/uniq.json"
assert_json "build-normalized over budget" '
import json,sys
d=json.load(sys.stdin)
assert d["overflow"] is True and d["poolComplete"] is False
'

# invalid-pool diagnostic record.
run "" invalid-pool ipv4 128
assert_json "invalid-pool record" '
import json,sys
d=json.load(sys.stdin)
assert d["source"] == "run_pool" and d["reasonCode"] == "invalid_pool"
assert d["poolComplete"] is False and d["scopeComplete"] is False
assert d["authoritativeIps"] == []
assert d["config"] == {"ipType":"ipv4","budget":128}
'

# --- merge-run reason codes --------------------------------------------------

# checked=true, complete pool -> reason null, authoritative list published.
complete='{"rawCount":2,"validCount":2,"invalidCount":0,"totalCount":2,"poolComplete":true,"overflow":false,"normalizedIps":["104.16.0.1","104.16.0.2"]}'
run "$complete" merge-run true
assert_json "merge-run checked complete" '
import json,sys
d=json.load(sys.stdin)
assert d["poolComplete"] is True and d["scopeComplete"] is True
assert d["checkedCount"] == 2
assert d["authoritativeIps"] == ["104.16.0.1","104.16.0.2"]
assert d["reasonCode"] is None
'

# not checked -> authority_not_checked, authoritative empty.
run "$complete" merge-run false
assert_json "merge-run not checked" '
import json,sys
d=json.load(sys.stdin)
assert d["scopeComplete"] is False and d["checkedCount"] == 0
assert d["authoritativeIps"] == []
assert d["reasonCode"] == "authority_not_checked"
'

# empty pool.
empty='{"rawCount":0,"validCount":0,"invalidCount":0,"totalCount":0,"poolComplete":false,"normalizedIps":[]}'
run "$empty" merge-run true
assert_json "merge-run empty pool" '
import json,sys
d=json.load(sys.stdin)
assert d["reasonCode"] == "empty_pool" and d["poolComplete"] is True
'

# invalid address present.
inv='{"rawCount":3,"validCount":2,"invalidCount":1,"totalCount":2,"poolComplete":false,"normalizedIps":["104.16.0.1"]}'
run "$inv" merge-run true
assert_json "merge-run invalid address" '
import json,sys
d=json.load(sys.stdin)
assert d["reasonCode"] == "invalid_address"
'

# incomplete pool (old poolComplete false, not empty).
inc='{"rawCount":4,"validCount":4,"invalidCount":0,"totalCount":4,"poolComplete":false,"normalizedIps":["104.16.0.1","104.16.0.2","104.16.0.3","104.16.0.4"]}'
run "$inc" merge-run true
assert_json "merge-run incomplete pool" '
import json,sys
d=json.load(sys.stdin)
assert d["reasonCode"] == "incomplete_pool"
'

# over 512.
over='{"rawCount":513,"validCount":513,"invalidCount":0,"totalCount":513,"poolComplete":false,"overflow":false,"normalizedIps":[]}'
run "$over" merge-run true
assert_json "merge-run over 512" '
import json,sys
d=json.load(sys.stdin)
assert d["reasonCode"] == "pool_over_512"
'

# --- fragment branches -------------------------------------------------------

complete_fixture='{
 "ip_type":"ipv4","candidate_budget":128,
 "measurementScope":["104.16.0.1","104.16.0.2"],
 "measurementScopeTotal":2,"measurementScopeCheckedCount":2,
 "measurementScopeComplete":true,"measurementScopePoolComplete":true,
 "candidateScope":{"schemaVersion":1,"source":"run_pool","rawCount":2,"validCount":2,"invalidCount":0,"duplicateCount":0,"totalCount":2,"checkedCount":2,"poolComplete":true,"scopeComplete":true,"authoritativeIps":["104.16.0.1","104.16.0.2"],"config":{"ipType":"ipv4","budget":128},"reasonCode":null}
}'
printf '%s' "$complete_fixture" >"$TMP/frag-complete.json"
run "" fragment "$TMP/frag-complete.json" ipv4 128
assert_json "fragment complete" '
import json,sys
d=json.load(sys.stdin)
assert d["measurementScopeComplete"] is True
assert d["measurementScopeTotal"] == 2 and d["measurementScopeCheckedCount"] == 2
assert d["measurementScopePoolComplete"] is True
assert d["measurementScopeConfigMatches"] is True
c=d["candidateScope"]
assert c["scopeComplete"] is True and c["historyOnly"] is False
assert c["authoritativeIps"] == ["104.16.0.1","104.16.0.2"]
assert c["reasonCode"] is None
'

# Legacy best-ips only: no current-run proof, history limited.
legacy='{"best_ips":["104.16.0.1"],"ip_type":"ipv4","candidate_budget":128}'
printf '%s' "$legacy" >"$TMP/frag-legacy.json"
run "" fragment "$TMP/frag-legacy.json" ipv4 128
assert_json "fragment legacy best-ips" '
import json,sys
d=json.load(sys.stdin)
assert d["measurementScopeComplete"] is False
c=d["candidateScope"]
assert c["historyOnly"] is True and c["scopeComplete"] is False
assert c["authoritativeIps"] == []
assert c["source"] == "selected_best_ips"
'

# Config mismatch: reason config wins over history.
printf '%s' "$complete_fixture" >"$TMP/frag-config.json"
run "" fragment "$TMP/frag-config.json" ipv4 256
assert_json "fragment config changed" '
import json,sys
d=json.load(sys.stdin)
assert d["measurementScopeConfigMatches"] is False
c=d["candidateScope"]
assert c["reasonCode"] == "config_changed" and c["historyOnly"] is True
'

# Empty history: empty status.
printf '%s' '{"ip_type":"ipv4","candidate_budget":128}' >"$TMP/frag-empty.json"
run "" fragment "$TMP/frag-empty.json" ipv4 128
assert_json "fragment empty history" '
import json,sys
d=json.load(sys.stdin)
assert d["measurementScope"] == []
c=d["candidateScope"]
assert c["reasonCode"] == "empty_history" and c["historyOnly"] is True
'

# Prior explicit reason survives when config matches but incomplete.
prior_bad='{
 "ip_type":"ipv4","candidate_budget":128,
 "measurementScope":["104.16.0.1"],
 "candidateScope":{"source":"run_pool","reasonCode":"invalid_address","rawCount":2,"validCount":1,"invalidCount":1,"authoritativeIps":[],"config":{"ipType":"ipv4","budget":128}}
}'
printf '%s' "$prior_bad" >"$TMP/frag-prior.json"
run "" fragment "$TMP/frag-prior.json" ipv4 128
assert_json "fragment preserves prior reason" '
import json,sys
d=json.load(sys.stdin)
c=d["candidateScope"]
assert c["reasonCode"] == "invalid_address"
'

if [ "$fail" -gt 0 ]; then
	echo "FAIL cfip-candidate-scope parity: $fail check(s)"
	exit 1
fi
echo "cfip-candidate-scope parity passed"
