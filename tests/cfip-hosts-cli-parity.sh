#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Self-contained parity/regression for the cfip-hosts ucode CLI (hosts.sh backend).
# Replaces the old hosts.sh jsonq calls. JSON is decoded with python3 only; jsonq is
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

run() {
	set +e
	"$BIN" "$LIB/cfip-hosts-cli.uc" "$@" <"$TMP/in" >"$TMP/out" 2>"$TMP/err"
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
put() { printf '%s\n' "$2" >"$TMP/$1"; }

# --- predicates ---
put b '[{"domain":"a.example","count":"1"},{"domain":"b.example","count":"2"}]'
run length "$TMP/b"; [ "$(cat "$TMP/out")" = "2" ] && note length-array || bad length-array
run is-object "$TMP/b"; [ "$(rc)" -eq 1 ] && note is-object-rejects-array || bad is-object-rejects-array
put o '{"x":1}'
run is-object "$TMP/o"; [ "$(rc)" -eq 0 ] && note is-object-accepts-object || bad is-object-accepts-object

run valid-bindings "$TMP/b"; [ "$(rc)" -eq 0 ] && note valid-bindings-ok || bad valid-bindings-ok
run valid-bindings "$TMP/b" 1; [ "$(rc)" -eq 1 ] && note valid-bindings-max || bad valid-bindings-max
put badb '[{"domain":"a.example"}]'
run valid-bindings "$TMP/badb"; [ "$(rc)" -eq 1 ] && note valid-bindings-missing-count || bad valid-bindings-missing-count

put sel '[{"ip":"104.16.1.1","family":"ipv4"},{"ip":"2606:4700::1","family":"ipv6"}]'
run selection-valid "$TMP/sel"; [ "$(rc)" -eq 0 ] && note selection-valid-ok || bad selection-valid-ok
put badsel '[{"ip":"104.16.1.1","family":"ipx"}]'
run selection-valid "$TMP/badsel"; [ "$(rc)" -eq 1 ] && note selection-valid-family || bad selection-valid-family

# --- TSV serialization ---
run bindings-seps "$TMP/b"
[ "$(printf '%s' "$(cat "$TMP/out")" | tr '\001' '|')" = $'a.example|1\nb.example|2' ] && note bindings-seps || bad bindings-seps
run selection-tsv "$TMP/sel"
[ "$(printf '%s' "$(cat "$TMP/out")" | tr '\t' '|')" = $'ipv4|104.16.1.1\nipv6|2606:4700::1' ] && note selection-tsv || bad selection-tsv
run render-pairs "$TMP/sel"
[ "$(printf '%s' "$(cat "$TMP/out")" | grep -c '104.16.1.1')" = "1" ] && [ "$(printf '%s' "$(cat "$TMP/out")" | grep -c '2606:4700::1')" = "1" ] && note render-pairs || bad render-pairs

# rows-file-strict: TSV file into objects with explicit key names.
printf '104.16.1.1\ta.example\n2606:4700::1\tb.example\n' >"$TMP/rows.tsv"
run rows-file-strict "$TMP/rows.tsv" ip domain
[ "$(jget "len(d)")" = "2" ] && [ "$(jget "d[0][\"ip\"]")" = "104.16.1.1" ] && note rows-file-strict || bad rows-file-strict

# --- projections ---
put ext '["a.example","x.example"]'
run conflict-contains "$TMP/ext" a.example; [ "$(rc)" -eq 0 ] && note conflict-contains-yes || bad conflict-contains-yes
run conflict-contains "$TMP/ext" b.example; [ "$(rc)" -eq 1 ] && note conflict-contains-no || bad conflict-contains-no

printf 'a.example\nb.example\n' >"$TMP/ext.txt"
run external-conflicts "$TMP/b" "$TMP/ext.txt"
[ "$(jget "len(d)")" = "2" ] && [ "$(jget "d[0][\"domain\"]")" = "a.example" ] && note external-conflicts || bad external-conflicts

put pairs '[{"ip":"104.16.1.1","domain":"a.example"},{"ip":"2606:4700::1","domain":"b.example"}]'
run plan-from-block "$TMP/b" "$TMP/pairs"
[ "$(jget "len(d)")" = "2" ] && note plan-from-block-count || bad plan-from-block-count

run conflict-domains "$TMP/b"
[ "$(tr -d '\n' < "$TMP/out")" = '["a.example","b.example"]' ] && note conflict-domains || bad conflict-domains

# pool-slice: first n ip rows for a domain.
put pool '[{"ip":"104.16.1.1"},{"ip":"104.16.1.2"},{"ip":"104.16.1.3"}]'
run pool-slice "$TMP/pool" 2 c.example
[ "$(printf '%s' "$(cat "$TMP/out")" | grep -c 'c.example')" = "2" ] && note pool-slice-limit || bad pool-slice-limit

# selected pair projection.
run selection-pairs "$TMP/sel"
[ "$(jget "len(d)")" = "2" ] && [ "$(jget "d[0][\"family\"]")" = "ipv4" ] && note selection-pairs || bad selection-pairs

# --- error status ---
run error-status '{"state":"synced","recoveryState":"verified"}' failed managed_block_edited ""
[ "$(jget "d[\"success\"]")" = "false" ] && [ "$(jget "d[\"applyState\"]")" = "failed" ] && note error-status-fields || bad error-status-fields
[ "$(jget "d[\"recoveryState\"]")" = "verified" ] && note error-status-keeps-recovery || bad error-status-keeps-recovery

# --- status payload ---
run status-payload waiting "" "$TMP/b" '[]' '[]' false unverified '[]' '[]' true 0 0 0 0 "" "" "" false false fp not_attempted waiting 100
[ "$(jget "d[\"state\"]")" = "waiting" ] && [ "$(jget "len(d[\"domains\"])")" = "2" ] && note status-payload-domains || bad status-payload-domains
[ "$(jget "d[\"applyState\"]")" = "waiting" ] && note status-payload-applyState || bad status-payload-applyState

# --- waiting merge ---
run waiting-merge '{"canSync":true}' '{"fileChanged":true}' 1
[ "$(jget "d[\"canSync\"]")" = "false" ] && [ "$(jget "d[\"mappingStale\"]")" = "true" ] && note waiting-merge || bad waiting-merge

# --- publish result ---
run publish-result "$TMP/sel" run-123 fp-1 2 "a.example,b.example"
[ "$(jget "d[\"schemaVersion\"]")" = "2" ] && [ "$(jget "d[\"verified\"]")" = "true" ] && note publish-result-verified || bad publish-result-verified
[ "$(jget "len(d[\"ips\"])")" = "2" ] && [ "$(jget "len(d[\"targetDomains\"])")" = "2" ] && note publish-result-ips-domains || bad publish-result-ips-domains

# --- status merge ---
run status-merge '{"mappingFingerprint":"fp-1","updatedAt":90}' true true '[{"ip":"104.16.1.1","domain":"a.example"}]' unverified 1 1 100 fp-1 managed false false unknown inactive true true
[ "$(jget "d[\"canSync\"]")" = "true" ] && [ "$(jget "d[\"managedMappingCount\"]")" = "1" ] && note status-merge-counts || bad status-merge-counts
[ "$(jget "d[\"statusSource\"]")" = "last-operation" ] && note status-merge-source || bad status-merge-source

# unknown command -> rc 2.
run no-such
[ "$(rc)" -eq 2 ] && note unknown-command-rc2 || bad unknown-command-rc2

if [ "$fails" -gt 0 ]; then
	printf '%s\n' "$fails failing check(s)"; exit 1
fi
echo "PASS cfip-hosts ucode CLI parity"
