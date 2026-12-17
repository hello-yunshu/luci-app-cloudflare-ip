#!/bin/sh

RPCD_VERSION="@PKG_VERSION@"
RPCD_PACKAGE_VERSION="@PKG_FULL_VERSION@"
RPCD_PACKAGE_RELEASE="@PKG_RELEASE@"
CF_IP_AUTO_BIN="${CF_IP_AUTO_BIN:-/usr/bin/cf-ip-auto}"
INIT_SCRIPT="${INIT_SCRIPT:-/etc/init.d/cf_ip}"
CF_IP_RUNTIME_DIR="${CF_IP_RUNTIME_DIR:-/tmp/cf_ip}"

# Keep valid failure details, but never turn a failing backend into RPC success.
command_result() {
	_result_rc=0
	_result_json="$("$CF_IP_AUTO_BIN" "$@" 2>/dev/null)" || _result_rc=$?
	if _result_json="$(printf '%s\n' "$_result_json" | jq -ces 'if length==1 and (.[0]|type)=="object" then .[0] else error("one result object required") end' 2>/dev/null)"; then
		if [ "$_result_rc" -ne 0 ]; then
			printf '%s\n' "$_result_json" | jq -c --argjson rc "$_result_rc" '.success=false | . + {error:(.error // "cf-ip-auto command failed"),rc:$rc}'
		else
			printf '%s\n' "$_result_json"
		fi
	else
		[ "$_result_rc" -ne 0 ] || _result_rc=1
		printf '{"success":false,"error":"cf-ip-auto returned no valid result","rc":%s}\n' "$_result_rc"
	fi
}

command_result_input() {
	_result_rc=0
	_result_input="$(head -c 16385)"
	if [ "${#_result_input}" -gt 16384 ] || ! printf '%s\n' "$_result_input" | jq -e 'type=="object"' >/dev/null 2>&1; then
		printf '{"success":false,"error":"invalid request"}\n'
		return 0
	fi
	_result_json="$(printf '%s\n' "$_result_input" | "$CF_IP_AUTO_BIN" --hosts-configure 2>/dev/null)" || _result_rc=$?
	if _result_json="$(printf '%s\n' "$_result_json" | jq -ces 'if length==1 and (.[0]|type)=="object" then .[0] else error("one result object required") end' 2>/dev/null)"; then
		if [ "$_result_rc" -ne 0 ]; then
			printf '%s\n' "$_result_json" | jq -c --argjson rc "$_result_rc" '.success=false | . + {error:(.error // "cf-ip-auto command failed"),rc:$rc}'
		else printf '%s\n' "$_result_json"; fi
	else
		[ "$_result_rc" -ne 0 ] || _result_rc=1
		printf '{"success":false,"error":"cf-ip-auto returned no valid result","rc":%s}\n' "$_result_rc"
	fi
}

command_result_input_mark() {
	_result_rc=0
	# TEST_ONLY VM diagnostic: field names/types/lengths only, never token value.
	printf %s "$_result_input" | jq -c '{keys:(keys|sort),confirmed:.confirmed,tokenType:(.confirmationToken|type),tokenLength:(.confirmationToken|length)}' >>/tmp/cf_ip/mark-rpc-input-shape.ndjson 2>/dev/null || echo INVALID_JSON >>/tmp/cf_ip/mark-rpc-input-shape.ndjson
	# TEST_ONLY VM diagnostic: forward the already validated fixed-field JSON.
	_result_json="$(printf '%s\n' "$_result_input" | "$CF_IP_AUTO_BIN" --mark-install 2>/dev/null)" || _result_rc=$?
	if _result_json="$(printf '%s\n' "$_result_json" | jq -ces 'if length==1 and (.[0]|type)=="object" then .[0] else error("one result object required") end' 2>/dev/null)"; then
		if [ "$_result_rc" -ne 0 ]; then
			printf '%s\n' "$_result_json" | jq -c --argjson rc "$_result_rc" '.success=false | . + {errorCode:(.errorCode // "mark_install_failed"),rc:$rc}'
		else
			printf '%s\n' "$_result_json"
		fi
	else
		[ "$_result_rc" -ne 0 ] || _result_rc=1
		printf '{"success":false,"errorCode":"backend_invalid_result","rc":%s}\n' "$_result_rc"
	fi
}

