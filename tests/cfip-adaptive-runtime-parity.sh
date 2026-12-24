#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Self-contained parity/regression checks for the cfip-adaptive-runtime ucode
# modules. JSON parsed with python3; no jsonq, no host-local baseline snapshot.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP"
# shellcheck source=/dev/null
source "$LIB/common.sh"
# shellcheck source=/dev/null
source "$LIB/adaptive-measurement.sh"
fail=0

json_eq() {
  python3 -c '
import json, sys
exp = json.loads(sys.argv[1]); act = json.loads(sys.argv[2])
sys.exit(0 if act == exp else 1)
' "$1" "$2"
}
check() {
  local name="$1" expected="$2" actual="$3"
  if json_eq "$expected" "$actual"; then echo "PASS $name"; else
    echo "FAIL $name"; echo "  expected: $expected"; echo "  actual:   $actual"; fail=1
  fi
}
check_rc() {
  local name="$1" want="$2" rc="$3"
  if (( rc == want )); then echo "PASS $name (rc=$rc)"; else
    echo "FAIL $name (want rc=$want, got $rc)"; fail=1
  fi
}
cli() { cfip_adaptive_runtime_cli "$@"; }

# --- default state shape and conservative defaults --------------------------
state="$(CFIP_ADAPTIVE_NOW=1700000000 cli default-state)"
check "default state fields" \
  '{"schemaVersion":1,"requestedMode":"shadow","effectiveMode":"shadow",
    "qualificationState":"insufficient","qualificationReason":"no_eligible_audit_evidence",
    "evidenceCount":0,"freshAt":null,"contextFingerprint":null,"lastContextFingerprint":null,
    "schedulerVersion":3,"featureContractVersion":1,"targetRatioPercent":25,
    "minProbeCount":8,"explorationRatioPercent":10,"selectedK":0,"lastRunId":null,
    "runCount":0,"auditSequence":0,"lastAuditAt":null,"lastAuditDue":false,
    "lastFallbackReason":null,"lastExpansionCount":0,"updatedAt":1700000000}' "$state"

# --- contract version / feature field whitelist -----------------------------
contract="$(cli contract)"
contract_version="$(printf '%s' "$contract" | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])')"
check "contract version" '1' "$contract_version"

# --- state validation: match ok, scheduler mismatch / corrupt rejected ------
set +e
printf '%s' '{"schemaVersion":1,"schedulerVersion":3}' >"$TMP/ok.json"
cli validate-state "$TMP/ok.json"; rc=$?; check_rc "validate-state match" 0 $rc
printf '%s' '{"schemaVersion":1,"schedulerVersion":9}' >"$TMP/mismatch.json"
cli validate-state "$TMP/mismatch.json"; rc=$?; check_rc "validate-state mismatch" 1 $rc
printf '%s' '{not json' >"$TMP/bad.json"
cli validate-state "$TMP/bad.json"; rc=$?; check_rc "validate-state corrupt" 1 $rc
set -e

# --- build-plan: 12 candidates, bounded subset, anchors/exploration/fill -----
python3 - <<'PY' >"$TMP/candidates.json"
import json
rows = []
for i in range(1, 13):
    rows.append({"ip": f"192.0.2.{i}", "family": "ipv4", "cfstRank": i,
                 "sources": [f"src-{i % 3}"], "sourceReliability": 0.5})
print(json.dumps(rows))
PY
plan="$(CFIP_ADAPTIVE_IP_COUNT=3 CFIP_IP_COUNT=3 cli build-plan "$TMP/candidates.json")"
sel_count="$(printf '%s' "$plan" | python3 -c 'import json,sys; p=json.load(sys.stdin); print(len(p["selectedIps"]))')"
check "build-plan selects a bounded subset" '9' "$sel_count"
if printf '%s' "$plan" | python3 -c '
import json, sys
want = sorted(["selectedIps","remainingCandidates","mandatoryAnchorIps","explorationIps","rankedFillIps","selectedK"])
got = sorted(k for k in json.load(sys.stdin) if k in want)
sys.exit(0 if got == want else 1)
'; then echo "PASS plan exposes selection groups"; else echo "FAIL plan exposes selection groups"; fail=1; fi

# --- probe-rows: selected/remaining partition matches plan selectedIps -----
printf '%s' "$plan" >"$TMP/plan.json"
rows="$(cli probe-rows "$TMP/plan.json" <"$TMP/candidates.json")"
if printf '%s' "$rows" | python3 -c '
import json, sys
r = json.load(sys.stdin)
plan = json.loads(sys.argv[1])
sys.exit(0 if sorted(x["ip"] for x in r["selected"]) == sorted(plan["selectedIps"]) else 1)
' "$plan"; then echo "PASS probe-rows selected matches plan"; else echo "FAIL probe-rows selected matches plan"; fail=1; fi
remain="$(printf '%s' "$rows" | python3 -c 'import json,sys; r=json.load(sys.stdin); print(len(r["remaining"]))')"
check "probe-rows remaining count" '3' "$remain"

# --- enrich: history statistics and previous winner map through --------------
hist='{"192.0.2.1":{"medianTotalMs":120,"p95TotalMs":180,"ewmaTotalMs":150,
  "lastSeen":1700000000,"lastSuccess":1700000000,"lastSelected":true}}'
printf '%s' '[{"ip":"192.0.2.1","family":"ipv4","cfstRank":1}]' >"$TMP/inh.json"
enriched="$(cli enrich "$TMP/inh.json" "$hist" '{}' '{}' 1700000000)"
check "enrich history fields" \
  '[{"ip":"192.0.2.1","family":"ipv4","cfstRank":1,"historyMedianTotalMs":120,
    "historyP95TotalMs":180,"historyEWMA":150,"historyConsecutiveFailures":0,
    "historyLastSeen":1700000000,"historyLastSuccess":1700000000,
    "prefixHistory":null,"coloHistory":null,"previousWinner":true}]' "$enriched"

# --- scalar helpers: length, unique, slice, aggregate-concat ----------------
arr='[{"ip":"10.0.0.1"},{"ip":"10.0.0.2"},{"ip":"10.0.0.1"}]'
len="$(printf '%s' "$arr" | cli length)"; check "length" '3' "$len"
uniq="$(printf '%s' "$arr" | cli unique)"
check "unique by ip" '[{"ip":"10.0.0.1"},{"ip":"10.0.0.2"}]' "$uniq"
sl="$(printf '%s' "$arr" | cli slice 1 2)"
check "slice" '[{"ip":"10.0.0.2"},{"ip":"10.0.0.1"}]' "$sl"
printf '%s' '[{"ip":"10.0.0.9"}]' >"$TMP/next.json"
agg="$(printf '%s' "$arr" | cli aggregate-concat "$TMP/next.json")"
check "aggregate-concat dedup" \
  '[{"ip":"10.0.0.1"},{"ip":"10.0.0.2"},{"ip":"10.0.0.9"}]' "$agg"

if (( fail != 0 )); then
  echo "adaptive runtime parity: FAILED"; exit 1
fi
echo "adaptive runtime parity: all passed"
