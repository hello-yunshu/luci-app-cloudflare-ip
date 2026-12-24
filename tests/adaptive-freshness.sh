#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export CFIP_STATUS_DIR="$tmp" CFIP_ADAPTIVE_NOW=1797522100 CFIP_ADAPTIVE_CONTEXT_FINGERPRINT=ctx
export CFIP_ADAPTIVE_MEASUREMENT_ENABLED=true CFIP_ADAPTIVE_MEASUREMENT_MODE=guarded
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/adaptive-measurement.sh"
jsonq -n --argjson now "$CFIP_ADAPTIVE_NOW" --argjson scheduler "$CFIP_ADAPTIVE_SCHEDULER_VERSION" '
  {runId:"current",schedulerVersion:$scheduler,featureContractVersion:1,at:$now,contextFingerprint:"ctx",
   fullAudit:true,auditComplete:true,auditCensored:false,winnerRecall:1,topNRecall:1,
   severeMiss:0,eligibleInsufficiencyRate:0,probeSavings:0.25}' >"$tmp/item"
jsonq '[range(1;50) as $i | .runId=($i|tostring) | .at-=($i+604800)]' "$tmp/item" >"$CFIP_ADAPTIVE_EVIDENCE_FILE"
cfip_adaptive_record_audit "$tmp/item"
test "$(cfip_adaptive_effective_mode)" = shadow
cfip_adaptive_status_json | jsonq -e '.evidenceCount==1 and .aggregate.sampleCount==1 and
  .samplingRequirements.scheduledRunsNeeded==1000 and .qualificationState=="insufficient"' >/dev/null
for filter in '.at+=1' '.at-=604801' 'del(.at)' '.auditCensored=true' '.auditComplete=false' '.schedulerVersion=2' '.contextFingerprint="other"'; do
    jsonq "$filter" "$tmp/item" >"$tmp/invalid"
    if cfip_adaptive_record_audit "$tmp/invalid"; then exit 1; fi
done
# The oldest sample is exactly on the inclusive cutoff. One second later
# the cached qualification must not enable a guarded run.
jsonq '[range(49) as $i | .runId=($i|tostring) | .at-=(604800-$i)]' "$tmp/item" >"$CFIP_ADAPTIVE_EVIDENCE_FILE"
cfip_adaptive_record_audit "$tmp/item"
test "$(cfip_adaptive_effective_mode)" = guarded
CFIP_ADAPTIVE_NOW=$((CFIP_ADAPTIVE_NOW+1))
test "$(cfip_adaptive_effective_mode)" = shadow
cfip_adaptive_status_json | jsonq -e '.evidenceCount==49 and .qualificationState=="insufficient"' >/dev/null
echo 'Freshness cutoff, cached qualification, invalid samples and sampling requirements passed'
