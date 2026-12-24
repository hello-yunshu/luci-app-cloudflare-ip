#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Layer C: run lifecycle with the real resolver and real publication gates.
#
# The measurement clients, probe executor and Hosts/LAN writers are stubs at the
# file boundary (CFST cannot run here), but every decision that gates a run is
# real: the resolved direct path, the authoritative re-resolution with the
# candidate scope, Reuse hard gates, fail_run, transaction/status writing and
# the publication calls. The point is that a refused path must not publish, and
# an accepted native/identity path must.
set -Eeuo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
here="$root/tests/simulation"
tmp="$(mktemp -d)"
out="${SIM_OUT:-$here/evidence/layer-c}"
mkdir -p "$out"
finish() {
    local rc=$?
    cp "$tmp/log" "$out/run.log" 2>/dev/null || true
    local file
    for file in "$tmp"/c*.out "$tmp"/c*.err "$tmp"/reuse-debug.txt; do
        [[ -f "$file" ]] && cp "$file" "$out/"
    done
    if ((rc != 0)); then tail -n 60 "$tmp/log" 2>/dev/null || true; fi
    rm -rf "$tmp"
    exit "$rc"
}
trap finish EXIT
mkdir -p "$tmp/bin"
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' >"$tmp/bin/uci"
chmod +x "$tmp/bin/uci"
export PATH="$tmp/bin:$PATH"
export CFIP_LIB_DIR="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
export CFIP_STATUS_DIR="$tmp/state" CFIP_RUNTIME_DIR="$tmp/runtime"
export CFIP_LOG_FILE="$tmp/log" CFIP_INIT_DIR="$tmp/init" CFIP_SKIP_STARTUP_DELAY=true
mkdir -p "$CFIP_STATUS_DIR" "$CFIP_RUNTIME_DIR" "$CFIP_INIT_DIR"
export CFIP_STATUS_FILE="$CFIP_STATUS_DIR/status.json"

base_config='{"cf_ip.main.enabled":"1","cf_ip.main.bypass_proxy":"1","cf_ip.main.validation_domains":"one.example","cf_ip.main.ip_count":"1","cf_ip.main.ip_type":"ipv4","cf_ip.main.speedtest_protocol":"tcp","cf_ip.main.measurement_timeout":"20","cf_ip.main.candidate_budget":"100","cf_ip.main.probe_top_count":"1","cf_ip.main.probe_concurrency":"1","cf_ip.main.probe_timeout":"1","cf_ip.main.probe_batch_size":"1","cf_ip.main.max_probe_count":"1","cf_ip.main.source_policy":"balanced","cf_ip.main.reuse_enabled":"0","cf_ip.main.cron_interval":"1h","cf_ip.main.adaptive_measurement_enabled":"0","cf_ip.rill.enabled":"0","cf_ip.rill.mode":"shadow"}'
export CFIP_VALIDATE_CANDIDATE_JSON="$base_config"

# shellcheck source=/dev/null
source "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"

