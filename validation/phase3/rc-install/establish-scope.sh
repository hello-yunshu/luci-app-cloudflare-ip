#!/usr/bin/env bash
# TEST_ONLY: persist a real resolver result for an explicitly supplied pool.
# No source download, CFST, network probe, speed test or result publication.
set -Eeuo pipefail
export CFIP_LIB_DIR=/usr/libexec/cf-ip
export CFIP_STATUS_DIR=/etc/cf_ip
export CFIP_RUNTIME_DIR=/tmp/cf_ip
export CFIP_STATUS_FILE=/etc/cf_ip/status.json
export CFIP_LOG_FILE=/tmp/cf_ip/cf-ip-auto.log
export CFIP_RUN_HISTORY=/etc/cf_ip/run-history.ndjson
export CFIP_WORK_DIR=/usr/bin
export CFIP_DP_NO_WRITE=1
CFIP_RUN_REQUEST_ID=""
CFIP_CFST_EXECUTOR_JSON=""
CFIP_CFST_LAST_RUN_JSON=""
CFIP_MEASUREMENT_SCOPE_CHECKED=false

# Sourcing the real installed entrypoint defines load_config/write_status and
# every helper; its CLI dispatch is guarded by BASH_SOURCE[0] == $0.
source /usr/bin/cf-ip-auto

load_config aux >/dev/null
init_run_paths "rc-install-scope"
printf '%s\n' '[{"ip":"10.0.2.2","family":"ipv4"}]' >"$CFIP_INPUT_POOL_FILE"
CFIP_MEASUREMENT_CANDIDATES_FILE="$CFIP_INPUT_POOL_FILE"
cfip_dp_capture authoritative
CFIP_MEASUREMENT_SCOPE_CHECKED=true
write_status false failed measurement_path_rule_intervention \
    "TEST_ONLY complete-scope resolver gate; Mark absent; no CFST or probe" \
    >/root/cfi-rc-install-work/write-status.json
python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
m=d.get("measurementPathCurrent") or {}
out={"testOnly":True,"mode":m.get("mode"),"reason":m.get("reason"),"proven":m.get("proven"),
     "mark":m.get("socketMark"),"analysis":m.get("markAnalysis"),
     "scopeTotal":d.get("measurementScopeTotal"),"scopeComplete":d.get("measurementScopeComplete"),
     "scopeChecked":d.get("measurementScopeCheckedCount"),"candidateScope":d.get("candidateScope")}
print(json.dumps(out,separators=(",",":")))' /root/cfi-rc-install-work/write-status.json \
    | tee /root/cfi-rc-install-work/scope-result.json