service_running_state() {
	case "$(uci -q get cf_ip.main.enabled 2>/dev/null)" in
		1|on|true|enabled)
			# Cron-scheduled mode is not a long-running procd daemon. Accept
			# either an active task or fresh scheduled status; --status also
			# verifies the exact managed crontab entry and config validity.
			_status="$("$CF_IP_AUTO_BIN" --status 2>/dev/null)" || return 1
			# Legacy .running mirrors UCI enabled, not a live task or healthy
			# cron. Accept only an active job or the exact scheduled contract.
			printf '%s' "$_status" | jq -e '.enabled==true and ((.active_run==true or .jobRunning==true) or (.schedulingHealthy==true and .scheduleState=="scheduled"))' >/dev/null 2>&1
			return $?
			;;
	esac
	return 1
}

service_stopped_state() {
	_status="$("$CF_IP_AUTO_BIN" --status 2>/dev/null)" || return 1
	printf '%s' "$_status" | jq -e '.enabled==false and .scheduleState=="disabled"' >/dev/null 2>&1
}

cf_ip_rpc_lock_acquire() {
	local lib="${CFIP_LIB_DIR:-/usr/libexec/cf-ip}/writer-lock.sh"
	[ -r "$lib" ] || { CF_IP_WRITER_LOCK_ERROR=helper_unavailable; CF_IP_WRITER_LOCK_RC=0; return 1; }
	. "$lib"
	cf_ip_writer_lock_acquire "$CF_IP_RUNTIME_DIR"
}

cf_ip_rpc_lock_release() {
	cf_ip_writer_lock_release "$CF_IP_RUNTIME_DIR" || true
}

service_action_unlocked() {
	action="$1"

	case "$action" in
		start|restart) _enabled=1 ;;
		stop) _enabled=0 ;;
		*) echo '{"success":false,"error":"unknown_action"}'; return 0 ;;
	esac
	uci set "cf_ip.main.enabled=$_enabled" 2>/dev/null; _rc=$?
	if [ "$_rc" -ne 0 ]; then
		printf '{"success":false,"action":"%s","error":"uci_set_failed","rc":%d}\n' "$action" "$_rc"
		return 0
	fi
	uci commit cf_ip 2>/dev/null; _rc=$?
	if [ "$_rc" -ne 0 ]; then
		printf '{"success":false,"action":"%s","error":"uci_commit_failed","rc":%d}\n' "$action" "$_rc"
		return 0
	fi
	case "$action" in
		start|restart)
			"$INIT_SCRIPT" enable >/dev/null 2>&1; _rc=$?
			if [ "$_rc" -ne 0 ]; then
				printf '{"success":false,"action":"%s","error":"init_enable_failed","rc":%d}\n' "$action" "$_rc"
				return 0
			fi
			;;
	esac

	case "$action" in
		start)
		CF_IP_LOCK_HELD=1 "$INIT_SCRIPT" start >/dev/null 2>&1
			;;
		stop)
		CF_IP_LOCK_HELD=1 "$INIT_SCRIPT" stop >/dev/null 2>&1
			;;
		restart)
		CF_IP_LOCK_HELD=1 "$INIT_SCRIPT" restart >/dev/null 2>&1
			;;
		*)
			echo '{"success":false,"error":"unknown_action"}'
			return 0
			;;
	esac

	_rc=$?
	if [ "$_rc" -ne 0 ]; then
		printf '{"success":false,"action":"%s","error":"init_action_failed","rc":%d}\n' "$action" "$_rc"
		return 0
	fi

	_wait=0
	while [ "$_wait" -lt 4 ]; do
		if [ "$action" = "stop" ]; then
			if service_stopped_state; then
				printf '{"success":true,"action":"%s","running":false}\n' "$action"
				return 0
			fi
		else
			if service_running_state; then
				printf '{"success":true,"action":"%s","running":true}\n' "$action"
				return 0
			fi
		fi
		sleep 1
		_wait=$((_wait + 1))
	done

	if [ "$action" = "stop" ]; then
		printf '{"success":false,"action":"%s","error":"service_still_running"}\n' "$action"
	else
		printf '{"success":false,"action":"%s","error":"service_not_running"}\n' "$action"
	fi
}

