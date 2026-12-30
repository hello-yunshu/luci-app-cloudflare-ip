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

# Locate the ucode runtime for the cfip-rill backend. Standalone-sourceable: the
# library directory is derived from BASH_SOURCE.
cfip_rill_cli() {
    local bin lib_dir _name
    if [[ -n "${CFIP_UCODE_BIN:-}" && -x "${CFIP_UCODE_BIN}" ]]; then
        bin="${CFIP_UCODE_BIN}"
    elif bin="$(command -v ucode 2>/dev/null)" && [[ -n "$bin" && -x "$bin" ]]; then
        :
    elif [[ -x /usr/bin/ucode ]]; then
        bin=/usr/bin/ucode
    else
        echo 'ucode is required for CFI rill JSON operations' >&2
        return 1
    fi
    lib_dir="${CFIP_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
    if declare -F cfip_export_cfip_env >/dev/null 2>&1; then cfip_export_cfip_env; fi
    "$bin" "$lib_dir/cfip-rill-cli.uc" "$@"
}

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
    cfip_rill_cli state-generation2 "$CFIP_RILL_STATE" "cloudflare-ip" "$CFIP_RILL_PARTITION_KEY" 2>/dev/null || printf '0'
}

cfip_rill_existing_lineage_id() {
    local meta='{}' lineage
    [[ -s "$CFIP_RILL_STATE_META_FILE" ]] && meta="$(cfip_rill_cli obj-or-empty "$CFIP_RILL_STATE_META_FILE" 2>/dev/null || printf '{}')"
    lineage="$(cfip_rill_cli get lineageId '' <<<"$meta")"
    [[ "$lineage" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s' "$lineage"
}

cfip_rill_lineage_id() {
    local meta='{}' lineage
    lineage="$(cfip_rill_existing_lineage_id 2>/dev/null || true)"
    [[ -n "$lineage" ]] && { printf '%s' "$lineage"; return 0; }
    [[ -s "$CFIP_RILL_STATE_META_FILE" ]] && meta="$(cfip_rill_cli obj-or-empty "$CFIP_RILL_STATE_META_FILE" 2>/dev/null || printf '{}')"
    lineage="$(printf '%s:%s:%s' "${CFIP_RILL_STATE:-}" "$(date +%s%N 2>/dev/null || date +%s)" "${RANDOM:-0}" | sha256sum | awk '{print $1}')"
    printf '%s' "$meta" | cfip_rill_cli merge-obj @stdin lineageId s "$lineage" | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE" || return 1
    printf '%s' "$lineage"
}

cfip_rill_reset_holdout_cadence() {
    local fingerprint="${1:-}" lineage="${2:-}"
    [[ -n "$fingerprint" ]] || fingerprint="$(cfip_rill_context_fingerprint 2>/dev/null || printf '')"
    [[ -n "$lineage" ]] || lineage="$(cfip_rill_lineage_id 2>/dev/null || printf '')"
    cfip_rill_cli holdout-reset "$fingerprint" "$lineage" \
      | cfip_atomic_write "$CFIP_RILL_HOLDOUT_STATE_FILE"
}

cfip_rill_rotate_lineage() {
    local reason="${1:-reset}" lineage meta='{}'
    lineage="$(printf '%s:%s:%s' "${CFIP_RILL_STATE:-}" "$(date +%s%N 2>/dev/null || date +%s)" "${RANDOM:-0}" | sha256sum | awk '{print $1}')"
    [[ -s "$CFIP_RILL_STATE_META_FILE" ]] && meta="$(cfip_rill_cli obj-or-empty "$CFIP_RILL_STATE_META_FILE" 2>/dev/null || printf '{}')"
    printf '%s' "$meta" | cfip_rill_cli merge-obj @stdin resetRequired b false resetReason s "$reason" lineageId s "$lineage" featureSchemaVersion n "$CFIP_RILL_SCHEMA_VERSION" at now "" \
      | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE"
}

cfip_rill_context_json() {
    cfip_rill_cli context-json
}

# Execution comparability is separate from the model/workload context. The
# fingerprint identifies the rules/routes, while mode/uid/gid identify how the
# socket was executed. `targetIp` keeps an item-scoped observation from being
# compared under the main candidate pool's identity.
cfip_rill_measurement_context_json() {
    local target_ip="${1:-}" bypass=true proven=false authority=false
    [[ "${CFIP_BYPASS_PROXY:-1}" != 0 ]] || bypass=false
    [[ "${CFIP_DP_PROVEN:-false}" != true ]] || proven=true
    if declare -F cfip_dp_capture >/dev/null 2>&1 && declare -F cfip_dp_check >/dev/null 2>&1; then authority=true; fi
    cfip_rill_cli measurement-context2 "$bypass" "$proven" "$authority" "$target_ip"
}

cfip_rill_measurement_contexts_comparable() {
    local stored="$1" current="$2"
    cfip_rill_cli comparable-json "$stored" "$current" >/dev/null 2>&1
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
    printf '%s\n' "$(cfip_rill_cli scope-json "$ip" "$family")" >"$scope"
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
    cfip_rill_cli censor-observation "$reason" "$kind" | cfip_atomic_write "$output"
}

cfip_rill_probe_record_valid() {
    local record="$1"
    cfip_rill_cli probe-record-valid <<<"$record" >/dev/null 2>&1
}

# Return the leading Native candidates that carry complete, valid measurement
# evidence. The list is the *only* action scope Assisted mode may ask the
# Runtime to decide over, so a safe filter can never silently replace the
# Runtime's choice after the fact.
cfip_rill_safe_candidates_json() {
    local native="$1" top_k="${2:-${CFIP_RILL_SAFE_TOP_K:-3}}" history="${3:-}"
    [[ -s "$native" ]] || { printf '[]\n'; return 1; }
    [[ "$top_k" =~ ^[1-9][0-9]*$ ]] || top_k=3
    [[ -n "$history" ]] || history="$(cfip_rill_history_json)"
    cfip_rill_cli safe-candidates "$native" "$top_k" "$history"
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
    cfip_rill_cli legacy-equivalent-json "$meta" "$context" >/dev/null 2>&1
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
    if [[ "$(cfip_rill_cli get qualificationRevalidationRequired false <<<"$qualification")" == true ]] && cfip_rill_cli path-type revalidationBaselineAt number <<<"$qualification"; then
        return 0
    fi
    state="$(cfip_rill_cli get state cold <<<"$qualification")"
    case "$state" in
        reset-required) ;;
        *) state=shadow ;;
    esac
    cfip_rill_cli qual-downgrade "$qualification" "$at" "$fingerprint" "$previous" "$state" \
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
    cfip_rill_cli meta-migrate-v2 "$meta" "$fingerprint" "$stored" "$context" "$CFIP_RILL_CONTEXT_SCHEMA_VERSION" "$at" | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE" || return 1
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
    [[ -s "$CFIP_RILL_STATE_META_FILE" ]] && meta="$(cfip_rill_cli obj-or-empty "$CFIP_RILL_STATE_META_FILE" 2>/dev/null || printf '{}')"
    stored="$(cfip_rill_cli get contextFingerprint '' <<<"$meta")"
    mkdir -p "$CFIP_RILL_BASE_DIR"
    if [[ -z "$stored" ]]; then
        cfip_rill_cli meta-context-init "$meta" "$fingerprint" "$context" "$CFIP_RILL_CONTEXT_SCHEMA_VERSION" | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE" || return 1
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
        if cfip_rill_cli get contextMigrated false <<<"$meta" 2>/dev/null | grep -qx true; then
            local repair_state repair_q
            repair_q="$(cfip_rill_qualification_json)" || return 1
            # A completed re-verification is final: it must not be downgraded
            # again on the next guard run (that loop kept Assisted off forever).
            if [[ "$(cfip_rill_cli get qualificationRevalidationRequired false <<<"$repair_q")" != true ]] && ! cfip_rill_cli path-type revalidationCompletedAt number <<<"$repair_q"; then
                repair_state="$(cfip_rill_cli get state cold <<<"$repair_q")"
                case "$repair_state" in
                    guarded-assisted|shadow-qualified)
                        cfip_rill_downgrade_qualification_for_migration "$fingerprint" \
                            "$(cfip_rill_cli get previousContextFingerprint '' <<<"$meta")" \
                            "$(cfip_rill_now_seconds)" || return 1
                        cfip_log "Rill migration completed: the stored qualification was downgraded for Shadow re-verification"
                        ;;
                esac
            fi
        fi
        cfip_rill_cli meta-current-update "$meta" "$fingerprint" | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE"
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
    scope="$(cfip_rill_cli context-scope "$(cfip_rill_cli get-json contextSummary '{}' <<<"$meta")" "$context")"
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
    if [[ -s "$CFIP_RILL_PENDING_FILE" ]] && cfip_rill_cli is-type array "$CFIP_RILL_PENDING_FILE" >/dev/null 2>&1; then
        pending="$(cfip_rill_cli pending-context-changed "$CFIP_RILL_PENDING_FILE" "$(date +%s)")"
        printf '%s\n' "$pending" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE" array || return 1
    fi
    cfip_rill_rotate_lineage context_changed || return 1
    lineage="$(cfip_rill_lineage_id)" || return 1
    cfip_rill_reset_holdout_cadence "$fingerprint" "$lineage" || return 1
    meta="$(cat "$CFIP_RILL_STATE_META_FILE" 2>/dev/null || printf '{}')"
    at="$(date +%s)"
    cfip_rill_cli meta-context-changed "$meta" "$fingerprint" "$stored" "$scope" "$context" "$CFIP_RILL_CONTEXT_SCHEMA_VERSION" "$at" | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE"
}

