#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# RC 6.1: prepare and record the executor selected by the authoritative path,
# and never accept a partial CSV after a nonzero CFST process result.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/work/cfst" "$TMP/lib" "$TMP/runtime" "$TMP/status"

export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
export CFIP_WORK_DIR="$TMP/work" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_STATUS_DIR="$TMP/status"
export CFIP_LOG_FILE="$TMP/runtime/log" CFIP_CFST_DOWNLOAD_WORKER="$TMP/worker"
export CFIP_PROBE_EXEC="$TMP/probe-exec"
export CFIP_MARK_CFST_BIN="$TMP/lib/cfst-mark"
export CFIP_MARK_CURL_BIN="$TMP/lib/cfip-mark-curl"
export CFIP_RUN_ID=executor-test

# shellcheck source=/dev/null
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
# The entry point initializes package defaults while being sourced.
CFIP_WORK_DIR="$TMP/work"
CFIP_RUN_ID=executor-test

# A controlled wrapper records argv and can emulate permission/SO_MARK failure
# without needing root or changing the host network.
cat >"$CFIP_PROBE_EXEC" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CFIP_TEST_EXEC_LOG"
if [[ "${CFIP_TEST_EXEC_FAIL:-0}" != 0 ]]; then exit "$CFIP_TEST_EXEC_FAIL"; fi
exec "$@"
SH
chmod +x "$CFIP_PROBE_EXEC"
cat >"$CFIP_CFST_DOWNLOAD_WORKER" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == --download-cfst-worker ]]; then
    echo standard-download >>"$CFIP_TEST_DOWNLOAD_LOG"
    mkdir -p "$WORK_DIR_OVERRIDE/cfst"
    cp "$CFIP_TEST_STANDARD_BIN" "$WORK_DIR_OVERRIDE/cfst/cfst"
    printf 'v2.3.5\n' >"$WORK_DIR_OVERRIDE/cfst/cfst_version.txt"
    exit 0
