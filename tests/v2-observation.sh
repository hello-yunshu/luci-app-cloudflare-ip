#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
CFIP_RUN_ID=test-run; CFIP_LOG_FILE="$TMP/test.log"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"
cfip_parse_cfst "$TMP/candidates.json" tcp 32 "$ROOT/tests/fixtures/cfst/tcp-normal.csv:ipv4"
test "$(jsonq 'length' "$TMP/candidates.json")" -eq 2
test "$(jsonq -r '.[1].lossRate' "$TMP/candidates.json")" = 0.25
test "$(jsonq -r '.[0].avgLatencyMs' "$TMP/candidates.json")" = 35.2
cfip_parse_cfst "$TMP/malformed.json" tcp 32 "$ROOT/tests/fixtures/cfst/malformed.csv:ipv4"
test "$(jsonq 'length' "$TMP/malformed.json")" -eq 1
jsonq -e '.[0].lossRate==null and .[0].avgLatencyMs==null and .[0].downloadMBps==null' "$TMP/malformed.json" >/dev/null
cfip_probe_one(){ local ip="$1" domain="$2" family="$3"; if [[ "$ip" == 104.16.1.1 ]]; then jsonq -cn --arg ip "$ip" --arg d "$domain" --arg f "$family" '{ip:$ip,domain:$d,family:$f,success:true,connectMs:20,tlsMs:30,ttfbMs:40,totalMs:50}'; else jsonq -cn --arg ip "$ip" --arg d "$domain" --arg f "$family" '{ip:$ip,domain:$d,family:$f,success:false,connectMs:0,tlsMs:0,ttfbMs:0,totalMs:0}'; fi; }
cfip_probe_candidates "$TMP/candidates.json" "$TMP/probed.json" example.com 3
cfip_native_rank "$TMP/probed.json" "$TMP/native.json"
test "$(jsonq 'length' "$TMP/native.json")" -eq 1
test "$(jsonq -r '.[0].ip' "$TMP/native.json")" = 104.16.1.1
jsonq '.[0:4]' "$TMP/native.json" >"$TMP/selected.json"; test "$(jsonq 'length' "$TMP/selected.json")" -eq 1

# Post-apply verification must cover every unique applied IP, not just selected[0].
cfip_probe_one(){ local ip="$1" domain="$2" family="$3"; jsonq -cn --arg ip "$ip" --arg d "$domain" --arg f "$family" '{ip:$ip,domain:$d,family:$f,success:true,connectMs:10,tlsMs:20,ttfbMs:30,totalMs:40}'; }
CFIP_RUN_ID=post-apply-test; printf '%s\n' '[{"ip":"104.16.1.1","family":"ipv4"},{"ip":"104.16.1.2","family":"ipv4"}]' >"$TMP/post-selected.json"; cfip_post_apply_probe "$TMP/post-selected.json" example.com 3 "$TMP/post.json"
jsonq -e '.validated==true and (.appliedIps|length)==2 and (.probes|length)==2' "$TMP/post.json" >/dev/null
echo 'v2 observation/eligibility tests passed'

# Post-apply verification is one pass over every unique applied IP; there is no
# proxy-specific settling loop behind it any more.
(
 cfip_probe_one(){ local ip="$1" domain="$2" family="$3"; jsonq -cn --arg ip "$ip" --arg d "$domain" --arg f "$family" '{ip:$ip,domain:$d,family:$f,success:false,errorClass:"timeout",curlExit:28,totalMs:5000}'; }
 if cfip_post_apply_probe "$TMP/post-selected.json" one.example,two.example 3 "$TMP/post-failed.json"; then
   echo 'FAIL failed post-apply probe was reported as validated' >&2; exit 1
 fi
 jsonq -e '.validated==false and (.probes|length)==4 and ([.probes[].ip]|unique|length)==2' "$TMP/post-failed.json" >/dev/null \
   || { echo 'FAIL failed post-apply probe did not record every attempt' >&2; exit 1; }
 echo 'PASS post-apply verification probes every applied IP exactly once'
)

# A failed post-apply run must say which probe failed instead of a bare
# "validation failed": the UI and the log both consume this one-line summary.
cat >"$TMP/outcome-failed.json" <<'JSON'
{"schemaVersion":2,"validated":false,"probes":[
 {"ip":"103.31.4.56","domain":"assets.hey.run","success":false,"errorClass":"timeout","curlExit":28,"totalMs":5001.84},
 {"ip":"103.31.4.56","domain":"static.hey.run","success":true,"curlExit":0,"totalMs":3359.7},
 {"ip":"104.17.52.125","domain":"assets.hey.run","success":true,"curlExit":0,"totalMs":866.9},
 {"ip":"104.17.52.125","domain":"static.hey.run","success":true,"curlExit":0,"totalMs":3294.4}]}
JSON
test "$(cfip_post_apply_failure_summary "$TMP/outcome-failed.json" 8)" = "1/4 probes failed: 103.31.4.56 -> assets.hey.run (timeout) (limit 8s)"
test "$(cfip_post_apply_failure_summary "$TMP/outcome-failed.json")" = "1/4 probes failed: 103.31.4.56 -> assets.hey.run (timeout)"
printf '%s\n' '{"schemaVersion":2,"validated":true,"probes":[{"ip":"1.1.1.1","domain":"one.example","success":true}]}' >"$TMP/outcome-ok.json"
test -z "$(cfip_post_apply_failure_summary "$TMP/outcome-ok.json" 8)"
test -z "$(cfip_post_apply_failure_summary "$TMP/missing.json" 8)"
printf '%s\n' '{"schemaVersion":2,"validated":false}' >"$TMP/outcome-empty.json"
test -z "$(cfip_post_apply_failure_summary "$TMP/outcome-empty.json" 8)"
V2="$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
grep -Fq 'fail_run "pre-publication validation failed${validation_summary:+: $validation_summary}"' "$V2"
grep -Fq 'cfip_post_apply_failure_summary' "$V2"
echo 'PASS post-apply failure summary names the failing probe and stays empty when nothing failed'