# --- file/system boundary stubs -------------------------------------------
ensure_cfst() { touch "$tmp/ensure-cfst"; return 0; }
cfip_prepare_candidate_pool() {
    printf '%s\n' '[{"ip":"1.1.1.1","family":"ipv4"}]' >"$1"
    printf '%s\n' '1.1.1.1' >"$2"
    printf '%s\n' '[]' >"$3"
}
run_cfst() {
    printf '%s\n' '[{"ip":"1.1.1.1","family":"ipv4","cfstRank":1}]' >"$CFIP_CANDIDATES_FILE"
}
cfip_probe_candidates() { probe_fixture "$1" "$2"; }
cfip_probe_candidates_batched() {
    printf '%s:%s:%s\n' "${CFIP_DP_MODE:-}" "${CFIP_DP_UID:-}" "${CFIP_DP_GID:-}" >>"$tmp/probe-env.ndjson"
    probe_fixture "$1" "$2"
}
probe_fixture() {
    jsonq 'map(. + {eligible:true,lossRate:0,downloadMBps:20,probes:[{errorClass:"none"}],
        probeSummary:{probeCount:1,successCount:1,totalMs:40,ttfbMs:20}})' "$1" >"$2"
}
cfip_probe_one() {
    jsonq -cn --arg ip "$1" '{success:true,pathEvidence:"connected-address",pathInterventionSuspected:false,remoteIp:$ip,expectedIp:$ip,errorClass:"none",curlExit:0,httpCode:200}'
}
cfip_post_apply_probe() {
    local selected="$1"
    jsonq -cn --arg ip "$(jsonq -r '.[0].ip' "$selected")" \
        '{schemaVersion:2,validated:true,candidateOutcome:"success",hostOutcome:"success",censored:false,observedIp:$ip,decisionActionId:$ip,probes:[{ip:$ip,success:true,totalMs:40,ttfbMs:20}]}' >"$4"
}
cfip_rill_update_history() { touch "$tmp/history-updated"; }
cfip_rill_process_pending_feedback() { touch "$tmp/feedback-consumed"; }
cfip_publish_result() { touch "$tmp/lan-published"; }
hosts_file="$tmp/hosts"
cfip_hosts_publish_final() {
    cp "$tmp/hosts-next" "$hosts_file"
    CFIP_HOSTS_SNAPSHOT_SAVED=true; CFIP_HOSTS_APPLY_RC=0; CFIP_HOSTS_APPLY_WARNING=""
    CFIP_HOSTS_RECOVERY_STATE=not_required; CFIP_HOSTS_OPERATION_STATE=current
    CFIP_HOSTS_BINDING_COUNT=1; CFIP_HOSTS_CONFLICT_COUNT=0; CFIP_HOSTS_ALLOWED_COUNT=1
    CFIP_HOSTS_PLANNED_DOMAIN_COUNT=1; CFIP_HOSTS_DNS_STATE=verified; CFIP_HOSTS_FILE_CHANGED=true
    touch "$tmp/hosts-published"
    return 0
}
printf '%s\n' '198.51.100.9 one.example' >"$hosts_file"

# Resolver-side executor is a stub here; layers B and D prove the real drop.
cat >"$tmp/probe-exec" <<'SH'
#!/bin/sh
case "${CFIP_DP_MODE:-}" in
    identity) printf '%s:%s\n' "${CFIP_DP_UID:-0}" "${CFIP_DP_GID:-}"; exit 0 ;;
esac
exec "$@"
SH
chmod +x "$tmp/probe-exec"
nft() { return 1; }
iptables-save() { return 1; }
ip() {
    case "$1 $2" in
        "-4 route") echo "1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.2" ;;
        "-6 route") echo "2606:4700::1111 via fe80::1 dev eth0 src 240e::2" ;;
        *) : ;;
    esac
}
CFIP_PROBE_EXEC="$tmp/probe-exec"

results="$out/cases.ndjson"
: >"$results"
failures=0

record() {
    local label="$1" ok="$2" detail="${3:-}"
    jsonq -cn --arg label "$label" --argjson ok "$ok" --arg detail "$detail" \
        '{label:$label,ok:$ok,detail:$detail}' >>"$results"
    if [[ "$ok" == true ]]; then
        printf 'PASS layer-c %s\n' "$label"
    else
        printf 'FAIL layer-c %s: %s\n' "$label" "$detail" >&2
        failures=$((failures + 1))
    fi
}

reset_run_markers() {
    rm -f "$tmp/lan-published" "$tmp/hosts-published" "$tmp/history-updated" \
        "$tmp/feedback-consumed" "$tmp/ensure-cfst" "$tmp/probe-env.ndjson"
}

last_run_dir() { ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1; }