cfip_rill_prepare_state() {
    [[ -z "${CFIP_RILL_STATE:-}" ]] && return 0
    cfip_rill_context_guard || return 1
    cfip_rill_normalize_legacy_statistics || true
    mkdir -p "${CFIP_RILL_STATE%/*}"
    [[ ! -e "$CFIP_RILL_STATE" ]] && return 0
    local reason="" valid=true state_width
    cfip_rill_cli state-valid "$CFIP_RILL_STATE" "$CFIP_RILL_CANDIDATE_PARTITION_KEY" >/dev/null 2>&1 || valid=false
    if [[ "$valid" == true ]]; then
        state_width="$(cfip_rill_cli state-width "$CFIP_RILL_STATE" "cloudflare-ip" "$CFIP_RILL_PARTITION_KEY" 2>/dev/null || printf 0)"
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
    cfip_rill_cli meta-reset-quarantine "$reason" "$quarantine" "$CFIP_RILL_SCHEMA_VERSION" \
      | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE"
    cfip_log "Rill state quarantined: $reason ($quarantine)"
}

cfip_rill_history_json() {
    [[ -s "$CFIP_RILL_HISTORY_FILE" ]] && cfip_rill_cli obj-or-empty "$CFIP_RILL_HISTORY_FILE" 2>/dev/null || printf '{}'
}

# Status only reports the number of learned candidates. Loading and re-emitting
# the whole map is wasted work, so keep a count-only path for that caller.
cfip_rill_history_count() {
    [[ -s "$CFIP_RILL_HISTORY_FILE" ]] || { printf 0; return 0; }
    cfip_rill_cli object-length "$CFIP_RILL_HISTORY_FILE" 2>/dev/null || printf 0
}

cfip_rill_evidence_json() {
    local max_bytes="${CFIP_RILL_EVIDENCE_MAX_BYTES:-262144}" bytes=0
    [[ "$max_bytes" =~ ^[1-9][0-9]*$ ]] || max_bytes=262144
    if [[ -e "$CFIP_RILL_EVIDENCE_FILE" ]]; then bytes="$(wc -c <"$CFIP_RILL_EVIDENCE_FILE")"; else bytes=0; fi
    if [[ -s "$CFIP_RILL_EVIDENCE_FILE" ]] && ((bytes <= max_bytes)) && cfip_rill_cli is-array-max "$CFIP_RILL_EVIDENCE_LIMIT" "$CFIP_RILL_EVIDENCE_FILE" >/dev/null 2>&1; then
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
    ((bytes <= max_bytes)) && cfip_rill_cli is-array-max "$CFIP_RILL_EVIDENCE_LIMIT" "$CFIP_RILL_EVIDENCE_FILE" >/dev/null 2>&1 && return 0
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
        count="$(cfip_rill_cli length "$tmp" 2>/dev/null || printf 0)"
        if ((count <= 1)); then
            printf '[]\n' >"$tmp"
            break
        fi
        next="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-evidence-next.XXXXXX")" || { rm -f "$tmp"; return 1; }
        cfip_rill_cli drop-first "$tmp" >"$next" || { rm -f "$tmp" "$next"; return 1; }
        mv "$next" "$tmp"
    done
    cat "$tmp" | cfip_atomic_write "$CFIP_RILL_EVIDENCE_FILE"
    local rc=$?
    rm -f "$tmp"
    return "$rc"
}

cfip_rill_prefix_history_json() {
    [[ -s "$CFIP_RILL_PREFIX_HISTORY_FILE" ]] && cfip_rill_cli obj-or-empty "$CFIP_RILL_PREFIX_HISTORY_FILE" 2>/dev/null || printf '{}'
}

cfip_rill_colo_history_json() {
    [[ -s "$CFIP_RILL_COLO_HISTORY_FILE" ]] && cfip_rill_cli colo-or-default "$CFIP_RILL_COLO_HISTORY_FILE" 2>/dev/null || printf '{"schemaVersion":1,"entries":{},"unknownCount":0,"lastObserved":null}'
}

cfip_rill_update_prefix_history() {
    local observations="$1" now tmp
    [[ -s "$observations" ]] || return 0
    now="$(date +%s)"
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-prefix-history.XXXXXX")" || return 1
    cfip_rill_prefix_history_json | cfip_rill_cli prefix-history-update "$observations" "$now" >"$tmp" && cat "$tmp" | cfip_atomic_write "$CFIP_RILL_PREFIX_HISTORY_FILE"
    local rc=$?; rm -f "$tmp"; return "$rc"
}

cfip_rill_update_colo_history() {
    local observations="$1" now tmp
    [[ -s "$observations" ]] || return 0
    now="$(date +%s)"
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-colo-history.XXXXXX")" || return 1
    cfip_rill_colo_history_json | cfip_rill_cli colo-history-update "$observations" "$now" >"$tmp" && cat "$tmp" | cfip_atomic_write "$CFIP_RILL_COLO_HISTORY_FILE"
    local rc=$?; rm -f "$tmp"; return "$rc"
}

cfip_rill_reward_json() {
    local outcome="$1"
    cfip_rill_cli reward "$outcome"
}

cfip_rill_reward_from_outcome() {
    cfip_rill_reward_json "$1" | cfip_rill_cli get reward
}

cfip_rill_update_history() {
    local observations="$1" now tmp
    [[ -s "$observations" ]] || return 0
    now="$(date +%s)"
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-history.XXXXXX")" || return 1
    cfip_rill_history_json | cfip_rill_cli update-history "$observations" "$now" >"$tmp" && cat "$tmp" | cfip_atomic_write "$CFIP_RILL_HISTORY_FILE" object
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
    cfip_rill_cli probe-priority "$input" "$(date +%s)" | cfip_atomic_write "$output"
}

cfip_rill_mark_selected() {
    local id="$1" current
    [[ -n "$id" ]] || return 0
    current="$(cfip_rill_history_json)"
    printf '%s\n' "$current" | cfip_rill_cli mark-selected "$id" | cfip_atomic_write "$CFIP_RILL_HISTORY_FILE" object
}

cfip_rill_qualification_json() {
    local current=""
    if [[ -s "$CFIP_RILL_QUALIFICATION_FILE" ]] && cfip_rill_cli is-type object "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null 2>&1; then
        current="$(cfip_rill_cli obj-or-empty "$CFIP_RILL_QUALIFICATION_FILE" 2>/dev/null || true)"
    fi
    if [[ -n "$current" ]]; then
        printf '%s' "$current"
    else
        cfip_rill_cli qualification-default "${CFIP_RILL_MIN_FEEDBACK_SAMPLES:-30}"
    fi
}

# Terminal state of one Runtime feedback attempt, keyed by decisionId. The
# ledger is the idempotency guard: a retry, a restart or a second consumer of
# the same queue item must not train or count the same decision twice.
cfip_rill_feedback_ledger_status() {
    local decision_id="$1" current
    [[ -n "$decision_id" ]] || { printf 'none'; return 0; }
    current="$(cfip_rill_qualification_json)"
    cfip_rill_cli ledger-status "$decision_id" <<<"$current" 2>/dev/null || printf none
}

