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
export CFIP_LOG_FILE="$TMP/log" CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow CFIP_RILL_STATE="$TMP/state.json"
export CFIP_RILL_QUALIFICATION_FILE="$TMP/qualification.json"
export CFIP_RILL_SCHEMA_FILE="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
cat > "$TMP/decision.json" <<'JSON'
{"decisionId":"outcome-test","selectedActionId":"104.16.1.2"}
JSON
cat > "$TMP/fake-runtime" <<'SH'
#!/usr/bin/env bash
touch "${RILL_MARKER:?}"
id="$(jsonq -r .requestId)"
jsonq -cn --arg id "$id" '{requestId:$id,apiVersion:3,response:{kind:"result",output:{accepted:true}}}'
SH
chmod +x "$TMP/fake-runtime"
export CFIP_RILL_RUNTIME="$TMP/fake-runtime" RILL_MARKER="$TMP/called"

cat > "$TMP/host-failure.json" <<'JSON'
{"candidateOutcome":"unknown","hostOutcome":"failure","censored":true,"observedIp":"104.16.1.1","decisionActionId":"104.16.1.1","reward":-1}
JSON
# A blocked host result is terminal and censored: it is counted, but no
# request is sent and nothing trains.
rc=0; cfip_rill_feedback "$TMP/decision.json" "$TMP/host-failure.json" || rc=$?
test "$rc" -eq 13
test ! -e "$RILL_MARKER"
test "$(jsonq -r .feedbackCensored "$CFIP_RILL_QUALIFICATION_FILE")" = 1
test "$(jsonq -r .validFeedback "$CFIP_RILL_QUALIFICATION_FILE")" = 0

cat > "$TMP/wrong-candidate.json" <<'JSON'
{"candidateOutcome":"failure","hostOutcome":"success","censored":false,"observedIp":"104.16.1.1","decisionActionId":"104.16.1.1","reward":-1}
JSON
rc=0; cfip_rill_feedback "$TMP/decision.json" "$TMP/wrong-candidate.json" || rc=$?
test "$rc" -ne 0
test ! -e "$RILL_MARKER"
test "$(jsonq -r .validFeedback "$CFIP_RILL_QUALIFICATION_FILE")" = 0
echo 'Rill candidate/host outcome attribution tests passed'