# run_v2 installs its own cleanup EXIT trap and keeps the writer lock across a
# failed run inside this sourced test. Release both before the next scenario so
# the next run starts from a clean lock and writes its own run directory.
invoke_run() {
    local label="$1" rc=0
    # A sourced run inherits the previous run's workspace variables; a real run
    # is a new process. Clear them so this scenario resolves its own scope.
    unset CFIP_MEASUREMENT_CANDIDATES_FILE CFIP_MEASUREMENT_CANDIDATE_IPS \
        CFIP_MEASUREMENT_PATH_FINGERPRINT CFIP_MEASUREMENT_PATH_MODE CFIP_PROBE_GUARD \
        CFIP_DP_MODE CFIP_DP_REASON CFIP_DP_PROVEN CFIP_DP_UID CFIP_DP_GID
    run_v2 >"$tmp/$label.out" 2>"$tmp/$label.err" || rc=$?
    release_lock || true
    trap - EXIT INT TERM
    trap finish EXIT
    return "$rc"
}
# Record why Reuse accepted or refused before acting, so the evidence shows the
# gate inputs without changing the real decision.
eval "$(declare -f cfip_reuse_try_current | sed '1s/cfip_reuse_try_current/cfip_reuse_try_current_real/')"
cfip_reuse_try_current() {
    printf 'reuse-gate enabled=%s guard=%s fingerprint=%s stateFingerprint=%s\n' \
        "$CFIP_REUSE_ENABLED" "${CFIP_PROBE_GUARD:-}" \
        "$(cfip_reuse_config_fingerprint)" \
        "$(jsonq -r '.configFingerprint // ""' "$CFIP_REUSE_STATE_FILE" 2>/dev/null)" >>"$tmp/reuse-debug.txt"
    cfip_reuse_try_current_real "$@"
}

# C1: native direct path publishes a verified result and Hosts mapping.
reset_run_markers
printf '%s\n' '198.51.100.9 one.example' >"$hosts_file"
printf '%s\n' '203.0.113.7 one.example' >"$tmp/hosts-next"
CFIP_DP_NFT_JSON_FIXTURE="$here/fixtures/native.json" invoke_run c1 || true
c1_ok=true c1_detail=""
[[ -f "$tmp/lan-published" ]] || { c1_ok=false; c1_detail+="LAN result not published; "; }
[[ -f "$tmp/hosts-published" ]] || { c1_ok=false; c1_detail+="Hosts not published; "; }
[[ -f "$tmp/history-updated" ]] || { c1_ok=false; c1_detail+="history not updated; "; }
[[ -f "$tmp/feedback-consumed" ]] || { c1_ok=false; c1_detail+="proven path did not consume deferred feedback; "; }
jsonq -e '.last_result=="success" and .best_ips==["1.1.1.1"]' "$CFIP_STATUS_FILE" >/dev/null 2>&1 ||
    { c1_ok=false; c1_detail+="status not successful; "; }
grep -q 'measurement direct path confirmed' "$tmp/log" ||
    { c1_ok=false; c1_detail+="no confirmed-path log; "; }
record native-success "$c1_ok" "$c1_detail"

# C2: identity path publishes and every probe child sees the borrowed id.
reset_run_markers
printf '%s\n' '198.51.100.9 one.example' >"$hosts_file"
printf '%s\n' '203.0.113.8 one.example' >"$tmp/hosts-next"
CFIP_DP_NFT_JSON_FIXTURE="$here/fixtures/openclash_gid.json" invoke_run c2 || true
c2_ok=true c2_detail=""
[[ -f "$tmp/lan-published" && -f "$tmp/hosts-published" ]] ||
    { c2_ok=false; c2_detail+="identity run did not publish; "; }
grep -q '^identity:0:65534$' "$tmp/probe-env.ndjson" 2>/dev/null ||
    { c2_ok=false; c2_detail+="probes did not run as identity 0:65534 ($(tr '\n' ' ' <"$tmp/probe-env.ndjson" 2>/dev/null)); "; }
jsonq -e '.last_result=="success" and .directPath.mode=="identity"' "$CFIP_STATUS_FILE" >/dev/null 2>&1 ||
    { c2_ok=false; c2_detail+="status did not record the identity path; "; }
record identity-success "$c2_ok" "$c2_detail"

