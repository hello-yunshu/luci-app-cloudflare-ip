#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Self-contained parity/behavior tests for the cfip-validation ucode modules.
#
# These exercise the cfip-validation-cli.uc entry point directly (no shell
# orchestration), verifying field names, types, null semantics, exit codes and
# redaction contracts that were previously produced by inline jsonq filters in
# validation-targets.sh. JSON is parsed with python3; jsonq is intentionally not
# required. No absolute local paths are referenced.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
CLI="$LIB/cfip-validation-cli.uc"

# Resolve the ucode binary the same way validation-targets.sh does.
UCODE_BIN="${CFIP_UCODE_BIN:-}"
if [[ -z "$UCODE_BIN" ]]; then UCODE_BIN="$(command -v ucode 2>/dev/null || true)"; fi
if [[ -z "$UCODE_BIN" && -x /usr/bin/ucode ]]; then UCODE_BIN=/usr/bin/ucode; fi

if [[ -z "$UCODE_BIN" ]]; then
    echo "SKIP cfip-validation parity: ucode binary not available"
    exit 0
fi
if [[ ! -f "$CLI" ]]; then
    echo "FAIL cfip-validation CLI missing: $CLI"
    exit 1
fi

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

UC_ERR="$(mktemp)"
TMP=""
trap 'rm -f "$UC_ERR"; [[ -n "$TMP" ]] && rm -rf "$TMP"' EXIT

# run <stdin_json> <cmd> [args...] — captures stdout into UC_OUT, rc into UC_RC.
run() {
    local stdin="$1"; shift
    set +e
    UC_OUT="$(printf '%s' "$stdin" | "$UCODE_BIN" "$CLI" "$@" 2>"$UC_ERR")"
    UC_RC=$?
    set -e
    return 0
}

# json_eq <name> <expected_json> <actual_stdout>
json_eq() {
    local name="$1" expected="$2" actual="$3"
    python3 - "$expected" "$actual" "$name" <<'PY'
import json, sys
expected_s, actual_s, name = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    expected = json.loads(expected_s)
    actual = json.loads(actual_s)
except Exception as e:
    print(f"FAIL {name}: JSON parse error: {e}\nexpected={expected_s}\nactual={actual_s}")
    sys.exit(1)
if expected != actual:
    print(f"FAIL {name}: mismatch\n  expected={expected}\n  actual={actual}")
    sys.exit(1)
print(f"ok {name}")
PY
}

# json_subset <name> <expected_partial_json> <actual_stdout>
json_subset() {
    local name="$1" expected="$2" actual="$3"
    python3 - "$expected" "$actual" "$name" <<'PY'
import json, sys
expected_s, actual_s, name = sys.argv[1], sys.argv[2], sys.argv[3]
expected = json.loads(expected_s)
actual = json.loads(actual_s)
def deep(part, whole, path=""):
    if isinstance(part, dict):
        if not isinstance(whole, dict):
            print(f"FAIL {name}: {path} not an object"); sys.exit(1)
        for k, v in part.items():
            if k not in whole:
                print(f"FAIL {name}: missing {path}.{k}"); sys.exit(1)
            deep(v, whole[k], f"{path}.{k}")
    elif isinstance(part, list):
        if not isinstance(whole, list) or len(whole) != len(part):
            print(f"FAIL {name}: {path} list mismatch {whole}"); sys.exit(1)
        for i, (a, b) in enumerate(zip(part, whole)):
            deep(a, b, f"{path}[{i}]")
    else:
        if part != whole:
            print(f"FAIL {name}: {path} = {whole!r} != {part!r}"); sys.exit(1)
deep(expected, actual)
print(f"ok {name}")
PY
}

expect_rc() {
    local name="$1" want="$2"
    if [[ "$UC_RC" -ne "$want" ]]; then
        echo "FAIL $name: rc=$UC_RC want=$want; stderr=$(cat "$UC_ERR")"
        exit 1
    fi
    echo "ok $name (rc=$want)"
}

# --- Primitive reads / counts / accumulators ---------------------------------

run '{"a":1,"b":"x"}' v-get a
[[ "$UC_OUT" == "1" ]] && echo "ok v-get scalar" || fail "v-get scalar: $UC_OUT"

run '{"a":1}' v-get b default
[[ "$UC_OUT" == "default" ]] && echo "ok v-get default" || fail "v-get default: $UC_OUT"

run '{"a":null}' v-get a
[[ "$UC_OUT" == "" ]] && echo "ok v-get null renders empty" || fail "v-get null: '$UC_OUT'"

run '[1,2,3]' v-count
json_eq "v-count array" "3" "$UC_OUT"

