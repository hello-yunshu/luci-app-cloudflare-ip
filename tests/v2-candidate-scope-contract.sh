#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# RC 6.2: the persisted candidate scope is the exact, normalized input pool,
# not the selected best IPs and not a silently truncated 256-address sample.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/status" "$TMP/runtime" "$TMP/run" "$TMP/work"

export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
export CFIP_STATUS_DIR="$TMP/status" CFIP_RUNTIME_DIR="$TMP/runtime"
export CFIP_LOG_FILE="$TMP/runtime/log"
export CFIP_WORK_DIR="$TMP/work"

# The serializer is under test; replacing unrelated learning/publisher readers
# keeps this fixture focused on candidate persistence.
# shellcheck source=/dev/null
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
cfip_rill_status_json() { printf '%s\n' '{"available":false,"state":"disabled"}'; }
cfip_adaptive_status_json() { printf '%s\n' '{"available":false,"effectiveMode":"shadow"}'; }
cfip_publisher_status_json() { printf '%s\n' '{"success":true,"state":"disabled"}'; }
cfip_operational_state_json() { printf '%s\n' '{}'; }
cfip_operational_why_run() { :; }
cfip_rill_context_json() { printf '%s\n' '{}'; }
cfip_rill_evidence_aggregate_json() { printf '%s\n' '{}'; }
cfip_source_policy_json() { printf '%s\n' '{"policy":"balanced"}'; }

CFIP_RUN_ID=scope-contract
CFIP_ENABLED=true
CFIP_IP_COUNT=4
CFIP_IP_TYPE=ipv4
CFIP_SPEEDTEST_PROTOCOL=tcp
CFIP_TARGET_DOMAINS=one.example
CFIP_RECOVERY_ACTIVE=false
CFIP_DP_MODE=''
CFIP_INPUT_POOL_FILE="$TMP/run/pool.json"
CFIP_CANDIDATES_FILE="$TMP/run/candidates.json"
CFIP_NATIVE_FILE="$TMP/run/native.json"
CFIP_SELECTED_FILE="$TMP/run/selected.json"
CFIP_SOURCE_STATUS_FILE="$TMP/run/sources.json"
CFIP_TXN_RESULT_FILE="$TMP/run/transaction.json"
CFIP_PROBE_METRICS_FILE=''
CFIP_REUSE_DECISION_FILE=''
printf '%s\n' '[]' >"$CFIP_SOURCE_STATUS_FILE"

generate_pool() {
    local output="$1" count="$2" mode="${3:-valid}"
    python3 - "$output" "$count" "$mode" <<'PY'
import ipaddress, json, sys
out, count, mode = sys.argv[1], int(sys.argv[2]), sys.argv[3]
net = ipaddress.ip_network('104.16.0.0/12')
hosts = list(net.hosts())
rows = [{'ip': str(hosts[i]), 'family': 'ipv4'} for i in range(count)]
if mode == 'invalid':
    rows = [{'ip': 'not-an-address'}, {'ip': '104.16.0.1'}]
with open(out, 'w') as f:
    json.dump(rows, f)
PY
}

# Function output is captured as JSON by write_status. Any progress/IP line on
# stdout invalidates the entire status projection (seen with BusyBox sort -o).
printf '[{"ip":"104.16.0.1","family":"ipv4"}]\n' >"$TMP/one-pool.json"
normalized_only="$(cfip_candidate_scope_run_json "$TMP/one-pool.json" ipv4 128 true)"
jsonq -e 'type=="object" and .scopeComplete==true and (.authoritativeIps|length)==1' <<<"$normalized_only" >/dev/null
printf 'ok normalizer emits exactly one JSON object\n'

write_pool_status() {
    local count="$1" budget="$2" mode="${3:-valid}"
    generate_pool "$CFIP_INPUT_POOL_FILE" "$count" "$mode"
    CFIP_CANDIDATE_BUDGET="$budget"
    CFIP_MEASUREMENT_SCOPE_CHECKED=true
    write_status false done success '' >/dev/null
}

# Acquisition alone is not an authoritative path check. The full pool is
# retained for the resolver, but checkedCount/scopeComplete stay false until
# run_v2 records the successful authoritative capture.
write_pool_status 128 128
CFIP_MEASUREMENT_SCOPE_CHECKED=false
write_status true acquiring running '' >/dev/null
jsonq -e '
  (.measurementScope | length) == 128 and
  .measurementScopeComplete == false and
  .measurementScopeCheckedCount == 0 and
  .measurementScopeLimitedHistory == true and
  .candidateScope.poolComplete == true and
  .candidateScope.scopeComplete == false and
  .candidateScope.reasonCode == "authority_not_checked" and
  (.candidateScope.normalizedIps | length) == 128 and
  (.candidateScope.authoritativeIps | length) == 0