# C3/C4: a refused path must not publish, must not touch Hosts and must not
# replace the previous published result with a fabricated one.
run_refusal() {
    local label="$1" fixture="$2" want_reason="$3"
    reset_run_markers
    printf '%s\n' '198.51.100.9 one.example' >"$hosts_file"
    printf '%s\n' '203.0.113.99 one.example' >"$tmp/hosts-next"
    local hosts_before status_before rc=0
    hosts_before="$(sha256sum "$hosts_file" | awk '{print $1}')"
    printf '%s\n' '{"schemaVersion":2,"last_result":"success","best_ips":["198.51.100.9"]}' >"$CFIP_STATUS_FILE"
    status_before="$(sha256sum "$CFIP_STATUS_FILE" | awk '{print $1}')"
    CFIP_DP_NFT_JSON_FIXTURE="$here/fixtures/$fixture.json" invoke_run "$label" ||
        rc=$?
    local ok=true detail="rc=$rc"
    ((rc != 0)) || { ok=false; detail+="; refused path returned success"; }
    [[ ! -e "$tmp/lan-published" ]] || { ok=false; detail+="; LAN result published"; }
    [[ ! -e "$tmp/hosts-published" ]] || { ok=false; detail+="; Hosts published"; }
    [[ ! -e "$tmp/probe-env.ndjson" ]] || { ok=false; detail+="; measurement probes ran"; }
    [[ "$(sha256sum "$hosts_file" | awk '{print $1}')" == "$hosts_before" ]] ||
        { ok=false; detail+="; Hosts file changed"; }
    jsonq -e '.snapshotSaved==false' "$(last_run_dir)/transaction.json" >/dev/null 2>&1 ||
        { ok=false; detail+="; transaction did not record discarded snapshot"; }
    jsonq -e --arg detail "unsupported/$want_reason" '.detail==$detail' "$(last_run_dir)/transaction.json" >/dev/null 2>&1 ||
        { ok=false; detail+="; transaction detail $(jsonq -r .detail "$(last_run_dir)/transaction.json" 2>/dev/null) != unsupported/$want_reason"; }
    jsonq -e '.last_result=="error" and (.best_ips|length)==0' "$CFIP_STATUS_FILE" >/dev/null 2>&1 ||
        { ok=false; detail+="; status invented a result"; }
    [[ ! -e "$tmp/feedback-consumed" ]] || { ok=false; detail+="; deferred feedback consumed"; }
    # Status is rewritten by the failed run (last_result=error); the previously
    # published best_ips must not survive as this run's result.
    [[ "$(sha256sum "$CFIP_STATUS_FILE" | awk '{print $1}')" != "$status_before" ]] ||
        { ok=false; detail+="; failed run did not record its error"; }
    record "$label" "$ok" "$detail"
}
run_refusal mark-fail-closed passwall2_mark_mask socket_mark_not_enforceable
run_refusal unknown-goto-fail-closed unknown_cgroup_goto local_output_interception_unresolved
run_refusal unknown-mark-fail-closed unknown_cgroup_mark rule_semantics_uncertain

# C5: Reuse validation is suppressed when the authoritative scope turns the
# deferred rule into a real interception. Reuse must not publish, must not
# consume feedback, and must not touch the validated result or Hosts.
reset_run_markers
printf '%s\n' '198.51.100.9 one.example' >"$hosts_file"
printf '%s\n' '203.0.113.99 one.example' >"$tmp/hosts-next"
# The refusal scenarios above legitimately degrade operational health, and the
# degraded guardrail disables Reuse by design. This scenario is about the
# authoritative path check, so start from a healthy rollup.
rm -f "$CFIP_STATUS_DIR/operational-health.json" "$CFIP_STATUS_DIR/operational-history.json"
now="$(date +%s)"
fp="$(CFIP_TARGET_DOMAINS="one.example" CFIP_IP_TYPE=ipv4 CFIP_SPEEDTEST_PROTOCOL=tcp \
    CFIP_SOURCE_POLICY=balanced cfip_reuse_config_fingerprint)"
