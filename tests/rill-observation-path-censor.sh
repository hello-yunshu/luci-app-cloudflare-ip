#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_LOG_FILE="$TMP/log"
export CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow CFIP_RILL_STATE="$TMP/state.json"
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json"
mkdir -p "$CFIP_RUNTIME_DIR"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"

cfip_probe_one() {
    jsonq -cn --arg ip "$1" --arg domain "$2" --arg family "$3" '{
      ip:$ip,domain:$domain,family:$family,success:false,errorClass:"measurement_path_intervention",
      pathInterventionSuspected:true,remoteIp:"198.51.100.20",expectedIp:$ip,
      connectMs:1,tlsMs:1,ttfbMs:1,totalMs:2
    }'
}

decision="$TMP/decision.json"
rill="$TMP/rill.json"
jsonq -n '{decisionId:"shadow-censor",selectedActionId:"104.16.1.1",effectiveMode:"assisted",nativeOrder:["104.16.1.1"],authorityActionId:"104.16.1.2",candidates:[{ip:"104.16.1.1",family:"ipv4",downloadMBps:20}]}' >"$decision"
jsonq -n '{candidates:[{ip:"104.16.1.1",family:"ipv4",downloadMBps:20}]}' >"$rill"
set +e
cfip_rill_shadow_observe "$decision" "$rill" 'verify.cfi-gate.org' 1 "$TMP/shadow-outcome.json"
shadow_rc=$?
set -e
test "$shadow_rc" -eq 2
jsonq -e '.feedbackEligible==false and .observationUnavailable==true and .censored==true and .candidateOutcome=="unknown" and .reason=="measurement_path_intervention"' "$TMP/shadow-outcome.json" >/dev/null

native="$TMP/native.json"
actual="$TMP/actual.json"
jsonq -n '[{ip:"104.16.1.1",family:"ipv4",lossRate:0,downloadMBps:20}]' >"$native"
jsonq -n '{candidateOutcome:"success",hostOutcome:"success",censored:false}' >"$actual"
cfip_rill_holdout_due() { return 0; }
set +e
cfip_rill_holdout "$decision" "$native" "$actual" 'verify.cfi-gate.org' 1 "$TMP/holdout-outcome.json"
holdout_rc=$?
set -e
test "$holdout_rc" -eq 2
jsonq -e '.performed==false and .feedbackEligible==false and .holdoutFailure==false and .comparison=="unavailable" and .censored==true and .reason=="measurement_path_intervention"' "$TMP/holdout-outcome.json" >/dev/null

original="$TMP/original.json"
jsonq -n '{observedIp:"104.16.1.1",decisionActionId:"104.16.1.1",probes:[{family:"ipv4"}]}' >"$original"
set +e
cfip_rill_refresh_delayed_observation "$decision" "$original" 'verify.cfi-gate.org' "$TMP/delayed-outcome.json"
delayed_rc=$?
set -e
test "$delayed_rc" -eq 2
jsonq -e '.feedbackEligible==false and .observationUnavailable==true and .censored==true and .candidateOutcome=="unknown" and .reason=="measurement_path_intervention"' "$TMP/delayed-outcome.json" >/dev/null

echo 'PASS Shadow, Holdout and delayed observation path intervention is unavailable/censored, never candidate failure or success'