fi
exit 0
SH
chmod +x "$CFIP_CFST_DOWNLOAD_WORKER"
cat >"$TMP/standard-cfst" <<'SH'
#!/usr/bin/env bash
printf 'standard\n' >>"$CFIP_TEST_CLIENT_LOG"
out=''
while (($#)); do [[ "$1" == -o ]] && { shift; out="$1"; }; shift; done
[[ -n "$out" && "${CFIP_TEST_CLIENT_KEEP_STALE:-0}" != 1 ]] && cp "$CFIP_TEST_CSV" "$out"
exit "${CFIP_TEST_CLIENT_RC:-0}"
SH
chmod +x "$TMP/standard-cfst"
cat >"$CFIP_MARK_CFST_BIN" <<'SH'
#!/usr/bin/env bash
printf 'mark:%s\n' "$*" >>"$CFIP_TEST_CLIENT_LOG"
if [[ "$*" == *--version* ]]; then printf 'v2.3.5-cfi-mark\n'; exit 0; fi
out=''
while (($#)); do [[ "$1" == -o ]] && { shift; out="$1"; }; shift; done
[[ -n "$out" ]] && cp "$CFIP_TEST_CSV" "$out"
exit "${CFIP_TEST_CLIENT_RC:-0}"
SH
chmod +x "$CFIP_MARK_CFST_BIN"
cat >"$CFIP_MARK_CURL_BIN" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == --cfip-preflight ]]; then exit "${CFIP_TEST_MARK_PREFLIGHT_RC:-0}"; fi
exit 0
SH
chmod +x "$CFIP_MARK_CURL_BIN"
printf 'v2.3.5-cfi-mark\n' >"$TMP/lib/cfst-mark_version.txt"

export CFIP_TEST_DOWNLOAD_LOG="$TMP/downloads" CFIP_TEST_CLIENT_LOG="$TMP/clients"
export CFIP_TEST_EXEC_LOG="$TMP/exec" CFIP_TEST_STANDARD_BIN="$TMP/standard-cfst"
export CFIP_TEST_CSV="$TMP/result.csv"
cp "$ROOT/tests/fixtures/cfst/mixed-normal.csv" "$CFIP_TEST_CSV"
: >"$CFIP_TEST_DOWNLOAD_LOG"; : >"$CFIP_TEST_CLIENT_LOG"

# Native/Identity share the standard executor. Missing standard CFST may use
# the existing download path; Mark never enters it.
CFIP_DP_MODE=native
ensure_cfst
[[ -x "$CFIP_WORK_DIR/cfst/cfst" ]]
[[ "$(wc -l <"$CFIP_TEST_DOWNLOAD_LOG")" -eq 1 ]]
cfip_cfst_executor_json native >"$TMP/executor-native.json"
jsonq -e '.kind=="standard" and .installed==true and .version=="v2.3.5" and .compatible==true and .path=="standard"' \
    "$TMP/executor-native.json" >/dev/null
CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID=65534
ensure_cfst
jsonq -e '.kind=="standard"' <<<"$(cfip_cfst_executor_json identity)" >/dev/null
printf 'ok native/identity standard preparation\n'

# Mark requires only the already verified matching executor. Remove every
# trace of standard CFST first: absence must not trigger a download or be
# reported as the Mark version.
rm -rf "$CFIP_WORK_DIR/cfst"
: >"$CFIP_TEST_DOWNLOAD_LOG"
CFIP_DP_MODE=mark CFIP_DP_MARK=354 CFIP_DP_MASK=4294967295
ensure_cfst
[[ ! -e "$CFIP_WORK_DIR/cfst/cfst" ]]
[[ ! -s "$CFIP_TEST_DOWNLOAD_LOG" ]]
cfip_cfst_executor_json mark >"$TMP/executor-mark.json"
jsonq -e '.kind=="cfst-mark" and .installed==true and .version=="v2.3.5-cfi-mark" and .compatible==true and .path=="mark"' \
    "$TMP/executor-mark.json" >/dev/null
[[ "$(jsonq -r '.version' "$TMP/executor-mark.json")" != v2.3.5 ]]
mv "$CFIP_MARK_CFST_BIN" "$CFIP_MARK_CFST_BIN.off"
if ensure_cfst >/dev/null 2>&1; then echo 'FAIL missing Mark CFST accepted' >&2; exit 1; fi
[[ ! -s "$CFIP_TEST_DOWNLOAD_LOG" ]]
mv "$CFIP_MARK_CFST_BIN.off" "$CFIP_MARK_CFST_BIN"
printf 'ok mark-only preparation, version and no standard download\n'

export CFIP_TEST_EXEC_FAIL=125
if ensure_cfst >/dev/null 2>&1; then echo 'FAIL Mark CFST SO_MARK preflight failure accepted' >&2; exit 1; fi
unset CFIP_TEST_EXEC_FAIL
printf 'ok Mark CFST SO_MARK preflight failure blocks preparation\n'

# A mismatched Mark version is not accepted and is not replaced by standard.
printf 'v9.9.9-wrong\n' >"$TMP/lib/cfst-mark_version.txt"
if ensure_cfst >/dev/null 2>&1; then echo 'FAIL incompatible Mark version accepted' >&2; exit 1; fi
[[ ! -s "$CFIP_TEST_DOWNLOAD_LOG" ]]
printf 'v2.3.5-cfi-mark\n' >"$TMP/lib/cfst-mark_version.txt"
printf 'ok incompatible mark rejected without standard fallback\n'

CFIP_DP_MODE=mark CFIP_DP_MARK=354 CFIP_DP_MASK=4294967295
cfip_https_executor_ready
export CFIP_TEST_MARK_PREFLIGHT_RC=125
if cfip_https_executor_ready >/dev/null 2>&1; then
    echo 'FAIL Mark HTTPS SO_MARK preflight failure accepted' >&2; exit 1; fi
unset CFIP_TEST_MARK_PREFLIGHT_RC
printf 'ok Mark HTTPS adapter and SO_MARK preflight checked before measurement\n'

# Restore the ordinary executor for the process-result cases below.
mkdir -p "$CFIP_WORK_DIR/cfst"
cp "$TMP/standard-cfst" "$CFIP_WORK_DIR/cfst/cfst"
printf 'v2.3.5\n' >"$CFIP_WORK_DIR/cfst/cfst_version.txt"

# run_cfst: a nonzero process result invalidates even parseable partial CSV.
mkdir -p "$CFIP_RUNTIME_DIR/run-test"
CFIP_CANDIDATE_INPUT_FILE="$TMP/input.txt"
CFIP_CANDIDATES_FILE="$TMP/candidates.json"
printf '104.16.1.1/32\n' >"$CFIP_CANDIDATE_INPUT_FILE"
CFIP_SPEEDTEST_THREADS=1 CFIP_SPEEDTEST_PING_COUNT=1 CFIP_SPEEDTEST_DN=1 CFIP_SPEEDTEST_DT=1
CFIP_SPEEDTEST_TLL=0 CFIP_SPEEDTEST_TL='' CFIP_SPEEDTEST_PROTOCOL=tcp CFIP_SPEEDTEST_CFCOLO=''
CFIP_PROBE_TOP_COUNT=3 CFIP_MEASUREMENT_DEADLINE=0
CFIP_MONOTONIC_SECONDS=100
CFIP_DP_MODE=native
# The Mark-only section intentionally removed standard CFST. Prepare the
# Native executor before testing process failures; otherwise rc=127 missing
# binary is the correct result and does not exercise partial CSV handling.
ensure_cfst
for spec in '1:partial_csv_rejected' '124:measurement_timeout' '125:executor_preflight_failed'; do
    rc_want="${spec%%:*}"; reason_want="${spec#*:}"
    rm -f "$CFIP_CANDIDATES_FILE"
    set +e
    CFIP_TEST_CLIENT_RC="$rc_want" run_cfst >/dev/null 2>&1
    actual=$?
    set -e
    [[ "$actual" -eq "$rc_want" ]] || {
        echo "FAIL run_cfst rc=$actual want=$rc_want" >&2; exit 1; }
    [[ ! -s "$CFIP_CANDIDATES_FILE" ]] || {
        echo "FAIL rc=$rc_want accepted partial CSV candidates" >&2; exit 1; }
    [[ "$(cfip_cfst_failure_reason_code "$actual")" == "$reason_want" ]] || {
        echo "FAIL rc=$actual reason=$(cfip_cfst_failure_reason_code "$actual") want=$reason_want" >&2; exit 1; }
    jsonq -e --argjson rc "$actual" --arg reason "$reason_want" '
      .rc==$rc and .reasonCode==$reason and .accepted==false and
      .executor.kind=="standard" and .executor.version=="v2.3.5"' \
      <<<"$CFIP_CFST_LAST_RUN_JSON" >/dev/null || {
        echo "FAIL run record for rc=$actual: $CFIP_CFST_LAST_RUN_JSON" >&2; exit 1; }
    printf 'ok reject rc=%s with parseable CSV (%s)\n' "$actual" "$reason_want"
done

# A legitimate zero exit may contain only the header/no qualifying rows. That
# is the upstream no-candidate contract (2), not a process/executor failure.
printf 'IP,Sent,Received,Loss,Latency,Download,Colo\n' >"$TMP/header-only.csv"
CFIP_TEST_CSV="$TMP/header-only.csv"
set +e
CFIP_TEST_CLIENT_RC=0 run_cfst >/dev/null 2>&1
actual=$?
set -e
[[ "$actual" -eq 2 ]] || { echo "FAIL header-only successful CFST rc=$actual want=2" >&2; exit 1; }
[[ "$(cfip_cfst_failure_reason_code 2)" == "no_valid_candidates" ]]
printf 'ok legitimate zero-exit empty upstream result remains no_valid_candidates\n'

# A zero process exit with some valid rows is a legitimate upstream filtered
# result even when fewer than -dn addresses were downloaded.
head -n 2 "$ROOT/tests/fixtures/cfst/mixed-normal.csv" >"$TMP/one-row.csv"
CFIP_TEST_CSV="$TMP/one-row.csv"
CFIP_TEST_CLIENT_RC=0
run_cfst
[[ "$(jsonq length "$CFIP_CANDIDATES_FILE")" -eq 1 ]]
jsonq -e '.rc==0 and .accepted==true and .candidateCount==1 and .partialCsvPresent==true' \
    <<<"$CFIP_CFST_LAST_RUN_JSON" >/dev/null
printf 'ok zero-exit one-row upstream result accepted as valid filtered output\n'

# A stale CSV from a prior invocation must not satisfy a killed invocation.
stale_out="$CFIP_RUNTIME_DIR/cfst-$CFIP_RUN_ID.csv"
printf '%s\n' 'IP,Sent,Received,Loss,Latency,Download,Colo' \
    '104.16.1.1,3,3,0,31.2,12.5,HKG' >"$stale_out"
rm -f "$CFIP_CANDIDATES_FILE"
set +e
CFIP_TEST_CLIENT_RC=124 CFIP_TEST_CLIENT_KEEP_STALE=1 run_cfst >/dev/null 2>&1
actual=$?
set -e
[[ "$actual" -eq 124 && ! -e "$stale_out" && ! -s "$CFIP_CANDIDATES_FILE" ]]
printf 'ok stale CSV removed before invocation and not accepted after timeout\n'
unset CFIP_TEST_CLIENT_KEEP_STALE

# Executor/HTTPS activation failure is distinct from ordinary transport and
# must be aggregatable before ranking/learning.
export CFIP_TEST_EXEC_FAIL=125
p="$(cfip_probe_one 104.16.1.1 one.example ipv4 2 2>/dev/null || true)"
# Native mode executes real curl through the wrapper; force Mark so the wrapper
# rejects before invoking the network.
CFIP_DP_MODE=mark CFIP_DP_MARK=354
p="$(cfip_probe_one 104.16.1.1 one.example ipv4 2 2>/dev/null || true)"
jsonq -e '.success==false and .curlExit==125 and .errorClass=="measurement_executor_failed" and .executorFailure==true' \
    <<<"$p" >/dev/null || { echo "FAIL executor failure classification: $p" >&2; exit 1; }
printf '[{"ip":"104.16.1.1","family":"ipv4","eligible":false,"probes":['"$p"']}]' >"$TMP/probed.json"
cfip_probe_records_executor_failed "$TMP/probed.json"
unset CFIP_TEST_EXEC_FAIL
printf 'ok HTTPS 125 classified as executor failure, not candidate quality\n'

# Full run_v2 ordering with only network/learning boundaries doubled. This
# proves the primitives above are wired in the required sequence, rather than
# merely existing as callable functions.
cfip_rill_status_json() { printf '%s\n' '{"available":false,"state":"disabled"}'; }
cfip_adaptive_status_json() { printf '%s\n' '{"available":false,"effectiveMode":"off"}'; }
cfip_publisher_status_json() { printf '%s\n' '{"success":false,"state":"disabled"}'; }
cfip_operational_state_json() { printf '%s\n' '{}'; }
cfip_operational_why_run() { :; }
cfip_rill_context_json() { printf '%s\n' '{}'; }
cfip_rill_evidence_aggregate_json() { printf '%s\n' '{}'; }
cfip_source_policy_json() { printf '%s\n' '{"policy":"balanced"}'; }
remember_history() { :; }

eval "$(declare -f ensure_cfst | sed '1s/^ensure_cfst ()/cfip_test_ensure_cfst_original ()/')"
ORDER_LOG="$TMP/run-order"
export ORDER_LOG

load_config() {
    CFIP_ENABLED=true CFIP_BYPASS_PROXY=1 CFIP_IP_TYPE=ipv4 CFIP_IP_COUNT=1
    CFIP_CANDIDATE_BUDGET=128 CFIP_PROBE_TOP_COUNT=1 CFIP_MAX_PROBE_COUNT=1
    CFIP_PROBE_CONCURRENCY=1 CFIP_PROBE_BATCH_SIZE=1 CFIP_PROBE_TIMEOUT=1
    CFIP_MEASUREMENT_TIMEOUT=20 CFIP_RECOVERY_TIMEOUT=30
    CFIP_REUSE_ENABLED=false CFIP_RILL_ENABLED=false
    CFIP_ADAPTIVE_MEASUREMENT_ENABLED=false CFIP_ADAPTIVE_MEASUREMENT_MODE=off
    CFIP_HOSTS_ENABLED=false CFIP_PUBLISH_ENABLED=false
    CFIP_TARGET_DOMAINS=one.example CFIP_VALIDATION_DOMAINS=one.example
    CFIP_SPEEDTEST_PROTOCOL=tcp CFIP_STARTUP_DELAY='' CFIP_SKIP_STARTUP_DELAY=true
    CFIP_WORK_DIR="$TMP/work" CFIP_LOG_FILE="$TMP/runtime/log"
    CFIP_STATUS_DIR="$TMP/status" CFIP_RUNTIME_DIR="$TMP/runtime"
    CFIP_SOURCE_RUNTIME_DIR="$TMP/runtime/sources" CFIP_SOURCE_CACHE_DIR="$TMP/cache"
    CFIP_MEASUREMENT_DEADLINE=0
}
cfip_reuse_try_current() { return 1; }
cfip_rill_process_pending_feedback() { :; }
cfip_prepare_candidate_pool() {
    echo pool >>"$ORDER_LOG"
    printf '[{"ip":"104.16.0.1","family":"ipv4"}]\n' >"$1"
    printf '104.16.0.1/32\n' >"$2"
    printf '[]\n' >"$3"
}
cfip_dp_capture() {
    if [[ "${1:-}" == authoritative ]]; then
        echo capture >>"$ORDER_LOG"
        CFIP_TEST_AUTHORITATIVE_CAPTURED=true
    fi
    if [[ "${CFIP_TEST_RUN_MODE:-native}" == mark ]]; then
        CFIP_DP_MODE=mark CFIP_DP_MARK=354 CFIP_DP_MASK=4294967295
        CFIP_DP_REASON=socket_mark_exempt CFIP_DP_UID='' CFIP_DP_GID=''
        CFIP_PROBE_GUARD=mark
    else
        CFIP_DP_MODE=native CFIP_DP_REASON=direct_egress
        CFIP_DP_MARK='' CFIP_DP_MASK='' CFIP_DP_UID='' CFIP_DP_GID=''
        CFIP_PROBE_GUARD=standard
    fi
    CFIP_DP_PROVEN=true CFIP_DP_FINGERPRINT=fp CFIP_MEASUREMENT_PATH_FINGERPRINT=fp
    CFIP_MEASUREMENT_PATH_MODE="$CFIP_DP_MODE"
    CFIP_DP_SCOPE_JSON='["104.16.0.1"]' CFIP_DP_SCOPE_KNOWN=true
    CFIP_MEASUREMENT_PATH_SCOPE_JSON="$CFIP_DP_SCOPE_JSON"
    CFIP_MEASUREMENT_PATH_SCOPE_KNOWN=true
    CFIP_DP_FAMILIES_JSON='{"ip4":{"state":"direct","route":"direct"}}'
    return 0
}
cfip_https_executor_ready() {
    [[ "${CFIP_TEST_HTTPS_READY:-1}" == 1 ]]
}
cfip_dp_check() {
    [[ "${CFIP_TEST_AUTHORITATIVE_CAPTURED:-false}" == true ]] && echo check >>"$ORDER_LOG"
    if [[ "${CFIP_TEST_BLOCK_PRE_CFST:-0}" == 1 && "${CFIP_TEST_AUTHORITATIVE_CAPTURED:-false}" == true ]]; then
        CFIP_DP_PROVEN=false; CFIP_DP_REASON=measurement_path_changed
        return 2
    fi
    return 0
}
cfip_probe_one() {
    jsonq -cn '{success:false,errorClass:"timeout",curlExit:28,httpCode:0,remoteIp:"",expectedIp:"104.16.0.1",pathEvidence:"unavailable",pathInterventionSuspected:false,executorFailure:false}'
}
ensure_cfst() { echo ensure >>"$ORDER_LOG"; cfip_test_ensure_cfst_original; }
run_cfst() { echo cfst >>"$ORDER_LOG"; return 1; }

run_order_case() {
    local mode="$1" block="$2" rc
    : >"$ORDER_LOG"; rm -rf "$CFIP_WORK_DIR/cfst"
    : >"$CFIP_TEST_DOWNLOAD_LOG"
    unset CFIP_TEST_AUTHORITATIVE_CAPTURED CFIP_CFST_EXECUTOR_JSON CFIP_CFST_LAST_RUN_JSON
    export CFIP_TEST_RUN_MODE="$mode" CFIP_TEST_BLOCK_PRE_CFST="$block"
    set +e
    (run_v2) >"$TMP/run-v2-$mode-$block.out" 2>&1
    rc=$?
    set -e
    printf '%s' "$rc"
}

rc="$(run_order_case native 0)"
[[ "$rc" -ne 0 ]] || { echo 'FAIL order fixture unexpectedly completed after stub CFST rc=0' >&2; exit 1; }
[[ "$(paste -sd, "$ORDER_LOG")" == pool,capture,ensure,check,cfst ]] || {
    echo "FAIL native preparation order: $(paste -sd, "$ORDER_LOG")" >&2; exit 1; }
jsonq -e '.cfst_executor.kind=="standard" and .cfst_executor.version=="v2.3.5" and
  .cfst_version=="v2.3.5" and .measurementScopeComplete==true and
  .measurementScopeTotal==1 and .candidateScope.checkedCount==1' "$CFIP_STATUS_FILE" >/dev/null || {
    echo 'FAIL native run status executor/scope evidence' >&2; exit 1; }
