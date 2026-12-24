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
mkdir -p "$TMP/status" "$TMP/runtime" "$TMP/run"
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip" CFIP_STATUS_DIR="$TMP/status" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_LOG_FILE="$TMP/log"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
CFIP_RUN_ID=history-default-fixture; CFIP_LAST_RESULT=success; CFIP_IP_COUNT=1; CFIP_RILL_MODE=shadow
CFIP_ADAPTIVE_MEASUREMENT_MODE=shadow; CFIP_ADAPTIVE_EFFECTIVE_MODE=shadow
CFIP_SELECTED_FILE="$TMP/run/selected.json"; CFIP_PROBE_METRICS_FILE="$TMP/run/metrics.json"; CFIP_ADAPTIVE_STATE_FILE="$TMP/status/adaptive.json"; CFIP_DECISION_FILE="$TMP/run/decision.json"; CFIP_TXN_RESULT_FILE="$TMP/run/transaction.json"; CFIP_ADAPTIVE_AUDIT_FILE="$TMP/run/audit.json"
printf '%s\n' '[{"ip":"1.1.1.1"}]' >"$CFIP_SELECTED_FILE"
printf '%s\n' '{"fullCandidateCount":10,"plannedK":4,"actualUniqueProbeCount":4,"fallbackUsed":false,"expansionCount":0,"measurementDurationMs":123,"probeDurationMs":45,"auditRun":false,"effectiveAdaptiveMode":"shadow"}' >"$CFIP_PROBE_METRICS_FILE"
printf '%s\n' '{"effectiveMode":"shadow"}' >"$CFIP_DECISION_FILE"
printf '%s\n' '{"success":true}' >"$CFIP_TXN_RESULT_FILE"

assert_default() {
    local label="$1" row
    row="$(tail -n1 "$CFIP_RUN_HISTORY")"
    jsonq -e '(.adaptiveMode=="shadow") and (.candidateMode=="shadow") and (.adaptiveQualificationState=="insufficient") and (.candidateQualificationState=="cold") and (.adaptiveRequestedMode=="shadow") and (.candidateRequestedMode=="shadow")' <<<"$row" >/dev/null || {
        echo "FAIL $label expected default adaptive state, got: $row" >&2; exit 1;
    }
}

# 1. Missing adaptive state falls back to the default shadow/insufficient state.
rm -f "$CFIP_ADAPTIVE_STATE_FILE" "$CFIP_RUN_HISTORY"
remember_history
assert_default "adaptive-state-missing"

# 2. Corrupt adaptive state falls back to the same default.
printf '%s\n' '{broken' >"$CFIP_ADAPTIVE_STATE_FILE"
rm -f "$CFIP_RUN_HISTORY"
remember_history
assert_default "adaptive-state-corrupt"

# 3. Scheduler-version mismatch falls back instead of trusting stale evidence.
printf '%s\n' '{"schemaVersion":1,"schedulerVersion":999,"qualificationState":"qualified","requestedMode":"guarded","effectiveMode":"guarded"}' >"$CFIP_ADAPTIVE_STATE_FILE"
rm -f "$CFIP_RUN_HISTORY"
remember_history
assert_default "adaptive-state-scheduler-mismatch"

# 4. Valid state is still honored (existing behavior must not regress).
printf '%s\n' '{"schemaVersion":1,"schedulerVersion":3,"qualificationState":"qualified","requestedMode":"guarded","effectiveMode":"guarded"}' >"$CFIP_ADAPTIVE_STATE_FILE"
rm -f "$CFIP_RUN_HISTORY"
remember_history
row="$(tail -n1 "$CFIP_RUN_HISTORY")"
jsonq -e '(.adaptiveQualificationState=="qualified")' <<<"$row" >/dev/null || {
    echo "FAIL valid adaptive state not honored: $row" >&2; exit 1;
}
echo 'PASS run history restores default adaptive state for missing/corrupt/scheduler-mismatch files'
