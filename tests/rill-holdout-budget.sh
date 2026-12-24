#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"; TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP" CFIP_RILL_BASE_DIR="$TMP" CFIP_RILL_EVIDENCE_FILE="$TMP/evidence.json" CFIP_RILL_HOLDOUT_INTERVAL=5
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"; source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
cat >"$TMP/decision.json" <<'JSON'
{"effectiveMode":"assisted","nativeOrder":["104.16.1.1"],"authorityActionId":"104.16.1.2"}
JSON
for n in $(seq 1 4); do jsonq -cn --arg id "decision-$n" '{decisionId:$id,effectiveMode:"assisted",nativeOrder:["104.16.1.1"],authorityActionId:"104.16.1.2"}' >"$TMP/decision.json"; set +e; cfip_rill_holdout_due "$TMP/decision.json"; rc=$?; set -e; test "$rc" = 1; done
jsonq -cn '{decisionId:"decision-5",effectiveMode:"assisted",nativeOrder:["104.16.1.1"],authorityActionId:"104.16.1.2"}' >"$TMP/decision.json"; set +e; cfip_rill_holdout_due "$TMP/decision.json"; rc=$?; set -e
test "$rc" = 0
echo 'Assisted holdout sampling is deterministic and bounded by the configured interval'
