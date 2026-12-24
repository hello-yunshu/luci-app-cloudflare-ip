#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail
BIN="${1:?compiled rill-runtime binary required}"; ROOT="$(cd "$(dirname "$0")/.." && pwd)"; LIB_DIR="${CFIP_TEST_LIB_DIR:-$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip}"; SCHEMA_FILE="${CFIP_TEST_SCHEMA_FILE:-$ROOT/package/luci-app-cloudflare-ip/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json}"; TMP="$(mktemp -d)"
cfip_integration_cleanup() {
  rc=$?
  if ((rc != 0)) && [[ -s "$TMP/log" ]]; then
    echo 'rill feedback integration runtime diagnostics:' >&2
    cat "$TMP/log" >&2
  fi
  if ((rc != 0)); then
    [[ -s "$TMP/runtime-request.ndjson" ]] && { echo 'rill feedback integration request trace:' >&2; cat "$TMP/runtime-request.ndjson" >&2; }
    [[ -s "$TMP/runtime-response.ndjson" ]] && { echo 'rill feedback integration response trace:' >&2; cat "$TMP/runtime-response.ndjson" >&2; }
  fi
  rm -rf "$TMP"
  exit "$rc"
}
trap cfip_integration_cleanup EXIT
cat >"$TMP/runtime-wrapper" <<EOF_WRAPPER
#!/bin/sh
request="\$(cat)"
printf '%s\n' "\$request" >>"$TMP/runtime-request.ndjson"
printf '%s\n' "\$request" | "$BIN" "\$@" >"$TMP/runtime-response.current"
rc=\$?
cat "$TMP/runtime-response.current" >>"$TMP/runtime-response.ndjson"
cat "$TMP/runtime-response.current"
rm -f "$TMP/runtime-response.current"
exit \$rc
EOF_WRAPPER
chmod +x "$TMP/runtime-wrapper"
export CFIP_RUN_ID=shell-feedback-run CFIP_LOG_FILE="$TMP/log" CFIP_RILL_ENABLED=true CFIP_RILL_MODE=shadow CFIP_RILL_RUNTIME="$TMP/runtime-wrapper" CFIP_RILL_STATE="$TMP/state.json" CFIP_RILL_TIMEOUT_S=5 CFIP_RILL_SCHEMA_FILE="$SCHEMA_FILE"
source "$LIB_DIR/common.sh"
source "$LIB_DIR/rill-disabled.sh"
source "$LIB_DIR/observe.sh"
source "$LIB_DIR/candidate-rill.sh"
cat >"$TMP/native.json" <<'EOF_NATIVE'
[{"ip":"104.16.1.1","nativeRank":1,"avgLatencyMs":10,"downloadMBps":20,"lossRate":0,"probeSummary":{"connectMs":10,"tlsMs":10,"ttfbMs":20,"totalMs":40},"eligible":true}]
EOF_NATIVE
cat >"$TMP/selected.json" <<'EOF_SELECTED'
[{"ip":"104.16.1.1","family":"ipv4"}]
EOF_SELECTED
cfip_probe_one() { jsonq -cn --arg ip "$1" --arg domain "$2" --arg family "$3" '{ip:$ip,domain:$domain,family:$family,success:true,connectMs:10,tlsMs:10,ttfbMs:20,totalMs:40}'; }
cfip_rill_rank_shadow "$TMP/native.json" "$TMP/rill.json"
jsonq -e '.generation == 1' "$TMP/rill.json" >/dev/null
jsonq -e 'select(.request.method=="decide") | (.request.context.actions[0].features|length)==22' "$TMP/runtime-request.ndjson" >/dev/null
cp "$TMP/rill.json" "$TMP/decision-d1.json"
cat >"$TMP/native-f2.json" <<'EOF_NATIVE_F2'
[{"ip":"104.16.1.1","nativeRank":1,"avgLatencyMs":100,"downloadMBps":2,"lossRate":0.4,"probeSummary":{"connectMs":100,"tlsMs":100,"ttfbMs":200,"totalMs":400},"eligible":true}]
EOF_NATIVE_F2
CFIP_RUN_ID=shell-feedback-run-d2
cfip_rill_rank_shadow "$TMP/native-f2.json" "$TMP/rill-d2.json"
jsonq -e '.generation == 2' "$TMP/rill-d2.json" >/dev/null
cp "$TMP/rill-d2.json" "$TMP/decision-d2.json"
CFIP_RUN_ID=shell-feedback-run
CFIP_RUN_ID=shell-feedback-run cfip_post_apply_probe "$TMP/selected.json" example.com 5 "$TMP/outcome.json"
jsonq -e '.validated==true and .ip=="104.16.1.1" and (.reward|type)=="number" and .observedAt>0 and (.appliedIps|length)==1' "$TMP/outcome.json" >/dev/null
cfip_rill_feedback "$TMP/decision-d1.json" "$TMP/outcome.json" | cat >/dev/null
jsonq -e 'select(.request.method=="feedback") | .request.generation==2 and .modelGeneration==2 and .stateGeneration==2 and .request.selectedActionId=="104.16.1.1"' "$TMP/runtime-request.ndjson" >/dev/null
jsonq -e '([.partitions[] | select(.clientIdentityName=="cloudflare-ip" and .partitionKey=="candidate")][0]) as $p | $p.handlerSnapshot.stateGeneration==3 and ($p.handlerSnapshot.state|implode|fromjson).feedback==1 and ($p.handlerSnapshot.state|implode|fromjson).actions["104.16.1.1"].samples==1 and ($p.handlerSnapshot.state|implode|fromjson).featureCount==22' "$CFIP_RILL_STATE" >/dev/null
echo 'shell outcome to compiled Rill Runtime feedback integration passed'
