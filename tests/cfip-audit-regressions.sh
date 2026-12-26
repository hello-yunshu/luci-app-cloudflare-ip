#!/usr/bin/env bash
# Regression coverage for the status-layer audit:
#   * cfip-report-cli config-basis-matches dispatches to cfip-mark.uc;
#   * shell cfip_config_basis_matches positive/negative;
#   * stored direct-path evidence on the unchanged basis is not config_changed;
#   * validation-target CLI forwards CFIP environment and rejects configured
#     cf_ip.hosts.binding aliases as well as cf-*.home.arpa names;
#   * every cfip-report-cli subcommand exists and returns cleanly.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
lib="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
tmp="$(mktemp -d)"
trap 'test -n "$tmp" && test "$tmp" != / && rm -rf -- "$tmp"' EXIT
ucode="${CFIP_UCODE_BIN:-$(command -v ucode)}"
export CFIP_UCODE_BIN="$ucode" CFIP_LIB_DIR="$lib"
export CFIP_STATUS_DIR="$tmp/status" CFIP_RUNTIME_DIR="$tmp/run" CFIP_MARK_RUNTIME_DIR="$tmp/mark"
mkdir -p "$CFIP_STATUS_DIR" "$CFIP_RUNTIME_DIR" "$CFIP_MARK_RUNTIME_DIR" "$tmp/bin"
fail=0
check() { if [[ "$3" == "$2" ]]; then printf 'ok %s\n' "$1"; else printf 'FAIL %s expected=<%s> actual=<%s>\n' "$1" "$2" "$3"; fail=$((fail+1)); fi; }
json_get() {
    python3 -c 'import json,sys
value=json.loads(sys.argv[1])
for key in sys.argv[2].split("."):
    value=value[int(key)] if isinstance(value,list) else value[key]
print("true" if value is True else "false" if value is False else "" if value is None else json.dumps(value,separators=(",",":"),ensure_ascii=False) if isinstance(value,(dict,list)) else value)' "$1" "$2"
}
cli() { "$ucode" "$lib/cfip-report-cli.uc" "$@"; }

# --- config-basis-matches: CLI + shell positive/negative --------------------
record='{"config":{"ipType":"ipv4","budget":128,"bypassEnabled":true}}'
check cli-positive 0 "$(printf '%s' "$record" | cli config-basis-matches ipv4 128 1 >/dev/null 2>"$tmp/err"; echo $?)"
check cli-negative-budget 1 "$(printf '%s' "$record" | cli config-basis-matches ipv4 512 1 >/dev/null 2>"$tmp/err2"; echo $?)"
check cli-negative-bypass 1 "$(printf '%s' "$record" | cli config-basis-matches ipv4 128 0 >/dev/null 2>/dev/null; echo $?)"
! grep -q "Type error" "$tmp/err" "$tmp/err2"

# shellcheck source=/dev/null
source "$lib/common.sh"
# shellcheck source=/dev/null
source "$lib/source.sh"
# shellcheck source=/dev/null
source "$lib/candidate-scope.sh"
cfip_config_basis_matches "$record" ipv4 128 1
check shell-positive 0 "$?"
if cfip_config_basis_matches "$record" ipv4 512 1; then check shell-negative 1 0; else check shell-negative 1 1; fi

# --- stored direct-path evidence for unchanged configuration ---------------
# shellcheck source=/dev/null
source "$lib/direct-path.sh"
# shellcheck source=/dev/null
source "$lib/mark-install.sh"
cfip_mark_installed_version() { printf ''; }
eval "$(awk '/^cfip_write_mark_path_state\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' \
    "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2")"
