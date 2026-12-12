#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"

# Recovery runs on its own clock: an exhausted measurement deadline cannot
# shorten the recovery window, and an already active window is never restarted
# by a second call.
export CFIP_MONOTONIC_SECONDS=100
CFIP_MEASUREMENT_DEADLINE=99
CFIP_RECOVERY_TIMEOUT=30
cfip_begin_recovery
test "$CFIP_RECOVERY_ACTIVE" = true
test "$CFIP_RECOVERY_STARTED_AT" -eq 100
test "$CFIP_RECOVERY_DEADLINE" -eq 130
test "$(cfip_measurement_remaining)" -eq 0
test "$(cfip_recovery_remaining)" -eq 30

# Past the deadline the remaining budget is exactly zero: never negative, and
# never unbounded.
export CFIP_MONOTONIC_SECONDS=140
test "$(cfip_recovery_remaining)" -eq 0
test "$(cfip_measurement_remaining)" -eq 0

# A second call is a no-op while the window is still marked active.
CFIP_RECOVERY_DEADLINE=199
cfip_begin_recovery
test "$CFIP_RECOVERY_DEADLINE" -eq 199
test "$(cfip_recovery_remaining)" -eq 59

# An unset deadline means "no bound" for both clocks.
CFIP_RECOVERY_DEADLINE=0
CFIP_MEASUREMENT_DEADLINE=0
test "$(cfip_recovery_remaining)" -eq 86400
test "$(cfip_measurement_remaining)" -eq 86400

echo 'measurement/recovery deadline behavior passed'