printf 'ok run_v2 native order pool->authority->ensure->recheck->cfst (rc=%s)\n' "$rc"

rc="$(run_order_case mark 0)"
[[ "$rc" -ne 0 ]] || exit 1
[[ "$(paste -sd, "$ORDER_LOG")" == pool,capture,ensure,check,cfst ]] || {
    echo "FAIL Mark preparation order: $(paste -sd, "$ORDER_LOG")" >&2; exit 1; }
[[ ! -s "$CFIP_TEST_DOWNLOAD_LOG" ]] || { echo 'FAIL Mark run downloaded standard CFST' >&2; exit 1; }
jsonq -e '.cfst_executor.kind=="cfst-mark" and .cfst_executor.version=="v2.3.5-cfi-mark" and
  .cfst_executor.compatible==true and .cfst_version==null and .cfst_installed==false' \
    "$CFIP_STATUS_FILE" >/dev/null || {
    echo 'FAIL Mark run status mixed executor versions' >&2
    jsonq '{cfst_executor,cfst_version,cfst_installed}' "$CFIP_STATUS_FILE" >&2
    exit 1; }
printf 'ok run_v2 Mark order, no standard download, actual version reported (rc=%s)\n' "$rc"

rc="$(run_order_case native 1)"
[[ "$rc" -ne 0 ]] || { echo 'FAIL pre-CFST path change did not stop run' >&2; exit 1; }
[[ "$(paste -sd, "$ORDER_LOG")" == pool,capture,ensure,check ]] || {
    echo "FAIL pre-CFST check ordering/short-circuit: $(paste -sd, "$ORDER_LOG")" >&2; exit 1; }