run 'null' v-count
json_eq "v-count null" "0" "$UC_OUT"

run '["a"]' v-arr-push '{"x":1}'
json_eq "v-arr-push" '["a",{"x":1}]' "$UC_OUT"

run '["a"]' v-arr-push-str 'b'
json_eq "v-arr-push-str" '["a","b"]' "$UC_OUT"

run '[{"ip":"1.1.1.1"},{"ip":"1.1.1.1"},{"ip":"2.2.2.2"}]' v-unique-by-ip
json_eq "v-unique-by-ip keeps first" '[{"ip":"1.1.1.1"},{"ip":"2.2.2.2"}]' "$UC_OUT"

# Corrupt / missing input fails closed without crashing.
run '{not valid json' v-count
json_eq "corrupt JSON count -> 0" "0" "$UC_OUT"
run "$(echo '[]')" auto-load-samples "/nonexistent/cfip-validation-samples.json"
json_eq "missing samples file -> []" "[]" "$UC_OUT"

run '{"addresses":["1.1.1.1","2.2.2.2"]}' v-field-lines addresses
[[ "$UC_OUT" == $'1.1.1.1\n2.2.2.2' ]] && echo "ok v-field-lines" || fail "v-field-lines: $UC_OUT"

# --- Anchor target detection (jsonq -e exit semantics) ----------------------------

run '[{"enabled":true,"dnsAnchor":true,"host":"a.example"}]' anchor-has-targets
expect_rc "anchor-has-targets present" 0

run '[{"enabled":false,"dnsAnchor":true,"host":"a.example"},{"enabled":true,"dnsAnchor":false,"host":"b.example"}]' anchor-has-targets
expect_rc "anchor-has-targets absent" 1

# --- Parse grammar ------------------------------------------------------------

run '' parse-result ex.com 443 /ws wss wss lab
json_subset "parse-result" '{"ok":true,"host":"ex.com","port":443,"path":"/ws","adapter":"wss","scheme":null,"forced":"wss","label":"lab"}' "$UC_OUT"

run '' parse-fail invalid_input 'bad path'
json_eq "parse-fail" '{"ok":false,"errorCode":"invalid_input","error":"bad path"}' "$UC_OUT"

run '{"errorCode":"e1","error":"boom"}' parse-error-passthrough
json_eq "parse-error-passthrough" '{"success":false,"errorCode":"e1","error":"boom"}' "$UC_OUT"

# --- Sensitive header / detail redaction --------------------------------------

run '{"success":true,"responseHeaders":{"Cookie":"x","Authorization":"y","X-OK":"z"},"detail":"secret"}' auto-safe-record
json_eq "safe-record strips secrets" '{"success":true,"responseHeaders":{"X-OK":"z"}}' "$UC_OUT"

run '[{"responseHeaders":{"Cookie":"x"},"detail":"d"},{"a":1}]' auto-safe-samples
json_eq "safe-samples" '[{"responseHeaders":{}},{"a":1}]' "$UC_OUT"

run '{"responseHeaders":{"Authorization":"p","Keep":"1"}}' auto-safe-headers
json_eq "safe-headers" '{"Keep":"1"}' "$UC_OUT"

# --- Derived targets and persisted config -------------------------------------

run '' auto-mk-base example.com example.com 443 auto true
json_subset "mk-base" '{"host":"example.com","sni":"example.com","port":443,"ipFamily":"auto","headers":{},"alpn":[],"timeoutSec":null,"dnsAnchor":true,"id":"autodetect","validationLevel":"http-status"}' "$UC_OUT"

run "$UC_OUT" auto-target wss "" /ws GET 1.1 '[101]' "" ws-upgrade
json_subset "auto-target wss" '{"adapter":"wss","path":"/ws","method":"GET","httpVersion":"1.1","expectedStatus":[101],"validationLevel":"ws-upgrade"}' "$UC_OUT"

run '{"host":"h","port":443}' auto-config tcp / '[]' "" "" "" tcp
json_subset "auto-config tcp nulls httpVersion" '{"adapter":"tcp","path":"/","method":null,"httpVersion":null,"expectedStatus":[],"validationLevel":"tcp"}' "$UC_OUT"

run '{"id":"keep","origin":"generic","host":"h"}' auto-wrap-array
run "$UC_OUT" auto-cfg-final
json_eq "cfg-final drops id/origin" '{"host":"h"}' "$UC_OUT"

# --- Sample statistics ---------------------------------------------------------