# Older qualification files only had one counter that was incremented before
# the Runtime answered. Recalculate from the training window so history is
# displayed and used honestly: only attributed, non-error samples are valid.
# Idempotent (guarded by has("feedbackAttempted")) and never deletes samples.
cfip_rill_normalize_legacy_statistics() {
    local current normalized
    [[ "${CFIP_RILL_READONLY:-false}" != true ]] || return 0
    [[ -s "$CFIP_RILL_QUALIFICATION_FILE" ]] || return 0
    if cfip_rill_cli is-type object "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null 2>&1 && ! cfip_rill_cli has-field feedbackAttempted "$CFIP_RILL_QUALIFICATION_FILE" >/dev/null 2>&1; then
        current="$(cat "$CFIP_RILL_QUALIFICATION_FILE")"
        normalized="$(printf '%s' "$current" | cfip_rill_cli normalize-legacy "$(cfip_rill_now_seconds)")" || return 1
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
    latest="$(cfip_rill_cli latest-eval <<<"$current" 2>/dev/null || printf 0)"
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
    state="$(cfip_rill_cli get state cold <<<"$current")"
    health="$(cfip_rill_cli get evaluationHealth insufficient <<<"$current")"
    # A retained-but-unverified qualification (context migration) is never
    # usable, whatever the stored state says.
    [[ "$(cfip_rill_cli get qualificationRevalidationRequired false <<<"$current")" != true ]] || return 1
    # The migration transaction commits the downgrade before the fingerprint. A
    # crash in between, or a half-migrated file from the previous write order,
    # must not hand out a qualification that never completed Shadow
    # re-verification. This check does not depend on the guard having run.
    [[ ! -s "$CFIP_RILL_STATE_META_FILE" ]] || meta="$(<"$CFIP_RILL_STATE_META_FILE")"
    if cfip_rill_cli context-migrated <<<"$meta" >/dev/null 2>&1 &&
       cfip_rill_cli reval-unverified <<<"$current" >/dev/null 2>&1; then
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
    cfip_rill_cli recovery-sample "$fp" "$now" "${CFIP_RILL_MIN_FEEDBACK_SAMPLES:-30}"
}

cfip_rill_recover_quarantine() (
    local fp now status schema work backup qualification meta
    [[ "${CFIP_RILL_READONLY:-false}" != true && "${CFIP_RILL_ENABLED:-false}" == true &&
       "${CFIP_RILL_MODE:-off}" != off && -s "$CFIP_RILL_STATE_META_FILE" ]] || return 1
    cfip_rill_cli reset-invalid "$CFIP_RILL_STATE_META_FILE" >/dev/null || return 1
    fp="$(cfip_rill_context_fingerprint)" || return 1
    [[ "$fp" =~ ^[0-9a-f]{64}$ && -n "${CFIP_TARGET_DOMAINS:-}" ]] || return 1
    now="$(cfip_rill_now_seconds)" || return 1
    work="$(mktemp -d "${TMPDIR:-/tmp}/cfip-recovery.XXXXXX")" || return 1
    trap 'rm -rf "$work"' EXIT
    cfip_rill_recovery_sample "$fp" "$now" >"$work/qualification" || return 1
    # Reuse the normal health, freshness and regression gates on the isolated sample.
    local saved_qualification_file="$CFIP_RILL_QUALIFICATION_FILE"
    CFIP_RILL_QUALIFICATION_FILE="$work/qualification"
    cfip_rill_record_qualification "" false false false "" "" evaluation || { CFIP_RILL_QUALIFICATION_FILE="$saved_qualification_file"; return 1; }
    CFIP_RILL_QUALIFICATION_FILE="$saved_qualification_file"
    qualification="$(cfip_rill_cli shadow-healthy "$work/qualification")" || return 1
    schema="$(cfip_rill_schema_hash)" || return 1
    status="$(CFIP_RILL_READONLY=true cfip_rill_status_json)" || return 1
    printf '%s' "$status" | cfip_rill_cli recovery-status-ok "$schema" >/dev/null || return 1
    backup="$(mktemp -d "$CFIP_RILL_BASE_DIR/rill-recovery.XXXXXX")" || return 1
    cp -p "$CFIP_RILL_QUALIFICATION_FILE" "$backup/qualification.json" &&
      cp -p "$CFIP_RILL_STATE_META_FILE" "$backup/meta.json" || return 1
    meta="$(cfip_rill_cli meta-recovery-done "$backup/meta.json" "$fp" "$now" "$backup")" || return 1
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
    printf '%s' "$status" | cfip_rill_cli assisted-ready "$schema" >/dev/null 2>&1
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
    local training_max_age max_age result
    cfip_rill_normalize_legacy_statistics || true
    training_max_age="${CFIP_RILL_TRAINING_MAX_AGE_SECONDS:-604800}"; [[ "$training_max_age" =~ ^[1-9][0-9]*$ ]] || training_max_age=604800
    max_age="${CFIP_RILL_EVALUATION_MAX_AGE_SECONDS:-86400}"; [[ "$max_age" =~ ^[1-9][0-9]*$ ]] || max_age=86400
    result="$(cfip_rill_cli qual-record "$status" "$candidate_outcome" "$attribution" "$delayed" "$error" "${reward:-}" "$outcome_file" "${identity:-{\}}" "$(cfip_rill_now_seconds)" "${CFIP_RILL_MIN_FEEDBACK_SAMPLES:-30}" "${CFIP_RILL_REWARD_TIE_EPSILON:-0.02}" "$training_max_age" "$max_age")" || return 1
    printf '%s\n' "$result" | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE"
}

cfip_rill_pending_count() {
    [[ -s "$CFIP_RILL_PENDING_FILE" ]] && cfip_rill_cli length "$CFIP_RILL_PENDING_FILE" 2>/dev/null || printf 0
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
    request="$(cfip_rill_cli health-request "health-${CFIP_RUN_ID:-status}" "$schema" "$CFIP_RILL_PARTITION_KEY")"
    response="$(cfip_rill_runtime_call "$request" "$schema" 2>/dev/null || true)"
    cfip_rill_cli health-ok-simple <<<"$response" || return 1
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
        cfip_rill_cli status-static-build disabled off "$partition" "$package_channel"
        return 0
    fi
    if [[ ! -x "${CFIP_RILL_RUNTIME:-/usr/bin/rill-runtime}" ]]; then
        cfip_rill_cli status-static-build not-installed "$CFIP_RILL_MODE" "$partition" "$package_channel"
        return 0
    fi
    schema="$(cfip_rill_schema_hash 2>/dev/null || true)"
    [[ -n "$schema" ]] || { cfip_rill_cli status-static-build schema-unavailable "$CFIP_RILL_MODE" "$partition" "$package_channel"; return 0; }
    # handshake, health and inspect each call cfip_run_with_timeout inside their
    # own $(...), so a capability decision made down there dies with the
    # subshell: every call would re-probe fractional sleep (100 ms per probe on
    # devices that support it). Decide once here, in the common parent, and
    # export it so all three calls inherit the answer.
    cfip_watchdog_tick_init
    export CFIP_WATCHDOG_TICK CFIP_SLEEP_FRACTIONAL
    request="$(cfip_rill_cli status-request "status-${CFIP_RUN_ID:-status}" "$schema" "$CFIP_RILL_PARTITION_KEY")"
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
    last_effective="$(cfip_rill_cli get decision.effectiveMode '' "${CFIP_STATUS_FILE:-$CFIP_RILL_BASE_DIR/status.json}" 2>/dev/null || true)"
    context="$(cfip_rill_context_json 2>/dev/null || printf '{}')"
    aggregate="$(cfip_rill_evidence_aggregate_json "$context" "$meta" 2>/dev/null || printf '{}')"
    history_count="$(cfip_rill_history_count)"; pending="$(cfip_rill_pending_count)"
    now="$(cfip_rill_now_seconds)"
    max_age="${CFIP_RILL_EVALUATION_MAX_AGE_SECONDS:-86400}"; [[ "$max_age" =~ ^[1-9][0-9]*$ ]] || max_age=86400
    stale_age="${CFIP_RILL_EVALUATION_STALE_SECONDS:-604800}"; [[ "$stale_age" =~ ^[1-9][0-9]*$ ]] || stale_age=604800
    ((stale_age >= max_age)) || stale_age="$max_age"
    # Hand all inputs to the ucode status projection. Passing them through temp files
    # (created by shell redirection) avoids the five process substitutions and
    # keeps large payloads off the argv limit.
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-rill-status.XXXXXX")" || return 4
    printf '%s' "$qualification" >"$tmpdir/q"
    printf '%s' "$meta" >"$tmpdir/m"
    printf '%s' "$context" >"$tmpdir/ctx"
    printf '%s' "$aggregate" >"$tmpdir/agg"
    if cfip_rill_cli status-handshake-ok "status-${CFIP_RUN_ID:-status}" "$schema" <<<"$response"; then
        health="$(cfip_rill_health_json "$schema" 2>/dev/null || true)"
        health="$(cfip_rill_cli health-summary <<<"$health" 2>/dev/null || printf '{"status":"unknown","healthy":false,"reasonCodes":[]}')"
        inspect="$(cfip_rill_inspect_json "$schema" 2>/dev/null || printf '{}')"
        printf '%s' "$health" >"$tmpdir/h"
        printf '%s' "$inspect" >"$tmpdir/i"
        printf '%s' "$response" >"$tmpdir/s"
        # One ucode pass derives health, resource pressure, freshness and the
        # status payload; the five former q/extraction calls are folded in.
        cfip_rill_cli status-available-build "$tmpdir/s" "$tmpdir/h" "$tmpdir/i" "$tmpdir/q" "$tmpdir/m" "$tmpdir/ctx" "$tmpdir/agg" "$package_channel" "$partition" "$CFIP_RILL_MODE" "$now" "$schema" "$max_age" "$stale_age" "$pending" "$history_count" "$qualified_now" "$last_effective" || rc=$?
    else
        cfip_rill_cli status-incompatible-build "$tmpdir/q" "$tmpdir/m" "$tmpdir/ctx" "$tmpdir/agg" "$CFIP_RILL_MODE" "$partition" "$package_channel" "$pending" || rc=$?
    fi
    rm -rf "$tmpdir"
    return "$rc"
}

