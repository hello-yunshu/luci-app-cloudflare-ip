#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"; TMP="$(mktemp -d)"
trap 'rc=$?; if ((rc != 0)); then cat "$TMP/log" 2>/dev/null || true; fi; rm -rf "$TMP"; exit "$rc"' EXIT
mkdir -p "$TMP/bin"
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' >"$TMP/bin/uci"; chmod +x "$TMP/bin/uci"
export PATH="$TMP/bin:$PATH"
export CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip" CFIP_STATUS_DIR="$TMP/state" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_LOG_FILE="$TMP/log" CFIP_INIT_DIR="$TMP/init" CFIP_SKIP_STARTUP_DELAY=true
mkdir -p "$CFIP_STATUS_DIR" "$CFIP_RUNTIME_DIR" "$CFIP_INIT_DIR"
export CFIP_VALIDATE_CANDIDATE_JSON='{"cf_ip.main.enabled":"1","cf_ip.main.validation_domains":"one.example","cf_ip.main.ip_count":"1","cf_ip.main.ip_type":"ipv4","cf_ip.main.speedtest_protocol":"tcp","cf_ip.main.measurement_timeout":"20","cf_ip.main.candidate_budget":"100","cf_ip.main.probe_top_count":"3","cf_ip.main.probe_concurrency":"1","cf_ip.main.probe_timeout":"1","cf_ip.main.probe_batch_size":"1","cf_ip.main.max_probe_count":"3","cf_ip.main.source_policy":"balanced","cf_ip.main.reuse_enabled":"0","cf_ip.main.cron_interval":"1h","cf_ip.main.adaptive_measurement_enabled":"1","cf_ip.main.adaptive_measurement_mode":"shadow","cf_ip.main.adaptive_target_ratio_percent":"50","cf_ip.main.adaptive_min_probe_count":"1","cf_ip.main.adaptive_exploration_ratio_percent":"0","cf_ip.main.adaptive_min_evidence":"1","cf_ip.main.adaptive_evidence_window":"2","cf_ip.main.adaptive_evaluation_max_age_seconds":"604800","cf_ip.main.adaptive_audit_interval":"2","cf_ip.main.adaptive_max_probe_count":"3","cf_ip.main.adaptive_expansion_batch_size":"1","cf_ip.rill.enabled":"0","cf_ip.rill.mode":"shadow"}'

source "$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
ensure_cfst() { :; }
cfip_prepare_candidate_pool() {
    printf '%s\n' '[{"ip":"1.1.1.1","family":"ipv4"},{"ip":"1.1.1.2","family":"ipv4"},{"ip":"1.1.1.3","family":"ipv4"}]' >"$1"
    printf '%s\n' '1.1.1.1' '1.1.1.2' '1.1.1.3' >"$2"
    printf '%s\n' '[]' >"$3"
}
run_cfst() { printf '%s\n' '[{"ip":"1.1.1.1","family":"ipv4","cfstRank":1},{"ip":"1.1.1.2","family":"ipv4","cfstRank":2},{"ip":"1.1.1.3","family":"ipv4","cfstRank":3}]' >"$CFIP_CANDIDATES_FILE"; }
cfip_rill_probe_priority() { cp "$1" "$2"; }
probe_fixture() { jq 'map(. + {eligible:true,lossRate:0,downloadMBps:20,probes:[{errorClass:"none"}],probeSummary:{probeCount:1,successCount:1,totalMs:40,ttfbMs:20}})' "$1" >"$2"; }
eval "$(declare -f load_config | sed '1s/load_config/original_load_config/')"
load_config() { original_load_config "$@"; [[ "${CFIP_TEST_FORCE_HOSTS:-0}" == 1 ]] && CFIP_HOSTS_ENABLED=true || true; }
cfip_probe_candidates() { probe_fixture "$1" "$2"; }
cfip_probe_candidates_batched() { probe_fixture "$1" "$2"; }
cfip_rill_update_history() { :; }
cfip_reuse_try_current() { return 1; }
cfip_reuse_write_event() { :; }
cfip_publish_result() { touch "$TMP/lan-published"; }
write_status() { :; }
remember_history() { :; }
cfip_post_apply_probe() { local selected="$1"; jq -cn --arg ip "$(jq -r '.[0].ip' "$selected")" '{schemaVersion:2,validated:true,candidateOutcome:"success",hostOutcome:"success",censored:false,observedIp:$ip,decisionActionId:$ip,probes:[{ip:$ip,success:true,totalMs:40,ttfbMs:20}]}' >"$4"; }

run_one() { run_v2 >/dev/null; ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1; }

