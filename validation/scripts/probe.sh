#!/bin/bash
# Production HTTPS probe (observe.sh cfip_probe_one) from the guest.
# usage: probe.sh direct|proxied
export CFIP_LIB_DIR=/usr/libexec/cf-ip CFIP_RUNTIME_DIR=/tmp/cf_ip_test CFIP_STATUS_DIR=/tmp/cf_ip_test
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR"
source /usr/bin/cf-ip-auto
set +e
if [[ "$1" == direct ]]; then
    export CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID=65534
else
    export CFIP_DP_MODE=""
fi
out="$(cfip_probe_one 1.1.1.100 cfi.test ipv4 8)"
printf '%s' "$out" | python3 -c 'import json,sys
d=json.load(sys.stdin)
keys=("success","errorClass","httpCode","remoteIp","expectedIp","pathEvidence","pathInterventionSuspected","connectMs","totalMs")
print(json.dumps({k:d.get(k) for k in keys},separators=(",",":")))'