service_action() {
	local action="$1" rc
	cf_ip_rpc_lock_acquire || { printf '{"success":false,"action":"%s","error":"busy","reason":"%s","lockRc":%s}\n' "$action" "${CF_IP_WRITER_LOCK_ERROR:-lock_busy}" "${CF_IP_WRITER_LOCK_RC:-0}"; return 0; }
	trap 'cf_ip_rpc_lock_release' EXIT INT TERM
	service_action_unlocked "$action"; rc=$?
	trap - EXIT INT TERM
	cf_ip_rpc_lock_release
	return "$rc"
}

# A private anonymous pipe carries startup confirmation separately from task
# stdout. Bash is already a package dependency and used by the backend.
run_start() {
	local reply wait_seconds="${CFIP_RPC_RUN_WAIT_SECONDS:-8}"
	case "$wait_seconds" in [1-8]) ;; *) echo '{"success":false,"error":"invalid_start_wait","accepted":false,"running":false}'; return 0 ;; esac
	[ -x "$CF_IP_AUTO_BIN" ] || { echo '{"success":false,"error":"backend_unavailable","accepted":false,"running":false}'; return 0; }
	if ! reply="$(bash -s -- "$0" "$CF_IP_AUTO_BIN" "$CF_IP_RUNTIME_DIR" "$wait_seconds" <<'STARTUP'
