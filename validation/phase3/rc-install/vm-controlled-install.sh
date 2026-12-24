#!/usr/bin/env bash
# TEST_ONLY controlled real install worker; no mocks, no CFST/probe.
set -Eeuo pipefail
export CFIP_MARK_RUNTIME_DIR=/root/cfi-rc-install-test-only/runtime
export CFIP_MARK_NO_SPAWN=1
mkdir -p "$CFIP_MARK_RUNTIME_DIR"
chmod 700 "$CFIP_MARK_RUNTIME_DIR"
source /usr/bin/cf-ip-auto
cfip_mark_context >/dev/null
info="$(cfip_mark_info)"
token="$(printf '%s' "$info" | python3 -c 'import json,sys
v=(json.load(sys.stdin).get("confirmationToken") or "")
print(v)')"
[ "${#token}" -eq 48 ] || { printf '%s\n' "$info"; exit 2; }
start="$(python3 -c 'import json,sys
print(json.dumps({"confirmed":True,"confirmationToken":sys.argv[1]},separators=(",",":")))' "$token" | cfip_mark_install_start)"
printf 'START %s\n' "$start"
task_id="$(printf '%s' "$start" | python3 -c 'import json,sys
print(json.load(sys.stdin).get("taskId") or "")')"
cfip_mark_install_worker "$task_id"
printf 'TASK '
cfip_mark_task_read | python3 -c 'import json,sys
d=json.load(sys.stdin)
keys=("taskId","phase","state","errorCode","managerRc","installed","installedVersion","pathProven","cancelRequested")
print(json.dumps({k:d.get(k) for k in keys},separators=(",",":")))'