first="$(run_one)"
test "$(jq -r '.effectiveMode' "$first/decision.json")" = off
test "$(jq -r '.auditRun' "$first/probe-metrics.json")" = false
second="$(run_one)"
test "$(jq -r '.auditRun' "$second/probe-metrics.json")" = true
test "$(jq -r '.transactionApplied' "$second/adaptive-audit.json")" = true
test "$(jq -r '.finalSelectedCandidates[0]' "$second/adaptive-audit.json")" = 1.1.1.1
test "$(jq -r '.appliedCandidates[0]' "$second/adaptive-audit.json")" = 1.1.1.1
test "$(jq -r '.qualificationState' "$CFIP_STATUS_DIR/adaptive-measurement-state.json")" = qualified
test "$(jq -r '.measurementDurationMs | type' "$second/probe-metrics.json")" = number
test "$(jq -r '.fullCandidateCount' "$second/probe-metrics.json")" = 3
test "$(jq -r '.plannedK' "$second/probe-metrics.json")" = 2
test "$(jq -r '.actualUniqueProbeCount' "$second/probe-metrics.json")" = 3
test "$(jq -r '.expansionCount' "$second/probe-metrics.json")" = 0
test "$(jq -r '.fallbackUsed' "$second/probe-metrics.json")" = false
test "$(jq -r '.effectiveAdaptiveMode' "$second/probe-metrics.json")" = shadow
test "$(jq -r '.effectiveCandidateMode' "$second/probe-metrics.json")" = shadow

export CFIP_VALIDATE_CANDIDATE_JSON="$(printf '%s' "$CFIP_VALIDATE_CANDIDATE_JSON" | sed 's/"cf_ip.main.adaptive_measurement_mode":"shadow"/"cf_ip.main.adaptive_measurement_mode":"guarded"/')"
third="$(run_one)"
test "$(jq -r '.effectiveAdaptiveMode' "$third/probe-metrics.json")" = guarded
test "$(jq 'length' "$third/adaptive-probe-input.json")" -lt 3

jq -n '{fullAudit:true,auditComplete:true,auditCensored:false,at:2000,contextFingerprint:"",schedulerVersion:1,featureContractVersion:1,winnerRecall:0.5,topNRecall:0.5,severeMiss:0.2,eligibleInsufficiencyRate:0,probeSavings:0.3}' >"$TMP/negative.json"
CFIP_ADAPTIVE_NOW=2000 cfip_adaptive_record_audit "$TMP/negative.json"
fourth="$(run_one)"
test "$(jq -r '.effectiveAdaptiveMode' "$fourth/probe-metrics.json")" = shadow
test "$(jq 'length' "$fourth/adaptive-probe-input.json")" = 3

export CFIP_VALIDATE_CANDIDATE_JSON="$(printf '%s' "$CFIP_VALIDATE_CANDIDATE_JSON" | sed 's/"cf_ip.main.adaptive_audit_interval":"2"/"cf_ip.main.adaptive_audit_interval":"1"/')"
# The authoritative publication is the only "applied" gate left: a failed Hosts
# publication must keep the audit evidence unapplied.
cfip_hosts_publish_final() { return 1; }
if (run_v2) >/dev/null; then
    echo 'expected publication failure did not occur' >&2
    exit 1
fi
failed_run="$(ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1)"
test "$(jq -r '.transactionApplied' "$failed_run/adaptive-audit.json")" = false
test "$(jq -r '.appliedCandidates | length' "$failed_run/adaptive-audit.json")" = 0

# A durable snapshot plus a Hosts application failure is a partial success,
# not a candidate-quality failure: LAN publishing still runs and Adaptive keeps
# the accepted decision while recording the failed Hosts state separately.
rm -f "$TMP/lan-published"
CFIP_TEST_FORCE_HOSTS=1
cfip_hosts_publish_final() { CFIP_HOSTS_SNAPSHOT_SAVED=true; CFIP_HOSTS_APPLY_RC=1; CFIP_HOSTS_APPLY_WARNING=managed_block_edited; return 0; }
warning_output="$(run_v2)"
warning_run="$(ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1)"
jq -e '.success==true and .last_result=="warning" and .hostsSaved==true and .hostsApplied==false and .hostsApplyState=="failed" and (.warning|contains("managed_block_edited"))' <<<"$warning_output" >/dev/null
test -f "$TMP/lan-published"
test "$(jq -r '.transactionApplied' "$warning_run/adaptive-audit.json")" = true
test "$(jq -r '.hostsApplyState' "$warning_run/adaptive-audit.json")" = failed
jq -e '.success==false and .hostsApplyState=="failed" and .snapshotSaved==true' "$warning_run/transaction.json" >/dev/null

# LAN publication is independently best-effort after a verified full run: its
# failure must not erase the durable snapshot or turn a Hosts application
# success into a candidate-quality failure.
rm -f "$TMP/lan-published"
cfip_hosts_publish_final() { CFIP_HOSTS_SNAPSHOT_SAVED=true; CFIP_HOSTS_APPLY_RC=0; CFIP_HOSTS_APPLY_WARNING=""; return 0; }
cfip_publish_result() { return 1; }
lan_warning_output="$(run_v2)"
jq -e '.success==true and .last_result=="warning" and .hostsSaved==true and .hostsApplied==true and (.warning|contains("LAN result publisher failed"))' <<<"$lan_warning_output" >/dev/null
cfip_publish_result() { touch "$TMP/lan-published"; }