' "$CFIP_STATUS_FILE" >/dev/null || {
    echo 'FAIL acquiring phase claimed full authoritative scope' >&2
    exit 1
}
printf 'ok acquired-but-unchecked pool remains pending\n'

for n in 128 256 512; do
    write_pool_status "$n" "$n"
    jsonq -e --argjson n "$n" '
      (.measurementScope | length) == $n and
      (.measurement_input_count == $n) and
      (.measurementScopeTotal == $n) and
      (.measurementScopeCheckedCount == $n) and
      (.measurementScopeComplete == true) and
      (.measurementScopePoolComplete == true) and
      (.measurementScopeLimitedHistory == false) and
      (.measurementScopeConfigMatches == true) and
      (.candidateScope.schemaVersion == 1) and
      (.candidateScope.source == "run_pool") and
      (.candidateScope.totalCount == $n) and
      (.candidateScope.checkedCount == $n) and
      (.candidateScope.scopeComplete == true) and
      (.candidateScope.poolComplete == true) and
      (.candidateScope.authoritativeIps | length) == $n and
      (.candidateScope.config.ipType == "ipv4") and
      (.candidateScope.config.budget == $n)
    ' "$CFIP_STATUS_FILE" >/dev/null || {
        echo "FAIL complete scope not preserved for n=$n" >&2
        jsonq '{measurementScope:(.measurementScope|length),measurement_input_count,candidateScope}' "$CFIP_STATUS_FILE" >&2
        exit 1
    }
    bytes="$(jsonq -c '.candidateScope' "$CFIP_STATUS_FILE" | wc -c | tr -d ' ')"
    [[ "$bytes" -lt 65536 ]] || {
        echo "FAIL candidate metadata exceeds bounded size at n=$n: $bytes" >&2
        exit 1
    }
    printf 'ok complete scope n=%s bytes=%s\n' "$n" "$bytes"
done

# Duplicate textual forms collapse to one canonical address; leading-zero IPv4
# and compressed/expanded IPv6 must not create separate authoritative targets.
CFIP_IP_TYPE=both
cat >"$CFIP_INPUT_POOL_FILE" <<'JSON'
[
  {"ip":"104.016.000.001","family":"ipv4"},
  {"ip":"104.16.0.1","family":"ipv4"},
  {"ip":"2606:4700:0:0:0:0:1111:84E5","family":"ipv6"},
  {"ip":"2606:4700::1111:84e5","family":"ipv6"}
]
JSON
CFIP_CANDIDATE_BUDGET=128
CFIP_MEASUREMENT_SCOPE_CHECKED=true
write_status false done success '' >/dev/null
jsonq -e '
  .measurementScope == ["104.16.0.1","2606:4700:0000:0000:0000:0000:1111:84e5"] and
  .candidateScope.rawCount == 4 and
  .candidateScope.validCount == 4 and
  .candidateScope.duplicateCount == 2 and
  .candidateScope.totalCount == 2 and
  .candidateScope.checkedCount == 2 and
  .candidateScope.scopeComplete == true and
  .measurementScopeComplete == true
' "$CFIP_STATUS_FILE" >/dev/null || {
    echo 'FAIL IP validation/canonicalization/deduplication' >&2
    jsonq '.measurementScope,.candidateScope' "$CFIP_STATUS_FILE" >&2
    exit 1
}
cfip_status_candidate_scope_fragment "$CFIP_STATUS_FILE" both 128 >"$TMP/read-duplicates.json"
jsonq -e '.measurementScopeComplete == true and .measurementScopeTotal == 2 and
  (.candidateScope.authoritativeIps | length) == 2' "$TMP/read-duplicates.json" >/dev/null || {
    echo 'FAIL canonical duplicate aliases lost unique complete scope' >&2
    jsonq '{flat:{measurementScopeComplete,measurementScopeTotal,measurementScopeCheckedCount},candidateScope}' "$TMP/read-duplicates.json" >&2
    exit 1; }
printf 'ok canonical v4/v6 unique dedup and duplicate counts\n'