jsonq -cn --arg fp "$fp" --argjson now "$now" \
    '{schemaVersion:1,lastFullOptimizeAt:$now,lastValidationAt:$now,validationSuccess:true,
      configFingerprint:$fp,probeGuard:"standard",reuseCount:0,fullOptimizeCount:1,
      savedProbes:null,savedRuntimeSeconds:null,validationProbeCount:0,validationRuntimeSeconds:0,
      fullOptimizeCandidates:[{ip:"104.16.5.5",family:"ipv4",lossRate:0.01}],recent:[]}' \
    >"$CFIP_REUSE_STATE_FILE"
printf '%s\n' '{"schemaVersion":2,"last_result":"success","best_ips":["104.16.5.5"]}' >"$CFIP_STATUS_FILE"
hosts_before="$(sha256sum "$hosts_file" | awk '{print $1}')"
reuse_before="$(sha256sum "$CFIP_REUSE_STATE_FILE" | awk '{print $1}')"
export CFIP_VALIDATE_CANDIDATE_JSON="${base_config/\"cf_ip.main.reuse_enabled\":\"0\"/\"cf_ip.main.reuse_enabled\":\"1\"}"
reuse_rc=0
(
    export CFIP_DP_NFT_JSON_FIXTURE="$here/fixtures/daddr_scope_redirect.json"
    cfip_dp_capture
    printf 'startup %s/%s/%s\n' "$CFIP_DP_MODE" "$CFIP_DP_REASON" "$CFIP_DP_PROVEN"
) >"$out/c5-debug.txt" 2>&1
CFIP_DP_NFT_JSON_FIXTURE="$here/fixtures/daddr_scope_redirect.json" \
    invoke_run c5 || reuse_rc=$?
c5_ok=true c5_detail="rc=$reuse_rc"
((reuse_rc != 0)) || { c5_ok=false; c5_detail+="; reuse refusal returned success"; }
grep -q 'reuse validation suppressed: measurement path unproven' "$tmp/log" ||
    { c5_ok=false; c5_detail+="; authoritative refusal not logged"; }
[[ ! -e "$tmp/lan-published" && ! -e "$tmp/hosts-published" ]] ||
    { c5_ok=false; c5_detail+="; reuse refusal still published"; }
[[ ! -e "$tmp/feedback-consumed" ]] ||
    { c5_ok=false; c5_detail+="; deferred feedback consumed before proof"; }
[[ ! -e "$tmp/ensure-cfst" ]] ||
    { c5_ok=false; c5_detail+="; reuse refusal fell through to CFST"; }
[[ "$(sha256sum "$hosts_file" | awk '{print $1}')" == "$hosts_before" ]] ||
    { c5_ok=false; c5_detail+="; Hosts changed"; }
[[ "$(sha256sum "$CFIP_REUSE_STATE_FILE" | awk '{print $1}')" == "$reuse_before" ]] ||
    { c5_ok=false; c5_detail+="; reuse policy state changed"; }
jsonq -e '.last_result=="error" and .best_ips==["104.16.5.5"]' "$CFIP_STATUS_FILE" >/dev/null 2>&1 ||
    { c5_ok=false; c5_detail+="; validated current IP was not preserved"; }
jsonq -e '.snapshotSaved==false and .reason=="measurement_path_rule_intervention"' \
    "$(last_run_dir)/transaction.json" >/dev/null 2>&1 ||
    { c5_ok=false; c5_detail+="; transaction did not record the refused reuse"; }
record reuse-authoritative-refusal "$c5_ok" "$c5_detail"
cp "$(last_run_dir)/reuse-decision.json" "$out/c5-reuse-decision.json" 2>/dev/null || true
cp "$(last_run_dir)/transaction.json" "$out/c5-transaction.json" 2>/dev/null || true

total="$(jsonq -s 'length' "$results")"
passed="$(jsonq -s 'map(select(.ok)) | length' "$results")"
if ((failures > 0)); then
    echo "layer C: $passed/$total checks passed, $failures failed" | tee "$out/summary.txt" >&2
    exit 1
fi
echo "layer C: $passed/$total checks passed" | tee "$out/summary.txt"