cfip_rill_actions_json() {
    local history prefix_history now tmp
    history="$(cfip_rill_history_json)"; prefix_history="$(cfip_rill_prefix_history_json)"; now="$(cfip_rill_now_seconds)"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/cfip-rill-actions.XXXXXX")" || return 1
    printf '%s' "$history" >"$tmp/h"; printf '%s' "$prefix_history" >"$tmp/ph"
    cfip_rill_cli actions-json "$1" "$tmp/h" "$tmp/ph" "$now"
    local rc=$?; rm -rf "$tmp"; return "$rc"
}

cfip_rill_rank_shadow() (
    local native_json="$1" output="$2" scope_json="${3:-}" request tmp stderr_file rc=0 response_bytes rill_set schema actions selected_id generation action_scope=native scope_set
    [[ "${CFIP_RILL_ENABLED:-false}" == true && "${CFIP_RILL_MODE:-off}" != off ]] || return 2
    [[ -x "$CFIP_RILL_RUNTIME" ]] || return 3
    CFIP_RILL_PARTITION_KEY="$CFIP_RILL_CANDIDATE_PARTITION_KEY"
    cfip_rill_prepare_state || return 10
    schema="$(cfip_rill_schema_hash)" || return 4
    if [[ -z "$scope_json" || ! -s "$scope_json" ]]; then
        scope_json="$native_json"
    else
        action_scope=safe
        cfip_rill_cli set-subset "$scope_json" "$native_json" || return 4
    fi
    actions="$(cfip_rill_actions_json "$scope_json")" || return 4
    request="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-request.XXXXXX")" || return 4
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-response.XXXXXX")" || { rm -f "$request"; return 4; }
    stderr_file="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-stderr.XXXXXX")" || { rm -f "$request" "$tmp"; return 4; }
    cfip_rill_cli decision-request "decision-$CFIP_RUN_ID" "$schema" "$CFIP_RILL_PARTITION_KEY" "$(cfip_rill_state_generation)" "$actions" >"$request" || { rm -f "$request" "$tmp" "$stderr_file"; return 4; }
    cfip_rill_run_captured "$tmp" "$stderr_file" decide \
      cfip_run_with_timeout "${CFIP_RILL_TIMEOUT_S:-2}" sh -c 'cat "$1" | "$2" preview-serve --state "$3" --feature-schema-hash "$4" --model-generation "$5"' sh "$request" "$CFIP_RILL_RUNTIME" "$CFIP_RILL_STATE" "$schema" "$CFIP_RILL_MODEL_GENERATION" || rc=$?
    rm -f "$request" "$stderr_file"; response_bytes="$(wc -c <"$tmp" 2>/dev/null || printf 0)"
    if ((rc != 0 || response_bytes > 262144)) || ! cfip_rill_cli rank-shadow-response-ok "$tmp" "decision-$CFIP_RUN_ID"; then rm -f "$tmp"; return 5; fi
    selected_id="$(cfip_rill_cli get response.output.selectedActionId --file "$tmp")"
    scope_set="$(cfip_rill_cli ips-json-sorted "$scope_json")"; rill_set="$(cfip_rill_cli scores-ids-sorted "$tmp")"
    [[ "$scope_set" == "$rill_set" ]] || { rm -f "$tmp"; return 6; }
    cfip_rill_cli selected-in-scope "$scope_json" "$selected_id" >/dev/null || { rm -f "$tmp"; return 7; }
    generation="$(cfip_rill_cli get stateGeneration --file "$tmp")"
    cfip_rill_cli rank-shadow-build "$tmp" "$native_json" "$scope_json" "$selected_id" "$CFIP_RILL_PARTITION_KEY" "$generation" "$action_scope" >"$output" || { rm -f "$tmp" "$output"; return 8; }
    rm -f "$tmp"
)

cfip_rill_shadow_observe() (
    local decision="$1" rill="$2" domains="$3" timeout_s="$4" output="$5" native_outcome="${6:-}" selected candidate probe all_ok=true probes='[]' domain family tmp reward_json native_reward=null rill_reward disagreement=false probe_rc=0 expected_domains=0 measurement_context path_rc
    selected="$(cfip_rill_cli runtime-action --file "$decision")"; [[ -n "$selected" ]] || return 2
    candidate="$(cfip_rill_cli decision-candidate "$rill" "$selected")" || return 2
    family="$(cfip_rill_cli get family '' <<<"$candidate")"
    cfip_rill_prepare_target_path "$selected" "$family" || {
        cfip_rill_censor_observation "$output" measurement_path_unproven shadow; return 2; }
    IFS=',' read -r -a domain_list <<<"$domains"; expected_domains="${#domain_list[@]}"
    for domain in "${domain_list[@]}"; do
        [[ -n "$domain" ]] || continue
        probe_rc=0; probe="$(cfip_probe_one "$selected" "$domain" "$family" "$timeout_s")" || probe_rc=$?
        if ((probe_rc!=0)); then
            cfip_rill_censor_observation "$output" probe_unavailable shadow; return 1
        fi
        if ! cfip_rill_cli probe-valid <<<"$probe"; then
            cfip_rill_censor_observation "$output" probe_evidence_invalid shadow; return 1
        fi
        if declare -F cfip_probe_record_path_blocked >/dev/null 2>&1 && cfip_probe_record_path_blocked "$probe"; then
            cfip_rill_censor_observation "$output" measurement_path_intervention shadow
            return 2
        fi
        local loss throughput
        { IFS= read -r loss; IFS= read -r throughput; } <<<"$(cfip_rill_cli candidate-loss <<<"$candidate")"
        probes="$(cfip_rill_cli probe-append "$probes" "$probe" "$loss" "$throughput")"
        [[ "$(cfip_rill_cli get success <<<"$probe")" == true ]] || all_ok=false
    done
    if (( $(cfip_rill_cli probes-length <<<"$probes") != expected_domains || expected_domains == 0 )); then
        cfip_rill_censor_observation "$output" probe_evidence_invalid shadow; return 1
    fi
    if ! cfip_rill_recheck_target_path; then
        path_rc="$CFIP_RILL_PATH_CHECK_RC"
        cfip_rill_censor_observation "$output" "$([[ "$path_rc" == 2 ]] && printf measurement_path_changed || printf measurement_path_unavailable)" shadow
        return 2
    fi
    measurement_context="$(cfip_rill_measurement_context_json "$selected")"
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-shadow-outcome.XXXXXX")" || return 1
    cfip_rill_cli outcome-build "${CFIP_RUN_ID:-}" "$selected" "$(cfip_rill_cli get decisionId '' "$decision")" "$all_ok" "$probes" "$measurement_context" shadow >"$tmp" || { rm -f "$tmp"; return 1; }
    reward_json="$(cfip_rill_reward_json "$tmp")"
    if [[ -n "$native_outcome" && -s "$native_outcome" ]]; then native_reward="$(cfip_rill_reward_from_outcome "$native_outcome" 2>/dev/null || printf null)"; fi
    [[ "$(cfip_rill_cli get observedIp '' "$native_outcome" 2>/dev/null || true)" == "$selected" ]] || disagreement=true
    cfip_rill_cli outcome-enrich-shadow "$tmp" "$reward_json" "$native_reward" "$disagreement" "${CFIP_RILL_REWARD_TIE_EPSILON:-0.02}" | cfip_atomic_write "$output"
    rm -f "$tmp"
)

