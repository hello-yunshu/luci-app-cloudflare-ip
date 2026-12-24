#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"; TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP" CFIP_RILL_BASE_DIR="$TMP" CFIP_RILL_EVIDENCE_FILE="$TMP/evidence.json" CFIP_RILL_QUALIFICATION_FILE="$TMP/qualification.json" CFIP_TARGET_DOMAINS=one.example
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"; source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
printf '%s\n' '{"decisionId":"confidence-source","effectiveMode":"assisted","nativeOrder":["1.1.1.1"],"authorityActionId":"2.2.2.2","confidenceLevel":"high","confidenceReasons":["qualification_valid","runtime_healthy"]}' >"$TMP/decision.json"; printf '%s\n' '{"reward":0.8,"candidateOutcome":"success"}' >"$TMP/outcome.json"; printf '%s\n' '{"performed":true,"nativeHoldoutReward":0.7,"actualCandidateReward":0.8,"rewardDelta":0.1,"comparison":"win","failure":false}' >"$TMP/holdout.json"
cfip_rill_record_evidence "$TMP/decision.json" "$TMP/outcome.json" "$TMP/holdout.json"
test "$(jsonq -r '.[-1].confidenceLevel' "$CFIP_RILL_EVIDENCE_FILE")" = high; test "$(jsonq -r '.lastDecisionConfidenceLevel' "$CFIP_RILL_QUALIFICATION_FILE")" = high; test "$(jsonq -c '.[-1].confidenceReasons' "$CFIP_RILL_EVIDENCE_FILE")" = '["qualification_valid","runtime_healthy"]'; test "$(jsonq -c '.lastDecisionConfidenceReasons' "$CFIP_RILL_QUALIFICATION_FILE")" = '["qualification_valid","runtime_healthy"]'
echo 'Decision, evidence, and status confidence use one source of truth'