# Address-family mismatch is invalid for the configured run, not silently
# filtered into a smaller "complete" pool.
CFIP_IP_TYPE=ipv4
cat >"$CFIP_INPUT_POOL_FILE" <<'JSON'
[{"ip":"104.16.0.1","family":"ipv4"},{"ip":"2606:4700::1","family":"ipv6"}]
JSON
CFIP_MEASUREMENT_SCOPE_CHECKED=true
write_status false done success '' >/dev/null
jsonq -e '.candidateScope.invalidCount == 1 and .measurementScopeComplete == false and
  (.candidateScope.authoritativeIps | length) == 0' "$CFIP_STATUS_FILE" >/dev/null || {
    echo 'FAIL ip_type/family mismatch accepted' >&2; exit 1; }
printf 'ok configured address-family mismatch invalidates pool\n'

printf '{broken json\n' >"$CFIP_INPUT_POOL_FILE"
write_status false failed error '' >/dev/null
jsonq -e '.candidateScope.reasonCode == "invalid_pool" and .measurementScopeComplete == false and
  (.measurementScope | length) == 0' "$CFIP_STATUS_FILE" >/dev/null || {
    echo 'FAIL malformed pool did not produce explicit incomplete evidence' >&2; exit 1; }
printf 'ok malformed pool remains explicit and bounded\n'

# An invalid record is never silently dropped to make the pool look complete.
write_pool_status 2 128 invalid
jsonq -e '
  .candidateScope.invalidCount == 1 and
  .candidateScope.poolComplete == false and
  .candidateScope.scopeComplete == false and
  .measurementScopeComplete == false and
  (.candidateScope.authoritativeIps | length) == 0
' "$CFIP_STATUS_FILE" >/dev/null || {
    echo 'FAIL invalid address pool was accepted as complete' >&2
    exit 1
}
printf 'ok invalid address fails completeness\n'

# Empty is a known empty pool, not a successful non-empty authoritative scope.
printf '[]\n' >"$CFIP_INPUT_POOL_FILE"
CFIP_MEASUREMENT_SCOPE_CHECKED=true
write_status false done success '' >/dev/null
jsonq -e '
  .measurementScope == [] and
  .candidateScope.totalCount == 0 and
  .candidateScope.poolComplete == true and
  .candidateScope.scopeComplete == false and
  .candidateScope.reasonCode == "empty_pool" and
  .measurementScopeComplete == false
' "$CFIP_STATUS_FILE" >/dev/null || {
    echo 'FAIL empty pool semantics' >&2
    exit 1
}
printf 'ok empty pool remains unproven\n'

# Reuse has no new input pool. Its selected IPs stay visible as limited
# validation history, never becoming a fresh complete source-pool snapshot.
rm -f "$CFIP_INPUT_POOL_FILE"
printf '[{"ip":"104.16.0.1"},{"ip":"104.16.0.2"}]\n' >"$CFIP_SELECTED_FILE"
write_status false done success '' >/dev/null
jsonq -e '.candidateScope == null and .measurementScope == [] and
  .measurementScopeComplete == false and .measurementScopeLimitedHistory == true' \
    "$CFIP_STATUS_FILE" >/dev/null || {
    echo 'FAIL Reuse/write without pool fabricated complete scope' >&2; exit 1; }
cfip_status_candidate_scope_fragment "$CFIP_STATUS_FILE" ipv4 128 >"$TMP/read-reuse.json"
jsonq -e '.candidateScope.source == "selected_best_ips" and
  .measurementScopeLimitedHistory == true and .measurementScopeComplete == false and
  (.candidateScope.authoritativeIps | length) == 0' "$TMP/read-reuse.json" >/dev/null || {
    echo 'FAIL Reuse selected IPs promoted to full pool' >&2; exit 1; }
printf 'ok reuse/selected-only status is limited history\n'

# More than the supported maximum is reported as overflow, never quietly
# truncated and labelled complete. Persisted IP output stays bounded.
write_pool_status 513 512
jsonq -e '
  .candidateScope.overflow == true and
  .candidateScope.reportedTotalCount == 513 and
  .candidateScope.poolComplete == false and
  .candidateScope.scopeComplete == false and
  (.measurementScope | length) <= 512 and
  (.candidateScope.authoritativeIps | length) == 0
' "$CFIP_STATUS_FILE" >/dev/null || {
    echo 'FAIL oversized pool was silently truncated' >&2
    exit 1
}
printf 'ok 513 pool overflow is explicit and bounded\n'

write_pool_status 512 128
jsonq -e '.candidateScope.reasonCode == "pool_over_budget" and
  .measurementScopeComplete == false and .measurementScopePoolComplete == false and
  (.candidateScope.authoritativeIps | length) == 0' "$CFIP_STATUS_FILE" >/dev/null || {
    echo 'FAIL actual pool above configured budget accepted' >&2; exit 1; }
