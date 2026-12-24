#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/operational-health.sh"

mixed="$(jsonq -n '{schemaVersion:1,records:[
  {completed:true,result:"success",fallbackUsed:true,expansionCount:null,reuseAttempted:false},
  {completed:true,result:"success",fallbackUsed:null,expansionCount:null,reuseAttempted:false},
  {completed:true,result:"success",fallbackUsed:null,expansionCount:null,reuseAttempted:false},
  {completed:true,result:"success",fallbackUsed:null,expansionCount:null,reuseAttempted:false},
  {completed:true,result:"success",fallbackUsed:null,expansionCount:null,reuseAttempted:false}
]}')"
rollup="$(cfip_operational_rollup_json "$mixed")"
test "$(jsonq -r '.sampleCounts.fallback' <<<"$rollup")" = 1
test "$(jsonq -r '.fallbackRate' <<<"$rollup")" = 1
test "$(jsonq -r '.meaningfulByMetric.fallback' <<<"$rollup")" = false
test "$(jsonq -r '.sampleCounts.expansion' <<<"$rollup")" = 0
test "$(jsonq -r '.expansionRunRate' <<<"$rollup")" = null

enough="$(jsonq -n '{schemaVersion:1,records:[range(0;5) as $i | {completed:true,result:"success",fallbackUsed:($i==0),expansionCount:$i,reuseAttempted:true,reuseResult:(if ($i%2)==0 then "success" else "validation_failure" end),schedulerVersion:3,auditRun:true,auditComplete:true,auditCensored:false,winnerRecall:1,topNRecall:1,severeMiss:0}]}')"
rollup="$(cfip_operational_rollup_json "$enough")"
test "$(jsonq -r '.sampleCounts.fallback' <<<"$rollup")" = 5
test "$(jsonq -r '.fallbackRate' <<<"$rollup")" = 0.2
test "$(jsonq -r '.sampleCounts.reuse' <<<"$rollup")" = 5
test "$(jsonq -r '.meaningfulByMetric.reuse and .meaningfulByMetric.audit' <<<"$rollup")" = true

echo 'Operational comparable-sample null denominator contract passed'