file="$CFIP_STATUS_DIR/mark-path.json"
CFIP_IP_TYPE=ipv4; CFIP_CANDIDATE_BUDGET=128; CFIP_BYPASS_PROXY=1
CFIP_DP_MODE=mark; CFIP_DP_REASON=candidate_firewall_and_route_verified
CFIP_DP_FINGERPRINT=fp-same; CFIP_DP_UID=453; CFIP_DP_GID=65534
CFIP_DP_IDENTITY_KIND=root-group-exemption; CFIP_DP_IDENTITY_DETAIL=sing-box
CFIP_DP_MARK=354; CFIP_DP_MASK=255; CFIP_DP_MARK_DETECTED=true
CFIP_DP_SCOPE_ID=scope-same
CFIP_DP_FAMILIES_JSON='{"ip4":{"state":"direct"},"ip6":{"state":"direct"}}'
CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"candidate_verified","value":354,"mask":255,"checkedCount":2,"totalCount":2,"scopeComplete":true}'
CFIP_DP_SCOPE_COMPLETE=true; CFIP_DP_SCOPE_JSON='["104.16.1.1","104.16.1.2"]'
cfip_write_mark_path_state ready path_proven_for_checked_scope >/dev/null
CFIP_DP_MODE=""; CFIP_DP_PROVEN=false; CFIP_DP_EVIDENCE=""; CFIP_DP_REASON=""
cfip_dp_load_evidence >/dev/null
check direct-same-proven true "$CFIP_DP_PROVEN"
check direct-same-evidence stored "$CFIP_DP_EVIDENCE"
if [[ "$CFIP_DP_REASON" == config_changed ]]; then check direct-same-not-config-changed true false; else check direct-same-not-config-changed true true; fi
CFIP_CANDIDATE_BUDGET=512
cfip_dp_load_evidence >/dev/null || true
check direct-changed-reason config_changed "$CFIP_DP_REASON"
check direct-changed-evidence stored_config_changed "$CFIP_DP_EVIDENCE"

# --- validation target CLI environment + Hosts aliases ---------------------
cat >"$tmp/bin/uci" <<'UCI'
#!/bin/sh
case "$*" in
  *"show cf_ip"*) printf "%s\n" "cf_ip.@hosts[0]=hosts" "cf_ip.@hosts[0].binding='dl.hey.run=1' 'alias.hey.run=1' 'node-b.home.arpa=1' 'cf-pool.home.arpa=2'" ;;
  *) exit 1 ;;
esac
UCI
chmod +x "$tmp/bin/uci"
# shellcheck source=/dev/null
source "$lib/validation-targets.sh"
PATH="$tmp/bin:$PATH"
unset CFIP_HOSTS_MANAGED_ALIASES
# Public hostnames remain valid validation targets even when they also have a
# Hosts binding; local/reserved aliases keep the dedicated rejection.
public_alias='[{"host":"dl.hey.run","port":443,"adapter":"https"}]'
if cfip_vt_normalize_targets "$public_alias" >"$tmp/alias.out" 2>"$tmp/alias.err"; then check public-binding-alias-accepted 1 1; else check public-binding-alias-accepted 1 0; fi
if cfip_vt_host_is_cfi_alias "dl.hey.run"; then check public-binding-alias-not-local 1 0; else check public-binding-alias-not-local 1 1; fi
local_alias='[{"host":"node-b.home.arpa","port":443,"adapter":"https"}]'
if cfip_vt_normalize_targets "$local_alias" >/dev/null 2>&1; then check local-binding-alias-rejected 1 0; else check local-binding-alias-rejected 1 1; fi
reserved='[{"host":"cf-abc.home.arpa","port":443,"adapter":"https"}]'
if cfip_vt_normalize_targets "$reserved" >"$tmp/reserved.out" 2>"$tmp/reserved.err"; then check home-arpa-rejected 1 0; else check home-arpa-rejected 1 1; fi
grep -q "Hosts alias" <<<"$CFIP_VT_LAST_ERROR" && check home-arpa-reason true true || check home-arpa-reason true false
good='[{"host":"example.com","port":443,"adapter":"https"}]'
good_out="$(cfip_vt_normalize_targets "$good")" && check normal-host-accepted 'example.com' "$(json_get "$good_out" 0.host)" || fail=$((fail+1))
# Direct CLI with explicit environment follows the same public/local boundary.
if printf '%s' "$public_alias" | CFIP_HOSTS_MANAGED_ALIASES='dl.hey.run' "$ucode" "$lib/cfip-report-cli.uc" vt-normalize-targets >/dev/null 2>"$tmp/direct.err"; then check env-public-alias-accepted 1 1; else check env-public-alias-accepted 1 0; fi
if printf '%s' "$local_alias" | CFIP_HOSTS_MANAGED_ALIASES='node-b.home.arpa' "$ucode" "$lib/cfip-report-cli.uc" vt-normalize-targets >/dev/null 2>"$tmp/direct2.err"; then check env-local-alias-rejected 1 0; else check env-local-alias-rejected 1 1; fi
autodetect="$(cfip_vt_autodetect_parse "https://alias.hey.run/path")"
check autodetect-public-alias-ok true "$(json_get "$autodetect" ok)"
autodetect="$(cfip_vt_autodetect_parse "dl.hey.run/v2/6b1f9d")"
check autodetect-dl-hey-ok true "$(json_get "$autodetect" ok)"