run '[{"success":true,"adapter":"https","totalMs":110},{"success":true,"adapter":"https","totalMs":120},{"success":false,"adapter":"https","totalMs":999},{"success":true,"adapter":"ws","totalMs":10}]' auto-sample-stats https
json_eq "sample-stats" '{"successes":2,"count":4,"median":120}' "$UC_OUT"

run '[]' auto-sample-stats https
json_eq "sample-stats empty median null" '{"successes":0,"count":0,"median":null}' "$UC_OUT"

run '{"httpCode":200,"responseHeaders":{"content-type":"text/html; charset=utf-8"}}' auto-sig
[[ "$UC_OUT" == "200|text/html" ]] && echo "ok auto-sig" || fail "auto-sig: $UC_OUT"

# --- Core combine / fingerprint remain on the shared core ---------------------

run '[{"id":"g1","host":"api.x","adapter":"https"}]' vt-combine "www.cloudflare.com"
json_subset "combine legacy first" '[{"origin":"legacy"},{"id":"g1"}]' "$UC_OUT"

FP1="$(run '[{"host":"ex.com","adapter":"https"}]' vt-fingerprint "" ; printf '%s' "$UC_OUT")"
FP2="$(run '[{"host":"ex.com","adapter":"https"}]' vt-fingerprint 1.1.1.1 ; printf '%s' "$UC_OUT")"
[[ -n "$FP1" && "$FP1" != "$FP2" ]] && echo "ok fingerprint varies with resolver" || fail "fingerprint: $FP1 vs $FP2"

# --- Resolver discovery, DNS records and anchor envelopes ---------------------

run '' resolver-configured 1.1.1.1 ipv4
json_subset "resolver-configured" '{"fallback":false,"resolvers":[{"ip":"1.1.1.1","family":"ipv4","source":"configured"}]}' "$UC_OUT"

run '[{"ip":"1.1.1.1","family":"ipv4"}]' resolver-add 2.2.2.2 ipv6 wan
json_subset "resolver-add appends keeps first" '[{"ip":"1.1.1.1"},{"ip":"2.2.2.2","family":"ipv6","source":"wan"}]' "$UC_OUT"

run '[{"ip":"1.1.1.1"}]' resolver-wrap arr true
json_subset "resolver-wrap fallback" '{"resolvers":[{"ip":"1.1.1.1"}],"fallback":true}' "$UC_OUT"

run '' dns-unavailable example.com res ipv4
json_eq "dns-unavailable" '{"domain":"example.com","resolver":"res","family":"ipv4","state":"unavailable","error":"nslookup_unavailable","addresses":[]}' "$UC_OUT"

run '' anchor-expand 1.1.1.1 ipv4 cf-x.home.arpa res
json_subset "anchor-expand protected" '[{"ip":"1.1.1.1","origin":"dns-anchor","protected":true,"dnsAnchor":true,"anchorDomain":"cf-x.home.arpa","anchorResolver":"res"}]' "$UC_OUT"

run '' verify-success '[{"x":1},{"y":2},{"z":3}]'
json_subset "verify-success" '{"success":true,"checked":3}' "$UC_OUT"

run '{"targetCount":2,"successCount":1}' probe-summary
json_subset "probe-summary" '{"successCount":1,"probeCount":2,"validator":"multi-target"}' "$UC_OUT"

# --- Status summary: fingerprint gating ----------------------------------------

TMP="$(mktemp -d)"
export CFIP_RUNTIME_DIR="$TMP"
FP="abc123"
printf '%s' "{\"fingerprint\":\"$FP\",\"completedAt\":1,\"targetStatus\":[]}" >"$TMP/validation-targets-status.json"
printf '%s' '{"fingerprint":"old","completedAt":2}' >"$TMP/dns-anchor-status.json"

run '[{"host":"x"}]' status-summary generic "" "$FP"
json_subset "status summary keeps matching validation" '{"schemaVersion":1,"mode":"generic","fingerprint":"abc123","lastValidation":{"completedAt":1}}' "$UC_OUT"

run '[{"host":"x"}]' status-summary generic "" "different"
json_subset "status summary hides mismatched validation" '{"lastValidation":null}' "$UC_OUT"

run '[{"host":"x"}]' status-summary generic "" ""
json_subset "status summary null fingerprint hides validation" '{"lastValidation":null,"fingerprint":null}' "$UC_OUT"

# --- Source file must carry no jsonq executable call ------------------------------

if grep -qE '\bjq\b' "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/validation-targets.sh"; then
    echo "FAIL validation-targets.sh still references jsonq"
    exit 1
fi
echo "ok validation-targets.sh has zero jsonq references"

printf 'PASS cfip-validation parity: primitives, grammar, redaction, targets, stats, fingerprint and status gating\n'