cfip_hosts_publish_final() { CFIP_HOSTS_SNAPSHOT_SAVED=false; return 1; }
if (run_v2) >/dev/null; then
    echo 'expected snapshot persistence failure to remain a hard error' >&2
    exit 1
fi

# Known path intervention in the main probe stops before history learning and
# result publication; it must not be recorded as candidate quality evidence.
rm -f "$TMP/history-updated" "$TMP/hosts-published"
CFIP_TEST_FORCE_HOSTS=0
cfip_rill_update_history() { touch "$TMP/history-updated"; }
cfip_hosts_publish_final() { touch "$TMP/hosts-published"; return 0; }
blocked_probe='[{"ip":"1.1.1.1","family":"ipv4","eligible":false,"success":false,"errorClass":"measurement_path_intervention","pathInterventionSuspected":true,"probes":[{"success":false,"errorClass":"measurement_path_intervention","pathInterventionSuspected":true}]}]'
cfip_probe_candidates() { jq -n --argjson rows "$blocked_probe" '$rows' >"$2"; }
cfip_probe_candidates_batched() { jq -n --argjson rows "$blocked_probe" '$rows' >"$2"; }
if (run_v2) >/dev/null 2>&1; then
    echo 'expected measurement path intervention to fail the run' >&2
    exit 1
fi
test ! -e "$TMP/history-updated"
test ! -e "$TMP/hosts-published"

# R3: normal candidate probing and ranking succeed, but the authoritative final
# recheck reports intervention. No late history, Adaptive qualification or
# publication may survive from this polluted run.
cfip_probe_candidates() { probe_fixture "$1" "$2"; }
cfip_probe_candidates_batched() { probe_fixture "$1" "$2"; }
rm -f "$TMP/history-updated" "$TMP/hosts-published" "$TMP/lan-published"
evidence_before="$(jq 'length' "$CFIP_STATUS_DIR/adaptive-measurement-evidence.json" 2>/dev/null || printf 0)"
cfip_post_apply_probe() {
    jq -cn '{schemaVersion:2,validated:false,candidateOutcome:"unknown",hostOutcome:"unknown",censored:true,reason:"measurement_path_intervention",probes:[{success:false,errorClass:"measurement_path_intervention",pathInterventionSuspected:true}]}' >"$4"
}
if (run_v2) >/dev/null 2>&1; then
    echo 'expected final-recheck intervention to fail the run' >&2
    exit 1
fi
test ! -e "$TMP/history-updated"
test ! -e "$TMP/hosts-published"
test ! -e "$TMP/lan-published"
evidence_after="$(jq 'length' "$CFIP_STATUS_DIR/adaptive-measurement-evidence.json" 2>/dev/null || printf 0)"
test "$evidence_after" = "$evidence_before"
final_blocked_run="$(ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1)"
jq -e '.auditCensored==true and .auditComplete==false and .transactionApplied==false' "$final_blocked_run/adaptive-audit.json" >/dev/null
cfip_post_apply_probe() { local selected="$1"; jq -cn --arg ip "$(jq -r '.[0].ip' "$selected")" '{schemaVersion:2,validated:true,candidateOutcome:"success",hostOutcome:"success",censored:false,observedIp:$ip,decisionActionId:$ip,probes:[{ip:$ip,success:true,totalMs:40,ttfbMs:20}]}' >"$4"; }

# R1: Reuse intervention is terminal for this run; a later healthy candidate
# probe must not fall through to CFST/FULL_OPTIMIZE or publish anything.
CFIP_REUSE_ENABLED=true
cfip_reuse_hard_gate_reason() { return 1; }
cfip_reuse_try_current() {
    CFIP_REUSE_FALLBACK_REASON=measurement_path_intervention
    CFIP_MEASUREMENT_PATH_BLOCKED=true
    return 1
}
cfip_reuse_record_decision() { :; }
cfip_rill_process_pending_feedback() { :; }
ensure_cfst() { touch "$TMP/cfst-started"; return 0; }
rm -f "$TMP/cfst-started" "$TMP/history-updated" "$TMP/hosts-published" "$TMP/lan-published"
if (run_v2) >/dev/null 2>&1; then
    echo 'expected Reuse intervention to stop the run' >&2
    exit 1
fi
test ! -e "$TMP/cfst-started"
test ! -e "$TMP/history-updated"
test ! -e "$TMP/hosts-published"
test ! -e "$TMP/lan-published"
jq -e '.reason=="measurement_path_intervention" and .snapshotSaved==false' "$(ls -td "$CFIP_RUNTIME_DIR"/run-* | head -n1)/transaction.json" >/dev/null

echo 'run_v2 Adaptive lifecycle covered Shadow, audit, Guarded subset, fallback downgrade, applied/unapplied evidence, partial Hosts success, independent LAN failure, hard snapshot failure, final-recheck and Reuse path quarantine'
