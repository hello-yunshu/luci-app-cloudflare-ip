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
token="$(jq -r '.confirmationToken // empty' <<<"$info")"
[ "${#token}" -eq 48 ] || { printf '%s\n' "$info"; exit 2; }
start="$(jq -cn --arg t "$token" '{confirmed:true,confirmationToken:$t}' | cfip_mark_install_start)"
printf 'START %s\n' "$start"
task_id="$(jq -r '.taskId' <<<"$start")"
cfip_mark_install_worker "$task_id"
printf 'TASK '
cfip_mark_task_read | jq -c '{taskId,phase,state,errorCode,managerRc,installed,installedVersion,pathProven,cancelRequested}'
