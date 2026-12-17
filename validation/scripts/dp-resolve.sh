#!/bin/bash
# Real-kernel Direct Path resolver probe (OpenWrt guest).
# usage: dp-resolve.sh [candidate-ip ...]
export CFIP_LIB_DIR=/usr/libexec/cf-ip
export CFIP_RUNTIME_DIR=/tmp/cf_ip_test
export CFIP_STATUS_DIR=/tmp/cf_ip_test
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR"
[ $# -gt 0 ] && export CFIP_MEASUREMENT_CANDIDATE_IPS="$*"
source /usr/bin/cf-ip-auto
cfip_dp_capture || echo "capture_rc=$?"
printf 'mode=%s reason=%s proven=%s uid=%s gid=%s mark=%s fp=%s\n' \
    "$CFIP_DP_MODE" "$CFIP_DP_REASON" "$CFIP_DP_PROVEN" "${CFIP_DP_UID:-}" "${CFIP_DP_GID:-}" \
    "$CFIP_DP_MARK_DETECTED" "${CFIP_DP_FINGERPRINT:0:12}"
printf 'evaluator=%s families=%s\n' "$(cfip_dp_legacy_mode)" "$CFIP_DP_FAMILIES_JSON"
