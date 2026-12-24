#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip" CFIP_STATUS_DIR="$TMP/status" CFIP_RUNTIME_DIR="$TMP/runtime"
mkdir -p "$CFIP_STATUS_DIR" "$CFIP_RUNTIME_DIR"
source "$CFIP_LIB_DIR/common.sh"
source "$CFIP_LIB_DIR/operational-health.sh"

# record_run with an explicitly empty reason argument must use CFIP_LAST_RESULT,
# matching the legacy ${2:-$result} shell default.
captured="$( (
    export CFIP_LAST_RESULT=success
    cfip_operational_collect_inputs() { :; }
    cfip_report_cli() { printf '%s' "$CFIP_OP_REASON"; }
    cfip_operational_record_run completed-run ""
) 2>/dev/null || true)"
[[ "$captured" == "success" ]] || { echo "FAIL empty reason did not fall back to CFIP_LAST_RESULT: <$captured>" >&2; exit 1; }

# Operational rollup windows must match jsonq's [-$window:] slicing, including
# window=0 (jsonq's [-0:] keeps the whole array) and negative windows.
history="$TMP/history.json"
jsonq -n '{schemaVersion:1,records:[range(0;5) as $i|{completed:true,result:"success",fallbackUsed:($i==0),expansionCount:$i,schedulerVersion:3,reuseAttempted:false}]}' >"$history"
export CFIP_OP_ROLLUP_STDIN=true
export CFIP_OPERATIONAL_ROLLING_WINDOW=999 CFIP_OPERATIONAL_MIN_SAMPLES=1
CFIP_OPERATIONAL_HISTORY_FILE="$history"
for window in 0 -1 2; do
    actual="$(CFIP_OPERATIONAL_ROLLING_WINDOW="$window" cfip_report_cli operational-rollup <"$history")"
    got="$(jsonq -r '.windowSize' <<<"$actual")"
    expected="$(jsonq -r --argjson w "$window" '[.records[]|select(.completed==true)][-$w:]|length' "$history")"
    [[ "$got" == "$expected" ]] || { echo "FAIL rollup window=$window expected=$expected actual=$got" >&2; exit 1; }
done
echo 'PASS operational record-run empty reason and rollup window boundaries match legacy jsonq semantics'