rpc_file="$1"; backend="$2"; runtime="$3"; wait_seconds="$4"
set -- __source_only__
# Reuse the same result normalizer; do not execute a second RPC method.
source "$rpc_file" >/dev/null || exit 1
CF_IP_AUTO_BIN="$backend"
request="rpc-run.$$.${RANDOM}.${RANDOM}"
if ! exec 3< <(
    # The worker inherits only the pipe write endpoint. Closing the reader
    # therefore makes a late acknowledgement fail before context mutation.
    exec 3>&1
    exec </dev/null 2>/dev/null
    CFIP_RUN_ACK_FD=3 CFIP_RUN_REQUEST_ID="$request" CFIP_RUNTIME_DIR="$runtime" command_result --run --no-delay </dev/null
); then exit 1; fi
if LC_ALL=C IFS= read -r -n 16385 -t "$wait_seconds" reply <&3; then
    exec 3<&-
    if (( ${#reply} > 16384 )) || ! reply="$(printf '%s\n' "$reply" | jq -ces 'if length==1 and (.[0]|type)=="object" then .[0] else error("one result object required") end' 2>/dev/null)"; then
        echo '{"success":false,"action":"run","error":"run_start_not_acknowledged","accepted":null,"running":null,"unconfirmed":true}'
    elif printf '%s\n' "$reply" | jq -e --arg request "$request" '.success==true and .action=="run" and .running==true and .acknowledged==true and .accepted==true and .requestId==$request and (.runId|type)=="string" and (.runId|length)>0 and (.pid|type)=="number" and .pid>1 and (.pid|floor)==.pid' >/dev/null 2>&1; then
        printf '%s\n' "$reply"
    elif printf '%s\n' "$reply" | jq -e '.success==false' >/dev/null 2>&1; then
        printf '%s\n' "$reply" | jq -c '. + {action:"run",accepted:false,running:false}'
    else
        echo '{"success":false,"action":"run","error":"run_start_not_acknowledged","accepted":null,"running":null,"unconfirmed":true}'
    fi
else
    exec 3<&-
    echo '{"success":false,"action":"run","error":"run_start_unconfirmed","accepted":null,"running":null,"unconfirmed":true}'
fi
STARTUP
)"; then
		echo '{"success":false,"error":"startup_channel_failed","accepted":false,"running":false}'
		return 0
	fi
	printf '%s\n' "$reply"
}

case "$1" in
	__source_only__) : ;;
	list)
		cat <<'EOF'
{
	"status": {},
		"validate-config": { "candidate": "candidate" },
	"check-env": {},
	"refresh-env": {},
	"run": {},
	"speedtest-status": {},
	"version": {},
	"read-log": {},
	"clear-log": {},
	"ip-history": {},
	"download-cfst": {},
	"mark-info": {},
	"mark-install": { "confirmed": "confirmed", "confirmationToken": "confirmationToken" },
	"mark-task-status": {},
	"mark-cancel": {},
	"source-status": {},
	"source-registry": {},
	"source-refresh": {},
	"publisher-status": {},
	"hosts-status": {},
	"hosts-sync": {},
	"hosts-enable": { "enabled": "enabled" },
	"hosts-configure": { "domains": "domains" },
	"adaptive-status": {},
	"rill-self-check": {},
	"rill-diagnostics": {},
	"rill-reset": { "expectedGeneration": "expectedGeneration" },
	"self-update": {},
	"start": {},
	"stop": {},
	"restart": {}
}
EOF
		;;
	call)
		method="$2"
		case "$method" in
			status|check-env|refresh-env|read-log|clear-log|ip-history|download-cfst|source-status|source-registry|source-refresh|publisher-status|hosts-status|adaptive-status|rill-self-check|rill-diagnostics|self-update)
				command_result "--$method"
				;;
			mark-info)
				command_result --mark-info
				;;
			mark-install)
				# The helper accepts exactly two fixed fields. It ignores any
				# extra URL/package/architecture/version keys and revalidates
				# the one-time confirmation against its signed metadata.
				_result_input="$(head -c 16385)"
				if [ "${#_result_input}" -gt 16384 ]; then
					printf '{"success":false,"errorCode":"invalid_request"}\n'
				else
					printf '%s\n' "$_result_input" | command_result_input_mark
				fi
				;;
			mark-task-status)
				command_result --mark-task-status
				;;
			mark-cancel)
				command_result --mark-cancel
				;;
			hosts-sync)
				command_result --hosts-sync
				;;
			hosts-enable)
				read _input
				_enabled="$(jsonfilter -s "$_input" -e '$.enabled' 2>/dev/null)" || _enabled=''
				case "$_enabled" in 1|0) command_result --hosts-enable "$_enabled" ;; true) command_result --hosts-enable 1 ;; false) command_result --hosts-enable 0 ;; *) echo '{"success":false,"error":"invalid Hosts enabled value"}' ;; esac
				;;
			hosts-configure)
				command_result_input
				;;
			validate-config)
				read _input
				_candidate="$(printf '%s\n' "$_input" | jq -c '.candidate // {}' 2>/dev/null)" || _candidate='{}'
				command_result --validate-config "$_candidate"
				;;
			run)
				run_start
				;;
			speedtest-status)
				_status="$(command_result --status)"
				_log="$(command_result --read-log)"
				# Both branches are normalized to one object, preserving their own
				# backend failures without emitting a second top-level JSON value.
				printf '%s\n' "$_status" "$_log" | jq -cs '.[0] + {log_data: .[1]}'
				;;
			version)
				printf '{"version":"%s","package_version":"%s","package_release":"%s"}\n' "$RPCD_VERSION" "$RPCD_PACKAGE_VERSION" "$RPCD_PACKAGE_RELEASE"
				;;
			rill-reset)
				read _input
				_generation="$(jsonfilter -s "$_input" -e '$.expectedGeneration' 2>/dev/null)" || true
				command_result --rill-reset "$_generation"
				;;
			start)
				service_action start
				;;
			stop)
				service_action stop
				;;
			restart)
				service_action restart
				;;
			*)
				echo '{"error":"unknown_method"}'
				;;
		esac
		;;
	*)
		echo '{"error":"invalid_usage"}'
		;;
esac