cfip_rill_holdout_due() {
    local decision="$1" interval count native authority fingerprint lineage cadence decision_id last_decision updated
    [[ "$(cfip_rill_cli get effectiveMode '' "$decision" 2>/dev/null)" == assisted ]] || return 1
    native="$(cfip_rill_cli first-raw nativeOrder.0 "$decision" 2>/dev/null)"
    authority="$(cfip_rill_cli get authorityActionId '' "$decision" 2>/dev/null)"
    [[ -n "$native" && -n "$authority" && "$native" != "$authority" ]] || return 1
    interval="${CFIP_RILL_HOLDOUT_INTERVAL:-5}"
    [[ "$interval" =~ ^[1-9][0-9]*$ ]] || interval=5
    fingerprint="$(cfip_rill_context_fingerprint 2>/dev/null || printf '')"; lineage="$(cfip_rill_lineage_id 2>/dev/null || printf '')"
    decision_id="$(cfip_rill_cli get decisionId '' "$decision" 2>/dev/null || printf '')"
    [[ -n "$decision_id" ]] || decision_id="$(sha256sum "$decision" | awk '{print $1}')"
    cadence="$(cfip_rill_cli holdout-cadence-init "$CFIP_RILL_HOLDOUT_STATE_FILE" "$fingerprint" "$lineage")" || cadence='{}'
    count="$(cfip_rill_cli get assistedDisagreementCount 0 <<<"$cadence")"; [[ "$count" =~ ^[0-9]+$ ]] || count=0
    last_decision="$(cfip_rill_cli get lastDecisionId '' <<<"$cadence")"
    if [[ "$last_decision" != "$decision_id" ]]; then
        updated="$(cfip_rill_cli holdout-cadence-next <<<"$cadence" "$fingerprint" "$lineage" "$decision_id" "$(date +%s)")" || return 1
        printf '%s
' "$updated" | cfip_atomic_write "$CFIP_RILL_HOLDOUT_STATE_FILE" object || return 1
        count="$(cfip_rill_cli get assistedDisagreementCount 0 <<<"$updated")"
        [[ "$count" =~ ^[0-9]+$ ]] || count=0
    fi
    (( count % interval == 0 ))
}

