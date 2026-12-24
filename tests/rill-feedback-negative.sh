#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export CFIP_LOG_FILE="$TMP/log"
export CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow CFIP_RILL_STATE="$TMP/state.json"
export CFIP_RILL_TIMEOUT_S=2
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"

cat >"$TMP/decision.json" <<'JSON'
{"decisionId":"decision-negative","selectedActionId":"104.16.1.1","generation":1}
JSON
cat >"$TMP/outcome.json" <<'JSON'
{"validated":true,"candidateOutcome":"success","hostOutcome":"success","censored":false,"observedIp":"104.16.1.1","decisionActionId":"104.16.1.1","reward":0.5}
JSON
cat >"$TMP/fake-runtime" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
request="$(cat)"
request_id="$(jsonq -r '.requestId' <<<"$request")"
case "${CFIP_NEGATIVE_CASE:?}" in
  malformed) printf '%s\n' 'not-json' ;;
  rejected-result) jsonq -cn --arg id "$request_id" '{requestId:$id,apiVersion:3,response:{kind:"result",output:{accepted:false}}}' ;;
  duplicate) jsonq -cn --arg id "$request_id" '{requestId:$id,apiVersion:3,response:{kind:"error",error:{code:"duplicateFeedback",retryable:false,message:"feedback was already applied"}}}' ;;
  unknown) jsonq -cn --arg id "$request_id" '{requestId:$id,apiVersion:3,response:{kind:"error",error:{code:"internal",retryable:false,message:"decision id is not pending"}}}' ;;
  stale) jsonq -cn --arg id "$request_id" '{requestId:$id,apiVersion:3,response:{kind:"error",error:{code:"incompatibleGeneration",retryable:false,message:"feedback generation is stale"}}}' ;;
  schema) jsonq -cn --arg id "$request_id" '{requestId:$id,apiVersion:3,response:{kind:"error",error:{code:"stateMismatch",retryable:false,message:"feature schema hash does not match"}}}' ;;
  mismatched-request) jsonq -cn '{requestId:"wrong-request",apiVersion:3,response:{kind:"result",output:{accepted:true}}}' ;;
  *) exit 2 ;;
esac
SH
chmod +x "$TMP/fake-runtime"
export CFIP_RILL_RUNTIME="$TMP/fake-runtime"

for test_case in duplicate unknown stale schema malformed rejected-result mismatched-request; do
  : >"$CFIP_LOG_FILE"
  export CFIP_NEGATIVE_CASE="$test_case" CFIP_RUN_ID="negative-$test_case"
  if cfip_rill_feedback "$TMP/decision.json" "$TMP/outcome.json"; then
    echo "feedback negative case unexpectedly succeeded: $test_case" >&2
    exit 1
  fi
  cat "$CFIP_LOG_FILE" >>"$TMP/all-log"
done

grep -Fq 'code=duplicateFeedback' "$TMP/all-log" || {
  echo 'duplicate feedback diagnostic was not recorded' >&2
  exit 1
}
echo 'Rill feedback negative acknowledgement tests passed'