printf 'ok 512 actual candidates under budget=128 are not certified complete\n'

# Read-side compatibility contract for cmd_status/RPC. The helper is pure and
# read-only; cmd_status can merge this fragment without reimplementing checks.
write_pool_status 256 256
cfip_status_candidate_scope_fragment "$CFIP_STATUS_FILE" ipv4 256 >"$TMP/read-same.json"
jsonq -e '
  .measurementScopeComplete == true and
  .measurementScopeTotal == 256 and
  (.measurementScope | length) == 256 and
  (.candidateScope.authoritativeIps | length) == 256 and
  .candidateScope.configMatches == true and
  .measurementScopeLimitedHistory == false
' "$TMP/read-same.json" >/dev/null || {
    echo 'FAIL read-side accepted complete current scope' >&2
    exit 1
}
cfip_status_candidate_scope_fragment "$CFIP_STATUS_FILE" ipv4 512 >"$TMP/read-budget-change.json"
jsonq -e '
  .measurementScopeComplete == false and
  .measurementScopeConfigMatches == false and
  .measurementScopeLimitedHistory == true and
  .candidateScope.historyOnly == true and
  (.candidateScope.authoritativeIps | length) == 0 and
  .candidateScope.reasonCode == "config_changed"
' "$TMP/read-budget-change.json" >/dev/null || {
    echo 'FAIL candidate_budget change did not invalidate historical scope' >&2
    exit 1
}
cfip_status_candidate_scope_fragment "$CFIP_STATUS_FILE" both 256 >"$TMP/read-type-change.json"
jsonq -e '.measurementScopeComplete == false and .measurementScopeConfigMatches == false' \
    "$TMP/read-type-change.json" >/dev/null || {
    echo 'FAIL ip_type change did not invalidate historical scope' >&2
    exit 1
}
printf 'ok config changes invalidate authoritative scope\n'

# Legacy records have no proof that their stored array is complete. Their
# historical input count is reportable, but totalCount/checkedCount may not be
# inferred from a truncated array or selected best IPs.
generate_pool "$TMP/legacy-ips.json" 300
python3 - "$TMP/legacy-ips.json" "$TMP/legacy-status.json" <<'PY'
import json, sys
rows = json.load(open(sys.argv[1]))
ips = [r['ip'] for r in rows]
json.dump({
    'schemaVersion': 2, 'ip_type': 'ipv4', 'candidate_budget': 512,
    'measurementScope': ips, 'measurement_input_count': 512,
    'best_ips': ips[:4]
}, open(sys.argv[2], 'w'))
PY
cfip_status_candidate_scope_fragment "$TMP/legacy-status.json" ipv4 512 >"$TMP/read-legacy.json"
jsonq -e '
  .measurementScopeComplete == false and
  .measurementScopeLimitedHistory == true and
  .candidateScope.historyOnly == true and
  .candidateScope.source == "legacy_status" and
  .candidateScope.totalCount == null and
  .candidateScope.checkedCount == 0 and
  .candidateScope.reportedTotalCount == 512 and
  (.candidateScope.authoritativeIps | length) == 0 and
  .measurementScopeTotal == null
' "$TMP/read-legacy.json" >/dev/null || {
    echo 'FAIL legacy truncated scope inferred as complete' >&2
    jsonq . "$TMP/read-legacy.json" >&2
    exit 1
}
jsonq '{best_ips:["104.16.0.1","104.16.0.2"],measurement_input_count:512,ip_type:"ipv4",candidate_budget:512}' \
    "$CFIP_STATUS_FILE" >"$TMP/best-only-status.json"
cfip_status_candidate_scope_fragment "$TMP/best-only-status.json" ipv4 512 >"$TMP/read-best.json"
jsonq -e '
  .measurementScopeComplete == false and
  .measurementScopeLimitedHistory == true and
  .candidateScope.source == "selected_best_ips" and
  .candidateScope.totalCount == null and
  .candidateScope.reportedTotalCount == 512 and
  (.measurementScope | length) == 2 and
  (.candidateScope.authoritativeIps | length) == 0
' "$TMP/read-best.json" >/dev/null || {
    echo 'FAIL selected best IPs were presented as the full pool' >&2
    exit 1
}
printf 'ok legacy and best-only status remain limited history\n'

echo 'PASS candidate scope 128/256/512, canonicalization, empty/invalid/overflow, config change and legacy limits'
