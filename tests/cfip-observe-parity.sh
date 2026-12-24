#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Self-contained parity/regression checks for the cfip-observe ucode module.
# JSON parsed with python3; no jsonq, no host-local baseline snapshot path.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
# shellcheck source=/dev/null
source "$LIB/common.sh"
# shellcheck source=/dev/null
source "$LIB/observe.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0

json_eq() { # expected actual
  python3 -c '
import json, sys
exp = json.loads(sys.argv[1]); act = json.loads(sys.argv[2])
sys.exit(0 if act == exp else 1)
' "$1" "$2"
}
check() { # name expected actual
  local name="$1" expected="$2" actual="$3"
  if json_eq "$expected" "$actual"; then echo "PASS $name"; else
    echo "FAIL $name"; echo "  expected: $expected"; echo "  actual:   $actual"; fail=1
  fi
}
check_rc() { # name expected_rc actual_rc
  local name="$1" want="$2" rc="$3"
  if (( rc == want )); then echo "PASS $name (rc=$rc)"; else
    echo "FAIL $name (want rc=$want, got $rc)"; fail=1
  fi
}

# --- probe-record: decimal timings are coerced like jsonq tonumber ---------------
rec="$(cfip_observe_cli probe-record 104.16.1.1 example.com ipv4 none \
  104.16.1.1 104.16.1.1 connected-address false false true 0 200 \
  10.000 20.000 30.000 40.000)"
check "probe-record fields" \
  '{"schemaVersion":1,"ip":"104.16.1.1","domain":"example.com","family":"ipv4",
    "success":true,"errorClass":"none","curlExit":0,"httpCode":200,
    "connectMs":10,"tlsMs":20,"ttfbMs":30,"totalMs":40,
    "remoteIp":"104.16.1.1","expectedIp":"104.16.1.1",
    "pathEvidence":"connected-address","pathInterventionSuspected":false,
    "executorFailure":false}' "$rec"

# --- summary: means over successful probes, field shape --------------------
probes='[
  {"success":true,"connectMs":10,"tlsMs":5,"ttfbMs":20,"totalMs":100},
  {"success":true,"connectMs":30,"tlsMs":15,"ttfbMs":40,"totalMs":300},
  {"success":false,"connectMs":0,"tlsMs":0,"ttfbMs":0,"totalMs":0}
]'
summary="$(printf '%s' "$probes" | cfip_observe_cli summary)"
check "summary means" \
  '{"successCount":2,"probeCount":3,"connectMs":20,"tlsMs":10,"ttfbMs":30,"totalMs":200}' \
  "$summary"

# --- candidate-record preserves candidate fields, eligible, probes, summary -
cand='{"ip":"104.16.1.2","family":"ipv4","cfstRank":7}'
candidate_record="$(printf '%s' "$cand" | cfip_observe_cli candidate-record \
  '[{"success":true,"totalMs":120}]' true '{"successCount":1,"probeCount":1,"totalMs":120}')"
check "candidate-record merge" \
  '{"ip":"104.16.1.2","family":"ipv4","cfstRank":7,"eligible":true,
    "probes":[{"success":true,"totalMs":120}],
    "probeSummary":{"successCount":1,"probeCount":1,"totalMs":120}}' "$candidate_record"

# --- aggregate-files: same IP appears once (dedup by ip) --------------------
printf '%s' '{"ip":"104.16.1.3","eligible":true,"probeSummary":{"totalMs":90}}' >"$TMP/a.json"
printf '%s' '{"ip":"104.16.1.3","eligible":true,"probeSummary":{"totalMs":91}}' >"$TMP/b.json"
agg="$(cfip_observe_cli aggregate-files "$TMP/a.json" "$TMP/b.json")"
check "aggregate-files dedup" '[{"ip":"104.16.1.3","eligible":true,"probeSummary":{"totalMs":90}}]' "$agg"

# --- executor-failed: executor error classified, healthy not ---------------
set +e
exec_bad='{"errorClass":"measurement_executor_failed","success":false}'
printf '%s' "$exec_bad" | cfip_observe_cli executor-failed >/dev/null; rc=$?
check_rc "executor-failed bad" 0 $rc
exec_ok='{"success":true,"errorClass":"none"}'
printf '%s' "$exec_ok" | cfip_observe_cli executor-failed >/dev/null; rc=$?
check_rc "executor-failed healthy" 1 $rc

# --- record-path-blocked: intervention flagged, ordinary record not --------
blocked='{"pathInterventionSuspected":true}'
printf '%s' "$blocked" | cfip_observe_cli record-path-blocked >/dev/null; rc=$?
check_rc "record-path-blocked intervention" 0 $rc
ordinary='{"success":true,"httpCode":200}'
printf '%s' "$ordinary" | cfip_observe_cli record-path-blocked >/dev/null; rc=$?
check_rc "record-path-blocked ordinary" 1 $rc
set -e

# --- native-rank (legacy): eligible, ordered by totalMs then ttfb -----------
rank_input='[
  {"ip":"104.16.1.10","eligible":true,"probeSummary":{"totalMs":300,"ttfbMs":60}},
  {"ip":"104.16.1.11","eligible":true,"probeSummary":{"totalMs":100,"ttfbMs":20}},
  {"ip":"104.16.1.12","eligible":false,"probeSummary":{"totalMs":50}}
]'
ranked="$(printf '%s' "$rank_input" | CFIP_VALIDATION_MODE=legacy cfip_observe_cli native-rank)"
if printf '%s' "$ranked" | python3 -c '
import json, sys
want = ["104.16.1.11", "104.16.1.10"]
got = [x["ip"] for x in json.load(sys.stdin)]
sys.exit(0 if got == want else 1)
'; then echo "PASS native-rank legacy order"; else echo "FAIL native-rank legacy order ($ranked)"; fail=1; fi

# --- batch-metrics carries the contract counters ---------------------------
batch="$(cfip_observe_cli batch-metrics 12 9 2 3 4.5 true)"
check "batch-metrics fields" \
  '{"schemaVersion":1,"candidatesConsidered":12,"candidatesProbed":9,"probeBatches":2,
    "avoidedProbes":3,"totalProbeTimeSeconds":4.5,"earlyStopHit":true}' "$batch"

# --- loss / throughput extraction -------------------------------------------
loss="$(cfip_observe_cli loss-of '{"lossRate":0.12}')"
check "loss-of" '0.12' "$loss"
thr="$(cfip_observe_cli throughput-of '{"downloadMBps":5.5}')"
check "throughput-of" '5.5' "$thr"

if (( fail != 0 )); then
  echo "observe parity: FAILED"; exit 1
fi
echo "observe parity: all passed"
