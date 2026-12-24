#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"; TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP" CFIP_RILL_STATE="$TMP/state.json" CFIP_RILL_QUALIFICATION_FILE="$TMP/qualification.json" CFIP_RILL_MIN_FEEDBACK_SAMPLES=10
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"; source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
printf '%s\n' '{"candidateOutcome":"success","reward":0.8,"nativeCounterfactualReward":0.6,"rillShadowReward":0.8,"rewardDelta":0.2,"disagreement":true}' >"$TMP/good.json"
for _ in $(seq 1 12); do cfip_rill_record_qualification success true true false 0.8 "$TMP/good.json"; done
test "$(jsonq -r .state "$CFIP_RILL_QUALIFICATION_FILE")" = shadow-qualified
printf '%s\n' '{"candidateOutcome":"success","reward":0.1,"nativeCounterfactualReward":0.8,"rillShadowReward":0.1,"rewardDelta":-0.7,"disagreement":true}' >"$TMP/bad.json"
for _ in $(seq 1 5); do cfip_rill_record_qualification success true true false 0.1 "$TMP/bad.json"; done
test "$(jsonq -r .state "$CFIP_RILL_QUALIFICATION_FILE")" = shadow
echo 'Continuous qualification conservatively downgrades on rolling negative value'
