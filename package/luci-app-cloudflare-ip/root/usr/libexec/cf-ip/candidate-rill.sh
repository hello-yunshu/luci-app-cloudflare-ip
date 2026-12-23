#!/usr/bin/env bash
# shellcheck shell=bash

# Cloudflare owns this mapping layer. The generic Runtime remains an external,
# product-neutral dependency and never receives shell, UCI or service access.
CFIP_RILL_SCHEMA_FILE="${CFIP_RILL_SCHEMA_FILE:-/usr/share/cf-ip/candidate-rill-feature-schema-v2.json}"
CFIP_RILL_SCHEMA_VERSION=2
CFIP_RILL_MODEL_GENERATION=2
CFIP_RILL_CANDIDATE_PARTITION_KEY="${CFIP_RILL_CANDIDATE_PARTITION_KEY:-candidate}"
CFIP_RILL_PARTITION_KEY="$CFIP_RILL_CANDIDATE_PARTITION_KEY"
CFIP_RILL_BASE_DIR="${CFIP_STATUS_DIR:-}"
if [[ -z "$CFIP_RILL_BASE_DIR" ]]; then
    CFIP_RILL_BASE_DIR="${CFIP_RILL_STATE:-/etc/cf_ip}"
    [[ "$CFIP_RILL_BASE_DIR" == */* ]] && CFIP_RILL_BASE_DIR="${CFIP_RILL_BASE_DIR%/*}" || CFIP_RILL_BASE_DIR="/etc/cf_ip"
fi
CFIP_RILL_HISTORY_FILE="${CFIP_RILL_HISTORY_FILE:-$CFIP_RILL_BASE_DIR/candidate-history.json}"
CFIP_RILL_PENDING_FILE="${CFIP_RILL_PENDING_FILE:-$CFIP_RILL_BASE_DIR/rill-pending-feedback.json}"
CFIP_RILL_DEAD_LETTER_FILE="${CFIP_RILL_DEAD_LETTER_FILE:-$CFIP_RILL_BASE_DIR/rill-feedback-dead-letter.json}"
CFIP_RILL_QUALIFICATION_FILE="${CFIP_RILL_QUALIFICATION_FILE:-$CFIP_RILL_BASE_DIR/rill-qualification.json}"
CFIP_RILL_STATE_META_FILE="${CFIP_RILL_STATE_META_FILE:-$CFIP_RILL_BASE_DIR/rill-state-meta.json}"
CFIP_RILL_PREFIX_HISTORY_FILE="${CFIP_RILL_PREFIX_HISTORY_FILE:-$CFIP_RILL_BASE_DIR/prefix-history.json}"
CFIP_RILL_COLO_HISTORY_FILE="${CFIP_RILL_COLO_HISTORY_FILE:-$CFIP_RILL_BASE_DIR/colo-history.json}"
CFIP_RILL_DELAYED_FEEDBACK_EXPIRY_SECONDS="${CFIP_RILL_DELAYED_FEEDBACK_EXPIRY_SECONDS:-86400}"
CFIP_RILL_CONTEXT_SCHEMA_VERSION=2
CFIP_RILL_EVIDENCE_FILE="${CFIP_RILL_EVIDENCE_FILE:-$CFIP_RILL_BASE_DIR/rill-evidence.json}"
CFIP_RILL_EVIDENCE_LIMIT="${CFIP_RILL_EVIDENCE_LIMIT:-64}"
CFIP_RILL_EVIDENCE_MAX_BYTES="${CFIP_RILL_EVIDENCE_MAX_BYTES:-262144}"
CFIP_RILL_HOLDOUT_INTERVAL="${CFIP_RILL_HOLDOUT_INTERVAL:-5}"
CFIP_RILL_HOLDOUT_STATE_FILE="${CFIP_RILL_HOLDOUT_STATE_FILE:-$CFIP_RILL_BASE_DIR/rill-holdout-cadence.json}"
CFIP_RILL_REWARD_TIE_EPSILON="${CFIP_RILL_REWARD_TIE_EPSILON:-0.02}"
CFIP_RILL_EVALUATION_MAX_AGE_SECONDS="${CFIP_RILL_EVALUATION_MAX_AGE_SECONDS:-86400}"
CFIP_RILL_READONLY="${CFIP_RILL_READONLY:-false}"

# Run the Rill runtime with its stderr captured to a bounded temp file.
#
# These calls used to end in `2>>"$CFIP_LOG_FILE"`, which appended whatever the
# runtime (or a `bash -x` debug run of our own functions) wrote to stderr
# straight into the app log, without a timestamp or level. One traced run put
# 1,164 lines of `+ local limit=2 ...` into /tmp/cf_ip/cf-ip-auto.log and hid
# the real run history. Capture instead, report one summarized line per distinct
# failure, and stay quiet while the same failure repeats.
cfip_rill_run_captured() {
    local stdout_file="$1" stderr_file="$2" label="$3" rc=0 summary
    shift 3
    "$@" >"$stdout_file" 2>"$stderr_file" || rc=$?
    if ((rc != 0)); then
        summary="$(cfip_stderr_summary "$stderr_file")"
        cfip_log_once rill_runtime "rc:${rc}:${summary}" \
            "Rill runtime ${label} failed (rc=${rc})${summary:+: ${summary}}"
    else
        cfip_log_reset rill_runtime
    fi
    return "$rc"
}

cfip_rill_now_seconds() {
    if [[ "${CFIP_RILL_FAKE_NOW:-}" =~ ^[0-9]+$ ]]; then
        printf '%s' "$CFIP_RILL_FAKE_NOW"
    else
        date +%s
    fi
}

cfip_rill_schema_hash() {
    [[ -s "$CFIP_RILL_SCHEMA_FILE" ]] || return 1
    sha256sum "$CFIP_RILL_SCHEMA_FILE" | awk '{print $1}'
}

cfip_rill_state_generation() {
    [[ -f "$CFIP_RILL_STATE" ]] || { printf '0'; return 0; }
    jq -r --arg name "cloudflare-ip" --arg partition "$CFIP_RILL_PARTITION_KEY" \
      '([.partitions[]? | select(.clientIdentityName==$name and .partitionKey==$partition)][0].handlerSnapshot.stateGeneration // 0)' \
      "$CFIP_RILL_STATE" 2>/dev/null || printf '0'
}

cfip_rill_existing_lineage_id() {
    local meta='{}' lineage
    [[ -s "$CFIP_RILL_STATE_META_FILE" ]] && meta="$(jq -c 'if type=="object" then . else {} end' "$CFIP_RILL_STATE_META_FILE" 2>/dev/null || printf '{}')"
    lineage="$(jq -r '.lineageId // empty' <<<"$meta")"
    [[ "$lineage" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s' "$lineage"
}

cfip_rill_lineage_id() {
    local meta='{}' lineage
    lineage="$(cfip_rill_existing_lineage_id 2>/dev/null || true)"
    [[ -n "$lineage" ]] && { printf '%s' "$lineage"; return 0; }
    [[ -s "$CFIP_RILL_STATE_META_FILE" ]] && meta="$(jq -c 'if type=="object" then . else {} end' "$CFIP_RILL_STATE_META_FILE" 2>/dev/null || printf '{}')"
    lineage="$(printf '%s:%s:%s' "${CFIP_RILL_STATE:-}" "$(date +%s%N 2>/dev/null || date +%s)" "${RANDOM:-0}" | sha256sum | awk '{print $1}')"
    jq --arg lineage "$lineage" '. + {lineageId:$lineage}' <<<"$meta" | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE" || return 1
    printf '%s' "$lineage"
}

cfip_rill_reset_holdout_cadence() {
    local fingerprint="${1:-}" lineage="${2:-}"
    [[ -n "$fingerprint" ]] || fingerprint="$(cfip_rill_context_fingerprint 2>/dev/null || printf '')"
    [[ -n "$lineage" ]] || lineage="$(cfip_rill_lineage_id 2>/dev/null || printf '')"
    jq -cn --arg fp "$fingerprint" --arg lineage "$lineage" \
      '{schemaVersion:1,contextFingerprint:$fp,stateLineage:$lineage,assistedDisagreementCount:0,lastDecisionId:null,updatedAt:(now|floor)}' \
      | cfip_atomic_write "$CFIP_RILL_HOLDOUT_STATE_FILE"
}

cfip_rill_rotate_lineage() {
    local reason="${1:-reset}" lineage meta='{}'
    lineage="$(printf '%s:%s:%s' "${CFIP_RILL_STATE:-}" "$(date +%s%N 2>/dev/null || date +%s)" "${RANDOM:-0}" | sha256sum | awk '{print $1}')"
    [[ -s "$CFIP_RILL_STATE_META_FILE" ]] && meta="$(jq -c 'if type=="object" then . else {} end' "$CFIP_RILL_STATE_META_FILE" 2>/dev/null || printf '{}')"
    jq --arg reason "$reason" --arg lineage "$lineage" --argjson schema "$CFIP_RILL_SCHEMA_VERSION" \
      '. + {resetRequired:false,resetReason:$reason,lineageId:$lineage,featureSchemaVersion:$schema,at:(now|floor)}' <<<"$meta" \
      | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE"
}

cfip_rill_context_json() {
    local domains="${CFIP_TARGET_DOMAINS:-}" protocol="${CFIP_SPEEDTEST_PROTOCOL:-tcp}" ip_type="${CFIP_IP_TYPE:-ipv4}" colo="${CFIP_SPEEDTEST_CFCOLO:-}" trim_filter bypass=true
    trim_filter="$(cfip_jq_trim_filter)" || return 1
    [[ "${CFIP_BYPASS_PROXY:-1}" != 0 ]] || bypass=false
    jq -cnS --arg domains "$domains" --arg protocol "$protocol" --arg ipType "$ip_type" --arg colo "$colo" --argjson bypass "$bypass" \
      --arg validationMode "${CFIP_VALIDATION_MODE:-legacy}" --arg targetsFingerprint "${CFIP_VALIDATION_TARGETS_FINGERPRINT:-}" --arg dnsResolver "${CFIP_DNS_RESOLVER:-}" \
      "$trim_filter"'{normalizedTargetDomains:($domains|split(",")|map(cfip_trim|ascii_downcase)|map(select(length>0))|unique|sort),speedtestProtocol:($protocol|ascii_downcase),ipType:($ipType|ascii_downcase),cfColoRestriction:($colo|cfip_trim|ascii_downcase),bypassProxyEnabled:$bypass} + (if $validationMode == "generic" then {validationMode:$validationMode,validationTargetsFingerprint:$targetsFingerprint,dnsResolver:$dnsResolver} else {} end)'
}

# Execution comparability is separate from the model/workload context. The
# fingerprint identifies the rules/routes, while mode/uid/gid identify how the
# socket was executed. `targetIp` keeps an item-scoped observation from being
# compared under the main candidate pool's identity.
cfip_rill_measurement_context_json() {
    local target_ip="${1:-}" ips='[]' bypass=true proven=false authority=false
    [[ "${CFIP_BYPASS_PROXY:-1}" != 0 ]] || bypass=false
    [[ "${CFIP_DP_PROVEN:-false}" != true ]] || proven=true
    if declare -F cfip_dp_capture >/dev/null 2>&1 && declare -F cfip_dp_check >/dev/null 2>&1; then authority=true; fi
    if [[ -n "$target_ip" ]]; then ips="$(jq -cn --arg ip "$target_ip" '[$ip]')"; fi
    jq -cnS --argjson bypass "$bypass" --argjson proven "$proven" --argjson authority "$authority" --arg guard "${CFIP_PROBE_GUARD:-}" \
      --arg mode "${CFIP_DP_MODE:-}" --arg uid "${CFIP_DP_UID:-}" --arg gid "${CFIP_DP_GID:-}" \
      --arg mark "${CFIP_DP_MARK:-}" --arg mask "${CFIP_DP_MASK:-}" \
      --arg fp "${CFIP_MEASUREMENT_PATH_FINGERPRINT:-${CFIP_DP_FINGERPRINT:-}}" --argjson ips "$ips" \
      '{bypassEnabled:$bypass,authorityAvailable:$authority,trustedDirect:($bypass and $proven),measurementClass:(if $bypass then "authoritative-direct" else "ordinary-unverified" end),probeGuard:(if $guard=="" then null else $guard end),mode:(if $mode=="" then null else $mode end),uid:(if $uid=="" then null else $uid end),gid:(if $gid=="" then null else $gid end),mark:(if $mark=="" then null else $mark end),mask:(if $mask=="" then null else $mask end),pathFingerprint:(if $fp=="" then null else $fp end),targetIps:$ips}'
}

cfip_rill_measurement_contexts_comparable() {
    local stored="$1" current="$2"
    jq -en --argjson a "$stored" --argjson b "$current" '
      def execution: {bypassEnabled,probeGuard,mode,uid,gid,mark,mask,pathFingerprint};
      ($a|type)=="object" and ($b|type)=="object" and
      ($a.bypassEnabled|type)=="boolean" and $a.bypassEnabled==$b.bypassEnabled and
      (if $a.bypassEnabled then
        ($a.authorityAvailable != true or (
          $a.trustedDirect==true and $b.trustedDirect==true and
          ($a.pathFingerprint|type)=="string" and ($a.pathFingerprint|length)>0 and
          $a.pathFingerprint==$b.pathFingerprint))
       else true end) and
      ($a|execution)==($b|execution)' >/dev/null 2>&1
}

# Resolve and export one observation target. Callers run in a subshell, so the
# main run's candidate scope, fingerprint and uid/gid cannot be overwritten.
cfip_rill_prepare_target_path() {
    local ip="$1" family="$2" scope
    [[ "${CFIP_BYPASS_PROXY:-1}" != 0 ]] || return 0
    if ! declare -F cfip_dp_capture >/dev/null 2>&1; then
        [[ "${CFIP_RILL_REQUIRE_DP:-false}" == true ]] || return 0
        return 10
    fi
    cfip_is_ipv4 "$ip" || cfip_is_ipv6 "$ip" || return 10
    [[ "$family" == ipv4 || "$family" == ipv6 ]] || family="$(cfip_ip_family "$ip" 2>/dev/null || true)"
    [[ "$family" == ipv4 || "$family" == ipv6 ]] || return 10
    scope="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-target-scope.XXXXXX")" || return 10
    printf '%s\n' "$(jq -cn --arg ip "$ip" --arg family "$family" '[{ip:$ip,family:$family}]')" >"$scope"
    CFIP_RILL_TARGET_SCOPE_FILE="$scope"
    trap 'rm -f "${CFIP_RILL_TARGET_SCOPE_FILE:-}"' EXIT
    unset CFIP_MEASUREMENT_CANDIDATE_IPS CFIP_MEASUREMENT_CANDIDATES
    CFIP_MEASUREMENT_CANDIDATES_FILE="$scope"
    CFIP_IP_TYPE="$family"
    # Item-scoped resolution must not overwrite the main run's status snapshot.
    CFIP_DP_NO_WRITE=1
    cfip_dp_capture authoritative || return 10
    local path_fp="${CFIP_MEASUREMENT_PATH_FINGERPRINT:-${CFIP_DP_FINGERPRINT:-}}"
    [[ "${CFIP_DP_PROVEN:-false}" == true && -n "$path_fp" ]] || return 10
    CFIP_MEASUREMENT_PATH_FINGERPRINT="$path_fp"
    return 0
}

cfip_rill_recheck_target_path() {
    local rc=0
    CFIP_RILL_PATH_CHECK_RC=0
    [[ "${CFIP_BYPASS_PROXY:-1}" != 0 ]] || return 0
    if ! declare -F cfip_dp_check >/dev/null 2>&1; then
        [[ "${CFIP_RILL_REQUIRE_DP:-false}" == true ]] || return 0
        CFIP_RILL_PATH_CHECK_RC=1; return 1
    fi
    cfip_dp_check || rc=$?
    if ((rc != 0)) || [[ "${CFIP_DP_PROVEN:-false}" != true ]]; then
        ((rc != 0)) || rc=1
        CFIP_RILL_PATH_CHECK_RC="$rc"
        return 1
    fi
    return 0
}

cfip_rill_censor_observation() {
    local output="$1" reason="$2" kind="${3:-shadow}"
    jq -cn --arg reason "$reason" --arg kind "$kind" '{
      schemaVersion:2,performed:false,feedbackEligible:false,observationUnavailable:true,
      censored:true,reason:$reason,candidateOutcome:"unknown",hostOutcome:"unknown",
      comparison:"unavailable",holdoutFailure:false,evaluationSource:null,
      observationKind:$kind,reward:null,rewardDelta:null
    }' | cfip_atomic_write "$output"
}

cfip_rill_probe_record_valid() {
    local record="$1"
    jq -e 'type=="object" and (.success|type)=="boolean" and
      ((.errorClass // "none")|type)=="string"' <<<"$record" >/dev/null 2>&1
}

# One measurement-evidence rule shared by every safety gate that decides
# whether a candidate may be reordered by Rill/adaptive logic.
#
# Missing, null, non-numeric, non-finite, negative and clearly out-of-range
# values are "insufficient evidence", never a zero default. The previous filter
# used `(.probeSummary.ttfbMs // 0)`, so an unmeasured candidate looked like the
# fastest possible one and was reported as a high-confidence safe candidate.
cfip_rill_evidence_jq_defs() {
    cat <<'JQ'
def rill_num: (type=="number") and isfinite;
def rill_range($v;$lo;$hi): (($v|rill_num) and ($v >= $lo) and ($v <= $hi));
def rill_evidence_reason($h):
  if .eligible != true then "not_eligible"
  elif ((.probeSummary|type) != "object") then "probe_summary_missing"
  elif ((.probeSummary.totalMs|rill_range(.;0;5000))|not) then "total_ms_invalid"
  elif ((.probeSummary.ttfbMs|rill_range(.;0;3000))|not) then "ttfb_ms_invalid"
  elif ((.probeSummary.connectMs|rill_range(.;0;30000))|not) then "connect_ms_invalid"
  elif ((.probeSummary.tlsMs|rill_range(.;0;30000))|not) then "tls_ms_invalid"
  elif (((.lossRate|rill_range(.;0;0.25)) or (.probeSummary.lossRate|rill_range(.;0;0.25)))|not) then "loss_rate_invalid"
  elif ((.downloadMBps|rill_range(.;0;100000))|not) then "throughput_invalid"
  elif ((($h.consecutiveFailures // 0)|rill_num)|not) then "history_invalid"
  elif (($h.consecutiveFailures // 0) >= 3) then "consecutive_failures"
  else null end;
JQ
}

# Return the leading Native candidates that carry complete, valid measurement
# evidence. The list is the *only* action scope Assisted mode may ask the
# Runtime to decide over, so a safe filter can never silently replace the
# Runtime's choice after the fact.
cfip_rill_safe_candidates_json() {
    local native="$1" top_k="${2:-${CFIP_RILL_SAFE_TOP_K:-3}}" history="${3:-}" filter
    [[ -s "$native" ]] || { printf '[]\n'; return 1; }
    [[ "$top_k" =~ ^[1-9][0-9]*$ ]] || top_k=3
    [[ -n "$history" ]] || history="$(cfip_rill_history_json)"
    filter="$(cfip_rill_evidence_jq_defs)" || return 1
    jq --argjson k "$top_k" --slurpfile _h <(printf '%s' "$history") "$filter"'
      ($_h[0] // {}) as $history |
      .[0:$k] | map(. as $c | ($history[($c.ip|tostring)] // {}) as $h |
        . + {evidenceReason:(rill_evidence_reason($h))}) |
      map(select(.evidenceReason == null))
    ' "$native"
}

cfip_rill_context_fingerprint() {
    local context
    context="$(cfip_rill_context_json)" || return 1
    [[ -n "$context" ]] || return 1
    printf '%s' "$context" | sha256sum | awk '{print $1}'
}

# True only when a stored pre-v2 context provably describes the same
# measurement path as the current one. The legacy file has no bypass field, so
# the only safe assumption is the 3.0.0-r2 default (bypass enabled). Any other
# difference means the measurements are not comparable and the normal
# quarantine path must run.
cfip_rill_context_legacy_equivalent() {
    local meta="$1" context="$2"
    jq -en --argjson meta "$meta" --argjson current "$context" '
      def rill_bypass_default: if . == null then true else . end;
      (($meta.contextSchemaVersion // 0) < 2)
      and (($meta.contextSummary.bypassProxyEnabled // null) == null)
      and ((($meta.contextSummary // {}) | del(.bypassProxyEnabled)) == ($current | del(.bypassProxyEnabled)))
      and ((($meta.contextSummary.bypassProxyEnabled | rill_bypass_default)) == (($current.bypassProxyEnabled | rill_bypass_default)))
      and (($meta.contextSummary // {}) | length) > 0
    ' >/dev/null 2>&1
}

# Downgrade the stored qualification so it cannot be inherited before Shadow
# re-verification. This is the first write of the migration transaction, so an
# interrupted upgrade can only leave "not migrated" or "fully migrated".
#
# Idempotent and baseline-preserving: when the downgrade already committed (the
# restart after a crash between the two writes), the original revalidation
# baseline is kept instead of restarting the re-verification clock.
cfip_rill_downgrade_qualification_for_migration() {
    local fingerprint="$1" previous="$2" at="$3" qualification state
    qualification="$(cfip_rill_qualification_json)" || return 1
    if jq -e '.qualificationRevalidationRequired==true and (.revalidationBaselineAt|type)=="number"' <<<"$qualification" >/dev/null 2>&1; then
        return 0
    fi
    state="$(jq -r '.state // "cold"' <<<"$qualification")"
    case "$state" in
        reset-required) ;;
        *) state=shadow ;;
    esac
    jq --argjson at "$at" --arg fp "$fingerprint" --arg previous "$previous" --arg state "$state" \
      '. + {state:$state,qualificationRevalidationRequired:true,revalidationBaselineAt:$at,revalidationCompletedAt:null,contextMigratedAt:$at,contextMigration:{fromFingerprint:$previous,toFingerprint:$fp,reason:"bypass_field_added",at:$at,reverification:"shadow"}}' <<<"$qualification" \
      | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE" || return 1
    return 0
}

# Layer-preserving migration: models, training/evaluation history, evidence and
# pending feedback stay on disk under a retained-history marker. Only the
# qualification is downgraded and must be re-earned in Shadow mode.
#
# Write order is part of the contract: the qualification is downgraded *first*
# and the new fingerprint is committed second. A crash between the two leaves
# the old fingerprint, so the next run simply migrates again (the downgrade is
# idempotent). The opposite order let a crash leave a v2 fingerprint with an
# untouched Assisted/Guarded qualification, which the guard then accepted.
cfip_rill_migrate_context_v2() {
    local meta="$1" fingerprint="$2" context="$3" stored="$4" at
    at="$(cfip_rill_now_seconds)"
    cfip_rill_downgrade_qualification_for_migration "$fingerprint" "$stored" "$at" || return 1
    jq --arg fp "$fingerprint" --arg previous "$stored" --argjson context "$context" --argjson schema "$CFIP_RILL_CONTEXT_SCHEMA_VERSION" --argjson at "$at" \
      '. + {contextSchemaVersion:$schema,contextFingerprint:$fp,currentContextFingerprint:$fp,contextSummary:$context,previousContextFingerprint:$previous,contextChanged:false,contextChangeScope:null,contextTransitionPending:false,contextMigrated:true,contextMigratedAt:$at,
            contextMigration:{fromSchema:(.contextSchemaVersion//1),toSchema:$schema,reason:"bypass_field_added",fromFingerprint:$previous,toFingerprint:$fp,at:$at,retained:["model","state","training_window","evaluation_window","history","prefix_history","colo_history","evidence","pending_feedback"],invalidated:["assisted_qualification","guarded_qualification"],reverification:"shadow",recoveryCondition:"accepted_samples_and_comparable_evaluations_after_baseline"}}' <<<"$meta" | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE" || return 1
    cfip_rill_reset_holdout_cadence "$fingerprint" "" >/dev/null 2>&1 || true
    cfip_log "Rill context migrated to schema $CFIP_RILL_CONTEXT_SCHEMA_VERSION: history retained, qualification requires Shadow re-verification"
    return 0
}

cfip_rill_context_guard() {
    local context fingerprint meta stored stamp file quarantine pending at lineage scope
    local -a files=()
    context="$(cfip_rill_context_json)" || return 1
    fingerprint="$(printf '%s' "$context" | sha256sum | awk '{print $1}')"
    meta='{}'
    [[ -s "$CFIP_RILL_STATE_META_FILE" ]] && meta="$(jq -c 'if type=="object" then . else {} end' "$CFIP_RILL_STATE_META_FILE" 2>/dev/null || printf '{}')"
    stored="$(jq -r '.contextFingerprint // empty' <<<"$meta")"
    mkdir -p "$CFIP_RILL_BASE_DIR"
    if [[ -z "$stored" ]]; then
        jq --arg fp "$fingerprint" --argjson context "$context" --argjson schema "$CFIP_RILL_CONTEXT_SCHEMA_VERSION" \
          '. + {contextSchemaVersion:$schema,contextFingerprint:$fp,currentContextFingerprint:$fp,contextSummary:$context,contextChanged:false,contextChangeScope:null,contextTransitionPending:false}' <<<"$meta" | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE" || return 1
        lineage="$(cfip_rill_lineage_id)" || return 1
        cfip_rill_reset_holdout_cadence "$fingerprint" "$lineage"
        return $?
    fi
    if [[ "$stored" == "$fingerprint" ]]; then
        # The v2 fingerprint proves the meta write committed. The qualification
        # downgrade is written before it, so a matching fingerprint with an
        # untouched Assisted/Guarded qualification can only come from an
        # interrupted upgrade that used the old write order (or a hand-edited
        # file). Repair it here instead of accepting an unverified model.
        if jq -e '.contextMigrated==true' <<<"$meta" >/dev/null 2>&1; then
            local repair_state repair_q
            repair_q="$(cfip_rill_qualification_json)" || return 1
            # A completed re-verification is final: it must not be downgraded
            # again on the next guard run (that loop kept Assisted off forever).
            if jq -e '(.qualificationRevalidationRequired!=true) and ((.revalidationCompletedAt|type)!="number")' <<<"$repair_q" >/dev/null 2>&1; then
                repair_state="$(jq -r '.state // "cold"' <<<"$repair_q")"
                case "$repair_state" in
                    guarded-assisted|shadow-qualified)
                        cfip_rill_downgrade_qualification_for_migration "$fingerprint" \
                            "$(jq -r '.previousContextFingerprint // empty' <<<"$meta")" \
                            "$(cfip_rill_now_seconds)" || return 1
                        cfip_log "Rill migration completed: the stored qualification was downgraded for Shadow re-verification"
                        ;;
                esac
            fi
        fi
        jq --arg fp "$fingerprint" '. + {currentContextFingerprint:$fp,contextTransitionPending:false}' <<<"$meta" | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE"
        return $?
    fi
    # Fingerprint schema v2 added bypassProxyEnabled. A 3.0.0-r2 device has no
    # such field, so the hash changes without any real measurement change. When
    # every other dimension is identical and the effective bypass value matches
    # the historical default, migrate in place: keep the model, history and
    # evidence as history, but require Shadow re-authentication instead of
    # inheriting an Assisted/Guarded qualification.
    if cfip_rill_context_legacy_equivalent "$meta" "$context"; then
        cfip_rill_migrate_context_v2 "$meta" "$fingerprint" "$context" "$stored"
        return $?
    fi
    stamp="$(date +%Y%m%d%H%M%S)"
    # Not every context dimension invalidates every prior. Quarantining the
    # per-IP/prefix/colo histories on a plain domain change threw away dozens of
    # days of "is this IP actually fast" evidence that is domain independent, so
    # the learner restarted from zero for a workload the priors still describe.
    scope="$(jq -rn --argjson previous "$(jq -c '.contextSummary // {}' <<<"$meta")" --argjson current "$context" '
      def rill_bypass_default: if . == null then true else . end;
      if (($previous.bypassProxyEnabled | rill_bypass_default) != ($current.bypassProxyEnabled | rill_bypass_default)) then "measurement_path"
      elif ($previous.ipType // "") != ($current.ipType // "") then "ip_type"
      elif ($previous.speedtestProtocol // "") != ($current.speedtestProtocol // "") then "protocol"
      elif ($previous.cfColoRestriction // "") != ($current.cfColoRestriction // "") then "colo"
      else "domains" end')"
    files=()
    case "$scope" in
        # Address family or measurement-path changes: nothing measured on the
        # other family / through a different proxy path is comparable.
        ip_type|measurement_path)
            files=("$CFIP_RILL_STATE" "$CFIP_RILL_QUALIFICATION_FILE" "$CFIP_RILL_HISTORY_FILE" "$CFIP_RILL_PREFIX_HISTORY_FILE" "$CFIP_RILL_COLO_HISTORY_FILE" "$CFIP_RILL_EVIDENCE_FILE") ;;
        # tcp handshake and http total measure different things, so per-IP
        # latency priors are stale; prefix and colo quality still describe the
        # same endpoints and stay useful.
        protocol)
            files=("$CFIP_RILL_STATE" "$CFIP_RILL_QUALIFICATION_FILE" "$CFIP_RILL_HISTORY_FILE" "$CFIP_RILL_EVIDENCE_FILE") ;;
        # Domain or colo filter changes: the model and its evidence are workload
        # specific, the endpoint priors are not.
        *)
            files=("$CFIP_RILL_STATE" "$CFIP_RILL_QUALIFICATION_FILE" "$CFIP_RILL_EVIDENCE_FILE") ;;
    esac
    for file in "${files[@]}"; do
        [[ -n "$file" && -e "$file" ]] || continue
        quarantine="$(cfip_unique_path "${file}.quarantine.context.${stamp}")"
        mv "$file" "$quarantine" || return 1
    done
    if [[ -s "$CFIP_RILL_PENDING_FILE" ]] && jq -e 'type=="array"' "$CFIP_RILL_PENDING_FILE" >/dev/null 2>&1; then
        pending="$(jq --argjson at "$(date +%s)" 'map(. + {dueAt:0,rejectedReason:"context_changed",rejectedAt:$at})' "$CFIP_RILL_PENDING_FILE")"
        printf '%s\n' "$pending" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE" array || return 1
    fi
    cfip_rill_rotate_lineage context_changed || return 1
    lineage="$(cfip_rill_lineage_id)" || return 1
    cfip_rill_reset_holdout_cadence "$fingerprint" "$lineage" || return 1
    meta="$(cat "$CFIP_RILL_STATE_META_FILE" 2>/dev/null || printf '{}')"
    at="$(date +%s)"
    jq --arg fp "$fingerprint" --arg previous "$stored" --arg scope "$scope" --argjson context "$context" --argjson schema "$CFIP_RILL_CONTEXT_SCHEMA_VERSION" --argjson at "$at" \
      '. + {contextSchemaVersion:$schema,contextFingerprint:$fp,currentContextFingerprint:$fp,contextSummary:$context,previousContextFingerprint:$previous,contextChanged:true,contextChangedAt:$at,contextChangeScope:$scope,contextTransitionPending:false,resetRequired:false,resetReason:"context_changed",contextMigrated:false,contextMigratedAt:null,contextMigration:null}' <<<"$meta" | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE"
}

cfip_rill_prepare_state() {
    [[ -z "${CFIP_RILL_STATE:-}" ]] && return 0
    cfip_rill_context_guard || return 1
    cfip_rill_normalize_legacy_statistics || true
    mkdir -p "${CFIP_RILL_STATE%/*}"
    [[ ! -e "$CFIP_RILL_STATE" ]] && return 0
    local reason="" valid=true state_width
    jq -e --arg candidate "$CFIP_RILL_CANDIDATE_PARTITION_KEY" \
      '.formatVersion == 1 and (.partitions|type == "array") and ((.partitions|length) > 0) and all(.partitions[]?; .clientIdentityName != "cloudflare-ip" or .partitionKey == $candidate)' \
      "$CFIP_RILL_STATE" >/dev/null 2>&1 || valid=false
    if [[ "$valid" == true ]]; then
        state_width="$(jq -r --arg name cloudflare-ip --arg partition "$CFIP_RILL_PARTITION_KEY" \
          '([.partitions[]? | select(.clientIdentityName==$name and .partitionKey==$partition)][0].handlerSnapshot.state|implode|fromjson|.featureCount // 0)' \
          "$CFIP_RILL_STATE" 2>/dev/null || printf 0)"
        [[ "$state_width" == 0 || "$state_width" == 22 ]] || { valid=false; reason="feature_width_mismatch"; }
    else
        reason="invalid_or_legacy_snapshot"
    fi
    [[ "$valid" == true ]] && return 0
    [[ -n "$reason" ]] || reason="state_validation_failed"
    local stamp quarantine
    stamp="$(date +%Y%m%d%H%M%S)"
    quarantine="$(cfip_unique_path "${CFIP_RILL_STATE}.quarantine.${stamp}")"
    mv "$CFIP_RILL_STATE" "$quarantine" || return 1
    jq -cn --arg reason "$reason" --arg from "$quarantine" --argjson schema "$CFIP_RILL_SCHEMA_VERSION" \
      '{resetRequired:true,resetReason:$reason,migratedFrom:$from,quarantinedState:true,featureSchemaVersion:$schema,at:(now|floor)}' \
      | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE"
    cfip_log "Rill state quarantined: $reason ($quarantine)"
}

cfip_rill_history_json() {
    [[ -s "$CFIP_RILL_HISTORY_FILE" ]] && jq -e 'type == "object"' "$CFIP_RILL_HISTORY_FILE" >/dev/null 2>&1 && cat "$CFIP_RILL_HISTORY_FILE" || printf '{}'
}

# Status only reports the number of learned candidates. Loading and re-emitting
# the whole map is wasted work, so keep a count-only path for that caller.
cfip_rill_history_count() {
    [[ -s "$CFIP_RILL_HISTORY_FILE" ]] || { printf 0; return 0; }
    jq -r 'if type == "object" then length else 0 end' "$CFIP_RILL_HISTORY_FILE" 2>/dev/null || printf 0
}

cfip_rill_evidence_json() {
    local max_bytes="${CFIP_RILL_EVIDENCE_MAX_BYTES:-262144}" bytes=0
    [[ "$max_bytes" =~ ^[1-9][0-9]*$ ]] || max_bytes=262144
    if [[ -e "$CFIP_RILL_EVIDENCE_FILE" ]]; then bytes="$(wc -c <"$CFIP_RILL_EVIDENCE_FILE")"; else bytes=0; fi
    if [[ -s "$CFIP_RILL_EVIDENCE_FILE" ]] && ((bytes <= max_bytes)) && jq -e --argjson limit "$CFIP_RILL_EVIDENCE_LIMIT" 'type=="array" and length<=$limit' "$CFIP_RILL_EVIDENCE_FILE" >/dev/null 2>&1; then
        cat "$CFIP_RILL_EVIDENCE_FILE"
    else
        printf '[]\n'
    fi
}

cfip_rill_quarantine_evidence_if_invalid() {
    local max_bytes="${CFIP_RILL_EVIDENCE_MAX_BYTES:-262144}" bytes=0 quarantine
    [[ "$max_bytes" =~ ^[1-9][0-9]*$ ]] || max_bytes=262144
    [[ -s "$CFIP_RILL_EVIDENCE_FILE" ]] || return 0
    bytes="$(wc -c <"$CFIP_RILL_EVIDENCE_FILE")" || return 1
    ((bytes <= max_bytes)) && jq -e --argjson limit "$CFIP_RILL_EVIDENCE_LIMIT" 'type=="array" and length<=$limit' "$CFIP_RILL_EVIDENCE_FILE" >/dev/null 2>&1 && return 0
    quarantine="$(cfip_unique_path "${CFIP_RILL_EVIDENCE_FILE}.quarantine.$(date +%Y%m%d%H%M%S)")"
    mv "$CFIP_RILL_EVIDENCE_FILE" "$quarantine"
}

cfip_rill_write_evidence() {
    local input="$1" max_bytes="${CFIP_RILL_EVIDENCE_MAX_BYTES:-262144}" tmp next bytes count
    [[ "$max_bytes" =~ ^[1-9][0-9]*$ ]] || max_bytes=262144
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-evidence.XXXXXX")" || return 1
    cat "$input" >"$tmp" || { rm -f "$tmp"; return 1; }
    while :; do
        bytes="$(wc -c <"$tmp" 2>/dev/null || printf 0)"
        ((bytes <= max_bytes)) && break
        count="$(jq 'length' "$tmp" 2>/dev/null || printf 0)"
        if ((count <= 1)); then
            printf '[]\n' >"$tmp"
            break
        fi
        next="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-evidence-next.XXXXXX")" || { rm -f "$tmp"; return 1; }
        jq '.[1:]' "$tmp" >"$next" || { rm -f "$tmp" "$next"; return 1; }
        mv "$next" "$tmp"
    done
    cat "$tmp" | cfip_atomic_write "$CFIP_RILL_EVIDENCE_FILE"
    local rc=$?
    rm -f "$tmp"
    return "$rc"
}

cfip_rill_prefix_history_json() {
    [[ -s "$CFIP_RILL_PREFIX_HISTORY_FILE" ]] && jq -e 'type == "object"' "$CFIP_RILL_PREFIX_HISTORY_FILE" >/dev/null 2>&1 && cat "$CFIP_RILL_PREFIX_HISTORY_FILE" || printf '{}'
}

cfip_rill_colo_history_json() {
    [[ -s "$CFIP_RILL_COLO_HISTORY_FILE" ]] && jq -e 'type == "object" and (.entries|type=="object")' "$CFIP_RILL_COLO_HISTORY_FILE" >/dev/null 2>&1 && cat "$CFIP_RILL_COLO_HISTORY_FILE" || printf '{"schemaVersion":1,"entries":{},"unknownCount":0,"lastObserved":null}'
}

cfip_rill_update_prefix_history() {
    local observations="$1" now tmp
    [[ -s "$observations" ]] || return 0
    now="$(date +%s)"
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-prefix-history.XXXXXX")" || return 1
    cfip_rill_prefix_history_json | jq --argjson now "$now" --slurpfile rows "$observations" '
      def row: {samples:0,successes:0,failures:0,successRate:0.5,failureRate:0.5,latencySamples:[],ttfbSamples:[],lossSamples:[],throughputSamples:[],medianTotalMs:null,p95TotalMs:null,medianTtfbMs:null,lossRate:0.5,throughput:0,consecutiveFailures:0,lastSeen:0,rewardEWMA:0};
      def nums($a): ($a|map(select(type=="number" and isfinite)));
      def median($a): if ($a|length)>0 then $a|sort|.[((length-1)/2|floor)] else null end;
      def p95($a): if ($a|length)>0 then $a|sort|.[([((length*0.95)|floor),length-1]|min)] else null end;
      def ewma($old;$value): if ($value|type)!="number" then $old elif ($old|type)!="number" then $value else (0.8*$old+0.2*$value) end;
      reduce ($rows[0][]? | select((.prefixKey|type)=="string" and .prefixKey!="")) as $c (.;
        ($c.prefixKey) as $key | (.[$key] // row) as $old |
        (($c.eligible==true) and (($c.probeSummary.totalMs//null)|type=="number")) as $ok |
        ($c.probeSummary // {}) as $p |
        (($old.latencySamples + [($p.totalMs//null)|select(type=="number")])[-32:]|nums(.)) as $lat |
        (($old.ttfbSamples + [($p.ttfbMs//null)|select(type=="number")])[-32:]|nums(.)) as $ttfb |
        (($old.lossSamples + [($c.lossRate//null)|select(type=="number")])[-32:]|nums(.)) as $loss |
        (($old.throughputSamples + [($c.downloadMBps//null)|select(type=="number")])[-32:]|nums(.)) as $throughput |
        (if $ok then 0.5 else -0.5 end) as $reward |
        .[$key] = ($old + {samples:(($old.samples//0)+1),successes:(($old.successes//0)+(if $ok then 1 else 0 end)),failures:(($old.failures//0)+(if $ok then 0 else 1 end)),successRate:((($old.successes//0)+(if $ok then 1 else 0 end))/(($old.samples//0)+1)),failureRate:((($old.failures//0)+(if $ok then 0 else 1 end))/(($old.samples//0)+1)),latencySamples:$lat,ttfbSamples:$ttfb,lossSamples:$loss,throughputSamples:$throughput,medianTotalMs:median($lat),p95TotalMs:p95($lat),medianTtfbMs:median($ttfb),lossRate:(if ($loss|length)>0 then ($loss|add/length) else ($old.lossRate//0.5) end),throughput:(if ($throughput|length)>0 then ($throughput|add/length) else ($old.throughput//0) end),consecutiveFailures:(if $ok then 0 else (($old.consecutiveFailures//0)+1) end),lastSeen:$now,rewardEWMA:ewma($old.rewardEWMA;$reward)})
      ) | to_entries | sort_by(.value.lastSeen) | .[-256:] | from_entries
    ' >"$tmp" && cat "$tmp" | cfip_atomic_write "$CFIP_RILL_PREFIX_HISTORY_FILE"
    local rc=$?; rm -f "$tmp"; return "$rc"
}

cfip_rill_update_colo_history() {
    local observations="$1" now tmp trim_filter
    [[ -s "$observations" ]] || return 0
    trim_filter="$(cfip_jq_trim_filter)" || return 1
    now="$(date +%s)"
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-colo-history.XXXXXX")" || return 1
    cfip_rill_colo_history_json | jq --argjson now "$now" --slurpfile rows "$observations" "$trim_filter"'
      def row: {samples:0,successes:0,failures:0,successRate:0.5,failureRate:0.5,latencySamples:[],ttfbSamples:[],lossSamples:[],throughputSamples:[],medianLatency:null,p95Latency:null,medianTtfb:null,loss:0.5,throughput:0,rewardEWMA:0,lastSeen:0};
      def nums($a): ($a|map(select(type=="number" and isfinite)));
      def median($a): if ($a|length)>0 then $a|sort|.[((length-1)/2|floor)] else null end;
      def p95($a): if ($a|length)>0 then $a|sort|.[([((length*0.95)|floor),length-1]|min)] else null end;
      def ewma($old;$value): if ($value|type)!="number" then $old elif ($old|type)!="number" then $value else (0.8*$old+0.2*$value) end;
      reduce ($rows[0][]?) as $c (.;
        ($c.colo|tostring|cfip_trim) as $colo |
        if ($colo=="" or $colo=="null" or ($c.colo|type)!="string") then .unknownCount=(.unknownCount//0)+1
        else ($c.probeSummary//{}) as $p | ($c.eligible==true and (($p.totalMs//null)|type=="number")) as $ok | (.entries[$colo] // row) as $old |
          (($old.latencySamples + [($p.totalMs//null)|select(type=="number")])[-32:]|nums(.)) as $lat |
          (($old.ttfbSamples + [($p.ttfbMs//null)|select(type=="number")])[-32:]|nums(.)) as $ttfb |
          (($old.lossSamples + [($c.lossRate//null)|select(type=="number")])[-32:]|nums(.)) as $loss |
          (($old.throughputSamples + [($c.downloadMBps//null)|select(type=="number")])[-32:]|nums(.)) as $throughput |
          (if $ok then 0.5 else -0.5 end) as $reward |
          .entries[$colo]=($old+{samples:(($old.samples//0)+1),successes:(($old.successes//0)+(if $ok then 1 else 0 end)),failures:(($old.failures//0)+(if $ok then 0 else 1 end)),successRate:((($old.successes//0)+(if $ok then 1 else 0 end))/(($old.samples//0)+1)),failureRate:((($old.failures//0)+(if $ok then 0 else 1 end))/(($old.samples//0)+1)),latencySamples:$lat,ttfbSamples:$ttfb,lossSamples:$loss,throughputSamples:$throughput,medianLatency:median($lat),p95Latency:p95($lat),medianTtfb:median($ttfb),loss:(if ($loss|length)>0 then ($loss|add/length) else ($old.loss//0.5) end),throughput:(if ($throughput|length)>0 then ($throughput|add/length) else ($old.throughput//0) end),rewardEWMA:ewma($old.rewardEWMA;$reward),lastSeen:$now}) | .lastObserved=$colo
        end
      ) | .schemaVersion=1 | .entries=(.entries|to_entries|sort_by(.value.lastSeen)|.[-128:]|from_entries)
    ' >"$tmp" && cat "$tmp" | cfip_atomic_write "$CFIP_RILL_COLO_HISTORY_FILE"
    local rc=$?; rm -f "$tmp"; return "$rc"
}

cfip_rill_reward_json() {
    local outcome="$1"
    jq -cn --argjson outcome "$(cat "$outcome")" '
      def n($v;$d): if ($v|type)=="number" and ($v|isfinite) then $v else $d end;
      def clamp($v;$lo;$hi): if $v < $lo then $lo elif $v > $hi then $hi else $v end;
      def mean($a;$d): if ($a|length)>0 then ($a|add/length) else $d end;
      def p95($a;$d): if ($a|length)>0 then $a|sort|.[([((length*0.95)|floor),length-1]|min)] else $d end;
      ($outcome.probes // []) as $probes |
      ($probes|map(select(.success==true))) as $ok |
      ($ok|map(n(.totalMs;10000))) as $totals |
      ($ok|map(n(.ttfbMs;10000))) as $ttfbs |
      (p95($totals;10000)) as $p95Total |
      ($probes|map(if (.lossRate|type)=="number" then .lossRate elif (.candidateLossRate|type)=="number" then .candidateLossRate else null end)) as $losses |
      ($probes|map(n(.downloadMBps;.candidateDownloadMBps // 0))) as $throughputs |
      ($probes|group_by(.domain)|map({
        total:(map(n(.totalMs;10000))|max),
        ttfb:(map(n(.ttfbMs;10000))|max),
        loss:(map(if (.lossRate|type)=="number" then .lossRate elif (.candidateLossRate|type)=="number" then .candidateLossRate else null end)|map(select(type=="number"))|if length>0 then max else null end)
      })) as $domains |
      (if ($domains|length)>0 then ($domains|map(.total)|max) else 10000 end) as $worstTotal |
      (if ($domains|length)>0 then ($domains|map(.ttfb)|max) else 10000 end) as $worstTtfb |
      ([$domains[].loss|select(type=="number")]|if length>0 then max else null end) as $worstLoss |
      (if $worstLoss==null then 0 else 0.20*(1-clamp($worstLoss;0;1)) end) as $lossScore |
      ($probes|length) as $probeCount |
      ($ok|length) as $okCount |
      # A dead candidate (every probe failed) keeps the hard -1 floor. A partially
      # reachable one is graded instead: collapsing it to -1 made one flaky
      # domain indistinguishable from a dead IP, and a single -1 dominates a
      # 10-sample mean enough to revoke qualification (see evaluationHealth).
      (if $probeCount>0 then (($probeCount-$okCount)/$probeCount) else 0 end) as $failRatio |
      (0.25
       + 0.12*(1/(1+(mean($totals;10000)/1000)))
       + 0.08*(1/(1+($p95Total/1000)))
       + 0.15*(1/(1+(mean($ttfbs;10000)/1000)))
       + $lossScore
       + 0.10*clamp((mean($throughputs;0)/100);0;1)
       + 0.10*clamp((n($outcome.delayedStability;.5));0;1)
       - 0.15*clamp(($worstTotal/10000);0;1)
       - 0.10*clamp(($worstTtfb/10000);0;1)) as $base |
      (if ($probeCount>0 and $okCount==0) or ($probeCount==0 and $outcome.candidateOutcome=="failure") then -1 else $base - $failRatio end) as $reward |
      {reward:clamp($reward;-1;1),rewardVersion:2,components:{
        success:(if ($probeCount>0 and $okCount==0) or ($probeCount==0 and $outcome.candidateOutcome=="failure") then -1 else 0.25*(1-$failRatio) end),
        partialFailurePenalty:(-$failRatio),
        latency:(0.12*(1/(1+(mean($totals;10000)/1000)))),
        p95:(0.08*(1/(1+($p95Total/1000)))),
        ttfb:(0.15*(1/(1+(mean($ttfbs;10000)/1000)))),
        loss:(if $worstLoss==null then null else $lossScore end),
        throughput:(0.10*clamp((mean($throughputs;0)/100);0;1)),
        stability:(0.10*clamp((n($outcome.delayedStability;.5));0;1)),
        worstDomainPenalty:(-0.15*clamp(($worstTotal/10000);0;1)-0.10*clamp(($worstTtfb/10000);0;1))},
        worstDomain:{totalMs:$worstTotal,ttfbMs:$worstTtfb,lossRate:$worstLoss}}
    '
}

cfip_rill_reward_from_outcome() {
    cfip_rill_reward_json "$1" | jq -r '.reward'
}

cfip_rill_update_history() {
    local observations="$1" now tmp
    [[ -s "$observations" ]] || return 0
    now="$(date +%s)"
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-history.XXXXXX")" || return 1
    cfip_rill_history_json | jq --argjson now "$now" --slurpfile rows "$observations" '
      def row: {successCount:0,failureCount:0,latencySamples:[],ttfbSamples:[],lossSamples:[],throughputSamples:[],ewmaTotalMs:null,medianTotalMs:null,p95TotalMs:null,ewmaTtfbMs:null,ewmaLoss:null,lastSeen:0,lastSuccess:0,consecutiveFailures:0,lastSelected:false,previousWinner:false,prefixScore:0.5,sourceReliability:0.5,delayedStability:0.5};
      def nums($a): ($a|map(select(type=="number" and isfinite)));
      def median($a): if ($a|length)>0 then $a|sort|.[((length-1)/2|floor)] else null end;
      def p95($a): if ($a|length)>0 then $a|sort|.[([((length*0.95)|floor),length-1]|min)] else null end;
      def ewma($old;$value): if ($value|type)!="number" then $old elif ($old|type)!="number" then $value else (0.7*$old+0.3*$value) end;
      reduce ($rows[0][]? // {}) as $c (.;
        ($c.ip|tostring) as $id |
        (.[$id] // row) as $old |
        (($c.eligible == true) and (($c.probeSummary.totalMs // null)|type == "number")) as $ok |
        (($old.latencySamples + [($c.probeSummary.totalMs // null)|select(type=="number")])[-32:] | nums(.)) as $samples |
        (($old.ttfbSamples + [($c.probeSummary.ttfbMs // null)|select(type=="number")])[-32:] | nums(.)) as $ttfb |
        (($old.lossSamples + [($c.lossRate // null)|select(type=="number")])[-32:] | nums(.)) as $loss |
        (($old.throughputSamples + [($c.downloadMBps // null)|select(type=="number")])[-32:] | nums(.)) as $throughput |
        .[$id] = ($old + {
          successCount: (($old.successCount // 0) + (if $ok then 1 else 0 end)),
          failureCount: (($old.failureCount // 0) + (if $ok then 0 else 1 end)),
          latencySamples: $samples,
          ttfbSamples: $ttfb,
          lossSamples: $loss,
          throughputSamples: $throughput,
          ewmaTotalMs: ewma($old.ewmaTotalMs; $c.probeSummary.totalMs),
          medianTotalMs: median($samples),
          p95TotalMs: p95($samples),
          ewmaTtfbMs: ewma($old.ewmaTtfbMs; $c.probeSummary.ttfbMs),
          ewmaLoss: ewma($old.ewmaLoss; $c.lossRate),
          prefixScore: (if $ok then 0.7*($old.prefixScore//0.5)+0.3 else 0.7*($old.prefixScore//0.5) end),
          sourceReliability: (if $ok then 0.7*($old.sourceReliability//0.5)+0.3 else 0.7*($old.sourceReliability//0.5) end),
          lastSeen: $now,
          lastSuccess: (if $ok then $now else ($old.lastSuccess // 0) end),
          consecutiveFailures: (if $ok then 0 else (($old.consecutiveFailures // 0)+1) end),
          delayedStability: (if $ok then 0.8*($old.delayedStability//0.5)+0.2 else 0.8*($old.delayedStability//0.5) end)
        })
      ) | to_entries | sort_by(.value.lastSeen) | .[-256:] | from_entries
    ' >"$tmp" && cat "$tmp" | cfip_atomic_write "$CFIP_RILL_HISTORY_FILE" object
    local rc=$?; rm -f "$tmp"
    cfip_rill_update_prefix_history "$observations" || cfip_log "prefix history update deferred"
    cfip_rill_update_colo_history "$observations" || cfip_log "colo history update deferred"
    return "$rc"
}

cfip_rill_probe_priority() {
    local input="$1" output="$2" history prefix_history colo_history
    [[ -s "$input" ]] || { printf '[]\n' | cfip_atomic_write "$output"; return 0; }
    if [[ "${CFIP_RILL_ENABLED:-false}" != true || "${CFIP_RILL_MODE:-off}" == off ]]; then
        cat "$input" | cfip_atomic_write "$output"
        return $?
    fi
    history="$(cfip_rill_history_json)"; prefix_history="$(cfip_rill_prefix_history_json)"; colo_history="$(cfip_rill_colo_history_json)"
    jq --slurpfile _h <(printf '%s' "$history") --slurpfile _ph <(printf '%s' "$prefix_history") --slurpfile _ch <(printf '%s' "$colo_history") --argjson now "$(date +%s)" '
      ($_h[0]) as $history | ($_ph[0]) as $prefixHistory | ($_ch[0]) as $coloHistory |
      map((.ip|tostring) as $id |
        (($history[$id].successCount//0)+($history[$id].failureCount//0)) as $samples |
        (($history[$id].successCount//0) / ($samples+1)) as $prior |
        ((($history[$id].ewmaTotalMs // 10000) / 10000) | if . < 0 then 0 elif . > 1 then 1 else . end) as $latency |
        ((($history[$id].sourceReliability // .sourceReliability // 0.5))|if .<0 then 0 elif .>1 then 1 else . end) as $source |
        ($prefixHistory[(.prefixKey // "")] // {}) as $prefix |
        (if (($prefix.samples//0)>0) then
          ([1-(($now-($prefix.lastSeen//0))/604800),0]|max) as $freshness |
          (0.5 + ((($prefix.successRate//0.5)-0.5) * $freshness) - ([($prefix.consecutiveFailures//0),3]|min)*0.05*$freshness)
        else 0.5 end) as $prefixScore |
        ($coloHistory.entries[(.colo|tostring)] // {}) as $colo |
        (if (($colo.samples//0)>0) then ($colo.successRate//0.5) else 0.5 end) as $coloScore |
        . + {prefixHistoryScore:$prefixScore,coloQuality:$coloScore,probePriority:(0.30*$prior + 0.20*(1-$latency) + 0.15*$source + 0.15*$prefixScore + 0.10*$coloScore + 0.10*(1-((.cfstRank//128)/128)))}
      ) | sort_by(-.probePriority,($history[(.ip|tostring)].consecutiveFailures//0),(.cfstRank//999999),(.ip|tostring))
    ' "$input" | cfip_atomic_write "$output"
}

cfip_rill_mark_selected() {
    local id="$1" current
    [[ -n "$id" ]] || return 0
    current="$(cfip_rill_history_json)"
    printf '%s\n' "$current" | jq --arg id "$id" 'with_entries(.value.lastSelected = (.key == $id))' | cfip_atomic_write "$CFIP_RILL_HISTORY_FILE" object
}

cfip_rill_qualification_json() {
    local current=""
    if [[ -s "$CFIP_RILL_QUALIFICATION_FILE" ]]; then
        current="$(jq -c 'if type == "object" then . else empty end' "$CFIP_RILL_QUALIFICATION_FILE" 2>/dev/null || true)"
    fi
    if [[ -n "$current" ]]; then
        printf '%s' "$current"
    else
        jq -cn --argjson minimum "${CFIP_RILL_MIN_FEEDBACK_SAMPLES:-30}" \
          '{state:"cold",validFeedback:0,attributedFeedback:0,feedbackAttempted:0,feedbackAccepted:0,feedbackRejected:0,feedbackExpired:0,feedbackCensored:0,feedbackAttributionFailed:0,feedbackRuntimeError:0,feedbackDuplicateSuppressed:0,delayedCompleted:0,delayedExpired:0,delayedRejected:0,disagreements:0,disagreementWin:0,disagreementLoss:0,disagreementTie:0,disagreementWinRate:null,errors:0,candidateFailures:0,recentRewards:[],window:[],trainingWindow:[],evaluationWindow:[],feedbackLedger:{},feedbackEvents:[],legacyEvaluationCompatibility:true,lastReward:null,rollingReward:null,nativeReward:null,rillReward:null,rewardDelta:null,shadowRegret:0,minFeedbackSamples:$minimum,minDisagreementSamples:10,trainingHealth:"cold",evaluationHealth:"insufficient",evaluationFreshAt:null,qualificationRevalidationRequired:false,revalidationBaselineAt:null,revalidationCompletedAt:null,lastDecisionConfidenceLevel:null,lastDecisionConfidenceReasons:[],updatedAt:null}'
    fi
}

# Terminal state of one Runtime feedback attempt, keyed by decisionId. The
# ledger is the idempotency guard: a retry, a restart or a second consumer of
# the same queue item must not train or count the same decision twice.
cfip_rill_feedback_ledger_status() {
    local decision_id="$1" current
    [[ -n "$decision_id" ]] || { printf 'none'; return 0; }
    current="$(cfip_rill_qualification_json)"
    jq -r --arg id "$decision_id" '(.feedbackLedger // {})[$id].status // "none"' <<<"$current" 2>/dev/null || printf none
}

# Older qualification files only had one counter that was incremented before
# the Runtime answered. Recalculate from the training window so history is
# displayed and used honestly: only attributed, non-error samples are valid.
# Idempotent (guarded by has("feedbackAttempted")) and never deletes samples.
cfip_rill_normalize_legacy_statistics() {
    local current normalized
    [[ "${CFIP_RILL_READONLY:-false}" != true ]] || return 0
    [[ -s "$CFIP_RILL_QUALIFICATION_FILE" ]] || return 0
    if jq -e 'type=="object" and (has("feedbackAttempted")|not)' "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null 2>&1; then
        current="$(cat "$CFIP_RILL_QUALIFICATION_FILE")"
        normalized="$(jq --argjson at "$(cfip_rill_now_seconds)" '
          ((.trainingWindow // .window // []) | map(select((.candidateOutcome=="success" or .candidateOutcome=="failure")))) as $rows |
          ($rows | map(select(.attributed==true and .error!=true))) as $accepted |
          ($rows | map(select(.error==true))) as $errors |
          ($rows | map(select(.attributed!=true and .error!=true))) as $censored |
          if ($rows|length)>0 then
            # Never inflate: an inflated legacy counter is clamped to what the
            # window can actually prove, while a deliberately lower counter is
            # preserved.
            (([(if has("validFeedback") then (.validFeedback // 0) else ($accepted|length) end), ($accepted|length)] | min)) as $validated |
            . + {validFeedback:$validated,attributedFeedback:([(if has("attributedFeedback") then (.attributedFeedback // 0) else $validated end), $validated] | min),
                 feedbackAttempted:($rows|length),feedbackAccepted:$validated,
                 feedbackRejected:($errors|length),feedbackCensored:($censored|length),
                 feedbackExpired:0,feedbackAttributionFailed:0,feedbackRuntimeError:0,feedbackDuplicateSuppressed:0,
                 statisticsRecalculated:true,statisticsRecalculatedAt:$at,
                 statisticsRecalculation:"legacy_training_window"}
          else
            # Pre-classification files had only one counter and no per-event
            # outcome. Keep them as accepted/rejected so a long-lived
            # qualification is not reset by the upgrade itself.
            . + {feedbackAccepted:(.validFeedback // 0),
                 feedbackAttempted:(((.validFeedback // 0)+(.errors // 0))),
                 feedbackRejected:(.errors // 0),feedbackCensored:0,feedbackExpired:0,
                 feedbackAttributionFailed:0,feedbackRuntimeError:0,feedbackDuplicateSuppressed:0,
                 statisticsRecalculated:true,statisticsRecalculatedAt:$at,
                 statisticsRecalculation:"legacy_counters"}
          end' <<<"$current")" || return 1
        printf '%s\n' "$normalized" | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE" object || return 1
    fi
    return 0
}

# Three-zone evidence freshness. `fresh` is full confidence, `stale` keeps the
# qualification but lowers the reported confidence, `expired` falls back to
# Native. The hard expiry is deliberately weeks away: with a sparse run
# schedule a 24h cutoff flaps assisted mode for no safety benefit, because the
# envelope and the runtime health gate are re-checked on every single run.
cfip_rill_qualification_freshness() {
    local current latest max_age stale_age now age
    current="$(cfip_rill_qualification_json)"
    latest="$(jq -r '.evaluationFreshAt // ([.evaluationWindow[]?|select(.comparisonResult=="win" or .comparisonResult=="tie" or .comparisonResult=="loss")|.at]|max // 0)' <<<"$current")"
    max_age="${CFIP_RILL_EVALUATION_MAX_AGE_SECONDS:-86400}"; [[ "$max_age" =~ ^[1-9][0-9]*$ ]] || max_age=86400
    stale_age="${CFIP_RILL_EVALUATION_STALE_SECONDS:-604800}"; [[ "$stale_age" =~ ^[1-9][0-9]*$ ]] || stale_age=604800
    ((stale_age >= max_age)) || stale_age="$max_age"
    now="$(cfip_rill_now_seconds)"
    [[ "$latest" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ ]] || { printf none; return 0; }
    ((latest>0)) || { printf none; return 0; }
    age=$((now-latest))
    if ((age<=max_age)); then printf fresh
    elif ((age<=stale_age)); then printf stale
    else printf expired; fi
}

cfip_rill_qualified() {
    local current state health freshness meta='{}'
    current="$(cfip_rill_qualification_json)"
    state="$(jq -r '.state // "cold"' <<<"$current")"
    health="$(jq -r '.evaluationHealth // "insufficient"' <<<"$current")"
    # A retained-but-unverified qualification (context migration) is never
    # usable, whatever the stored state says.
    [[ "$(jq -r '.qualificationRevalidationRequired // false' <<<"$current")" != true ]] || return 1
    # The migration transaction commits the downgrade before the fingerprint. A
    # crash in between, or a half-migrated file from the previous write order,
    # must not hand out a qualification that never completed Shadow
    # re-verification. This check does not depend on the guard having run.
    [[ ! -s "$CFIP_RILL_STATE_META_FILE" ]] || meta="$(<"$CFIP_RILL_STATE_META_FILE")"
    if jq -e '.contextMigrated==true' <<<"$meta" >/dev/null 2>&1 &&
       jq -e '(.state=="shadow-qualified" or .state=="guarded-assisted") and ((.revalidationCompletedAt|type)!="number")' <<<"$current" >/dev/null 2>&1; then
        return 1
    fi
    [[ "$state" == shadow-qualified || "$state" == guarded-assisted ]] || return 1
    [[ "$health" == healthy || "$health" == stale ]] || return 1
    freshness="$(cfip_rill_qualification_freshness)"
    [[ "$freshness" == fresh || "$freshness" == stale ]]
}

# Recover a *replaced* learner only under the writer lock. No reset, model
# mutation or fabricated feedback. Reject incomplete or mixed evidence.
cfip_rill_recovery_sample() {
    local fp="$1" now="$2"
    jq -ce --arg fp "$fp" --argjson now "$now" --argjson minimum "${CFIP_RILL_MIN_FEEDBACK_SAMPLES:-30}" \
      --slurpfile meta "$CFIP_RILL_STATE_META_FILE" --slurpfile audit "$CFIP_RILL_EVIDENCE_FILE" \
      --slurpfile q "$CFIP_RILL_QUALIFICATION_FILE" '
      $meta[0] as $m | $q[0] as $old |
      select($m.resetRequired==true and $m.quarantinedState==true and $m.resetReason=="invalid_or_legacy_snapshot"
        and $m.featureSchemaVersion==2 and $m.contextTransitionPending==false and $m.contextFingerprint==$fp
        and $m.currentContextFingerprint==$fp and ($m.lineageId|type=="string" and length==64 and (explode|all((.>=48 and .<=57) or (.>=97 and .<=102))))
        and ($m.at|type=="number") and $m.at>0 and $m.at<$now) |
      select(.formatVersion==1) |
      [.partitions[] | select(.clientIdentityName=="cloudflare-ip" and .partitionKey=="candidate")] |
      select(length==1) | .[0] as $p |
      ($p.handlerSnapshot.state | implode | fromjson) as $model |
      select($model.featureCount==22 and $model.feedback>=$minimum) |
      [$audit[0][] | select(.stateLineage==$m.lineageId and .contextFingerprint==$fp
        and .at>$m.at and .at<=$now and .modelGeneration==2 and .effectiveMode=="shadow")] as $events |
      select(($events|unique_by(.runId)|length)==($events|length)) |
      ([$old.trainingWindow[] | select(((.at|type)=="number") and .at>$m.at and .at<=$now)]) as $windowRows |
      ([$windowRows[] | select((.decisionId|type)=="string" and (.decisionId|length)>0)]) as $identityRows |
      ([$windowRows[] | select(.decisionId==null)]) as $anonymousRows |
      select(if ($identityRows|length)>0 then
               ($anonymousRows|length)==0
               and all($identityRows[]; .decisionId as $id | ($p.completedDecisions|has($id)) or (($p.pendingDecisions // {})|has($id)))
             else true end) |
      [$events[] as $e | ("decision-"+$e.runId) as $id | $p.completedDecisions[$id] as $c |
        select($c!=null and $c.decisionId==$id and $c.modelGeneration==2 and $c.stateGeneration==$e.stateGeneration
          and $c.stateGeneration<=$p.handlerSnapshot.stateGeneration and $c.createdAtUnixMs/1000>$m.at
          and $c.outcomeTimeUnixMs>=$c.createdAtUnixMs and $c.outcomeTimeUnixMs/1000<=$now+1) |
        ([$identityRows[] | select(.decisionId==$id and .stateLineage==$m.lineageId and .contextFingerprint==$fp
          and .modelGeneration==2 and .stateGeneration==$c.stateGeneration and .attributed==true and .delayed==true
          and .error==false and (.reward|type=="number") and ((.reward-($c.reward|tonumber))|fabs)<1e-9)] | .[0]) as $byIdentity |
        ([$anonymousRows[] | select(.attributed==true and .delayed==true and .error==false
          and (.reward|type=="number") and ((.reward-($c.reward|tonumber))|fabs)<1e-9
          and ((.at-($c.outcomeTimeUnixMs/1000))|fabs)<=5)]) as $legacyMatches |
        {id:$id,training:$byIdentity,legacy:(if ($legacyMatches|length)==1 then $legacyMatches[0] else null end),event:$e}] as $proof0 |
      [$proof0[] | . as $row |
        if $row.training != null then $row
        elif (($identityRows|length)==0 and $row.legacy != null) then ($row + {training:$row.legacy})
        else empty end] as $proof |
      select(($proof|length)>=$minimum) |
      select(if ($identityRows|length)>0 then
               ($proof|length)==([$identityRows[] | select(.decisionId as $id | ((($p.pendingDecisions // {})|has($id))|not))]|length)
               and ($proof|unique_by(.id)|length)==($proof|length)
             else
               ($proof|length)==($windowRows|length) and ($proof|unique_by(.training.at,.training.reward)|length)==($proof|length)
             end) |
      ($proof|map(.training)|sort_by(.at)) as $train |
      [$old.evaluationWindow[] | select(.at>$m.at and .at<=$now and .stateLineage==$m.lineageId
        and .contextFingerprint==$fp and .evaluationSource=="shadow")] as $comparisons |
      [$comparisons[] as $v | $proof[] | select(.id==$v.decisionId and .event.comparisonResult==$v.comparisonResult
        and (.event.rewardDelta|type=="number") and ((.event.rewardDelta-$v.rewardDelta)|fabs)<1e-9) | $v] as $eval |
      select(($eval|length)>=10 and ($eval|unique_by(.decisionId)|length)==($eval|length)
        and all($comparisons[]; .decisionId as $id | ($p.pendingDecisions|has($id)) or any($eval[]; .decisionId==$id))) |
      {state:"shadow",trainingWindow:$train,evaluationWindow:$eval,validFeedback:($train|length),
       attributedFeedback:($train|length),delayedCompleted:($train|length),errors:0,
       candidateFailures:([$train[]|select(.candidateOutcome=="failure")]|length),
       recentRewards:($train|map(.reward)|.[-32:]),legacyEvaluationCompatibility:false}' "$CFIP_RILL_STATE"
}

cfip_rill_recover_quarantine() (
    local fp now status schema work backup qualification meta
    [[ "${CFIP_RILL_READONLY:-false}" != true && "${CFIP_RILL_ENABLED:-false}" == true &&
       "${CFIP_RILL_MODE:-off}" != off && -s "$CFIP_RILL_STATE_META_FILE" ]] || return 1
    jq -e '.resetRequired==true and .resetReason=="invalid_or_legacy_snapshot"' "$CFIP_RILL_STATE_META_FILE" >/dev/null || return 1
    fp="$(cfip_rill_context_fingerprint)" || return 1
    [[ "$fp" =~ ^[0-9a-f]{64}$ && -n "${CFIP_TARGET_DOMAINS:-}" ]] || return 1
    now="$(cfip_rill_now_seconds)" || return 1
    work="$(mktemp -d "${TMPDIR:-/tmp}/cfip-recovery.XXXXXX")" || return 1
    trap 'rm -rf "$work"' EXIT
    cfip_rill_recovery_sample "$fp" "$now" >"$work/qualification" || return 1
    # Reuse the normal health, freshness and regression gates on the isolated sample.
    CFIP_RILL_QUALIFICATION_FILE="$work/qualification" cfip_rill_record_qualification "" false false false "" "" evaluation || return 1
    qualification="$(jq -ce 'select(.state=="shadow-qualified" and .trainingHealth=="healthy" and .evaluationHealth=="healthy")' "$work/qualification")" || return 1
    schema="$(cfip_rill_schema_hash)" || return 1
    status="$(CFIP_RILL_READONLY=true cfip_rill_status_json)" || return 1
    jq -e --arg schema "$schema" '.available==true and .state=="healthy" and .healthHealthy==true
      and .resourcePressure==false and .packageChannel=="stable" and .contextTransitionPending==false
      and .featureSchemaVersion==2 and .modelGeneration==2 and .featureSchemaHash==$schema and .resetRequired==true' <<<"$status" >/dev/null || return 1
    backup="$(mktemp -d "$CFIP_RILL_BASE_DIR/rill-recovery.XXXXXX")" || return 1
    cp -p "$CFIP_RILL_QUALIFICATION_FILE" "$backup/qualification.json" &&
      cp -p "$CFIP_RILL_STATE_META_FILE" "$backup/meta.json" || return 1
    meta="$(jq -ce --arg fp "$fp" --argjson now "$now" --arg backup "$backup" \
      'select(.resetRequired==true and .contextFingerprint==$fp) |
       . + {resetRequired:false,resetReason:"verified_replacement",recoveredAt:$now,recoveryBackup:$backup}' "$backup/meta.json")" || return 1
    printf '%s\n' "$qualification" | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE" object || return 1
    if ! printf '%s\n' "$meta" | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE" object; then
        cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE" object <"$backup/qualification.json"
        return 1
    fi
    cfip_log "Rill replacement verified against completed feedback; previous qualification saved in $backup"
)

cfip_rill_assisted_ready() {
    local status schema
    status="$(cfip_rill_status_json 2>/dev/null || true)"; schema="$(cfip_rill_schema_hash 2>/dev/null || true)"
    [[ -n "$schema" ]] || return 1
    jq -e --arg schema "$schema" '(.available==true and .state=="healthy" and .health=="healthy" and .healthHealthy==true and .resourcePressure==false and .featureSchemaVersion==2 and .modelGeneration==2 and .featureSchemaHash==$schema and (.qualificationState=="shadow-qualified" or .qualificationState=="guarded-assisted") and .resetRequired==false and (.contextTransitionPending // false)==false)' <<<"$status" >/dev/null 2>&1
}

# Record one feedback lifecycle event.
#
# Only `accepted` events are training samples: they are the only ones the
# Runtime confirmed and attributed to a decision. Rejected, expired, censored,
# attribution-failed, runtime-error and duplicate events are counted separately
# and never enter the training window, so `validFeedback`/`attributedFeedback`
# describe what the model actually learned.
#
# Optional arguments 7 and 8 carry the outcome classification and the decision
# identity (decisionId/lineage/context/generations). The identity makes the
# write idempotent across retries, restarts and duplicate queue consumption.
cfip_rill_record_qualification() {
    local candidate_outcome="$1" attribution="$2" delayed="$3" error="$4" reward="${5:-}" outcome_file="${6:-}" status="${7:-}" identity="${8:-}"
    local current state count attributed feedback_attempted feedback_accepted feedback_rejected feedback_expired feedback_censored feedback_attribution_failed feedback_runtime_error feedback_duplicate feedback_dead_lettered completed errors failures delayed_expired delayed_rejected minimum recent_rewards training_window evaluation_window feedback_ledger feedback_events native_reward rill_reward delta disagreement legacy_evaluation=false decision_id='' lineage='' context_fp='' state_generation='null' runtime_action='' revalidation_required revalidation_baseline revalidation_completed_at='' revalidation_done=false post_training=0 post_eval=0 verdict='' event_reason=''
    cfip_rill_normalize_legacy_statistics || true
    current="$(cfip_rill_qualification_json)"
    state="$(jq -r '.state // "cold"' <<<"$current")"
    count="$(jq -r '.validFeedback // 0' <<<"$current")"; attributed="$(jq -r '.attributedFeedback // 0' <<<"$current")"
    feedback_attempted="$(jq -r '.feedbackAttempted // 0' <<<"$current")"; feedback_accepted="$(jq -r '.feedbackAccepted // 0' <<<"$current")"
    feedback_rejected="$(jq -r '.feedbackRejected // 0' <<<"$current")"; feedback_expired="$(jq -r '.feedbackExpired // 0' <<<"$current")"
    feedback_censored="$(jq -r '.feedbackCensored // 0' <<<"$current")"; feedback_attribution_failed="$(jq -r '.feedbackAttributionFailed // 0' <<<"$current")"
    feedback_runtime_error="$(jq -r '.feedbackRuntimeError // 0' <<<"$current")"; feedback_duplicate="$(jq -r '.feedbackDuplicateSuppressed // 0' <<<"$current")"
    feedback_dead_lettered="$(jq -r '.feedbackDeadLettered // 0' <<<"$current")"
    completed="$(jq -r '.delayedCompleted // 0' <<<"$current")"; delayed_expired="$(jq -r '.delayedExpired // 0' <<<"$current")"; delayed_rejected="$(jq -r '.delayedRejected // 0' <<<"$current")"; errors="$(jq -r '.errors // 0' <<<"$current")"; failures="$(jq -r '.candidateFailures // 0' <<<"$current")"
    recent_rewards="$(jq -c '.recentRewards // []' <<<"$current")"
    training_window="$(jq -c '.trainingWindow // .window // []' <<<"$current")"
    feedback_ledger="$(jq -c '.feedbackLedger // {}' <<<"$current")"
    feedback_events="$(jq -c '.feedbackEvents // []' <<<"$current")"
    revalidation_required="$(jq -r '.qualificationRevalidationRequired // false' <<<"$current")"
    revalidation_baseline="$(jq -r '.revalidationBaselineAt // 0' <<<"$current")"
    revalidation_completed_at="$(jq -r '.revalidationCompletedAt // empty' <<<"$current")"
    if jq -e 'has("evaluationWindow")' <<<"$current" >/dev/null 2>&1; then evaluation_window="$(jq -c '.evaluationWindow // []' <<<"$current")"; [[ "$(jq -r '.legacyEvaluationCompatibility // false' <<<"$current")" == true ]] && legacy_evaluation=true; else evaluation_window="$(jq -c '.window // []' <<<"$current")"; legacy_evaluation=true; fi
    minimum="${CFIP_RILL_MIN_FEEDBACK_SAMPLES:-30}"
    [[ -n "$identity" ]] || identity='{}'
    decision_id="$(jq -r '.decisionId // empty' <<<"$identity" 2>/dev/null || true)"
    lineage="$(jq -r '.stateLineage // empty' <<<"$identity" 2>/dev/null || true)"
    context_fp="$(jq -r '.contextFingerprint // empty' <<<"$identity" 2>/dev/null || true)"
    state_generation="$(jq -c '.stateGeneration // null' <<<"$identity" 2>/dev/null || printf null)"
    runtime_action="$(jq -r '.runtimeSelectedActionId // empty' <<<"$identity" 2>/dev/null || true)"
    # A censored sample must say *why* it was dropped, not only that it was. The
    # reason rides on the identity object and is persisted in both the ledger and
    # the event log so a lost sample can be explained after the fact.
    event_reason="$(jq -r '.reason // empty' <<<"$identity" 2>/dev/null || true)"
    case "$status" in
        accepted|rejected|expired|censored|attribution_failed|runtime_error|duplicate|attempted|evaluation) ;;
        *)
            if [[ -z "$candidate_outcome" && -z "$outcome_file" ]]; then status=evaluation
            elif [[ "$attribution" == true ]]; then status=accepted
            elif [[ "$error" == true ]]; then status=runtime_error
            else status=censored; fi
            ;;
    esac
    # `evaluation` is a state recompute triggered by an independent comparison,
    # not a feedback attempt.
    [[ "$status" == evaluation ]] || feedback_attempted=$((feedback_attempted+1))
    # A previously accepted/terminal decision is never learned twice. The
    # ledger survives restarts, so a retried queue item or a second consumer
    # cannot inflate validFeedback.
    if [[ -n "$decision_id" ]]; then
        local prior
        prior="$(jq -r --arg id "$decision_id" '.feedbackLedger[$id].status // "none"' <<<"$current" 2>/dev/null || printf none)"
        if [[ "$prior" == accepted && "$status" == accepted ]] || { [[ "$status" == accepted ]] && jq -e --arg id "$decision_id" 'any(.trainingWindow[]?; .decisionId==$id)' <<<"$current" >/dev/null 2>&1; }; then
            status=duplicate
        fi
        if [[ "$prior" == rejected || "$prior" == expired ]] && [[ "$status" == accepted ]]; then
            # A terminal rejection is final for that decision identity.
            status=duplicate
        fi
    fi
    case "$status" in
        accepted)
            count=$((count+1)); attributed=$((attributed+1)); feedback_accepted=$((feedback_accepted+1))
            [[ "$candidate_outcome" == failure ]] && failures=$((failures+1))
            [[ "$delayed" == true ]] && completed=$((completed+1))
            if [[ "$reward" =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then
                recent_rewards="$(jq -cn --argjson a "$recent_rewards" --argjson reward "$reward" '($a+[$reward])[-32:]')"
            fi
            ;;
        rejected) feedback_rejected=$((feedback_rejected+1)) ;;
        expired) feedback_expired=$((feedback_expired+1)); delayed_expired=$((delayed_expired+1)) ;;
        censored) feedback_censored=$((feedback_censored+1)) ;;
        attribution_failed) feedback_attribution_failed=$((feedback_attribution_failed+1)) ;;
        runtime_error) feedback_runtime_error=$((feedback_runtime_error+1)); errors=$((errors+1)) ;;
        duplicate) feedback_duplicate=$((feedback_duplicate+1)) ;;
        attempted|evaluation) ;;
    esac
    # Copy the classification into a plain variable: the repository jq-argument
    # guard forbids expanding large payload names (such as `status`) with
    # --arg, and this value is always a short enum.
    verdict="$status"
    if [[ -n "$decision_id" && "$status" != duplicate && "$status" != attempted ]]; then
        feedback_ledger="$(jq -cn --argjson l "$feedback_ledger" --arg id "$decision_id" --arg verdict "$verdict" --arg reason "$event_reason" --argjson gen "$state_generation" --argjson reward "${reward:-null}" '($l + {($id):{status:$verdict,reason:(if $reason=="" then null else $reason end),at:(now|floor),modelGeneration:2,stateGeneration:$gen,reward:$reward}}) | to_entries | sort_by(.value.at) | .[-256:] | from_entries')"
    fi
    feedback_events="$(jq -cn --argjson e "$feedback_events" --arg id "$decision_id" --arg verdict "$verdict" --arg reason "$event_reason" --arg outcome "$candidate_outcome" --argjson delayed "$delayed" --argjson reward "${reward:-null}" '($e + [{decisionId:(if $id=="" then null else $id end),status:$verdict,reason:(if $reason=="" then null else $reason end),candidateOutcome:$outcome,delayed:$delayed,reward:$reward,at:(now|floor)}])[-64:]')"
    if [[ "$status" == accepted ]]; then
        training_window="$(jq -cn --argjson w "$training_window" --arg outcome "$candidate_outcome" --arg id "$decision_id" --arg lineage "$lineage" --arg fp "$context_fp" --arg action "$runtime_action" --argjson gen "$state_generation" --argjson delayed "$delayed" --argjson reward "${reward:-null}" '($w+[{evidenceType:"training",decisionId:(if $id=="" then null else $id end),stateLineage:(if $lineage=="" then null else $lineage end),contextFingerprint:(if $fp=="" then null else $fp end),modelGeneration:2,stateGeneration:$gen,runtimeSelectedActionId:(if $action=="" then null else $action end),candidateOutcome:$outcome,attributed:true,delayed:$delayed,error:false,reward:$reward,at:(now|floor)}])[-64:]')"
    elif [[ "$status" == runtime_error ]]; then
        # A Runtime failure is not a training sample, but it is a real signal
        # about the learner's health. Keeping it in the rolling window restores
        # the error-rate gate: without it `recentWindowErrors` stayed 0 and a
        # Runtime that kept failing never downgraded the qualification.
        #
        # Retries of the same decision share one row: a transient outage of N
        # attempts is one failing sample, not N, so a 40-sample window is not
        # pushed from 5% to 12.5% by retrying a single payload.
        training_window="$(jq -cn --argjson w "$training_window" --arg outcome "$candidate_outcome" --arg id "$decision_id" --arg lineage "$lineage" --arg fp "$context_fp" --arg action "$runtime_action" --argjson gen "$state_generation" --argjson delayed "$delayed" --argjson reward "${reward:-null}" '($w+[{evidenceType:"feedback_error",decisionId:(if $id=="" then null else $id end),stateLineage:(if $lineage=="" then null else $lineage end),contextFingerprint:(if $fp=="" then null else $fp end),modelGeneration:2,stateGeneration:$gen,runtimeSelectedActionId:(if $action=="" then null else $action end),candidateOutcome:$outcome,attributed:false,delayed:$delayed,error:true,reward:$reward,at:(now|floor)}] | if $id!="" then ([.[]|select(.error==true and .decisionId==$id)]|.[0:-1]) as $dup | . - $dup else . end)[-64:]')"
    fi
    if [[ "$status" == accepted && -n "$outcome_file" && -s "$outcome_file" ]]; then
        native_reward="$(jq -r '.nativeCounterfactualReward // .nativeReward // empty' "$outcome_file" 2>/dev/null || true)"
        rill_reward="$(jq -r '.rillShadowReward // .reward // empty' "$outcome_file" 2>/dev/null || true)"
        delta="$(jq -r '.rewardDelta // empty' "$outcome_file" 2>/dev/null || true)"
        disagreement="$(jq -r 'if .disagreement==true then true else false end' "$outcome_file" 2>/dev/null || printf false)"
        [[ "$native_reward" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || native_reward=null
        [[ "$rill_reward" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || rill_reward=null
        [[ "$delta" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || delta=null
        # Legacy qualification files may have carried evaluation fields in the
        # old combined window. New files receive evaluation only from the
        # explicit record_evaluation path below.
        if [[ "$disagreement" == true && "$legacy_evaluation" == true ]]; then
            evaluation_window="$(jq -cn --argjson w "$evaluation_window" --arg id "$decision_id" --argjson native "$native_reward" --argjson rill "$rill_reward" --argjson delta "$delta" '($w+[{evaluationSource:"shadow",decisionId:(if $id=="" then null else $id end),nativeReward:$native,rillReward:$rill,rewardDelta:$delta,comparisonResult:(if ($delta|type)!="number" then "unavailable" elif $delta>0.02 then "win" elif $delta < -0.02 then "loss" else "tie" end),at:(now|floor)}])[-64:]')"
        fi
    fi
    local training_count training_attributed training_delayed training_errors eval_count wins losses ties mean_delta median_delta severe eval_healthy training_healthy was_qualified epsilon latest_eval max_age eval_health newest_training training_max_age recent_median
    epsilon="${CFIP_RILL_REWARD_TIE_EPSILON:-0.02}"
    training_count="$(jq 'length' <<<"$training_window")"; training_attributed="$(jq '[.[]|select(.attributed==true)]|length' <<<"$training_window")"; training_delayed="$(jq '[.[]|select(.delayed==true)]|length' <<<"$training_window")"; training_errors="$(jq '[.[]|select(.error==true)]|length' <<<"$training_window")"
    eval_count="$(jq '[.[]|select(.comparisonResult=="win" or .comparisonResult=="tie" or .comparisonResult=="loss")]|length' <<<"$evaluation_window")"; wins="$(jq --argjson epsilon "$epsilon" '[.[]|select((.comparisonResult=="win") or ((.rewardDelta|type)=="number" and .rewardDelta>$epsilon))]|length' <<<"$evaluation_window")"; losses="$(jq --argjson epsilon "$epsilon" '[.[]|select((.comparisonResult=="loss") or ((.rewardDelta|type)=="number" and .rewardDelta<(-$epsilon))) ]|length' <<<"$evaluation_window")"; ties="$(jq --argjson epsilon "$epsilon" '[.[]|select((.comparisonResult=="tie") or ((.rewardDelta|type)=="number" and .rewardDelta>=(-$epsilon) and .rewardDelta<=$epsilon))]|length' <<<"$evaluation_window")"
    mean_delta="$(jq -r '[.[]|select(.rewardDelta|type=="number")|.rewardDelta] | if length>0 then add/length else null end' <<<"$evaluation_window")"; severe="$(jq '[.[]|select((.rewardDelta|type)=="number" and .rewardDelta < -0.25)]|length' <<<"$evaluation_window")"
    # The verdict used to ride on the mean, which the hard -1 failure floor
    # dominates: nine ties (~-0.02) plus one dead-probe sample (-1.66) gave a
    # mean of -0.18 and revoked a qualification built over days. The median
    # describes the typical comparison instead, while `severe` and the
    # win/loss counts still catch a systematically worse candidate.
    median_delta="$(jq -r '[.[]|select(.rewardDelta|type=="number")|.rewardDelta] | sort as $s | ($s|length) as $n | if $n==0 then null elif ($n%2)==1 then $s[($n-1)/2|floor] else (($s[($n/2)-1] + $s[$n/2])/2) end' <<<"$evaluation_window")"
    recent_median="$(jq -r 'sort as $s | ($s|length) as $n | if $n==0 then null elif ($n%2)==1 then $s[($n-1)/2|floor] else (($s[($n/2)-1] + $s[$n/2])/2) end' <<<"$recent_rewards")"
    newest_training="$(jq -r '[.[]|select((.at|type)=="number")|.at]|max // 0' <<<"$training_window")"
    training_max_age="${CFIP_RILL_TRAINING_MAX_AGE_SECONDS:-604800}"; [[ "$training_max_age" =~ ^[1-9][0-9]*$ ]] || training_max_age=604800
    # The window carries two kinds of rows: attributed training samples and
    # feedback errors (Runtime failures that never trained). Health requires
    # every non-error row to be attributed and the error rate to stay bounded,
    # so a learner that keeps failing its Runtime calls is downgraded.
    training_healthy=false; ((count >= minimum && training_count > 0 && (training_count - training_errors) > 0 && training_attributed == (training_count - training_errors) && training_delayed * 100 >= training_count * 80 && training_errors * 100 <= (training_count*5))) && training_healthy=true
    # Those three conditions cannot fail for entries written by the current
    # pipeline (only accepted feedback reaches the window), so they no longer
    # carry the verdict alone. Add signals that can actually be wrong: a
    # candidate whose recent rewards went negative is not learning, and a window
    # that stopped receiving samples says nothing about today.
    if [[ "$training_healthy" == true ]]; then
        [[ "$recent_median" == null ]] || awk -v x="$recent_median" 'BEGIN { exit !(x >= 0) }' || training_healthy=false
        ((newest_training==0)) || (( $(cfip_rill_now_seconds) - newest_training <= training_max_age )) || training_healthy=false
    fi
    latest_eval="$(jq -r '[.[]|select((.comparisonResult=="win" or .comparisonResult=="tie" or .comparisonResult=="loss") and (.at|type)=="number")|.at]|max // 0' <<<"$evaluation_window")"
    max_age="${CFIP_RILL_EVALUATION_MAX_AGE_SECONDS:-86400}"; [[ "$max_age" =~ ^[1-9][0-9]*$ ]] || max_age=86400
    eval_healthy=false; ((eval_count >= 10 && severe * 100 <= (eval_count*10))) && eval_healthy=true; if [[ "$median_delta" != null ]] && awk -v x="$median_delta" 'BEGIN { exit !(x < -0.05) }'; then eval_healthy=false; fi
    if ((eval_count==0)); then eval_health=cold
    elif ((eval_count<10)); then eval_health=insufficient
    elif ((severe * 100 > eval_count * 10)) || { [[ "$median_delta" != null ]] && awk -v x="$median_delta" 'BEGIN { exit !(x < -0.05) }'; }; then eval_health=negative
    elif ((latest_eval>0)) && (( $(cfip_rill_now_seconds) - latest_eval > max_age )); then eval_health=stale
    elif [[ "$eval_healthy" == true ]]; then eval_health=healthy
    else eval_health=insufficient; fi
    # Stale evidence downgrades confidence instead of revoking the state; the
    # hard expiry lives in cfip_rill_qualified so a device that stopped
    # collecting comparable evidence still eventually falls back to Native.
    [[ "$eval_health" == healthy || "$eval_health" == stale ]] || eval_healthy=false
    was_qualified=false; [[ "$state" == guarded-assisted || "$state" == shadow-qualified ]] && was_qualified=true
    # A context migration may retain history but never inherits a qualification
    # it did not re-earn: fresh accepted samples and comparable evaluations are
    # required after the migration baseline before assisted mode returns.
    if [[ "$revalidation_required" == true ]]; then
        # Every condition belongs inside select(); `select(A) and B` yields
        # booleans instead of filtering and would count unrelated rows.
        post_training="$(jq --argjson base "$revalidation_baseline" '[.[]|select(((.at|type)=="number") and .at >= $base and (.decisionId|type)=="string" and .error!=true)]|length' <<<"$training_window" 2>/dev/null || printf 0)"
        post_eval="$(jq --argjson base "$revalidation_baseline" '[.[]|select(((.at|type)=="number") and .at >= $base and (.comparisonResult=="win" or .comparisonResult=="tie" or .comparisonResult=="loss"))]|length' <<<"$evaluation_window" 2>/dev/null || printf 0)"
        if (( post_training >= minimum && post_eval >= 10 )); then
            revalidation_done=true
            revalidation_completed_at="$(cfip_rill_now_seconds)"
        fi
    fi
    [[ "$state" == reset-required ]] || {
        if [[ "$revalidation_done" == true && "$training_healthy" == true && "$eval_healthy" == true ]]; then state=shadow-qualified
        elif [[ "$revalidation_required" == true ]]; then state=shadow
        elif [[ "$training_healthy" == true && "$eval_healthy" == true ]]; then state=shadow-qualified
        elif [[ "$was_qualified" == true || "$state" == shadow ]]; then state=shadow
        elif ((count > 0)); then state=learning
        else state=cold; fi
    }
    local revalidation_still_required="$revalidation_required"
    [[ "$revalidation_done" == true ]] && revalidation_still_required=false
    jq -cn --arg state "$state" --arg evalHealth "$eval_health" --argjson maxAge "$max_age" --argjson freshAt "$latest_eval" --argjson count "$count" --argjson attributed "$attributed" \
      --argjson attempted "$feedback_attempted" --argjson accepted "$feedback_accepted" --argjson rejectedFeedback "$feedback_rejected" --argjson expiredFeedback "$feedback_expired" --argjson censoredFeedback "$feedback_censored" --argjson attributionFailed "$feedback_attribution_failed" --argjson runtimeError "$feedback_runtime_error" --argjson duplicateSuppressed "$feedback_duplicate" --argjson deadLettered "$feedback_dead_lettered" --argjson ledger "$feedback_ledger" --argjson events "$feedback_events" \
      --argjson completed "$completed" --argjson expired "$delayed_expired" --argjson rejected "$delayed_rejected" --argjson errors "$errors" --argjson failures "$failures" --argjson rewards "$recent_rewards" --argjson minimum "$minimum" --argjson training "$training_window" --argjson evaluation "$evaluation_window" --argjson legacyEvaluation "$legacy_evaluation" --argjson evalCount "$eval_count" --argjson dis "$eval_count" --argjson wins "$wins" --argjson losses "$losses" --argjson ties "$ties" --argjson meanDelta "$mean_delta" --argjson medianDelta "$median_delta" --argjson recentMedian "$recent_median" --argjson newestTraining "$newest_training" --argjson trainingMaxAge "$training_max_age" --argjson severe "$severe" --argjson trainingErrors "$training_errors" --argjson revalidationRequired "$revalidation_still_required" --argjson revalidationBaseline "$revalidation_baseline" --arg revalidationCompletedAt "$revalidation_completed_at" --arg trainingHealth "$(if [[ "$training_healthy" == true ]]; then printf healthy; else printf insufficient; fi)" --arg evaluationHealth "$eval_health" \
      '{state:$state,validFeedback:$count,attributedFeedback:$attributed,feedbackAttempted:$attempted,feedbackAccepted:$accepted,feedbackRejected:$rejectedFeedback,feedbackExpired:$expiredFeedback,feedbackCensored:$censoredFeedback,feedbackAttributionFailed:$attributionFailed,feedbackRuntimeError:$runtimeError,feedbackDuplicateSuppressed:$duplicateSuppressed,feedbackDeadLettered:$deadLettered,feedbackLedger:$ledger,feedbackEvents:$events,delayedCompleted:$completed,delayedExpired:$expired,delayedRejected:$rejected,errors:$errors,candidateFailures:$failures,recentRewards:$rewards,recentRewardMedian:$recentMedian,window:$training,trainingWindow:$training,evaluationWindow:$evaluation,legacyEvaluationCompatibility:$legacyEvaluation,lastReward:($rewards[-1] // null),rollingReward:(if ($rewards|length)>0 then ($rewards|add/length) else null end),nativeReward:($evaluation|map(select(.nativeReward|type=="number")|.nativeReward)|if length>0 then add/length else null end),rillReward:($evaluation|map(select(.rillReward|type=="number")|.rillReward)|if length>0 then add/length else null end),rewardDelta:$meanDelta,medianRewardDelta:$medianDelta,shadowRegret:($evaluation|map(select((.rewardDelta|type=="number") and .rewardDelta<0)|-.rewardDelta)|add//0),disagreements:$dis,disagreementWin:$wins,disagreementLoss:$losses,disagreementTie:$ties,disagreementWinRate:(if $dis>0 then $wins/$dis else null end),recentWindowErrors:$trainingErrors,windowSize:($training|length),trainingWindowSize:($training|length),newestTrainingAt:(if $newestTraining==0 then null else $newestTraining end),trainingMaxAgeSeconds:$trainingMaxAge,evaluationWindowSize:($evaluation|length),evaluationCount:$evalCount,severeRegressionCount:$severe,trainingHealth:$trainingHealth,evaluationHealth:$evalHealth,minFeedbackSamples:$minimum,minDisagreementSamples:10,evaluationFreshAt:(if $freshAt==0 then null else $freshAt end),evaluationMaxAgeSeconds:$maxAge,qualificationRevalidationRequired:$revalidationRequired,revalidationBaselineAt:(if $revalidationBaseline==0 then null else $revalidationBaseline end),revalidationCompletedAt:(if $revalidationCompletedAt=="" then null else ($revalidationCompletedAt|tonumber) end),updatedAt:(now|floor)}' \
      | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE"
}

cfip_rill_pending_count() {
    [[ -s "$CFIP_RILL_PENDING_FILE" ]] && jq 'length' "$CFIP_RILL_PENDING_FILE" 2>/dev/null || printf 0
}

cfip_rill_quarantine_pending_queue() {
    local stamp quarantine
    stamp="$(date +%Y%m%d%H%M%S)"
    quarantine="$(cfip_unique_path "${CFIP_RILL_PENDING_FILE}.quarantine.${stamp}")"
    mv "$CFIP_RILL_PENDING_FILE" "$quarantine" || return 1
    printf '[]\n' | cfip_atomic_write "$CFIP_RILL_PENDING_FILE" array
    cfip_log "Rill pending queue quarantined: invalid_or_corrupt ($quarantine)"
}

cfip_rill_runtime_call() {
    local request="$1" schema="${2:-}" response request_file response_file stderr_file rc=0 response_bytes call_dir
    local state_path="$CFIP_RILL_STATE" readonly_dir=""
    [[ -x "$CFIP_RILL_RUNTIME" ]] || return 3
    [[ -n "$schema" ]] || { schema="$(cfip_rill_schema_hash)" || return 4; }
    if [[ "${CFIP_RILL_READONLY:-false}" == true ]]; then
        # Read-only callers operate on a private copy; Runtime state must not
        # be created or mutated by status/diagnostics. Before the first real
        # candidate run there may be no snapshot yet; use a private, absent
        # state path so a read-only handshake can still verify the runtime.
        readonly_dir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-rill-readonly.XXXXXX")" || return 4
        if [[ -e "$state_path" || -L "$state_path" ]]; then
            [[ -f "$state_path" && ! -L "$state_path" ]] || { rm -rf "$readonly_dir"; return 10; }
            cp -p "$state_path" "$readonly_dir/state" || { rm -rf "$readonly_dir"; return 10; }
        fi
        state_path="$readonly_dir/state"
    else
        cfip_rill_prepare_state || return 10
        mkdir -p "${CFIP_RILL_STATE%/*}"
    fi
    # One temp directory per call beats three mktemp invocations; the three
    # paths are then created by shell redirection.
    call_dir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-rill-call.XXXXXX")" || { rm -rf "$readonly_dir"; return 4; }
    request_file="$call_dir/request"; response_file="$call_dir/response"; stderr_file="$call_dir/stderr"
    printf '%s\n' "$request" >"$request_file"
    cfip_rill_run_captured "$response_file" "$stderr_file" preview-serve \
      cfip_run_with_timeout "${CFIP_RILL_TIMEOUT_S:-2}" sh -c 'cat "$1" | "$2" preview-serve --state "$3" --feature-schema-hash "$4" --model-generation "$5"' \
      sh "$request_file" "$CFIP_RILL_RUNTIME" "$state_path" "$schema" "$CFIP_RILL_MODEL_GENERATION" || rc=$?
    response_bytes="$(wc -c <"$response_file" 2>/dev/null || printf 0)"
    rm -rf "$readonly_dir"
    if ((rc != 0)); then rm -rf "$call_dir"; return "$rc"; fi
    if ((response_bytes > 262144)); then rm -rf "$call_dir"; return 8; fi
    response="$(<"$response_file")"; rm -rf "$call_dir"
    [[ -n "$response" ]] || return 6
    printf '%s' "$response"
}

cfip_rill_health_json() {
    local schema="${1:-}" request response
    [[ -n "$schema" ]] || { schema="$(cfip_rill_schema_hash 2>/dev/null || true)"; }
    [[ -n "$schema" ]] || return 1
    request="$(jq -cn --arg id "health-${CFIP_RUN_ID:-status}" --arg schema "$schema" --arg partition "$CFIP_RILL_PARTITION_KEY" \
      '{requestId:$id,apiVersion:3,clientIdentity:{name:"cloudflare-ip",version:"2.0.0"},partitionKey:$partition,featureSchemaHash:$schema,modelGeneration:2,stateGeneration:0,payloadLimit:1048576,request:{method:"health"}}')"
    response="$(cfip_rill_runtime_call "$request" "$schema" 2>/dev/null || true)"
    jq -e '.response.kind=="health" and (.response.status|type)=="string"' <<<"$response" >/dev/null 2>&1 || return 1
    printf '%s' "$response"
}

cfip_rill_status_json() {
    local request response health inspect schema qualification meta history_count pending partition context aggregate package_channel now max_age stale_age tmpdir rc=0 last_effective qualified_now
    partition="$CFIP_RILL_CANDIDATE_PARTITION_KEY"
    cfip_rill_normalize_legacy_statistics || true
    # Two unrelated channels meet in this payload and must never be conflated:
    #   packageChannel  which Runtime *package* is installed (stable /
    #                   legacy-preview / unknown). Only this gates Rill.
    #   protocolChannel the wire surface the Runtime answers on (preview-serve
    #                   and org.rill.preview.* today). A Stable package still
    #                   speaks the "preview" protocol, so this value says
    #                   nothing about the package; it is null whenever no
    #                   Runtime was consulted.
    package_channel="$(cfip_rill_runtime_channel 2>/dev/null || printf unknown)"
    if [[ "${CFIP_RILL_ENABLED:-false}" != true || "${CFIP_RILL_MODE:-off}" == off ]]; then
        jq -cn --arg partition "$partition" --arg package "$package_channel" '{available:false,state:"disabled",mode:"off",protocolChannel:null,packageChannel:$package,partitionKey:$partition,featureSchemaVersion:2,modelGeneration:2}'
        return 0
    fi
    if [[ ! -x "${CFIP_RILL_RUNTIME:-/usr/bin/rill-runtime}" ]]; then
        jq -cn --arg mode "$CFIP_RILL_MODE" --arg partition "$partition" --arg package "$package_channel" '{available:false,state:"not-installed",mode:$mode,protocolChannel:null,packageChannel:$package,partitionKey:$partition,featureSchemaVersion:2,modelGeneration:2,runtimePath:"/usr/bin/rill-runtime",runtimeInstallHint:"Install the stable rill-runtime package matching the OpenWrt release and CPU architecture."}'
        return 0
    fi
    schema="$(cfip_rill_schema_hash 2>/dev/null || true)"
    [[ -n "$schema" ]] || { jq -cn --arg mode "$CFIP_RILL_MODE" --arg partition "$partition" --arg package "$package_channel" '{available:false,state:"schema-unavailable",mode:$mode,protocolChannel:null,packageChannel:$package,partitionKey:$partition}'; return 0; }
    # handshake, health and inspect each call cfip_run_with_timeout inside their
    # own $(...), so a capability decision made down there dies with the
    # subshell: every call would re-probe fractional sleep (100 ms per probe on
    # devices that support it). Decide once here, in the common parent, and
    # export it so all three calls inherit the answer.
    cfip_watchdog_tick_init
    export CFIP_WATCHDOG_TICK CFIP_SLEEP_FRACTIONAL
    request="$(jq -cn --arg id "status-${CFIP_RUN_ID:-status}" --arg schema "$schema" --arg partition "$CFIP_RILL_PARTITION_KEY" \
      '{requestId:$id,apiVersion:3,clientIdentity:{name:"cloudflare-ip",version:"2.0.0"},partitionKey:$partition,featureSchemaHash:$schema,modelGeneration:2,stateGeneration:0,payloadLimit:1048576,request:{method:"handshake"}}')"
    response="$(cfip_rill_runtime_call "$request" "$schema" 2>/dev/null || true)"
    qualification="$(cfip_rill_qualification_json)"; meta='{}'; [[ -s "$CFIP_RILL_STATE_META_FILE" ]] && meta="$(<"$CFIP_RILL_STATE_META_FILE")"
    # learningState shares one source with the runtime gate. A half-migrated
    # file keeps `state=guarded-assisted` (or `shadow-qualified`) while
    # `cfip_rill_qualified` already refuses it, so deriving the display state
    # from the stored fields alone reported a false "assisted" during the
    # window between the qualification downgrade and the fingerprint commit.
    qualified_now=false
    if cfip_rill_qualified; then qualified_now=true; fi
    # The configured mode is not what the last run actually did. Keep the two
    # separate so the UI never reports "assisted" after a Native fallback.
    last_effective="$(jq -r '.decision.effectiveMode // empty' "${CFIP_STATUS_FILE:-$CFIP_RILL_BASE_DIR/status.json}" 2>/dev/null || true)"
    context="$(cfip_rill_context_json 2>/dev/null || printf '{}')"
    aggregate="$(cfip_rill_evidence_aggregate_json "$context" "$meta" 2>/dev/null || printf '{}')"
    history_count="$(cfip_rill_history_count)"; pending="$(cfip_rill_pending_count)"
    now="$(cfip_rill_now_seconds)"
    max_age="${CFIP_RILL_EVALUATION_MAX_AGE_SECONDS:-86400}"; [[ "$max_age" =~ ^[1-9][0-9]*$ ]] || max_age=86400
    stale_age="${CFIP_RILL_EVALUATION_STALE_SECONDS:-604800}"; [[ "$stale_age" =~ ^[1-9][0-9]*$ ]] || stale_age=604800
    ((stale_age >= max_age)) || stale_age="$max_age"
    # Hand all inputs to a single jq process. Passing them through temp files
    # (created by shell redirection) avoids the five process substitutions and
    # keeps large payloads off the argv limit.
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-rill-status.XXXXXX")" || return 4
    printf '%s' "$qualification" >"$tmpdir/q"
    printf '%s' "$meta" >"$tmpdir/m"
    printf '%s' "$context" >"$tmpdir/ctx"
    printf '%s' "$aggregate" >"$tmpdir/agg"
    if jq -e --arg id "status-${CFIP_RUN_ID:-status}" --arg schema "$schema" \
      '.requestId==$id and .response.kind=="handshake" and .apiVersion==3 and (.response.capabilities|type=="array") and .response.featureSchemaHash==$schema and (.response.capabilities|index("org.rill.preview.decide")) and (.response.capabilities|index("org.rill.preview.feedback")) and .response.handlerApiVersion==2' <<<"$response" >/dev/null 2>&1; then
        health="$(cfip_rill_health_json "$schema" 2>/dev/null || true)"
        health="$(jq -c 'if .response.kind == "health" and (.response.status|type) == "string" then {status:.response.status,healthy:(.response.healthy // false),reasonCodes:(.response.reasonCodes // [])} else {status:"unknown",healthy:false,reasonCodes:[]} end' <<<"$health" 2>/dev/null || printf '{"status":"unknown","healthy":false,"reasonCodes":[]}')"
        inspect="$(cfip_rill_inspect_json "$schema" 2>/dev/null || printf '{}')"
        printf '%s' "$health" >"$tmpdir/h"
        printf '%s' "$inspect" >"$tmpdir/i"
        printf '%s' "$response" >"$tmpdir/s"
        # One jq pass derives health, resource pressure, freshness and the
        # status payload; the five former q/extraction calls are folded in.
        jq -cn --arg mode "$CFIP_RILL_MODE" --arg partition "$partition" --arg schema "$schema" --arg package "$package_channel" --arg lastEffective "$last_effective" \
          --argjson qualifiedNow "$qualified_now" \
          --argjson pending "$pending" --argjson historyCount "$history_count" --argjson now "$now" --argjson maxAge "$max_age" --argjson staleAge "$stale_age" \
          --slurpfile _s "$tmpdir/s" --slurpfile _h "$tmpdir/h" --slurpfile _i "$tmpdir/i" \
          --slurpfile _q "$tmpdir/q" --slurpfile _m "$tmpdir/m" --slurpfile _ctx "$tmpdir/ctx" --slurpfile _agg "$tmpdir/agg" '
          def near($used;$limit): (($limit|type)=="number" and $limit>0 and ($used|type)=="number" and ($used*10 >= $limit*9));
          ($_s[0]) as $s | ($_h[0]) as $health | ($_i[0]) as $inspect |
          ($_q[0]) as $q | ($_m[0]) as $m | ($_ctx[0]) as $context | ($_agg[0]) as $aggregate |
          (if ($health.status=="resource_pressure") or any($health.reasonCodes[]?; .=="resource_pressure") then true
           else (near($inspect.resourceUtilization.stateBytes;$inspect.resourceProfile.maxModelStateBytes)
             or near($inspect.resourceUtilization.pendingDecisions;$inspect.resourceProfile.maxPendingDecisions)
             or near($inspect.resourceUtilization.completedDecisions;$inspect.resourceProfile.maxCompletedDecisions)) end) as $resourcePressure |
          (($health.reasonCodes // []) + (if $resourcePressure then ["resource_pressure"] else [] end) | unique) as $reasonCodes |
          (if $resourcePressure then "resource_pressure" else $health.status end) as $healthStatus |
          (($q.evaluationWindow // []) as $w | ([$w[]? | select(.comparisonResult=="win" or .comparisonResult=="tie" or .comparisonResult=="loss") | .at] | max // 0)) as $windowLatest |
          (($q.evaluationFreshAt // $windowLatest) // 0) as $latest |
          (if (($latest|type)!="number") or ($latest|floor)!=$latest or $latest<=0 then "none"
           elif ([($now-$latest),0]|max)<=$maxAge then "fresh"
           elif ([($now-$latest),0]|max)<=$staleAge then "stale"
           else "expired" end) as $freshness |
          ($q.qualificationRevalidationRequired//false) as $revalidationPending |
          (($m.contextMigrated==true) and (($q.revalidationCompletedAt|type)!="number")) as $migrationUnverified |
          (if $m.resetRequired==true then
             (if $m.resetReason=="invalid_or_legacy_snapshot" and $health.healthy then "recovering" else "attention" end)
           elif $resourcePressure or ($health.healthy|not) or $mode=="off" then "native"
           elif ($revalidationPending or $migrationUnverified) and ($qualifiedNow|not) then "learning"
           elif $qualifiedNow then
             (if $mode=="shadow" then "observe"
              elif $lastEffective=="assisted" then "assisted"
              else "native" end)
           elif ($q.state=="shadow-qualified" or $q.state=="guarded-assisted") then "native"
           else "learning" end) as $learningState |
          {available:true,state:(if $resourcePressure or ($health.healthy|not) then "degraded" else "healthy" end),protocolChannel:($s.response.channel//null),packageChannel:$package,partitionKey:$partition,mode:$mode,runtimeVersion:$s.runtimeIdentity.version,runtimeApiVersion:$s.apiVersion,capabilities:$s.response.capabilities,featureSchemaVersion:2,featureSchemaHash:$schema,modelGeneration:$s.modelGeneration,stateGeneration:$s.stateGeneration,handlerApiVersion:$s.response.handlerApiVersion,health:$healthStatus,healthHealthy:($health.healthy and ($resourcePressure|not)),healthReasonCodes:$reasonCodes,qualificationState:(if $m.resetRequired==true then "reset-required" else ($q.state//"cold") end),learningState:$learningState,learningReason:(if $learningState=="recovering" then "verified_recovery_in_progress" elif $learningState=="attention" then ($m.resetReason//"runtime_attention") elif $learningState=="learning" then (if ($revalidationPending or $migrationUnverified) then "context_migration_revalidation" else "qualification_in_progress" end) elif $learningState=="native" then (if $resourcePressure then "resource_pressure" elif ($health.healthy|not) then "runtime_unhealthy" elif $mode=="off" then "automatic_disabled" elif ($qualifiedNow|not) then "qualification_not_verified" else "last_run_not_assisted" end) elif $learningState=="observe" then "observe_only_mode" else "qualified" end),runtimeQualified:$qualifiedNow,validFeedback:($q.validFeedback//0),attributedFeedback:($q.attributedFeedback//0),feedbackAttempted:($q.feedbackAttempted//0),feedbackAccepted:($q.feedbackAccepted//0),feedbackRejected:($q.feedbackRejected//0),feedbackExpired:($q.feedbackExpired//0),feedbackCensored:($q.feedbackCensored//0),feedbackAttributionFailed:($q.feedbackAttributionFailed//0),feedbackRuntimeError:($q.feedbackRuntimeError//0),feedbackDuplicateSuppressed:($q.feedbackDuplicateSuppressed//0),feedbackDeadLettered:($q.feedbackDeadLettered//0),qualificationRevalidationRequired:$revalidationPending,revalidationBaselineAt:($q.revalidationBaselineAt//null),contextMigratedAt:($q.contextMigratedAt//$m.contextMigratedAt//null),delayedCompleted:($q.delayedCompleted//0),delayedExpired:($q.delayedExpired//0),delayedRejected:($q.delayedRejected//0),candidateFailures:($q.candidateFailures//0),trainingHealth:($q.trainingHealth//"unknown"),evaluationHealth:($q.evaluationHealth//"insufficient"),qualificationFreshness:$freshness,trainingWindowSize:($q.trainingWindowSize//($q.window|length)),evaluationWindowSize:($q.evaluationWindowSize//($q.evaluationWindow|length)),evaluationCount:($q.evaluationCount//0),lastReward:($q.lastReward//null),rollingReward:($q.rollingReward//null),nativeReward:($q.nativeReward//null),rillReward:($q.rillReward//null),rewardDelta:($q.rewardDelta//null),shadowRegret:($q.shadowRegret//0),disagreements:($q.disagreements//0),disagreementWinRate:($q.disagreementWinRate//null),pendingDelayedFeedback:$pending,candidateHistoryCount:$historyCount,lastResetReason:($m.resetReason//null),resetRequired:($m.resetRequired//false),resourcePressure:$resourcePressure,inspect:$inspect,learningContext:$context,evidenceAggregate:$aggregate,contextChangedAt:($m.contextChangedAt//null),contextChanged:($m.contextChanged//false),contextTransitionPending:($m.contextTransitionPending//false),contextLineageId:($m.lineageId//null),confidenceLevel:($q.lastDecisionConfidenceLevel//null),confidenceReasons:($q.lastDecisionConfidenceReasons//[])}
        ' || rc=$?
    else
        jq -cn --arg mode "$CFIP_RILL_MODE" --arg partition "$partition" --arg package "$package_channel" --argjson pending "$pending" \
          --slurpfile _q "$tmpdir/q" --slurpfile _m "$tmpdir/m" --slurpfile _ctx "$tmpdir/ctx" --slurpfile _agg "$tmpdir/agg" '
          ($_q[0]) as $q | ($_m[0]) as $m | ($_ctx[0]) as $context | ($_agg[0]) as $aggregate |
          {available:false,state:"incompatible",protocolChannel:null,packageChannel:$package,partitionKey:$partition,mode:$mode,runtimeApiVersion:3,featureSchemaVersion:2,modelGeneration:2,qualificationState:(if $m.resetRequired==true then "reset-required" else $q.state end),learningState:(if $mode=="off" then "native" else "attention" end),learningReason:(if $mode=="off" then "automatic_disabled" else "runtime_incompatible" end),runtimeQualified:false,qualificationFreshness:null,pendingDelayedFeedback:$pending,lastResetReason:($m.resetReason//null),resetRequired:($m.resetRequired//false),validFeedback:($q.validFeedback//0),attributedFeedback:($q.attributedFeedback//0),feedbackAttempted:($q.feedbackAttempted//0),feedbackAccepted:($q.feedbackAccepted//0),feedbackRejected:($q.feedbackRejected//0),feedbackExpired:($q.feedbackExpired//0),feedbackCensored:($q.feedbackCensored//0),feedbackAttributionFailed:($q.feedbackAttributionFailed//0),feedbackRuntimeError:($q.feedbackRuntimeError//0),feedbackDuplicateSuppressed:($q.feedbackDuplicateSuppressed//0),qualificationRevalidationRequired:($q.qualificationRevalidationRequired//false),learningContext:$context,evidenceAggregate:$aggregate,contextChangedAt:($m.contextChangedAt//null),contextChanged:($m.contextChanged//false),contextTransitionPending:($m.contextTransitionPending//false),contextLineageId:($m.lineageId//null),confidenceLevel:($q.lastDecisionConfidenceLevel//null),confidenceReasons:($q.lastDecisionConfidenceReasons//[])}
        ' || rc=$?
    fi
    rm -rf "$tmpdir"
    return "$rc"
}

cfip_rill_actions_json() {
    local history prefix_history now
    history="$(cfip_rill_history_json)"; prefix_history="$(cfip_rill_prefix_history_json)"; now="$(date +%s)"
    jq -c --slurpfile _h <(printf '%s' "$history") --slurpfile _ph <(printf '%s' "$prefix_history") --argjson now "$now" '
      ($_h[0]) as $history | ($_ph[0]) as $prefixHistory |
      def n($v;$fallback): if ($v|type)=="number" and ($v|isfinite) then $v else $fallback end;
      def clamp($v;$fallback;$lo;$hi): (n($v;$fallback) | if . < $lo then $lo elif . > $hi then $hi else . end);
      def ms($v): clamp($v;10000;0;10000)/10000;
      def samples($v): (($v|map(select(type=="number"))|sort) // []);
      [.[] as $candidate |
        ($history[($candidate.ip|tostring)] // {}) as $h |
        ($prefixHistory[($candidate.prefixKey // "")] // {}) as $ph |
        (samples($h.latencySamples // [])) as $lat |
        ($lat|length) as $len |
        (if $len>0 then $lat[($len-1)/2|floor] else 10000 end) as $median |
        (if $len>0 then $lat[([$len*0.95|floor, $len-1]|min)] else 10000 end) as $p95 |
        {id:($candidate.ip|tostring),features:[
          ms($candidate.avgLatencyMs), clamp($candidate.downloadMBps;0;0;10000)/100,
          clamp($candidate.lossRate;1;0;1), ms($candidate.probeSummary.connectMs), ms($candidate.probeSummary.tlsMs),
          ms($candidate.probeSummary.ttfbMs), ms($candidate.probeSummary.totalMs), clamp($candidate.cfstRank;128;1;128)/128,
          (if $candidate.family=="ipv6" then 1 else 0 end), clamp($candidate.sourceCount;0;0;16)/16,
          (if $candidate.sourceStale==true then 1 else 0 end),
          (if any($candidate.sources[]?; tostring|ascii_downcase|contains("official")) then 1 else 0 end),
          (if any($candidate.sources[]?; tostring|ascii_downcase|contains("community")) then 1 else 0 end),
          (if any($candidate.sources[]?; tostring|ascii_downcase|contains("manual")) then 1 else 0 end),
          (if (($h.successCount//0)+($h.failureCount//0)) > 0 then clamp((($h.successCount//0) / (($h.successCount//0)+($h.failureCount//0)));0.5;0;1) else 0.5 end),
          (if (($h.successCount//0)+($h.failureCount//0)) > 0 then clamp((($h.failureCount//0) / (($h.successCount//0)+($h.failureCount//0)));0.5;0;1) else 0.5 end),
          clamp($median;10000;0;10000)/10000, clamp($p95;10000;0;10000)/10000,
          clamp($h.consecutiveFailures;0;0;10)/10, clamp((($now-($h.lastSeen//$now))/86400);1;0;1),
          (if $h.lastSelected==true then 1 else 0 end),
          (if (($ph.samples//0)>0) then
            ([1-(($now-($ph.lastSeen//0))/604800),0]|max) as $freshness |
            clamp((0.5 + ((($ph.successRate//0.5)-0.5) * $freshness) - ([($ph.consecutiveFailures//0),3]|min)*0.05*$freshness);0.5;0;1)
           else 0.5 end)
        ]}]
    ' "$1"
}

cfip_rill_rank_shadow() (
    local native_json="$1" output="$2" scope_json="${3:-}" request tmp stderr_file rc=0 response_bytes rill_set schema actions selected_id generation scores action_scope=native native_set_sorted scope_set_sorted
    [[ "${CFIP_RILL_ENABLED:-false}" == true && "${CFIP_RILL_MODE:-off}" != off ]] || return 2
    [[ -x "$CFIP_RILL_RUNTIME" ]] || return 3
    CFIP_RILL_PARTITION_KEY="$CFIP_RILL_CANDIDATE_PARTITION_KEY"
    cfip_rill_prepare_state || return 10
    schema="$(cfip_rill_schema_hash)" || return 4
    # Assisted mode offers the Runtime only the validated safe envelope, so a
    # safety filter can never rewrite the Runtime choice after the decision was
    # made. Every scope entry must still be a real Native candidate.
    if [[ -z "$scope_json" || ! -s "$scope_json" ]]; then
        scope_json="$native_json"
    else
        action_scope=safe
        native_set_sorted="$(jq -c '[.[].ip|tostring]|sort' "$native_json")"
        scope_set_sorted="$(jq -c '[.[].ip|tostring]|sort' "$scope_json")"
        jq -en --argjson scope "$scope_set_sorted" --argjson native "$native_set_sorted" '($scope|type)=="array" and ($scope|length)>0 and (($scope-$native)|length)==0' >/dev/null || return 4
    fi
    actions="$(cfip_rill_actions_json "$scope_json")" || return 4
    request="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-request.XXXXXX")" || return 4
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-response.XXXXXX")" || { rm -f "$request"; return 4; }
    stderr_file="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-stderr.XXXXXX")" || { rm -f "$request" "$tmp"; return 4; }
    jq -cn --arg id "decision-$CFIP_RUN_ID" --arg schema "$schema" --arg partition "$CFIP_RILL_PARTITION_KEY" --argjson generation "$(cfip_rill_state_generation)" --argjson actions "$actions" \
      '{requestId:$id,apiVersion:3,clientIdentity:{name:"cloudflare-ip",version:"2.0.0"},partitionKey:$partition,capability:"org.rill.preview.decide",featureSchemaHash:$schema,modelGeneration:2,stateGeneration:$generation,payloadLimit:1048576,request:{method:"decide",context:{actions:$actions}}}' >"$request"
    cfip_rill_run_captured "$tmp" "$stderr_file" decide \
      cfip_run_with_timeout "${CFIP_RILL_TIMEOUT_S:-2}" sh -c 'cat "$1" | "$2" preview-serve --state "$3" --feature-schema-hash "$4" --model-generation "$5"' sh "$request" "$CFIP_RILL_RUNTIME" "$CFIP_RILL_STATE" "$schema" "$CFIP_RILL_MODEL_GENERATION" || rc=$?
    rm -f "$request" "$stderr_file"; response_bytes="$(wc -c <"$tmp" 2>/dev/null || printf 0)"
    if ((rc != 0 || response_bytes > 262144)) || ! jq -e --arg id "decision-$CFIP_RUN_ID" '.requestId==$id and .response.kind=="result" and .response.output.accepted==true and (.response.output.selectedActionId|type=="string") and ((.response.output.selectedActionId|length)>0) and (.response.output.scores|type=="array") and ((.response.output.scores|length)>0) and all(.response.output.scores[]; (.id|type)=="string" and (.score|type=="number"))' "$tmp" >/dev/null 2>&1; then rm -f "$tmp"; return 5; fi
    selected_id="$(jq -r '.response.output.selectedActionId' "$tmp")"; scope_set="$(jq -c '[.[].ip|tostring]|sort' "$scope_json")"; rill_set="$(jq -c '[.response.output.scores[].id]|sort' "$tmp")"
    [[ "$scope_set" == "$rill_set" ]] || { rm -f "$tmp"; return 6; }
    jq -e --arg id "$selected_id" 'any(.[]; (.ip|tostring)==$id)' "$scope_json" >/dev/null || { rm -f "$tmp"; return 7; }
    generation="$(jq -r '.stateGeneration' "$tmp")"; scores="$(jq -c '[.response.output.scores[]] | sort_by(-.score,.id)' "$tmp")"
    jq --arg selected "$selected_id" --arg partition "$CFIP_RILL_PARTITION_KEY" --arg generation "$generation" --arg scopeKind "$action_scope" \
      --slurpfile _cand <(cat "$native_json") --slurpfile _scope <(cat "$scope_json") --slurpfile _scores <(printf '%s' "$scores") \
      '($_cand[0]) as $candidates | ($_scope[0]) as $scope | ($_scores[0]) as $scores |
       {success:true,decisionKind:"candidate",partitionKey:$partition,decisionId:.requestId,
        selectedActionId:$selected,runtimeSelectedActionId:$selected,
        runtimeTopScoredActionId:($scores[0].id // null),
        runtimeDecisionGeneration:(.decisionGeneration // null),
        actionScope:$scopeKind,scopeIps:[$scope[].ip],
        generation:($generation|tonumber),
        candidates:($candidates|map(. as $c | ($scores|to_entries|map(select(.value.id==($c.ip|tostring)))[0]) as $s | $c + {rillScore:($s.value.score//null),rillRank:(if $s then ($s.key+1) else null end),scoreMargin:(if $s and $scores[($s.key+1)] then ($s.value.score-$scores[($s.key+1)].score) else null end)}) | sort_by(.rillRank // 99999)),
        runtimeApiVersion:.apiVersion,shadowCandidateInvariant:true}' "$tmp" >"$output"
    rm -f "$tmp"
)

cfip_rill_shadow_observe() (
    local decision="$1" rill="$2" domains="$3" timeout_s="$4" output="$5" native_outcome="${6:-}" selected candidate probe all_ok=true probes='[]' domain family tmp reward_json native_reward=null rill_reward disagreement=false probe_rc=0 expected_domains=0 measurement_context path_rc
    selected="$(jq -r '.runtimeSelectedActionId // .selectedActionId // empty' "$decision")"; [[ -n "$selected" ]] || return 2
    candidate="$(jq -c --arg id "$selected" '.candidates[]|select((.ip|tostring)==$id)' "$rill" | head -n1)"; [[ -n "$candidate" ]] || return 2
    family="$(jq -r '.family' <<<"$candidate")"
    cfip_rill_prepare_target_path "$selected" "$family" || {
        cfip_rill_censor_observation "$output" measurement_path_unproven shadow; return 2; }
    IFS=',' read -r -a domain_list <<<"$domains"; expected_domains="${#domain_list[@]}"
    for domain in "${domain_list[@]}"; do
        [[ -n "$domain" ]] || continue
        probe_rc=0; probe="$(cfip_probe_one "$selected" "$domain" "$family" "$timeout_s")" || probe_rc=$?
        if ((probe_rc!=0)); then
            cfip_rill_censor_observation "$output" probe_unavailable shadow; return 1
        fi
        if ! jq -e 'type=="object" and (.ip|type)=="string" and (.domain|type)=="string" and (.success|type)=="boolean" and (.connectMs|type)=="number" and (.tlsMs|type)=="number" and (.ttfbMs|type)=="number" and (.totalMs|type)=="number"' <<<"$probe" >/dev/null 2>&1; then
            cfip_rill_censor_observation "$output" probe_evidence_invalid shadow; return 1
        fi
        if declare -F cfip_probe_record_path_blocked >/dev/null 2>&1 && cfip_probe_record_path_blocked "$probe"; then
            cfip_rill_censor_observation "$output" measurement_path_intervention shadow
            return 2
        fi
        probes="$(jq -cn --argjson a "$probes" --argjson p "$probe" --argjson loss "$(jq -r 'if (.lossRate|type)=="number" then .lossRate else null end' <<<"$candidate")" --argjson throughput "$(jq -r '.downloadMBps // 0' <<<"$candidate")" '$a+[$p+{lossRate:$loss,candidateLossRate:$loss,downloadMBps:$throughput}]')"; [[ "$(jq -r '.success' <<<"$probe")" == true ]] || all_ok=false
    done
    if (( $(jq 'length' <<<"$probes") != expected_domains || expected_domains == 0 )); then
        cfip_rill_censor_observation "$output" probe_evidence_invalid shadow; return 1
    fi
    if ! cfip_rill_recheck_target_path; then
        path_rc="$CFIP_RILL_PATH_CHECK_RC"
        cfip_rill_censor_observation "$output" "$([[ "$path_rc" == 2 ]] && printf measurement_path_changed || printf measurement_path_unavailable)" shadow
        return 2
    fi
    measurement_context="$(cfip_rill_measurement_context_json "$selected")"
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-shadow-outcome.XXXXXX")" || return 1
    jq -cn --arg runId "${CFIP_RUN_ID:-}" --arg ip "$selected" --arg decisionId "$(jq -r '.decisionId' "$decision")" --argjson ok "$all_ok" --argjson probes "$probes" --argjson measurement "$measurement_context" \
      '{schemaVersion:2,runId:$runId,decisionId:$decisionId,validated:$ok,candidateOutcome:(if $ok then "success" else "failure" end),hostOutcome:"success",censored:false,observedIp:$ip,decisionActionId:$ip,probes:$probes,measurementContext:$measurement}' >"$tmp"
    reward_json="$(cfip_rill_reward_json "$tmp")"; rill_reward="$(jq -r '.reward' <<<"$reward_json")"
    if [[ -n "$native_outcome" && -s "$native_outcome" ]]; then native_reward="$(cfip_rill_reward_from_outcome "$native_outcome" 2>/dev/null || printf null)"; fi
    [[ "$(jq -r '.observedIp // empty' "$native_outcome" 2>/dev/null || true)" == "$selected" ]] || disagreement=true
    jq --argjson reward "$reward_json" --argjson native "$native_reward" --argjson disagreement "$disagreement" --argjson epsilon "${CFIP_RILL_REWARD_TIE_EPSILON:-0.02}" \
      '. + {reward:$reward.reward,rewardVersion:$reward.rewardVersion,rewardComponents:$reward.components,worstDomain:$reward.worstDomain,rillShadowReward:$reward.reward,nativeCounterfactualReward:(if ($native|type)=="number" then $native else null end),rewardDelta:(if ($native|type)=="number" then ($reward.reward-$native) else null end),comparison:(if ($native|type)!="number" then "unavailable" elif ($reward.reward-$native)>$epsilon then "win" elif ($reward.reward-$native)<(-$epsilon) then "loss" else "tie" end),disagreement:$disagreement}' "$tmp" | cfip_atomic_write "$output"
    rm -f "$tmp"
)

cfip_rill_holdout_due() {
    local decision="$1" interval count native authority fingerprint lineage cadence decision_id last_decision
    [[ "$(jq -r '.effectiveMode // empty' "$decision" 2>/dev/null)" == assisted ]] || return 1
    native="$(jq -r '.nativeOrder[0] // empty' "$decision" 2>/dev/null)"
    authority="$(jq -r '.authorityActionId // empty' "$decision" 2>/dev/null)"
    [[ -n "$native" && -n "$authority" && "$native" != "$authority" ]] || return 1
    interval="${CFIP_RILL_HOLDOUT_INTERVAL:-5}"
    [[ "$interval" =~ ^[1-9][0-9]*$ ]] || interval=5
    fingerprint="$(cfip_rill_context_fingerprint 2>/dev/null || printf '')"; lineage="$(cfip_rill_lineage_id 2>/dev/null || printf '')"
    decision_id="$(jq -r '.decisionId // empty' "$decision" 2>/dev/null || printf '')"
    [[ -n "$decision_id" ]] || decision_id="$(sha256sum "$decision" | awk '{print $1}')"
    cadence='{}'
    [[ -s "$CFIP_RILL_HOLDOUT_STATE_FILE" ]] && cadence="$(jq -c 'if type=="object" then . else {} end' "$CFIP_RILL_HOLDOUT_STATE_FILE" 2>/dev/null || printf '{}')"
    if [[ "$(jq -r '.contextFingerprint // empty' <<<"$cadence")" != "$fingerprint" || "$(jq -r '.stateLineage // empty' <<<"$cadence")" != "$lineage" ]]; then
        cadence="$(jq -cn --arg fp "$fingerprint" --arg lineage "$lineage" '{schemaVersion:1,contextFingerprint:$fp,stateLineage:$lineage,assistedDisagreementCount:0,lastDecisionId:null}')"
    fi
    count="$(jq -r '.assistedDisagreementCount // 0' <<<"$cadence")"; [[ "$count" =~ ^[0-9]+$ ]] || count=0
    last_decision="$(jq -r '.lastDecisionId // empty' <<<"$cadence")"
    if [[ "$last_decision" != "$decision_id" ]]; then
        count=$((count+1))
        jq --arg fp "$fingerprint" --arg lineage "$lineage" --arg decisionId "$decision_id" --argjson count "$count" \
          '. + {schemaVersion:1,contextFingerprint:$fp,stateLineage:$lineage,assistedDisagreementCount:$count,lastDecisionId:$decisionId,updatedAt:(now|floor)}' \
          <<<"$cadence" | cfip_atomic_write "$CFIP_RILL_HOLDOUT_STATE_FILE" || return 1
    fi
    (( count % interval == 0 ))
}

cfip_rill_holdout() (
    local decision="$1" native_json="$2" actual_outcome="$3" domains="$4" timeout_s="$5" output="$6"
    local native family candidate domain probe probes='[]' all_ok=true reward_json actual_reward native_reward epsilon holdout_timeout holdout_deadline budget_unavailable=false probe_unavailable=false error_class expected_domains=0 measurement_context path_rc
    cfip_rill_holdout_due "$decision" || return 2
    native="$(jq -r '.nativeOrder[0] // empty' "$decision")"; [[ -n "$native" ]] || return 2
    epsilon="${CFIP_RILL_REWARD_TIE_EPSILON:-0.02}"
    candidate="$(jq -c --arg ip "$native" '.[]|select((.ip|tostring)==$ip)' "$native_json" | head -n1)"; [[ -n "$candidate" ]] || return 2
    family="$(jq -r '.family // "ipv4"' <<<"$candidate")"
    cfip_rill_prepare_target_path "$native" "$family" || {
        cfip_rill_censor_observation "$output" measurement_path_unproven holdout; return 2; }
    holdout_timeout="${CFIP_RILL_HOLDOUT_TIMEOUT:-$timeout_s}"
    [[ "$holdout_timeout" =~ ^[1-9][0-9]*$ ]] || holdout_timeout="$timeout_s"
    [[ "$holdout_timeout" =~ ^[1-9][0-9]*$ ]] || return 2
    holdout_deadline=$(( $(cfip_monotonic_seconds 2>/dev/null || date +%s) + holdout_timeout ))
    CFIP_MEASUREMENT_DEADLINE="$holdout_deadline"
    IFS=',' read -r -a domain_list <<<"$domains"; expected_domains=0; for domain in "${domain_list[@]}"; do [[ -n "$domain" ]] && expected_domains=$((expected_domains+1)); done
    for domain in "${domain_list[@]}"; do
        [[ -n "$domain" ]] || continue
        probe="$(cfip_probe_one "$native" "$domain" "$family" "$holdout_timeout")" || {
            probe_unavailable=true
            cfip_rill_censor_observation "$output" probe_unavailable holdout
            continue
        }
        if ! cfip_rill_probe_record_valid "$probe"; then
            cfip_rill_censor_observation "$output" probe_evidence_invalid holdout
            return 1
        fi
        if declare -F cfip_probe_record_path_blocked >/dev/null 2>&1 && cfip_probe_record_path_blocked "$probe"; then
            cfip_rill_censor_observation "$output" measurement_path_intervention holdout
            return 2
        elif ! declare -F cfip_probe_record_path_blocked >/dev/null 2>&1; then
            cfip_rill_censor_observation "$output" probe_evidence_invalid holdout
            return 1
        fi
        error_class="$(jq -r '.errorClass // empty' <<<"$probe" 2>/dev/null || printf '')"
        if [[ "$error_class" == measurement_budget || "$error_class" == evaluation_budget_exhausted ]]; then
            budget_unavailable=true
            break
        fi
        probes="$(jq -cn --argjson a "$probes" --argjson p "$probe" --argjson loss "$(jq -r 'if (.lossRate|type)=="number" then .lossRate else null end' <<<"$candidate")" --argjson throughput "$(jq -r '.downloadMBps // 0' <<<"$candidate")" '$a+[$p+{lossRate:$loss,candidateLossRate:$loss,downloadMBps:$throughput}]')"
        [[ "$(jq -r '.success' <<<"$probe")" == true ]] || all_ok=false
    done
    if [[ "$budget_unavailable" == true ]]; then
        jq -cn '{performed:false,reason:"budget_unavailable",feedbackEligible:false,holdoutFailure:false,comparison:"unavailable"}' | cfip_atomic_write "$output"
        return $?
    fi
    [[ "$(jq 'length' <<<"$probes")" == "$expected_domains" && "$expected_domains" -gt 0 ]] || {
        cfip_rill_censor_observation "$output" "$(if [[ "$probe_unavailable" == true ]]; then printf probe_unavailable; else printf no_complete_probe; fi)" holdout
        return $?
    }
    if ! cfip_rill_recheck_target_path; then
        path_rc="$CFIP_RILL_PATH_CHECK_RC"
        cfip_rill_censor_observation "$output" "$([[ "$path_rc" == 2 ]] && printf measurement_path_changed || printf measurement_path_unavailable)" holdout
        return 2
    fi
    measurement_context="$(cfip_rill_measurement_context_json "$native")"
    local tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-holdout.XXXXXX")" || return 1
    jq -cn --arg runId "${CFIP_RUN_ID:-holdout}" --arg ip "$native" --arg decisionId "$(jq -r '.decisionId // empty' "$decision")" --argjson ok "$all_ok" --argjson probes "$probes" --argjson measurement "$measurement_context" \
      '{schemaVersion:2,runId:$runId,decisionId:$decisionId,validated:$ok,candidateOutcome:(if $ok then "success" else "failure" end),hostOutcome:"success",censored:false,observedIp:$ip,decisionActionId:$ip,probes:$probes,holdout:true,measurementContext:$measurement}' >"$tmp"
    reward_json="$(cfip_rill_reward_json "$tmp")"; actual_reward="$(jq -r '.reward // null' "$actual_outcome" 2>/dev/null || printf null)"; native_reward="$(jq -r '.reward // null' <<<"$reward_json")"
    jq -cn --arg native "$native" --argjson performed true --argjson success "$all_ok" --argjson actual "$actual_reward" --argjson holdout "$native_reward" --argjson epsilon "$epsilon" --argjson delta "$(jq -cn --argjson a "$actual_reward" --argjson n "$native_reward" 'if ($a|type)=="number" and ($n|type)=="number" then $a-$n else null end')" \
      '{performed:$performed,evaluationSource:"holdout",nativeTop1:$native,actualCandidateReward:$actual,nativeHoldoutReward:$holdout,rewardDelta:$delta,comparison:(if ($delta|type)!="number" then "unavailable" elif $delta>$epsilon then "win" elif $delta < (-$epsilon) then "loss" else "tie" end),failure:($success|not),holdoutFailure:($success|not),feedbackEligible:false}' | cfip_atomic_write "$output"
    rm -f "$tmp"
)

cfip_rill_record_evaluation() {
    local decision="$1" outcome="$2" holdout="${3:-}" current evaluation_window effective source native_reward rill_reward delta result fingerprint lineage decision_id holdout_performed epsilon
    [[ -s "$decision" && -s "$outcome" ]] || return 1
    [[ -n "$holdout" ]] || holdout='{}'
    [[ -f "$holdout" ]] && holdout="$(cat "$holdout")"
    # A post-commit path/evidence failure is not a Native win/loss/tie and must
    # not enter the qualification window. Cadence state may already advance.
    current="$(cfip_rill_qualification_json)"
    evaluation_window="$(jq -c '.evaluationWindow // []' <<<"$current")"
    epsilon="${CFIP_RILL_REWARD_TIE_EPSILON:-0.02}"
    effective="$(jq -r '.effectiveMode // "off"' "$decision")"
    holdout_performed="$(jq -r '.performed // false' <<<"$holdout" 2>/dev/null || printf false)"
    source=""
    native_reward=null; rill_reward=null; delta=null; result=unavailable
    if jq -e '.censored==true or .observationUnavailable==true' "$outcome" >/dev/null 2>&1; then return 0; fi
    if [[ "$effective" == assisted ]] && jq -e '.censored==true or (.performed==false and .observationUnavailable==true)' <<<"$holdout" >/dev/null 2>&1; then return 0; fi
    if [[ "$effective" == assisted && "$holdout_performed" == true ]]; then
        source=holdout
        native_reward="$(jq -r '.nativeHoldoutReward // null' <<<"$holdout")"
        rill_reward="$(jq -r '.actualCandidateReward // null' <<<"$holdout")"
        delta="$(jq -r '.rewardDelta // null' <<<"$holdout")"
        result="$(jq -r '.comparison // "unavailable"' <<<"$holdout")"
    elif [[ "$effective" == shadow && "$(jq -r '.disagreement // false' "$outcome")" == true ]]; then
        source=shadow
        native_reward="$(jq -r '.nativeCounterfactualReward // null' "$outcome")"
        rill_reward="$(jq -r '.rillShadowReward // .reward // null' "$outcome")"
        delta="$(jq -r '.rewardDelta // null' "$outcome")"
        result="$(jq -r --argjson epsilon "$epsilon" '.comparison // (if (.rewardDelta|type)!="number" then "unavailable" elif .rewardDelta>$epsilon then "win" elif .rewardDelta < (-$epsilon) then "loss" else "tie" end)' "$outcome")"
    else
        return 0
    fi
    [[ "$native_reward" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || native_reward=null
    [[ "$rill_reward" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || rill_reward=null
    [[ "$delta" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || delta=null
    [[ "$result" == win || "$result" == tie || "$result" == loss ]] || result=unavailable
    fingerprint="$(cfip_rill_context_fingerprint 2>/dev/null || printf '')"; lineage="$(cfip_rill_lineage_id 2>/dev/null || printf '')"; decision_id="$(jq -r '.decisionId // empty' "$decision")"
    evaluation_window="$(jq -cn --argjson w "$(jq -c '.evaluationWindow // []' <<<"$current")" --arg source "$source" --arg fp "$fingerprint" --arg lineage "$lineage" --arg decisionId "$decision_id" --argjson native "$native_reward" --argjson rill "$rill_reward" --argjson delta "$delta" --arg result "$result" --argjson holdout "$holdout_performed" --argjson at "$(cfip_rill_now_seconds)" '($w + [{evaluationSource:$source,contextFingerprint:$fp,stateLineage:$lineage,decisionId:$decisionId,nativeReward:$native,rillReward:$rill,rewardDelta:$delta,comparisonResult:$result,holdoutPerformed:$holdout,feedbackEligible:false,at:$at}])[-64:]')"
    jq --argjson evaluation "$evaluation_window" '. + {evaluationWindow:$evaluation,legacyEvaluationCompatibility:false}' <<<"$current" | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE" || return 1
    cfip_rill_record_qualification "" false false false "" "" evaluation
}

cfip_rill_record_evidence() {
    local decision="$1" outcome="$2" holdout="${3:-}" current actual native rill delta result qualification context fp lineage effective requested authority agreement native_top1 holdout_performed holdout_reward feedback_eligible evidence epsilon confidence_level confidence_reasons evaluation_source
    [[ -f "$holdout" ]] && holdout="$(cat "$holdout" 2>/dev/null || printf '{}')"
    [[ -s "$decision" && -s "$outcome" ]] || return 1
    [[ -n "$holdout" ]] || holdout='{}'
    [[ -f "$holdout" ]] && holdout="$(cat "$holdout")"
    cfip_rill_quarantine_evidence_if_invalid || return 1
    current="$(cfip_rill_evidence_json)"
    local effective_mode censor_reason="" reason next_evidence rc
    effective_mode="$(jq -r '.effectiveMode // "off"' "$decision")"
    if jq -e '.censored==true or .observationUnavailable==true' "$outcome" >/dev/null 2>&1; then
        censor_reason="$(jq -r '.reason // "observation_unavailable"' "$outcome")"
    elif [[ "$effective_mode" == assisted ]] && jq -e '.censored==true or .observationUnavailable==true' <<<"$holdout" >/dev/null 2>&1; then
        censor_reason="$(jq -r '.reason // "observation_unavailable"' <<<"$holdout")"
    fi
    if [[ -n "$censor_reason" ]]; then
        reason="$censor_reason"
        next_evidence="$(jq -c --arg runId "${CFIP_RUN_ID:-}" --arg fp "$(cfip_rill_context_fingerprint 2>/dev/null || printf '')" --arg reason "$reason" \
          '. + [{runId:$runId,at:(now|floor),contextFingerprint:$fp,censored:true,evidenceSuccess:false,comparisonResult:"unavailable",evaluationSource:null,feedbackEligible:false,reward:null,rewardDelta:null,censorReason:$reason}] | .[-64:]' <<<"$current")" || return 1
        printf '%s\n' "$next_evidence" >"$CFIP_RILL_EVIDENCE_FILE.censored"
        cfip_rill_write_evidence "$CFIP_RILL_EVIDENCE_FILE.censored"
        rc=$?; rm -f "$CFIP_RILL_EVIDENCE_FILE.censored"
        return "$rc"
    fi
    context="$(cfip_rill_context_json)"; fp="$(cfip_rill_context_fingerprint)"
    actual="$(jq -r '.reward // null' "$outcome" 2>/dev/null || printf null)"
    native="$(jq -r '.nativeCounterfactualReward // null' "$outcome" 2>/dev/null || printf null)"
    rill="$(jq -r '.rillShadowReward // .reward // null' "$outcome" 2>/dev/null || printf null)"
    delta="$(jq -r '.rewardDelta // null' "$outcome" 2>/dev/null || printf null)"
    epsilon="${CFIP_RILL_REWARD_TIE_EPSILON:-0.02}"
    result="$(jq -r --argjson epsilon "$epsilon" '.comparison // (if (.rewardDelta|type)!="number" then "unavailable" elif .rewardDelta>$epsilon then "win" elif .rewardDelta < (-$epsilon) then "loss" else "tie" end)' "$outcome" 2>/dev/null || printf unavailable)"
    requested="$(jq -r '.requestedMode // "off"' "$decision")"; effective="$(jq -r '.effectiveMode // "off"' "$decision")"; authority="$(jq -r '.authorityActionId // empty' "$decision")"; native_top1="$(jq -r '.nativeOrder[0] // empty' "$decision")"; agreement="$(jq -r '.nativeRillTop1Agreement // false' "$decision")"; qualification="$(cfip_rill_qualification_json | jq -r '.state // "cold"')"; lineage="$(cfip_rill_lineage_id 2>/dev/null || printf '')"
    holdout_performed="$(jq -r '.performed // false' <<<"$holdout" 2>/dev/null || printf false)"; holdout_reward="$(jq -r '.nativeHoldoutReward // null' <<<"$holdout" 2>/dev/null || printf null)"; feedback_eligible="$(jq -r 'if has("feedbackEligible") then .feedbackEligible else empty end' "$outcome" 2>/dev/null || true)"; if [[ -z "$feedback_eligible" ]]; then
        # Queueing reads the *outcome* file, never the holdout. Falling back to
        # the holdout outside assisted mode marked every shadow sample "not
        # eligible" even though it was queued for feedback, so the evidence
        # store contradicted the pending queue during a learning audit.
        if [[ "$effective" == assisted ]] && jq -e 'has("feedbackEligible")' <<<"$holdout" >/dev/null 2>&1; then
            feedback_eligible="$(jq -r '.feedbackEligible' <<<"$holdout")"
        else
            feedback_eligible=true
        fi
    fi; [[ "$feedback_eligible" == true ]] || feedback_eligible=false
    if [[ "$effective" == assisted ]]; then
        native="$holdout_reward"
        delta="$(jq -cn --argjson a "$actual" --argjson n "$native" 'if ($a|type)=="number" and ($n|type)=="number" then $a-$n else null end')"
        result="$(jq -rn --argjson d "$delta" --argjson epsilon "$epsilon" 'if ($d|type)!="number" then "unavailable" elif $d>$epsilon then "win" elif $d < (-$epsilon) then "loss" else "tie" end')"
    fi
    confidence_level="$(jq -r '.confidenceLevel // "low"' "$decision" 2>/dev/null || printf low)"; confidence_reasons="$(jq -c '.confidenceReasons // []' "$decision" 2>/dev/null || printf '[]')"
    evaluation_source=null; [[ "$effective" == assisted && "$holdout_performed" == true ]] && evaluation_source=holdout; [[ "$effective" == shadow && "$result" != unavailable ]] && evaluation_source=shadow
    evidence="$(jq -cn --arg runId "${CFIP_RUN_ID:-}" --argjson at "$(date +%s)" --arg fp "$fp" --arg lineage "$lineage" --argjson context "$context" --arg requested "$requested" --arg effective "$effective" --arg nativeTop1 "$native_top1" --arg rillTop1 "$(jq -r '.rillOrder[0] // .runtimeSelectedActionId // .rillSelectedActionId // empty' "$decision")" --arg runtimeSelected "$(jq -r '.runtimeSelectedActionId // .selectedActionId // empty' "$decision")" --arg decisionId "$(jq -r '.decisionId // empty' "$decision")" --arg actionScope "$(jq -r '.actionScope // "native"' "$decision")" --arg authority "$authority" --argjson agreement "$agreement" --argjson holdout "$holdout" --argjson actual "$actual" --argjson native "$native" --argjson rill "$rill" --argjson delta "$delta" --arg result "$result" --argjson stateGeneration "$(jq -r '.generation // 0' "$decision")" --arg qualification "$qualification" --argjson holdoutPerformed "$holdout_performed" --argjson holdoutReward "$holdout_reward" --argjson feedbackEligible "$feedback_eligible" --arg confidenceLevel "$confidence_level" --argjson confidenceReasons "$confidence_reasons" --arg evaluationSource "$evaluation_source" \
      '{runId:$runId,at:$at,contextSchemaVersion:2,contextFingerprint:$fp,stateLineage:$lineage,contextSummary:$context,requestedMode:$requested,effectiveMode:$effective,decisionId:(if $decisionId=="" then null else $decisionId end),actionScope:$actionScope,runtimeSelectedActionId:(if $runtimeSelected=="" then null else $runtimeSelected end),nativeTop1:$nativeTop1,rillTop1:$rillTop1,authorityActionId:$authority,nativeRillTop1Agreement:$agreement,evaluationSource:(if $evaluationSource=="null" then null else $evaluationSource end),holdoutPerformed:$holdoutPerformed,actualReward:$actual,nativeCounterfactualReward:(if ($native|type)=="number" then $native else (if ($holdoutReward|type)=="number" then $holdoutReward else null end) end),rewardDelta:$delta,comparisonResult:$result,holdoutFailure:($holdout.failure//false),feedbackEligible:$feedbackEligible,stateGeneration:$stateGeneration,modelGeneration:2,qualificationState:$qualification,confidenceLevel:$confidenceLevel,confidenceReasons:$confidenceReasons,holdout:$holdout}' )"
    jq --slurpfile item <(printf '%s\n' "$evidence") --argjson limit "$CFIP_RILL_EVIDENCE_LIMIT" '(. + $item)[-$limit:]' <<<"$current" >"$CFIP_RILL_EVIDENCE_FILE.tmp" || return 1
    cfip_rill_write_evidence "$CFIP_RILL_EVIDENCE_FILE.tmp" || { rm -f "$CFIP_RILL_EVIDENCE_FILE.tmp"; return 1; }
    rm -f "$CFIP_RILL_EVIDENCE_FILE.tmp"
    cfip_rill_record_evaluation "$decision" "$outcome" "$holdout" || return 1
    current="$(cfip_rill_qualification_json)"
    jq --arg level "$confidence_level" --argjson reasons "$confidence_reasons" '. + {lastDecisionConfidenceLevel:$level,lastDecisionConfidenceReasons:$reasons}' <<<"$current" | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE"
}

cfip_rill_evidence_aggregate_json() {
    local context="${1:-}" meta="${2:-}" fingerprint
    [[ -n "$context" ]] || context="$(cfip_rill_context_json 2>/dev/null || printf '{}')"
    if [[ -z "$meta" ]]; then
        meta='{}'
        [[ -s "$CFIP_RILL_STATE_META_FILE" ]] && meta="$(<"$CFIP_RILL_STATE_META_FILE")"
    fi
    fingerprint="$(printf '%s' "$context" | sha256sum | awk '{print $1}')"
    cfip_rill_evidence_json | jq --arg fp "$fingerprint" --argjson meta "$meta" --argjson context "$context" '
      def comparable: select(.comparisonResult=="win" or .comparisonResult=="tie" or .comparisonResult=="loss");
      (($meta.lineageId // "") as $raw | if (($raw|type)=="string" and ($raw|length)==64 and all($raw|explode[]; (.>=48 and .<=57) or (.>=97 and .<=102))) then $raw else "" end) as $lineage |
      ($meta.contextChangedAt // null) as $changedAt |
      . as $all | [$all[]|select(.contextFingerprint==$fp and (.stateLineage==$lineage or .stateLineage==null))] as $current | [$current[]|comparable] as $c |
      {comparableDecisions:($c|length),wins:([$c[]|select(.comparisonResult=="win")]|length),ties:([$c[]|select(.comparisonResult=="tie")]|length),losses:([$c[]|select(.comparisonResult=="loss")]|length),winRate:(if ($c|length)>0 then ([$c[]|select(.comparisonResult=="win")]|length)/($c|length) else null end),meanRewardDelta:([$c[]|select(.rewardDelta|type=="number")|.rewardDelta]|if length>0 then add/length else null end),medianRewardDelta:([$c[]|select(.rewardDelta|type=="number")|.rewardDelta]|if length>0 then sort|.[(length-1)/2|floor] else null end),severeRegressionCount:([$c[]|select((.rewardDelta|type=="number") and .rewardDelta < -0.25)]|length),assistedSelections:([$current[]|select(.effectiveMode=="assisted")]|length),holdoutCount:([$current[]|select(.holdoutPerformed==true)]|length),holdoutFailures:([$current[]|select(.holdoutFailure==true)]|length),currentContextFingerprint:(if $fp!="" then $fp else ($current[-1].contextFingerprint // null) end),currentLineageId:(if $lineage!="" then $lineage else null end),contextSummary:$context,contextChangedAt:$changedAt}'
}

# Submit feedback for exactly the action the Runtime decided.
#
# `decisionId` and `runtimeSelectedActionId` are an immutable pair. CFI's own
# final selection (safe filtering, multi-IP diversity) can differ from it, and
# observing a different IP must never reward or punish the original decision.
# In that case the sample is censored and counted as attribution-failed; no
# request is sent. Runtime rejections are classified per code so a permanent
# rejection is not retried forever and never inflates validFeedback.
cfip_rill_feedback() (
    local decision_json="$1" outcome_json="$2" attempt="${3:-0}" request response_file stderr_file rc=0 decision_id selected_id observed_id schema state_generation decision_generation expected_request_id reward candidate_outcome host_outcome delayed partition error_code retryable identity generation_retry=false ledger_status censor_reason=''
    [[ "${CFIP_RILL_ENABLED:-false}" == true && -x "$CFIP_RILL_RUNTIME" ]] || return 0
    decision_id="$(jq -r '.decisionId // empty' "$decision_json" 2>/dev/null || true)"
    # The action the Runtime recorded for this decision, never CFI's later
    # re-selection. Older decision files only carry selectedActionId.
    selected_id="$(jq -r '.runtimeSelectedActionId // .selectedActionId // empty' "$decision_json" 2>/dev/null || true)"
    observed_id="$(jq -r '.observedIp // .decisionActionId // empty' "$outcome_json" 2>/dev/null || true)"
    partition="$(jq -r '.partitionKey // empty' "$decision_json" 2>/dev/null || true)"
    if [[ -n "$partition" && "$partition" != "$CFIP_RILL_CANDIDATE_PARTITION_KEY" ]]; then
        cfip_rill_record_qualification "" false false false "" "" censored "{\"decisionId\":\"${decision_id}\",\"reason\":\"non_candidate_partition\"}"
        cfip_log "Rill feedback censored: non-candidate partition"
        return 12
    fi
    CFIP_RILL_PARTITION_KEY="$CFIP_RILL_CANDIDATE_PARTITION_KEY"
    candidate_outcome="$(jq -r '.candidateOutcome // (if .validated==true then "success" else "unknown" end)' "$outcome_json")"; host_outcome="$(jq -r '.hostOutcome // "success"' "$outcome_json")"
    if [[ "$host_outcome" != success ]]; then
        censor_reason="host_outcome_${host_outcome}"
    elif [[ "$candidate_outcome" == unknown ]]; then
        censor_reason="candidate_outcome_unknown"
    elif [[ "$(jq -r '.censored // false' "$outcome_json")" == true ]]; then
        censor_reason="$(jq -r '.reason // "observation_censored"' "$outcome_json" 2>/dev/null || printf observation_censored)"
    fi
    if [[ -n "$censor_reason" ]]; then
        # The queued observation cannot support attribution (the host result was
        # blocked, the candidate failed or the observation was censored). It is
        # no training sample, but it must be visible instead of disappearing.
        cfip_rill_record_qualification "" false false false "" "$outcome_json" censored "{\"decisionId\":\"${decision_id}\",\"reason\":\"${censor_reason}\"}"
        cfip_log "Rill feedback censored: ${censor_reason}"
        return 13
    fi
    if [[ -z "$decision_id" || -z "$selected_id" ]]; then
        cfip_rill_record_qualification "$candidate_outcome" false false false "" "$outcome_json" censored "{\"decisionId\":\"$decision_id\",\"reason\":\"decision_identity_incomplete\"}"
        cfip_log "Rill feedback censored: decision identity incomplete"
        return 13
    fi
    if [[ "$observed_id" != "$selected_id" ]]; then
        # A legal decision was recorded, but CFI observed another IP (safe
        # envelope or diversity changed the final primary). Attribute nothing.
        cfip_rill_record_qualification "$candidate_outcome" false false false "" "$outcome_json" attribution_failed "{\"decisionId\":\"$decision_id\",\"runtimeSelectedActionId\":\"$selected_id\"}"
        cfip_log "Rill feedback censored: observed action ($observed_id) is not the decision action ($selected_id)"
        return 13
    fi
    ledger_status="$(cfip_rill_feedback_ledger_status "$decision_id")"
    if [[ "$ledger_status" == accepted || "$ledger_status" == rejected || "$ledger_status" == expired ]]; then
        cfip_rill_record_qualification "$candidate_outcome" false false false "" "$outcome_json" duplicate "{\"decisionId\":\"$decision_id\"}"
        return 14
    fi
    schema="$(cfip_rill_schema_hash)" || return 1
    state_generation="$(cfip_rill_state_generation)"
    # Identity keeps the generation the Runtime recorded for the decision, not
    # the (possibly newer) generation used to submit feedback, so rolling-window
    # recovery can link the sample to the exact decision state.
    decision_generation="$(jq -r '.generation // empty' "$decision_json" 2>/dev/null || true)"
    [[ "$decision_generation" =~ ^[0-9]+$ ]] || decision_generation="$state_generation"
    expected_request_id="feedback-${CFIP_RUN_ID:-feedback}"
    reward="$(jq -r '.reward // (if .candidateOutcome=="failure" then -1 else 0 end)' "$outcome_json")"
    [[ "$reward" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || reward=0
    identity="$(jq -cn --slurpfile d "$decision_json" --arg lineage "$(cfip_rill_lineage_id 2>/dev/null || printf '')" --arg fp "$(cfip_rill_context_fingerprint 2>/dev/null || printf '')" --argjson gen "$decision_generation" --arg action "$selected_id" '
      ($d[0]) as $d | {decisionId:($d.decisionId//null),stateLineage:(if $lineage=="" then null else $lineage end),contextFingerprint:(if $fp=="" then null else $fp end),modelGeneration:2,stateGeneration:$gen,runtimeSelectedActionId:$action}')"
    while :; do
        request="$(jq -cn --arg id "$expected_request_id" --arg decisionId "$decision_id" --arg selected "$selected_id" --arg schema "$schema" --arg partition "$CFIP_RILL_PARTITION_KEY" --argjson stateGeneration "$state_generation" --argjson reward "$reward" \
          '{requestId:$id,apiVersion:3,clientIdentity:{name:"cloudflare-ip",version:"2.0.0"},partitionKey:$partition,capability:"org.rill.preview.feedback",featureSchemaHash:$schema,modelGeneration:2,stateGeneration:$stateGeneration,payloadLimit:1048576,request:{method:"feedback",decisionId:$decisionId,selectedActionId:$selected,reward:$reward,outcomeTimeMs:(now*1000|floor),generation:2}}')"
        response_file="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-feedback-response.XXXXXX")" || return 1
        stderr_file="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-stderr.XXXXXX")" || { rm -f "$response_file"; return 1; }
        rc=0
        cfip_rill_run_captured "$response_file" "$stderr_file" feedback \
          cfip_run_with_timeout "${CFIP_RILL_TIMEOUT_S:-2}" sh -c 'printf "%s\n" "$1" | "$2" preview-serve --state "$3" --feature-schema-hash "$4" --model-generation "$5"' sh "$request" "$CFIP_RILL_RUNTIME" "$CFIP_RILL_STATE" "$schema" "$CFIP_RILL_MODEL_GENERATION" || rc=$?
        rm -f "$stderr_file"
        if ((rc != 0)) || ! jq -e --arg id "$expected_request_id" '(.requestId|type)=="string" and .requestId==$id and .apiVersion==3 and ((.response.kind=="result" and .response.output.accepted==true) or (.response.kind=="error" and (.response.error.code|type)=="string"))' "$response_file" >/dev/null 2>&1; then
            cfip_log "Rill feedback response invalid"
            rm -f "$response_file"
            cfip_rill_record_qualification "$candidate_outcome" false false false "" "$outcome_json" runtime_error "$identity"
            ((rc != 0)) && return "$rc"
            return 8
        fi
        if jq -e '.response.kind=="error"' "$response_file" >/dev/null 2>&1; then
            error_code="$(jq -r '.response.error.code' "$response_file")"
            retryable="$(jq -r '.response.error.retryable // false' "$response_file")"
            local server_generation
            server_generation="$(jq -r '.stateGeneration // empty' "$response_file" 2>/dev/null || printf '')"
            rm -f "$response_file"
            case "$error_code" in
                duplicateFeedback)
                    # The Runtime already applied this decision (for example a
                    # previous attempt succeeded before CFI could persist the
                    # ledger). Acknowledge idempotently without a second sample.
                    cfip_rill_record_qualification "$candidate_outcome" false false false "" "$outcome_json" duplicate "$identity"
                    cfip_log "Rill feedback duplicate acknowledged: decision=$decision_id code=duplicateFeedback"
                    return 14
                    ;;
                unknownDecision|invalidDecision)
                    cfip_rill_record_qualification "$candidate_outcome" false false false "" "$outcome_json" rejected "$identity"
                    cfip_log "Rill feedback rejected permanently: code=$error_code"
                    return 9
                    ;;
                stateMismatch)
                    # stateMismatch covers both a stale generation (retryable)
                    # and an action/decision mismatch (permanent). Only a
                    # generation advance justifies one retry.
                    if [[ "$generation_retry" != true && "$server_generation" =~ ^[0-9]+$ ]] && (( server_generation > state_generation )); then
                        generation_retry=true
                        state_generation="$server_generation"
                        identity="$(jq -c --argjson gen "$decision_generation" '.stateGeneration=$gen' <<<"$identity")"
                        cfip_log "Rill feedback generation advanced; retrying once at generation $state_generation"
                        continue
                    fi
                    cfip_rill_record_qualification "$candidate_outcome" false false false "" "$outcome_json" rejected "$identity"
                    cfip_log "Rill feedback rejected: stateMismatch for decision $decision_id"
                    return 9
                    ;;
                *)
                    if [[ "$retryable" == true && "$attempt" -lt "${CFIP_RILL_FEEDBACK_MAX_ATTEMPTS:-5}" ]]; then
                        cfip_rill_record_qualification "$candidate_outcome" false false false "" "$outcome_json" runtime_error "$identity"
                        cfip_log "Rill feedback failed transiently: code=$error_code"
                        return 8
                    fi
                    cfip_rill_record_qualification "$candidate_outcome" false false false "" "$outcome_json" rejected "$identity"
                    cfip_log "Rill feedback rejected permanently: code=$error_code"
                    return 9
                    ;;
            esac
        fi
        rm -f "$response_file"
        break
    done
    cfip_rill_mark_selected "$selected_id"
    delayed="${CFIP_RILL_PROCESSING_DELAYED:-false}"
    cfip_rill_record_qualification "$candidate_outcome" true "$delayed" false "$reward" "$outcome_json" accepted "$identity"
    return 0
)

cfip_rill_queue_feedback() {
    local decision="$1" outcome="$2" domains="${3:-}" queued="$(date +%s)" due="$(($(date +%s)+${CFIP_RILL_DELAYED_FEEDBACK_SECONDS:-600}))" expires="$(($(date +%s)+${CFIP_RILL_DELAYED_FEEDBACK_EXPIRY_SECONDS:-86400}))" current schema lineage partition context context_fp
    if [[ "$(jq -r 'if has("feedbackEligible") then .feedbackEligible else true end' "$outcome" 2>/dev/null || printf true)" != true ]]; then
        cfip_log "Rill feedback suppressed: outcome is not feedback-eligible"
        return 0
    fi
    schema="$(cfip_rill_schema_hash 2>/dev/null || printf '')"; lineage="$(cfip_rill_lineage_id 2>/dev/null || printf '')"
    partition="$CFIP_RILL_CANDIDATE_PARTITION_KEY"
    current='[]'
    if [[ -s "$CFIP_RILL_PENDING_FILE" ]] && jq -e 'type=="array"' "$CFIP_RILL_PENDING_FILE" >/dev/null 2>&1; then
        current="$(cat "$CFIP_RILL_PENDING_FILE")"
    fi
    context="$(cfip_rill_context_json)"; context_fp="$(cfip_rill_context_fingerprint)"
    local updated measurement
    measurement="$(cfip_rill_measurement_context_json "")" || return 1
    updated="$(jq -ce --argjson due "$due" --argjson expires "$expires" --argjson queued "$queued" --arg schema "$schema" --arg lineage "$lineage" --arg partition "$partition" --arg domains "$domains" --arg contextFp "$context_fp" --argjson context "$context" --argjson measurement "$measurement" --slurpfile decision_input "$decision" --slurpfile outcome_input "$outcome" \
      '$decision_input[0] as $decision | $outcome_input[0] as $outcome |
       ($outcome.measurementContext // $measurement) as $measured |
       ($decision.decisionId // "") as $decisionId |
       (if $decisionId == "" then . else map(select((.decision.decisionId // "") != $decisionId and (.decisionId // "") != $decisionId)) end) |
       (. + [{dueAt:$due,expiresAt:$expires,decision:$decision,outcome:($outcome + {measurementContext:$measured}),domains:(if $domains=="" then null else $domains end),queuedAt:$queued,attempts:0,decisionId:(if $decisionId=="" then null else $decisionId end),runtimeSelectedActionId:($decision.runtimeSelectedActionId // $decision.selectedActionId // null),modelGeneration:2,featureSchemaHash:$schema,contextSchemaVersion:2,contextFingerprint:$contextFp,contextSummary:$context,measurementContext:$measured,partitionKey:$partition,stateGeneration:($decision.generation//0),stateLineage:(if $lineage=="" then null else $lineage end)}] | reverse | unique_by(.decision.decisionId // .decisionId // ((.decision.selectedActionId // "") + ":" + ((.stateGeneration // 0)|tostring))) | reverse)[-64:]' <<<"$current")" || return 1
    printf '%s\n' "$updated" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE" array
}

cfip_rill_record_delayed_counter() {
    local field="$1" current
    current="$(cfip_rill_qualification_json)"
    jq --arg field "$field" '(.[$field] //= 0) | .[$field] += 1 | .updatedAt=(now|floor)' <<<"$current" | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE"
}

# A queued item that can never be attributed (expired, context or generation
# changed, partition mismatch, censored observation) is dropped, but it is
# counted in both axes: the feedback lifecycle (`censored`) and the delayed
# queue (`delayedRejected`). Silently discarding it hid real losses.
cfip_rill_pending_censor() {
    local decision_id="$1" reason="$2" identity
    identity="$(jq -cn --arg id "$decision_id" --arg reason "$reason" '{decisionId:$id,reason:$reason}')"
    cfip_rill_record_qualification "" false false false "" "" censored "$identity"
    cfip_rill_record_delayed_counter delayedRejected
}

cfip_rill_refresh_delayed_observation() (
    local decision="$1" original="$2" domains="$3" output="$4" selected expected family domain probe probes='[]' all_ok=true candidate loss throughput reward_json tmp measurement_context path_rc expected_domains=0
    selected="$(jq -r '.observedIp // .decisionActionId // empty' "$original")"; [[ -n "$selected" ]] || return 1
    expected="$(jq -r '.runtimeSelectedActionId // .selectedActionId // empty' "$decision")"
    [[ -z "$expected" || "$expected" == "$selected" ]] || {
        cfip_rill_censor_observation "$output" observation_action_mismatch delayed; return 2; }
    family="$(jq -r '.probes[0].family // empty' "$original")"; [[ -n "$family" ]] || family="$(cfip_ip_family "$selected" 2>/dev/null || printf ipv4)"
    cfip_rill_prepare_target_path "$selected" "$family" || {
        cfip_rill_censor_observation "$output" measurement_path_unproven delayed; return 3; }
    candidate="$(jq -c --arg ip "$selected" '.candidates[]? | select((.ip|tostring)==$ip)' "$decision" 2>/dev/null | head -n1)"
    [[ -n "$candidate" ]] || candidate='{}'
    loss="$(jq -r 'if (.lossRate|type)=="number" then .lossRate else null end' <<<"$candidate")"; throughput="$(jq -r '.downloadMBps // 0' <<<"$candidate")"
    IFS=',' read -r -a domain_list <<<"$domains"
    for domain in "${domain_list[@]}"; do [[ -n "$domain" ]] && expected_domains=$((expected_domains+1)); done
    for domain in "${domain_list[@]}"; do
        [[ -n "$domain" ]] || continue
        probe="$(cfip_probe_one "$selected" "$domain" "$family" "${CFIP_RILL_DELAYED_PROBE_TIMEOUT:-5}")" || {
            cfip_rill_censor_observation "$output" probe_unavailable delayed; return 3; }
        if ! cfip_rill_probe_record_valid "$probe"; then
            cfip_rill_censor_observation "$output" probe_evidence_invalid delayed; return 4
        fi
        if declare -F cfip_probe_record_path_blocked >/dev/null 2>&1 && cfip_probe_record_path_blocked "$probe"; then
            cfip_rill_censor_observation "$output" measurement_path_intervention delayed
            return 2
        fi
        probes="$(jq -cn --argjson a "$probes" --argjson p "$probe" --argjson loss "$loss" --argjson throughput "$throughput" '$a+[$p+{lossRate:$loss,candidateLossRate:$loss,downloadMBps:$throughput}]')"
        [[ "$(jq -r '.success' <<<"$probe")" == true ]] || all_ok=false
    done
    if (( $(jq 'length' <<<"$probes") != expected_domains || expected_domains == 0 )); then
        cfip_rill_censor_observation "$output" probe_evidence_invalid delayed; return 4
    fi
    if ! cfip_rill_recheck_target_path; then
        path_rc="$CFIP_RILL_PATH_CHECK_RC"
        cfip_rill_censor_observation "$output" "$([[ "$path_rc" == 2 ]] && printf measurement_path_changed || printf measurement_path_unavailable)" delayed
        return 3
    fi
    measurement_context="$(cfip_rill_measurement_context_json "$selected")"
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-delayed-outcome.XXXXXX")" || return 1
    jq -cn --arg runId "${CFIP_RUN_ID:-delayed}" --arg ip "$selected" --arg decisionId "$(jq -r '.decisionId // empty' "$decision")" --argjson ok "$all_ok" --argjson probes "$probes" --argjson measurement "$measurement_context" '{schemaVersion:2,runId:$runId,decisionId:$decisionId,validated:$ok,candidateOutcome:(if $ok then "success" else "failure" end),hostOutcome:"success",censored:false,observedIp:$ip,decisionActionId:$ip,probes:$probes,delayedObservation:true,measurementContext:$measurement}' >"$tmp"
    reward_json="$(cfip_rill_reward_json "$tmp")"
    jq --argjson reward "$reward_json" --argjson original "$(cat "$original")" '. + {reward:$reward.reward,rewardVersion:$reward.rewardVersion,rewardComponents:$reward.components,worstDomain:$reward.worstDomain,nativeCounterfactualReward:($original.nativeCounterfactualReward//null),rillShadowReward:$reward.reward,rewardDelta:(if ($original.nativeCounterfactualReward|type)=="number" then $reward.reward-$original.nativeCounterfactualReward else null end),disagreement:($original.disagreement//false)}' "$tmp" | cfip_atomic_write "$output"
    rm -f "$tmp"
)

cfip_rill_pending_target_context() (
    local selected="$1" family="$2"
    cfip_rill_prepare_target_path "$selected" "$family" || return 3
    cfip_rill_recheck_target_path || return 3
    cfip_rill_measurement_context_json "$selected"
)

cfip_rill_dead_letter_queue() {
    local item="$1" current='[]'
    [[ -s "$CFIP_RILL_DEAD_LETTER_FILE" ]] && jq -e 'type=="array"' "$CFIP_RILL_DEAD_LETTER_FILE" >/dev/null 2>&1 && current="$(cat "$CFIP_RILL_DEAD_LETTER_FILE")"
    # Terminal failures are retained for diagnosis instead of being deleted or
    # retried forever. The queue is bounded so a long outage cannot grow state.
    jq -cn --argjson a "$current" --argjson i "$item" '($a + [$i])[-64:]' | cfip_atomic_write "$CFIP_RILL_DEAD_LETTER_FILE" array
}

cfip_rill_process_pending_feedback() {
    [[ -s "$CFIP_RILL_PENDING_FILE" ]] || return 0
    if ! jq -e 'type=="array" and length<=64 and all(.[]; (.decision|type)=="object" and (.outcome|type)=="object" and ((.dueAt|type)=="number") and ((.expiresAt//0|type)=="number"))' "$CFIP_RILL_PENDING_FILE" >/dev/null 2>&1; then
        cfip_rill_quarantine_pending_queue || return 1
        return 0
    fi
    local now current due expires item tmp_decision tmp_outcome refreshed_outcome feedback_rc remaining='[]' domains current_lineage item_lineage item_generation item_partition item_context current_context_fp
    local refresh_rc refresh_reason item_attempts item_decision ledger_status backoff max_attempts
    max_attempts="${CFIP_RILL_FEEDBACK_MAX_ATTEMPTS:-5}"
    [[ "$max_attempts" =~ ^[1-9][0-9]*$ ]] || max_attempts=5
    current="$(cat "$CFIP_RILL_PENDING_FILE" 2>/dev/null || printf '[]')"
    current_lineage="$(cfip_rill_lineage_id 2>/dev/null || printf '')"
    current_context_fp="$(cfip_rill_context_fingerprint 2>/dev/null || printf '')"
    local processed=0
    while IFS= read -r item; do
        if [[ "${CFIP_MAINTENANCE_ACTIVE:-0}" == 1 ]] && cfip_maintenance_should_yield; then
            # Preserve untouched items, including the current one, in order.
            remaining="$(printf '%s\n' "$remaining" "$current" | jq -cs --argjson done "$processed" '.[0] + .[1][$done:]')" || return 1
            break
        fi
        processed=$((processed+1))
        now="$(date +%s)"
        # The ledger is authoritative. A decision that already reached a
        # terminal state (in this process or before a restart) is dropped from
        # the queue without recounting or resending anything.
        item_decision="$(jq -r '.decisionId // .decision.decisionId // empty' <<<"$item")"
        if [[ -n "$item_decision" ]]; then
            ledger_status="$(cfip_rill_feedback_ledger_status "$item_decision")"
            if [[ "$ledger_status" == accepted || "$ledger_status" == rejected || "$ledger_status" == expired ]]; then
                # A duplicate consumption after a restart must be visible, but it
                # must never train or resend the decision.
                cfip_rill_record_qualification "" false false false "" "" duplicate "{\"decisionId\":\"${item_decision}\",\"reason\":\"already_terminal\"}"
                cfip_log "Rill pending feedback already terminal ($ledger_status): $item_decision"
                continue
            fi
        fi
        due="$(jq -r '.dueAt // 0' <<<"$item")"
        if ((due > now)); then remaining="$(jq -cn --argjson a "$remaining" --argjson i "$item" '$a+[$i]')"; continue; fi
        expires="$(jq -r '.expiresAt // 0' <<<"$item")"
        if ((expires > 0 && expires <= now)); then
            cfip_rill_record_qualification "" false true false "" "" expired "{\"decisionId\":\"${item_decision}\",\"reason\":\"expired_before_delivery\"}"
            cfip_log "Rill delayed feedback expired before delivery: $item_decision"
            continue
        fi
        if [[ "$(jq -r '.rejectedReason // empty' <<<"$item")" == context_changed ]]; then
            cfip_rill_pending_censor "$item_decision" context_changed
            cfip_log "Rill delayed feedback rejected: context_changed"
            continue
        fi
        item_partition="$(jq -r '.partitionKey // .decision.partitionKey // empty' <<<"$item")"
        if [[ "$item_partition" != "$CFIP_RILL_CANDIDATE_PARTITION_KEY" ]]; then
            cfip_rill_pending_censor "$item_decision" invalid_partition
            cfip_log "Rill delayed feedback rejected: invalid_partition"
            continue
        fi
        item_context="$(jq -r '.contextFingerprint // empty' <<<"$item")"
        if [[ -n "$item_context" && "$item_context" != "$current_context_fp" ]]; then
            cfip_rill_pending_censor "$item_decision" context_fingerprint_changed
            cfip_log "Rill delayed feedback rejected: context_changed"
            continue
        fi
        CFIP_RILL_PARTITION_KEY="$CFIP_RILL_CANDIDATE_PARTITION_KEY"
        item_lineage="$(jq -r '.stateLineage // empty' <<<"$item")"; item_generation="$(jq -r '.stateGeneration // 0' <<<"$item")"
        if [[ "$(jq -r '.modelGeneration // 0' <<<"$item")" != "$CFIP_RILL_MODEL_GENERATION" || "$(jq -r '.featureSchemaHash // empty' <<<"$item")" != "$(cfip_rill_schema_hash 2>/dev/null || printf '')" ]]; then
            cfip_rill_pending_censor "$item_decision" generation_or_schema_mismatch
            cfip_log "Rill delayed feedback rejected: generation_or_schema_mismatch"
            continue
        fi
        if [[ -n "$item_lineage" && "$item_lineage" != "$current_lineage" ]]; then
            cfip_rill_pending_censor "$item_decision" lineage_mismatch
            cfip_log "Rill delayed feedback rejected: lineage_mismatch"
            continue
        fi
        if [[ -f "${CFIP_RILL_STATE:-}" ]] && ((item_generation > 0 && $(cfip_rill_state_generation) < item_generation)); then
            cfip_rill_pending_censor "$item_decision" state_generation_mismatch
            cfip_log "Rill delayed feedback rejected: state_generation_mismatch"
            continue
        fi
        tmp_decision="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-pending-decision.XXXXXX")"; tmp_outcome="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-pending-outcome.XXXXXX")"
        jq -c '.decision' <<<"$item" >"$tmp_decision"; jq -c '.outcome' <<<"$item" >"$tmp_outcome"
        domains="$(jq -r '.domains // empty' <<<"$item")"
        local item_selected item_family stored_measurement current_measurement comparability_rc=0
        item_selected="$(jq -r '.outcome.observedIp // .outcome.decisionActionId // .decision.selectedActionId // empty' <<<"$item")"
        item_family="$(jq -r '.outcome.probes[0].family // empty' <<<"$item")"
        [[ -n "$item_selected" ]] || {
            cfip_rill_pending_censor "$item_decision" missing_observed_action
            cfip_log "Rill delayed feedback rejected: missing_observed_action"
            rm -f "$tmp_decision" "$tmp_outcome"; continue; }
        if [[ -n "$domains" ]]; then
            refreshed_outcome="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-refreshed-outcome.XXXXXX")"
            if cfip_rill_refresh_delayed_observation "$tmp_decision" "$tmp_outcome" "$domains" "$refreshed_outcome"; then
                mv "$refreshed_outcome" "$tmp_outcome"
            else
                refresh_rc=$?
                refresh_reason="$(jq -r '.reason // empty' "$refreshed_outcome" 2>/dev/null || printf '')"
                if ((refresh_rc==2)); then
                    # Definite intervention or action mismatch is a terminal
                    # censored item; unknown/transient failures stay queued.
                    cfip_rill_pending_censor "$item_decision" "${refresh_reason:-measurement_path_intervention}"
                    cfip_log "Rill delayed feedback suppressed: ${refresh_reason:-measurement_path_intervention}"
                    rm -f "$refreshed_outcome" "$tmp_decision" "$tmp_outcome"
                    continue
                fi
                if [[ -s "$refreshed_outcome" ]]; then
                    item="$(jq -c --arg reason "${refresh_reason:-observation_unavailable}" '. + {lastDeferralReason:$reason,lastDeferredAt:(now|floor),feedbackEligible:false}' <<<"$item")"
                fi
                remaining="$(jq -cn --argjson a "$remaining" --argjson i "$item" '$a+[$i]')"
                rm -f "$refreshed_outcome" "$tmp_decision" "$tmp_outcome"
                continue
            fi
        else
            if ! current_measurement="$(cfip_rill_pending_target_context "$item_selected" "$item_family")"; then
                item="$(jq -c '. + {lastDeferralReason:"measurement_path_unproven",lastDeferredAt:(now|floor)}' <<<"$item")"
                remaining="$(jq -cn --argjson a "$remaining" --argjson i "$item" '$a+[$i]')"
                cfip_log "Rill delayed feedback deferred: target measurement path unproven ($item_selected)"
                rm -f "$tmp_decision" "$tmp_outcome"; continue
            fi
        fi
        if declare -F cfip_probe_records_path_blocked >/dev/null 2>&1 && cfip_probe_records_path_blocked "$tmp_outcome"; then
            cfip_rill_pending_censor "$item_decision" measurement_path_intervention
            cfip_log "Rill delayed feedback suppressed: measurement_path_intervention"
            rm -f "$tmp_decision" "$tmp_outcome"
            continue
        fi
        stored_measurement="$(jq -c '.measurementContext // .outcome.measurementContext // empty' <<<"$item")"
        if [[ -n "$domains" ]]; then current_measurement="$(jq -c '.measurementContext // empty' "$tmp_outcome")"; fi
        if [[ -n "$stored_measurement" && -n "$current_measurement" ]] && ! cfip_rill_measurement_contexts_comparable "$stored_measurement" "$current_measurement"; then
            cfip_rill_pending_censor "$item_decision" measurement_context_changed
            cfip_log "Rill delayed feedback rejected: measurement_context_changed"
            rm -f "$tmp_decision" "$tmp_outcome"; continue
        fi
        if [[ "${CFIP_BYPASS_PROXY:-1}" != 0 && -n "$stored_measurement" ]]; then
            jq -e '.authorityAvailable != true or (.trustedDirect==true and (.pathFingerprint|type=="string") and (.pathFingerprint|length)>0)' <<<"$stored_measurement" >/dev/null 2>&1 || {
                cfip_rill_pending_censor "$item_decision" untrusted_original_measurement
                cfip_log "Rill delayed feedback rejected: untrusted_original_measurement"
                rm -f "$tmp_decision" "$tmp_outcome"; continue; }
        fi
        # A due item can only be delivered through a running, enabled Runtime.
        # cfip_rill_feedback returns 0 for a missing or disabled Runtime, which
        # used to drop the item without any counter: the loss was invisible. It
        # is a censored sample on both axes, and the reason is recorded.
        if [[ "${CFIP_RILL_ENABLED:-false}" != true || "${CFIP_RILL_MODE:-off}" == off ||
              ! -x "${CFIP_RILL_RUNTIME:-/usr/bin/rill-runtime}" ]]; then
            cfip_rill_pending_censor "$item_decision" runtime_unavailable
            cfip_log "Rill delayed feedback censored: runtime_unavailable"
            rm -f "$tmp_decision" "$tmp_outcome"
            continue
        fi
        feedback_rc=0
        item_attempts="$(jq -r '.attempts // 0' <<<"$item")"
        [[ "$item_attempts" =~ ^[0-9]+$ ]] || item_attempts=0
        CFIP_RILL_PROCESSING_DELAYED=true
        cfip_rill_feedback "$tmp_decision" "$tmp_outcome" "$item_attempts" || feedback_rc=$?
        CFIP_RILL_PROCESSING_DELAYED=false
        case "$feedback_rc" in
            0|9|12|13|14)
                # Terminal and already classified once inside
                # cfip_rill_feedback: accepted (0), permanently rejected (9),
                # censored (12, 13) or duplicate (14). A disabled or absent
                # Runtime never reaches this point: it is censored above as
                # runtime_unavailable.
                ;;
            *)
                # Transient failure. Retry with backoff, and stop retrying a
                # payload that never becomes deliverable instead of leaving it
                # in the queue forever. The item is retained for diagnosis.
                item_attempts=$((item_attempts+1))
                if (( item_attempts >= max_attempts )); then
                    item="$(jq -c --argjson attempts "$item_attempts" --argjson at "$now" '. + {attempts:$attempts,lastAttemptAt:$at,lastErrorCode:"attempts_exhausted"}' <<<"$item")"
                    cfip_rill_dead_letter_queue "$item" || cfip_log "Rill feedback dead-letter write deferred"
                    cfip_rill_record_delayed_counter feedbackDeadLettered
                    cfip_log "Rill delayed feedback moved to dead letter after $item_attempts attempts"
                else
                    backoff=$(( 60 * (1 << item_attempts) ))
                    (( backoff > 21600 )) && backoff=21600
                    item="$(jq -c --argjson attempts "$item_attempts" --argjson at "$now" --argjson due "$((now+backoff))" '. + {attempts:$attempts,lastAttemptAt:$at,dueAt:$due,lastErrorCode:"retryable_transport_or_runtime"}' <<<"$item")"
                    remaining="$(jq -cn --argjson a "$remaining" --argjson i "$item" '$a+[$i]')"
                fi
                ;;
        esac
        rm -f "$tmp_decision" "$tmp_outcome"
    done < <(jq -c '.[]?' <<<"$current")
    printf '%s\n' "$remaining" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE" array
}

cfip_rill_inspect_json() {
    local schema="${1:-}" request response
    [[ -n "$schema" ]] || { schema="$(cfip_rill_schema_hash 2>/dev/null || true)"; }
    [[ -n "$schema" ]] || return 1
    request="$(jq -cn --arg id "inspect-${CFIP_RUN_ID:-status}" --arg schema "$schema" --arg partition "$CFIP_RILL_PARTITION_KEY" --argjson generation "$(cfip_rill_state_generation)" \
      '{requestId:$id,apiVersion:3,clientIdentity:{name:"cloudflare-ip",version:"2.0.0"},partitionKey:$partition,capability:"org.rill.preview.inspect",featureSchemaHash:$schema,modelGeneration:2,stateGeneration:$generation,payloadLimit:1048576,request:{method:"inspect"}}')"
    response="$(cfip_rill_runtime_call "$request" "$schema" 2>/dev/null || true)"
    # Validate and extract in one pass; callers only need the summary object.
    jq -c 'if .response.kind == "inspection" and (.response.summary|type) == "object" then .response.summary else {} end' <<<"$response" 2>/dev/null || printf '{}'
}
