#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Self-contained parity/regression checks for the cfip-context ucode module.
# Parses expected/actual JSON with python3; does not depend on jsonq or on any
# host-local baseline snapshot path.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
# shellcheck source=/dev/null
source "$LIB/context-policy.sh"

fail=0
check() { # name expected_json actual_json
  local name="$1" expected="$2" actual="$3"
  if python3 -c '
import json, sys
exp = json.loads(sys.argv[1])
act = json.loads(sys.argv[2])
sys.exit(0 if act == exp else 1)
' "$expected" "$actual"; then
    echo "PASS $name"
  else
    echo "FAIL $name"
    echo "  expected: $expected"
    echo "  actual:   $actual"
    fail=1
  fi
}

# --- Default policy: schema, fields and conservative defaults ---------------
unset CFIP_IP_TYPE CFIP_PROBE_TOP_COUNT CFIP_IP_COUNT CFIP_ADAPTIVE_TARGET_RATIO_PERCENT \
      CFIP_ADAPTIVE_MIN_PROBE_COUNT CFIP_ADAPTIVE_AUDIT_INTERVAL CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT \
      CFIP_CONTEXT_POLICY_ID

default_policy="$(cfip_context_policy_json)"
check "default policy body" \
  '{"schemaVersion":1,"policyId":"conservative-default","supported":false,
    "reason":"insufficient_context_evidence",
    "context":{"ipFamily":"ipv4","poolBucket":"small","ipCount":1},
    "targetRatioPercent":25,"minProbeCount":8,"auditInterval":20,
    "explorationRatioPercent":10,
    "allowedAdjustments":["targetRatioPercent","minProbeCount","auditInterval","explorationRatioPercent"],
    "protectedBoundaries":["nativeEligibility","transactionHealth","rillSafeTopK","rollbackPolicy"]}' \
  "$default_policy"

default_id="$(cfip_context_policy_id)"
[ "$default_id" = "conservative-default" ] && echo "PASS default policyId" || { echo "FAIL default policyId ($default_id)"; fail=1; }

# --- Pool bucket boundaries (16 small, 17 medium, 64 medium, 65 large) ------
for size_bucket in "0:small" "16:small" "17:medium" "64:medium" "65:large" "200:large"; do
  size="${size_bucket%%:*}"; want="${size_bucket##*:}"
  CFIP_PROBE_TOP_COUNT="$size" bucket="$(cfip_context_pool_bucket "$size")"
  check "bucket size=$size" "\"$want\"" "\"$bucket\""
  unset CFIP_PROBE_TOP_COUNT
done

# --- Environment overrides flow through into the policy ----------------------
export CFIP_IP_TYPE=ipv6 CFIP_IP_COUNT=3 CFIP_ADAPTIVE_TARGET_RATIO_PERCENT=30 \
       CFIP_ADAPTIVE_MIN_PROBE_COUNT=12 CFIP_ADAPTIVE_AUDIT_INTERVAL=24 \
       CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT=15 CFIP_CONTEXT_POLICY_ID=custom-ctx \
       CFIP_PROBE_TOP_COUNT=65
override_policy="$(cfip_context_policy_json)"
check "override policy body" \
  '{"schemaVersion":1,"policyId":"custom-ctx","supported":false,
    "reason":"insufficient_context_evidence",
    "context":{"ipFamily":"ipv6","poolBucket":"large","ipCount":3},
    "targetRatioPercent":30,"minProbeCount":12,"auditInterval":24,
    "explorationRatioPercent":15,
    "allowedAdjustments":["targetRatioPercent","minProbeCount","auditInterval","explorationRatioPercent"],
    "protectedBoundaries":["nativeEligibility","transactionHealth","rillSafeTopK","rollbackPolicy"]}' \
  "$override_policy"
[ "$(cfip_context_policy_id)" = "custom-ctx" ] && echo "PASS override policyId" || { echo "FAIL override policyId"; fail=1; }

if (( fail != 0 )); then
  echo "context parity: FAILED"
  exit 1
fi
echo "context parity: all passed"