cfip_rill_holdout() (
    local decision="$1" native_json="$2" actual_outcome="$3" domains="$4" timeout_s="$5" output="$6"
    local native family candidate domain probe probes='[]' all_ok=true reward_json actual_reward native_reward epsilon holdout_timeout holdout_deadline budget_unavailable=false probe_unavailable=false error_class expected_domains=0 measurement_context path_rc
    cfip_rill_holdout_due "$decision" || return 2
    native="$(cfip_rill_cli first-raw nativeOrder.0 "$decision")"; [[ -n "$native" ]] || return 2
    epsilon="${CFIP_RILL_REWARD_TIE_EPSILON:-0.02}"
    candidate="$(cfip_rill_cli array-candidate "$native_json" "$native")" || return 2
    family="$(cfip_rill_cli get family ipv4 <<<"$candidate")"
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
        error_class="$(cfip_rill_cli get errorClass '' <<<"$probe" 2>/dev/null || printf '')"
        if [[ "$error_class" == measurement_budget || "$error_class" == evaluation_budget_exhausted ]]; then
            budget_unavailable=true
            break
        fi
        { IFS= read -r loss; IFS= read -r throughput; } <<<"$(cfip_rill_cli candidate-loss <<<"$candidate")"
        probes="$(cfip_rill_cli probe-append "$probes" "$probe" "$loss" "$throughput")"
        [[ "$(cfip_rill_cli get success <<<"$probe")" == true ]] || all_ok=false
    done
    if [[ "$budget_unavailable" == true ]]; then
        cfip_rill_cli budget-unavailable | cfip_atomic_write "$output"
        return $?
    fi
    [[ "$(cfip_rill_cli probes-length <<<"$probes")" == "$expected_domains" && "$expected_domains" -gt 0 ]] || {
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
    cfip_rill_cli outcome-build "${CFIP_RUN_ID:-holdout}" "$native" "$(cfip_rill_cli get decisionId '' "$decision")" "$all_ok" "$probes" "$measurement_context" holdout >"$tmp" || { rm -f "$tmp"; return 1; }
    reward_json="$(cfip_rill_reward_json "$tmp")"; actual_reward="$(cfip_rill_cli get reward null "$actual_outcome" 2>/dev/null || printf null)"; native_reward="$(cfip_rill_cli get reward null <<<"$reward_json")"
    cfip_rill_cli holdout-result "$native" "$all_ok" "$actual_reward" "$native_reward" "$epsilon" | cfip_atomic_write "$output"
    rm -f "$tmp"
)

cfip_rill_record_evaluation() {
    local decision="$1" outcome="$2" holdout="${3:-}" current evaluation_window effective source native_reward rill_reward delta result fingerprint lineage decision_id holdout_performed epsilon
    [[ -s "$decision" && -s "$outcome" ]] || return 1
    [[ -n "$holdout" ]] || holdout='{}'
    [[ -f "$holdout" ]] && holdout="$(cat "$holdout")"
    current="$(cfip_rill_qualification_json)"
    evaluation_window="$(cfip_rill_cli get-json evaluationWindow '[]' <<<"$current")"
    epsilon="${CFIP_RILL_REWARD_TIE_EPSILON:-0.02}"
    effective="$(cfip_rill_cli get effectiveMode off "$decision")"
    holdout_performed="$(cfip_rill_cli get performed false <<<"$holdout" 2>/dev/null || printf false)"
    source=""; native_reward=null; rill_reward=null; delta=null; result=unavailable
    if cfip_rill_cli censor-check "$outcome"; then return 0; fi
    if [[ "$effective" == assisted ]] && cfip_rill_cli holdout-censor-check <<<"$holdout"; then return 0; fi
    if [[ "$effective" == assisted && "$holdout_performed" == true ]]; then
        source=holdout
        native_reward="$(cfip_rill_cli get nativeHoldoutReward null <<<"$holdout")"
        rill_reward="$(cfip_rill_cli get actualCandidateReward null <<<"$holdout")"
        delta="$(cfip_rill_cli get rewardDelta null <<<"$holdout")"
        result="$(cfip_rill_cli get comparison unavailable <<<"$holdout")"
    elif [[ "$effective" == shadow && "$(cfip_rill_cli get disagreement false "$outcome")" == true ]]; then
        source=shadow
        native_reward="$(cfip_rill_cli get nativeCounterfactualReward null "$outcome")"
        rill_reward="$(cfip_rill_cli outcome-reward-or-null "$outcome")"
        delta="$(cfip_rill_cli get rewardDelta null "$outcome")"
        result="$(cfip_rill_cli outcome-result "$outcome" "$epsilon")"
    else
        return 0
    fi
    [[ "$native_reward" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || native_reward=null
    [[ "$rill_reward" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || rill_reward=null
    [[ "$delta" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || delta=null
    [[ "$result" == win || "$result" == tie || "$result" == loss ]] || result=unavailable
    fingerprint="$(cfip_rill_context_fingerprint 2>/dev/null || printf '')"; lineage="$(cfip_rill_lineage_id 2>/dev/null || printf '')"; decision_id="$(cfip_rill_cli get decisionId '' "$decision")"
    evaluation_window="$(cfip_rill_cli evaluation-window-append "$evaluation_window" "$source" "$fingerprint" "$lineage" "$decision_id" "$native_reward" "$rill_reward" "$delta" "$result" "$holdout_performed" "$(cfip_rill_now_seconds)")"
    cfip_rill_cli qual-set-eval <<<"$current" "$evaluation_window" | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE" || return 1
    cfip_rill_record_qualification "" false false false "" "" evaluation
}

cfip_rill_record_evidence() {
    local decision="$1" outcome="$2" holdout="${3:-}" current actual native rill delta result qualification context fp lineage effective requested authority agreement native_top1 holdout_performed holdout_reward feedback_eligible evidence epsilon confidence_level confidence_reasons evaluation_source holdout_file
    [[ -f "$holdout" ]] && holdout="$(cat "$holdout" 2>/dev/null || printf '{}')"
    [[ -s "$decision" && -s "$outcome" ]] || return 1
    [[ -n "$holdout" ]] || holdout='{}'
    [[ -f "$holdout" ]] && holdout="$(cat "$holdout")"
    cfip_rill_quarantine_evidence_if_invalid || return 1
    current="$(cfip_rill_evidence_json)"
    local effective_mode censor_reason="" reason next_evidence rc
    effective_mode="$(cfip_rill_cli get effectiveMode off "$decision")"
    if cfip_rill_cli censor-check "$outcome"; then
        censor_reason="$(cfip_rill_cli get reason observation_unavailable "$outcome")"
    elif [[ "$effective_mode" == assisted ]] && cfip_rill_cli censor-check <<<"$holdout"; then
        censor_reason="$(cfip_rill_cli get reason observation_unavailable <<<"$holdout")"
    fi
    if [[ -n "$censor_reason" ]]; then
        reason="$censor_reason"
        next_evidence="$(cfip_rill_cli evidence-censor-push <<<"$current" "${CFIP_RUN_ID:-}" "$(cfip_rill_context_fingerprint 2>/dev/null || printf '')" "$reason" "$(date +%s)" 64)" || return 1
        printf '%s\n' "$next_evidence" >"$CFIP_RILL_EVIDENCE_FILE.censored"
        cfip_rill_write_evidence "$CFIP_RILL_EVIDENCE_FILE.censored"
        rc=$?; rm -f "$CFIP_RILL_EVIDENCE_FILE.censored"
        return "$rc"
    fi
    context="$(cfip_rill_context_json)"; fp="$(cfip_rill_context_fingerprint)"
    actual="$(cfip_rill_cli get reward null "$outcome" 2>/dev/null || printf null)"
    native="$(cfip_rill_cli get nativeCounterfactualReward null "$outcome" 2>/dev/null || printf null)"
    rill="$(cfip_rill_cli outcome-reward-or-null "$outcome" 2>/dev/null || printf null)"
    delta="$(cfip_rill_cli get rewardDelta null "$outcome" 2>/dev/null || printf null)"
    epsilon="${CFIP_RILL_REWARD_TIE_EPSILON:-0.02}"
    result="$(cfip_rill_cli outcome-result "$outcome" "$epsilon" 2>/dev/null || printf unavailable)"
    requested="$(cfip_rill_cli get requestedMode off "$decision")"; effective="$(cfip_rill_cli get effectiveMode off "$decision")"; authority="$(cfip_rill_cli get authorityActionId '' "$decision")"; native_top1="$(cfip_rill_cli first-raw nativeOrder.0 "$decision")"; agreement="$(cfip_rill_cli get nativeRillTop1Agreement false "$decision")"; qualification="$(cfip_rill_qualification_json | cfip_rill_cli get state cold)"; lineage="$(cfip_rill_lineage_id 2>/dev/null || printf '')"
    holdout_performed="$(cfip_rill_cli get performed false <<<"$holdout" 2>/dev/null || printf false)"; holdout_reward="$(cfip_rill_cli get nativeHoldoutReward null <<<"$holdout" 2>/dev/null || printf null)"
    feedback_eligible="$(cfip_rill_cli has-field-value feedbackEligible "$outcome" 2>/dev/null || true)"
    if [[ -z "$feedback_eligible" ]]; then
        if [[ "$effective" == assisted ]] && cfip_rill_cli has-field feedbackEligible <<<"$holdout"; then
            feedback_eligible="$(cfip_rill_cli get feedbackEligible <<<"$holdout")"
        else
            feedback_eligible=true
        fi
    fi; [[ "$feedback_eligible" == true ]] || feedback_eligible=false
    if [[ "$effective" == assisted ]]; then
        native="$holdout_reward"
        delta="$(cfip_rill_cli num-delta "$actual" "$native")"
        result="$(cfip_rill_cli delta-result "$delta" "$epsilon")"
    fi
    confidence_level="$(cfip_rill_cli get confidenceLevel low "$decision" 2>/dev/null || printf low)"; confidence_reasons="$(cfip_rill_cli get-json confidenceReasons '[]' "$decision" 2>/dev/null || printf '[]')"
    evaluation_source=null; [[ "$effective" == assisted && "$holdout_performed" == true ]] && evaluation_source=holdout; [[ "$effective" == shadow && "$result" != unavailable ]] && evaluation_source=shadow
    holdout_file="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-evidence-holdout.XXXXXX")" || return 1
    printf '%s' "$holdout" >"$holdout_file"
    evidence="$(cfip_rill_cli evidence-build "$decision" "$outcome" "$holdout_file" "$context" "$qualification" "$lineage" "$fp" "$actual" "$native" "$rill" "$delta" "$result" "$holdout_performed" "$holdout_reward" "$feedback_eligible" "$confidence_level" "$confidence_reasons" "$(date +%s)" "${CFIP_RUN_ID:-}" "$evaluation_source")" || { rm -f "$holdout_file"; return 1; }
    rm -f "$holdout_file"
    cfip_rill_cli evidence-push <<<"$current" "$evidence" "$CFIP_RILL_EVIDENCE_LIMIT" >"$CFIP_RILL_EVIDENCE_FILE.tmp" || return 1
    cfip_rill_write_evidence "$CFIP_RILL_EVIDENCE_FILE.tmp" || { rm -f "$CFIP_RILL_EVIDENCE_FILE.tmp"; return 1; }
    rm -f "$CFIP_RILL_EVIDENCE_FILE.tmp"
    cfip_rill_record_evaluation "$decision" "$outcome" "$holdout" || return 1
    current="$(cfip_rill_qualification_json)"
    cfip_rill_cli qual-set-confidence "$confidence_level" "$confidence_reasons" <<<"$current" | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE"
}

cfip_rill_evidence_aggregate_json() {
    local context="${1:-}" meta="${2:-}" fingerprint
    [[ -n "$context" ]] || context="$(cfip_rill_context_json 2>/dev/null || printf '{}')"
    if [[ -z "$meta" ]]; then
        meta='{}'
        [[ -s "$CFIP_RILL_STATE_META_FILE" ]] && meta="$(<"$CFIP_RILL_STATE_META_FILE")"
    fi
    fingerprint="$(printf '%s' "$context" | sha256sum | awk '{print $1}')"
    cfip_rill_evidence_json | cfip_rill_cli evidence-aggregate "$fingerprint" "$meta" "$context"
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
    decision_id="$(cfip_rill_cli get decisionId '' "$decision_json" 2>/dev/null || true)"
    # The action the Runtime recorded for this decision, never CFI's later
    # re-selection. Older decision files only carry selectedActionId.
    selected_id="$(cfip_rill_cli runtime-action "$decision_json" 2>/dev/null || true)"
    observed_id="$(cfip_rill_cli observed-action "$outcome_json" 2>/dev/null || true)"
    partition="$(cfip_rill_cli get partitionKey '' "$decision_json" 2>/dev/null || true)"
    if [[ -n "$partition" && "$partition" != "$CFIP_RILL_CANDIDATE_PARTITION_KEY" ]]; then
        cfip_rill_record_qualification "" false false false "" "" censored "{\"decisionId\":\"${decision_id}\",\"reason\":\"non_candidate_partition\"}"
        cfip_log "Rill feedback censored: non-candidate partition"
        return 12
    fi
    CFIP_RILL_PARTITION_KEY="$CFIP_RILL_CANDIDATE_PARTITION_KEY"
    candidate_outcome="$(cfip_rill_cli candidate-outcome-field "$outcome_json")"; host_outcome="$(cfip_rill_cli get hostOutcome success --file "$outcome_json")"
    if [[ "$host_outcome" != success ]]; then
        censor_reason="host_outcome_${host_outcome}"
    elif [[ "$candidate_outcome" == unknown ]]; then
        censor_reason="candidate_outcome_unknown"
    elif [[ "$(cfip_rill_cli get censored false "$outcome_json")" == true ]]; then
        censor_reason="$(cfip_rill_cli get reason observation_censored "$outcome_json" 2>/dev/null || printf observation_censored)"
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
    decision_generation="$(cfip_rill_cli get generation '' "$decision_json" 2>/dev/null || true)"
    [[ "$decision_generation" =~ ^[0-9]+$ ]] || decision_generation="$state_generation"
    expected_request_id="feedback-${CFIP_RUN_ID:-feedback}"
    reward="$(cfip_rill_cli reward-field "$outcome_json")"
    [[ "$reward" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || reward=0
    identity="$(cfip_rill_cli feedback-identity "$decision_json" "$(cfip_rill_lineage_id 2>/dev/null || printf '')" "$(cfip_rill_context_fingerprint 2>/dev/null || printf '')" "$decision_generation" "$selected_id")"
    while :; do
        request="$(cfip_rill_cli feedback-request "$expected_request_id" "$decision_id" "$selected_id" "$schema" "$CFIP_RILL_PARTITION_KEY" "$state_generation" "$reward" "$(date +%s)")"
        response_file="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-feedback-response.XXXXXX")" || return 1
        stderr_file="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-stderr.XXXXXX")" || { rm -f "$response_file"; return 1; }
        rc=0
        cfip_rill_run_captured "$response_file" "$stderr_file" feedback \
          cfip_run_with_timeout "${CFIP_RILL_TIMEOUT_S:-2}" sh -c 'printf "%s\n" "$1" | "$2" preview-serve --state "$3" --feature-schema-hash "$4" --model-generation "$5"' sh "$request" "$CFIP_RILL_RUNTIME" "$CFIP_RILL_STATE" "$schema" "$CFIP_RILL_MODEL_GENERATION" || rc=$?
        rm -f "$stderr_file"
        if ((rc != 0)) || ! cfip_rill_cli feedback-response-ok "$response_file" "$expected_request_id"; then
            cfip_log "Rill feedback response invalid"
            rm -f "$response_file"
            cfip_rill_record_qualification "$candidate_outcome" false false false "" "$outcome_json" runtime_error "$identity"
            ((rc != 0)) && return "$rc"
            return 8
        fi
        if cfip_rill_cli feedback-response-error "$response_file"; then
            error_code="$(cfip_rill_cli get response.error.code "$response_file")"
            retryable="$(cfip_rill_cli get response.error.retryable false "$response_file")"
            local server_generation
            server_generation="$(cfip_rill_cli get stateGeneration '' "$response_file" 2>/dev/null || printf '')"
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
                        identity="$(cfip_rill_cli feedback-identity-set-generation <<<"$identity" "$decision_generation")"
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
    if ! cfip_rill_cli feedback-eligible-check "$outcome" 2>/dev/null; then
        cfip_log "Rill feedback suppressed: outcome is not feedback-eligible"
        return 0
    fi
    schema="$(cfip_rill_schema_hash 2>/dev/null || printf '')"; lineage="$(cfip_rill_lineage_id 2>/dev/null || printf '')"
    partition="$CFIP_RILL_CANDIDATE_PARTITION_KEY"
    current='[]'
    if [[ -s "$CFIP_RILL_PENDING_FILE" ]] && cfip_rill_cli is-type array "$CFIP_RILL_PENDING_FILE" >/dev/null 2>&1; then
        current="$(cat "$CFIP_RILL_PENDING_FILE")"
    fi
    context="$(cfip_rill_context_json)"; context_fp="$(cfip_rill_context_fingerprint)"
    local updated measurement existing selected family
    measurement=""
    # The delayed recheck measures the selected target in its own single-target
    # scope, so the queued context must describe that same scope. Persisting
    # the main run's full-pool context here made every delayed comparison fail
    # as measurement_context_changed. Outcomes that already carry a context
    # (shadow observations) keep their own.
    existing="$(cfip_rill_cli outcome-measurement "$outcome" 2>/dev/null || printf '')"
    if [[ -z "$existing" ]]; then
        selected="$(cfip_rill_cli observed-action "$outcome" 2>/dev/null || printf '')"
        if [[ -n "$selected" ]]; then
            family="$(cfip_rill_cli probe-family "$outcome" 2>/dev/null || printf '')"
            [[ -n "$family" ]] || family="$(cfip_ip_family "$selected" 2>/dev/null || printf ipv4)"
            measurement="$(cfip_rill_pending_target_context "$selected" "$family" 2>/dev/null || printf '')"
        fi
    fi
    [[ -n "$measurement" ]] || measurement="$(cfip_rill_measurement_context_json "")" || return 1
    updated="$(cfip_rill_cli queue-upsert "$CFIP_RILL_PENDING_FILE" "$decision" "$outcome" "$due" "$expires" "$queued" "$schema" "$lineage" "$partition" "$domains" "$context_fp" "$context" "$measurement")" || return 1
    printf '%s\n' "$updated" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE" array
}

cfip_rill_record_delayed_counter() {
    local field="$1" current
    current="$(cfip_rill_qualification_json)"
    cfip_rill_cli qual-counter <<<"$current" "$field" "$(date +%s)" | cfip_atomic_write "$CFIP_RILL_QUALIFICATION_FILE"
}

# A queued item that can never be attributed (expired, context or generation
# changed, partition mismatch, censored observation) is dropped, but it is
# counted in both axes: the feedback lifecycle (`censored`) and the delayed
# queue (`delayedRejected`). Silently discarding it hid real losses.
cfip_rill_pending_censor() {
    local decision_id="$1" reason="$2" identity
    identity="$(cfip_rill_cli string-obj decisionId "$decision_id" reason "$reason")"
    cfip_rill_record_qualification "" false false false "" "" censored "$identity"
    cfip_rill_record_delayed_counter delayedRejected
}

cfip_rill_refresh_delayed_observation() (
    local decision="$1" original="$2" domains="$3" output="$4" selected expected family domain probe probes='[]' all_ok=true candidate loss throughput reward_json tmp measurement_context path_rc expected_domains=0
    selected="$(cfip_rill_cli observed-action "$original")"; [[ -n "$selected" ]] || return 1
    expected="$(cfip_rill_cli runtime-action "$decision")"
    [[ -z "$expected" || "$expected" == "$selected" ]] || {
        cfip_rill_censor_observation "$output" observation_action_mismatch delayed; return 2; }
    family="$(cfip_rill_cli probe-family "$original")"; [[ -n "$family" ]] || family="$(cfip_ip_family "$selected" 2>/dev/null || printf ipv4)"
    cfip_rill_prepare_target_path "$selected" "$family" || {
        cfip_rill_censor_observation "$output" measurement_path_unproven delayed; return 3; }
    candidate="$(cfip_rill_cli decision-candidate "$decision" "$selected" 2>/dev/null)" || candidate='{}'
    [[ -n "$candidate" ]] || candidate='{}'
    { IFS= read -r loss; IFS= read -r throughput; } <<<"$(cfip_rill_cli candidate-loss <<<"$candidate")"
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
        probes="$(cfip_rill_cli probe-append "$probes" "$probe" "$loss" "$throughput")"
        [[ "$(cfip_rill_cli get success <<<"$probe")" == true ]] || all_ok=false
    done
    if (( $(cfip_rill_cli probes-length <<<"$probes") != expected_domains || expected_domains == 0 )); then
        cfip_rill_censor_observation "$output" probe_evidence_invalid delayed; return 4
    fi
    if ! cfip_rill_recheck_target_path; then
        path_rc="$CFIP_RILL_PATH_CHECK_RC"
        cfip_rill_censor_observation "$output" "$([[ "$path_rc" == 2 ]] && printf measurement_path_changed || printf measurement_path_unavailable)" delayed
        return 3
    fi
    measurement_context="$(cfip_rill_measurement_context_json "$selected")"
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-rill-delayed-outcome.XXXXXX")" || return 1
    cfip_rill_cli outcome-build "${CFIP_RUN_ID:-delayed}" "$selected" "$(cfip_rill_cli get decisionId '' "$decision")" "$all_ok" "$probes" "$measurement_context" delayed >"$tmp"
    reward_json="$(cfip_rill_reward_json "$tmp")"
    cfip_rill_cli outcome-enrich-delayed "$tmp" "$reward_json" "$original" | cfip_atomic_write "$output"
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
    [[ -s "$CFIP_RILL_DEAD_LETTER_FILE" ]] && cfip_rill_cli is-type array "$CFIP_RILL_DEAD_LETTER_FILE" >/dev/null 2>&1 && current="$(cat "$CFIP_RILL_DEAD_LETTER_FILE")"
    # Terminal failures are retained for diagnosis instead of being deleted or
    # retried forever. The queue is bounded so a long outage cannot grow state.
    cfip_rill_cli dead-letter-push <<<"$current" "$item" | cfip_atomic_write "$CFIP_RILL_DEAD_LETTER_FILE" array
}

cfip_rill_process_pending_feedback() {
    [[ -s "$CFIP_RILL_PENDING_FILE" ]] || return 0
    if ! cfip_rill_cli pending-valid "$CFIP_RILL_PENDING_FILE"; then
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
    local processed=0 pending_items=() pending_line pending_count item_index
    while IFS= read -r pending_line; do pending_items+=("$pending_line"); done < <(cfip_rill_cli pending-iter "$CFIP_RILL_PENDING_FILE")
    pending_count=${#pending_items[@]}
    for ((item_index = 0; item_index < pending_count; item_index++)); do
        item="${pending_items[$item_index]}"
        if [[ "${CFIP_MAINTENANCE_ACTIVE:-0}" == 1 ]] && cfip_maintenance_should_yield; then
            # Preserve untouched items, including the current one, in order.
            remaining="$(cfip_rill_cli pending-slice "$remaining" "$processed" "$CFIP_RILL_PENDING_FILE")" || return 1
            break
        fi
        processed=$((processed+1))
        now="$(date +%s)"
        # The ledger is authoritative. A decision that already reached a
        # terminal state (in this process or before a restart) is dropped from
        # the queue without recounting or resending anything.
        item_decision="$(cfip_rill_cli decision-field <<<"$item")"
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
        due="$(cfip_rill_cli get dueAt 0 <<<"$item")"
        if ((due > now)); then remaining="$(cfip_rill_cli array-append "$item" <<<"$remaining")"; continue; fi
        expires="$(cfip_rill_cli get expiresAt 0 <<<"$item")"
        if ((expires > 0 && expires <= now)); then
            cfip_rill_record_qualification "" false true false "" "" expired "{\"decisionId\":\"${item_decision}\",\"reason\":\"expired_before_delivery\"}"
            cfip_log "Rill delayed feedback expired before delivery: $item_decision"
            continue
        fi
        if [[ "$(cfip_rill_cli get rejectedReason '' <<<"$item")" == context_changed ]]; then
            cfip_rill_pending_censor "$item_decision" context_changed
            cfip_log "Rill delayed feedback rejected: context_changed"
            continue
        fi
        item_partition="$(cfip_rill_cli partition-field <<<"$item")"
        if [[ "$item_partition" != "$CFIP_RILL_CANDIDATE_PARTITION_KEY" ]]; then
            cfip_rill_pending_censor "$item_decision" invalid_partition
            cfip_log "Rill delayed feedback rejected: invalid_partition"
            continue
        fi
        item_context="$(cfip_rill_cli get contextFingerprint '' <<<"$item")"
        if [[ -n "$item_context" && "$item_context" != "$current_context_fp" ]]; then
            cfip_rill_pending_censor "$item_decision" context_fingerprint_changed
            cfip_log "Rill delayed feedback rejected: context_changed"
            continue
        fi
        CFIP_RILL_PARTITION_KEY="$CFIP_RILL_CANDIDATE_PARTITION_KEY"
        item_lineage="$(cfip_rill_cli get stateLineage '' <<<"$item")"; item_generation="$(cfip_rill_cli get stateGeneration 0 <<<"$item")"
        if [[ "$(cfip_rill_cli get modelGeneration 0 <<<"$item")" != "$CFIP_RILL_MODEL_GENERATION" || "$(cfip_rill_cli get featureSchemaHash '' <<<"$item")" != "$(cfip_rill_schema_hash 2>/dev/null || printf '')" ]]; then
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
        cfip_rill_cli get-json decision '' <<<"$item" >"$tmp_decision"; cfip_rill_cli get-json outcome '' <<<"$item" >"$tmp_outcome"
        domains="$(cfip_rill_cli get domains '' <<<"$item")"
        local item_selected item_family stored_measurement current_measurement comparability_rc=0
        item_selected="$(cfip_rill_cli outcome-selected <<<"$item")"
        item_family="$(cfip_rill_cli outcome-probe-family <<<"$item")"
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
                refresh_reason="$(cfip_rill_cli get reason '' "$refreshed_outcome" 2>/dev/null || printf '')"
                if ((refresh_rc==2)); then
                    # Definite intervention or action mismatch is a terminal
                    # censored item; unknown/transient failures stay queued.
                    cfip_rill_pending_censor "$item_decision" "${refresh_reason:-measurement_path_intervention}"
                    cfip_log "Rill delayed feedback suppressed: ${refresh_reason:-measurement_path_intervention}"
                    rm -f "$refreshed_outcome" "$tmp_decision" "$tmp_outcome"
                    continue
                fi
                if [[ -s "$refreshed_outcome" ]]; then
                    item="$(cfip_rill_cli item-merge <<<"$item" lastDeferralReason s "${refresh_reason:-observation_unavailable}" lastDeferredAt now "$now" feedbackEligible b false)"
                fi
                remaining="$(cfip_rill_cli array-append "$item" <<<"$remaining")"
                rm -f "$refreshed_outcome" "$tmp_decision" "$tmp_outcome"
                continue
            fi
        else
            if ! current_measurement="$(cfip_rill_pending_target_context "$item_selected" "$item_family")"; then
                item="$(cfip_rill_cli item-merge <<<"$item" lastDeferralReason s measurement_path_unproven lastDeferredAt now "$now")"
                remaining="$(cfip_rill_cli array-append "$item" <<<"$remaining")"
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
        stored_measurement="$(cfip_rill_cli item-measurement <<<"$item")"
        if [[ -n "$domains" ]]; then current_measurement="$(cfip_rill_cli outcome-measurement "$tmp_outcome")"; fi
        if [[ -n "$stored_measurement" && -n "$current_measurement" ]] && ! cfip_rill_measurement_contexts_comparable "$stored_measurement" "$current_measurement"; then
            cfip_rill_pending_censor "$item_decision" measurement_context_changed
            cfip_log "Rill delayed feedback rejected: measurement_context_changed"
            rm -f "$tmp_decision" "$tmp_outcome"; continue
        fi
        if [[ "${CFIP_BYPASS_PROXY:-1}" != 0 && -n "$stored_measurement" ]]; then
            cfip_rill_cli stored-measurement-trusted <<<"$stored_measurement" || {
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
        item_attempts="$(cfip_rill_cli get attempts 0 <<<"$item")"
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
                    item="$(cfip_rill_cli item-merge <<<"$item" attempts n "$item_attempts" lastAttemptAt n "$now" lastErrorCode s attempts_exhausted)"
                    cfip_rill_dead_letter_queue "$item" || cfip_log "Rill feedback dead-letter write deferred"
                    cfip_rill_record_delayed_counter feedbackDeadLettered
                    cfip_log "Rill delayed feedback moved to dead letter after $item_attempts attempts"
                else
                    backoff=$(( 60 * (1 << item_attempts) ))
                    (( backoff > 21600 )) && backoff=21600
                    item="$(cfip_rill_cli item-merge <<<"$item" attempts n "$item_attempts" lastAttemptAt n "$now" dueAt n "$((now+backoff))" lastErrorCode s retryable_transport_or_runtime)"
                    remaining="$(cfip_rill_cli array-append "$item" <<<"$remaining")"
                fi
                ;;
        esac
        rm -f "$tmp_decision" "$tmp_outcome"
    done
    printf '%s\n' "$remaining" | cfip_atomic_write "$CFIP_RILL_PENDING_FILE" array
}

cfip_rill_inspect_json() {
    local schema="${1:-}" request response
    [[ -n "$schema" ]] || { schema="$(cfip_rill_schema_hash 2>/dev/null || true)"; }
    [[ -n "$schema" ]] || return 1
    request="$(cfip_rill_cli inspect-request "${CFIP_RUN_ID:-status}" "$schema" "$CFIP_RILL_PARTITION_KEY" "$(cfip_rill_state_generation)")"
    response="$(cfip_rill_runtime_call "$request" "$schema" 2>/dev/null || true)"
    # Validate and extract in one pass; callers only need the summary object.
    cfip_rill_cli inspect-summary <<<"$response" 2>/dev/null || printf '{}'
}