jsonq -e '.last_result=="error" and (.error|contains("unavailable or changed"))' "$CFIP_STATUS_FILE" >/dev/null
printf 'ok pre-CFST authoritative recheck failure prevents CFST (rc=%s)\n' "$rc"

# An unsupported/missing-Mark path is not trusted, but its fully acquired and
# evaluated scope remains complete evidence for the next read-only diagnosis.
eval "$(declare -f cfip_dp_capture | sed '1s/^cfip_dp_capture ()/cfip_test_dp_capture_original ()/')"
cfip_dp_capture() {
    if [[ "${1:-}" == authoritative && "${CFIP_TEST_DP_UNSUPPORTED:-0}" == 1 ]]; then
        echo capture >>"$ORDER_LOG"
        CFIP_TEST_AUTHORITATIVE_CAPTURED=true
        CFIP_DP_MODE=unsupported CFIP_DP_REASON=socket_mark_not_enforceable
        CFIP_DP_PROVEN=false CFIP_DP_SCOPE_KNOWN=true CFIP_DP_SCOPE_JSON='["104.16.0.1"]'
        CFIP_MEASUREMENT_PATH_MODE=unsupported
        return 0
    fi
    cfip_test_dp_capture_original "$@"
}
CFIP_TEST_DP_UNSUPPORTED=1
rc="$(run_order_case native 0)"
[[ "$rc" -ne 0 ]] || { echo 'FAIL unsupported path did not stop run' >&2; exit 1; }
[[ "$(paste -sd, "$ORDER_LOG")" == pool,capture ]] || {
    echo "FAIL unsupported path continued to executor: $(paste -sd, "$ORDER_LOG")" >&2; exit 1; }