# --- every report CLI subcommand exists and runs cleanly -------------------
# Minimal fixtures. Commands that need stdin receive a valid JSON object/array.
mkdir -p "$tmp/inputs"
printf '%s' '{"config":{"ipType":"ipv4","budget":128,"bypassEnabled":true}}' >"$tmp/basis.json"
printf '%s' '[]' >"$tmp/empty.json"
printf '%s' '[{"ip":"104.16.1.1","latencyMs":10}]' >"$tmp/selected.json"
printf '%s' '{"ip":"104.16.1.1"}' >"$tmp/candidate.json"
export CFIP_REPORT_INPUT_DIR="$tmp/inputs" CFIP_RUN_ID="" CFIP_WS_ENABLED=false
run_clean() {
    local name="$1" input="$2"; shift 2
    local rc=0 out err
    out="$(printf '%s' "$input" | cli "$@" 2>"$tmp/$name.err")" || rc=$?
    err="$(cat "$tmp/$name.err")"
    if [[ "$rc" -eq 0 && "$err" != *"Type error"* && "$err" != *"Unknown command"* ]]; then
        printf 'ok cli-%s\n' "$name"
    else
        printf 'FAIL cli-%s rc=%s err=%s out=%s\n' "$name" "$rc" "$err" "$out"
        fail=$((fail+1))
    fi
}
run_clean status '' status
run_clean scope-select '' scope-select "$tmp/selected.json" "$tmp/empty.json" ipv4 128 1
run_clean vt-normalize '[{"host":"example.com","port":443,"adapter":"https"}]' vt-normalize-targets
run_clean vt-legacy 'example.com,demo.example.net' vt-legacy-targets
run_clean vt-combine '{"domains":"example.com","generic":[]}' vt-combine-targets
run_clean vt-redact '[{"host":"example.com","port":443,"adapter":"https","auth":{"mode":"bearer","token":"secret"}}]' vt-redact-targets
run_clean vt-fingerprint '{"targets":[],"resolver":""}' vt-fingerprint
run_clean config-basis "$record" config-basis-matches ipv4 128 1
run_clean write-status '' write-status
run_clean history-append '' history-append
run_clean operational-history '' operational-history
run_clean operational-state '' operational-state
run_clean operational-state-name '' operational-state-name
run_clean operational-default '' operational-default
run_clean operational-rollup '' operational-rollup
run_clean operational-classify '{"rolling":{},"reasons":[]}' operational-classify
run_clean operational-record-item '' operational-record-item
run_clean operational-upsert '{"ts":1700000000,"result":"success","adaptive":{},"reuse":{},"publisher":{},"metrics":{}}' operational-upsert
run_clean operational-record-event '' operational-record-event
run_clean operational-record-run '' operational-record-run
run_clean operational-reason-codes '' operational-reason-codes
run_clean operational-update '' operational-update
run_clean operational-why '' operational-why
run_clean reuse-config-fingerprint '' reuse-config-fingerprint
run_clean reuse-state '' reuse-state
run_clean reuse-write-event '' reuse-write-event
# hard-gate returns its diagnostic reason in the empty environment.
hard_reason="$(printf '' | cli reuse-hard-gate-reason 2>"$tmp/reuse-hard-gate-reason.err")"
check cli-reuse-hard-gate-reason current_ip_missing "$hard_reason"
run_clean reuse-record-decision '' reuse-record-decision none false '' "$tmp/reuse-decision.json"
printf '%s' '{"best_ips":["104.16.1.1"]}' >"$tmp/status.json"
CFIP_IP_COUNT=1 run_clean reuse-current-candidates '' reuse-current-candidates "$tmp/status.json" "$tmp/reuse-current.json"
run_clean reuse-executor-reason '' reuse-executor-reason "$tmp/candidate.json"
printf '%s' '{"probes":[]}' >"$tmp/probes.json"
CFIP_REUSE_LOSS_LIMIT=10 CFIP_REUSE_TTFB_LIMIT=1000 CFIP_REUSE_TOTAL_LIMIT=2000 run_clean reuse-quality-ok '' reuse-quality-ok "$tmp/probes.json"
run_clean reuse-saved-probes '' reuse-saved-probes "$tmp/candidate.json"
# Unknown commands must return exit 2, not a parse error.
rc=0; cli definitely-not-a-command >/dev/null 2>&1 || rc=$?
check cli-unknown-exit 2 "$rc"

if [[ "$fail" -gt 0 ]]; then printf 'FAILED: %d checks\n' "$fail" >&2; exit 1; fi
printf 'PASS cfip audit regressions (config-basis, direct-path readback, alias validation, CLI smoke)\n'