jsonq -e '.measurementScopeComplete==true and .measurementScopeCheckedCount==1 and
  .candidateScope.scopeComplete==true and .directPath.proven==false and
  .cfst_executor==null' "$CFIP_STATUS_FILE" >/dev/null || {
    echo 'FAIL rejected path lost complete scope or invented executor/proof' >&2; exit 1; }
unset CFIP_TEST_DP_UNSUPPORTED
printf 'ok rejected path remains untrusted while complete checked scope is retained (rc=%s)\n' "$rc"

# HTTPS preparation is part of the same gate. The ordering log records it as
# "https" between CFST preparation and the path recheck.
eval "$(declare -f cfip_https_executor_ready | sed '1s/^cfip_https_executor_ready ()/cfip_test_https_ready_original ()/')"
cfip_https_executor_ready() { echo https >>"$ORDER_LOG"; cfip_test_https_ready_original; }
rc="$(run_order_case native 0)"
[[ "$rc" -ne 0 ]] || exit 1
[[ "$(paste -sd, "$ORDER_LOG")" == pool,capture,ensure,https,check,cfst ]] || {
    echo "FAIL executor readiness order: $(paste -sd, "$ORDER_LOG")" >&2; exit 1; }
printf 'ok both CFST and HTTPS executors prepared before measurement recheck (rc=%s)\n' "$rc"

echo 'PASS executor order primitives, full run_v2 wiring, version identity, nonzero CSV rejection and failure classification'
