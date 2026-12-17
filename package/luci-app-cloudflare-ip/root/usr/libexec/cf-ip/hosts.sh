#!/usr/bin/env bash
# Small, independent consumer for the last committed and revalidated CFI result.

CFIP_HOSTS_FILE="${CFIP_HOSTS_FILE:-/etc/hosts}"
CFIP_HOSTS_RESULT_FILE="${CFIP_HOSTS_RESULT_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/hosts-result.json}"
CFIP_HOSTS_STATUS_FILE="${CFIP_HOSTS_STATUS_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/hosts-status.json}"
CFIP_HOSTS_OWNERSHIP_FILE="${CFIP_HOSTS_OWNERSHIP_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/hosts-block.sha256}"
CFIP_HOSTS_PREIMAGE_FILE="${CFIP_HOSTS_PREIMAGE_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/hosts-preimage}"
CFIP_HOSTS_PREIMAGE_META_FILE="${CFIP_HOSTS_PREIMAGE_META_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/hosts-preimage.meta}"
# Minimal cross-run commit record: "<preimage hash> <new hash> <previous ownership>".
CFIP_HOSTS_PENDING_FILE="${CFIP_HOSTS_PENDING_FILE:-${CFIP_HOSTS_OWNERSHIP_FILE%/*}/hosts-transaction}"
# A committed replacement that still needs its DNS reload. Written after the
# ownership commit and cleared only once the refresh has been handled, so a
# crash between the file replacement and the reload is recovered on the next
# normal entry. A marker that no longer matches the live file is stale.
CFIP_HOSTS_REFRESH_FILE="${CFIP_HOSTS_REFRESH_FILE:-${CFIP_HOSTS_PENDING_FILE}.refresh}"
CFIP_HOSTS_REFRESH_PENDING=false
CFIP_HOSTS_POST_FINGERPRINT=""
CFIP_HOSTS_FILE_ROLLED_BACK=false
CFIP_HOSTS_BEGIN='# BEGIN CFI MANAGED HOSTS'
CFIP_HOSTS_END='# END CFI MANAGED HOSTS'
CFIP_HOSTS_MAX_DOMAINS=32
CFIP_HOSTS_MAX_LINE=253
# Per-binding retained count. The legacy single `hosts.ip_count` accepted 1..20
# from the UI while the engine always accepted any positive number; values above
# this bound stay readable (see cfip_hosts_normalize_bindings) so an existing
# configuration is never silently truncated, but new input stops here.
CFIP_HOSTS_MAX_COUNT=32
CFIP_HOSTS_DNS_CHECKED=0
CFIP_HOSTS_DNS_COMPLETED=0
CFIP_HOSTS_DNS_UNMAPPED=0
CFIP_HOSTS_DNS_TOTAL=0
CFIP_HOSTS_DNS_CHECKED_AT=""
CFIP_HOSTS_DNS_MAPPING_FINGERPRINT=""
CFIP_HOSTS_LAST_SUCCESS_AT=""
CFIP_HOSTS_DNS_RELOAD=skipped
CFIP_HOSTS_BINDING_COUNT=""
CFIP_HOSTS_CONFLICT_COUNT=""
CFIP_HOSTS_ALLOWED_COUNT=""
CFIP_HOSTS_PLANNED_DOMAIN_COUNT=""
CFIP_HOSTS_OPERATION_STATE=""
CFIP_HOSTS_APPLY_STATE=not_attempted
CFIP_HOSTS_FORCE_DNS_VERIFY=false
CFIP_HOSTS_DNS_MAX_CHECK="${CFIP_HOSTS_DNS_MAX_CHECK:-8}"
CFIP_HOSTS_DNS_TIMEOUT="${CFIP_HOSTS_DNS_TIMEOUT:-2}"
# False when the live managed block could not be read; an unreadable file is not
# the same evidence as "no mappings", and the UI must not print zero addresses.
CFIP_HOSTS_MAPPINGS_KNOWN=true
# Result snapshots written before per-binding counts were introduced carry no
# proof of real-target verification, so they can never be published again.
CFIP_HOSTS_RESULT_SCHEMA=2

CFIP_HOSTS_ENABLED=false
# Retained for the read-only legacy fallback in cfip_hosts_read_configured_bindings
# and for status compatibility; per-domain counts live in the binding list.
CFIP_HOSTS_IP_COUNT=1

cfip_hosts_atomic_json() {
    local target="$1" tmp
    mkdir -p "${target%/*}" || return 1
    tmp="$(mktemp "${target}.tmp.XXXXXX")" || return 1
    cat >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$target" || { rm -f "$tmp"; return 1; }
}

# Production keeps the rollback preimage root-owned and unreadable. A non-root
# test/dev harness cannot chown to root; ownership is already the safest one
# available there, so keep it and rely on the 0600 mode set by the caller.
cfip_hosts_own_preimage() {
    local file="$1"
    [[ "$(id -u)" == 0 ]] || return 0
    chown 0:0 "$file"
}

cfip_hosts_error() {
    local previous='{}' recovery="${CFIP_HOSTS_RECOVERY_STATE:-}"
    if [[ -s "$CFIP_HOSTS_STATUS_FILE" ]] && jq -e 'type=="object"' "$CFIP_HOSTS_STATUS_FILE" >/dev/null 2>&1; then
        previous="$(cat "$CFIP_HOSTS_STATUS_FILE")"
    fi
    jq -cn --argjson old "$previous" --arg state "${1:-failed}" --arg error "${2:-unknown}" --arg recovery "$recovery" \
      '$old + {success:false,state:$state,applyState:"failed",error:$error,observedAt:(now|floor),
               recoveryState:(if ($error=="rollback_failed" or $error=="rollback_conflict") then "failed"
                              elif $error=="transaction_recovery_failed" or $error=="transaction_conflict" then "failed"
                              elif ($recovery=="verified" or $recovery=="failed" or $recovery=="unknown") then $recovery
                              elif $old.recoveryState != null then $old.recoveryState
                              else "unknown" end)}' \
      | cfip_hosts_atomic_json "$CFIP_HOSTS_STATUS_FILE"
}

# Classify the actual Hosts file outcome. DNS verification and the trusted
# result snapshot are deliberately separate. Older callers/tests that do not
# provide target counts retain the previous warning-based compatibility path.
cfip_hosts_classify_apply_state() {
    local enabled="${1:-${CFIP_HOSTS_ENABLED:-false}}" operation="${2:-${CFIP_HOSTS_OPERATION_STATE:-}}" apply_rc="${3:-${CFIP_HOSTS_APPLY_RC:-0}}"
    CFIP_HOSTS_APPLY_STATE=not_attempted
    if [[ "$enabled" != true ]]; then
        CFIP_HOSTS_APPLY_STATE=disabled
    elif [[ "$apply_rc" != 0 ]]; then
        CFIP_HOSTS_APPLY_STATE=failed
    elif [[ "$operation" == empty ]]; then
        if [[ "${CFIP_HOSTS_FILE_CHANGED:-false}" == true ]]; then CFIP_HOSTS_APPLY_STATE=cleaned
        else CFIP_HOSTS_APPLY_STATE=no_targets; fi
    elif [[ "$operation" == stale || "$operation" == waiting ]]; then
        if [[ "${CFIP_HOSTS_ALLOWED_COUNT:-}" == 0 && "${CFIP_HOSTS_CONFLICT_COUNT:-0}" -gt 0 ]]; then
            CFIP_HOSTS_APPLY_STATE=conflict
        else CFIP_HOSTS_APPLY_STATE=waiting; fi
    elif [[ "$operation" == current ]] \
        && [[ "${CFIP_HOSTS_BINDING_COUNT:-}" =~ ^[0-9]+$ \
        && "${CFIP_HOSTS_ALLOWED_COUNT:-}" =~ ^[0-9]+$ \
        && "${CFIP_HOSTS_PLANNED_DOMAIN_COUNT:-}" =~ ^[0-9]+$ ]]; then
        if ((CFIP_HOSTS_ALLOWED_COUNT == 0)); then
            if ((CFIP_HOSTS_CONFLICT_COUNT > 0)); then CFIP_HOSTS_APPLY_STATE=conflict
            else CFIP_HOSTS_APPLY_STATE=no_targets; fi
        elif ((CFIP_HOSTS_PLANNED_DOMAIN_COUNT == 0)); then
            CFIP_HOSTS_APPLY_STATE=no_targets
        elif ((CFIP_HOSTS_PLANNED_DOMAIN_COUNT < CFIP_HOSTS_ALLOWED_COUNT)); then
            CFIP_HOSTS_APPLY_STATE=partial
        elif ((CFIP_HOSTS_CONFLICT_COUNT > 0)); then
            CFIP_HOSTS_APPLY_STATE=partial
        else CFIP_HOSTS_APPLY_STATE=applied; fi
    elif [[ "${CFIP_HOSTS_APPLY_WARNING:-}" == external_conflict ]]; then
        # Compatibility for older direct callers that only supplied warnings.
        CFIP_HOSTS_APPLY_STATE=partial
    else
        CFIP_HOSTS_APPLY_STATE=applied
    fi
    cfip_hosts_update_recovery_state "$apply_rc" "$enabled"
}

cfip_hosts_update_recovery_state() {
    local apply_rc="${1:-0}" enabled="${2:-${CFIP_HOSTS_ENABLED:-false}}"
    if [[ "${CFIP_HOSTS_FILE_ROLLED_BACK:-false}" == true ]]; then
        CFIP_HOSTS_RECOVERY_STATE=verified
        return 0
    fi
    case "${CFIP_HOSTS_ERROR:-}" in
        rollback_failed|rollback_conflict|transaction_recovery_failed|transaction_conflict)
            CFIP_HOSTS_RECOVERY_STATE=failed; return 0 ;;
    esac
    if [[ "$apply_rc" != 0 ]]; then
        CFIP_HOSTS_RECOVERY_STATE=unknown
    elif [[ "$enabled" == true || "${CFIP_HOSTS_FILE_CHANGED:-false}" == true ]]; then
        # A completed readback/idempotent apply needs no rollback. A disabled
        # no-op remains not_attempted, but an actual disable cleanup does not.
        CFIP_HOSTS_RECOVERY_STATE=not_required
    fi
}

cfip_hosts_apply_state_is_success() {
    case "$1" in
        applied|partial|cleaned|disabled) return 0 ;;
        no_targets) [[ "${CFIP_HOSTS_OPERATION_STATE:-}" == empty ]] && return 0 ;;
        *) return 1 ;;
    esac
}

cfip_hosts_apply_state_reason() {
    local state="${1:-${CFIP_HOSTS_APPLY_STATE:-not_attempted}}"
    if [[ -n "${CFIP_HOSTS_APPLY_WARNING:-}" ]]; then printf '%s' "$CFIP_HOSTS_APPLY_WARNING"; return 0; fi
    case "$state" in
        failed) printf '%s' "${CFIP_HOSTS_ERROR:-hosts_apply_failed}" ;;
        conflict) printf '%s' external_conflict ;;
        waiting) printf '%s' no_current_result ;;
        no_targets) printf '%s' no_mapped_targets ;;
        *) printf '%s' "${CFIP_HOSTS_ERROR:-hosts_apply_failed}" ;;
    esac
}

# Validate and normalise a single Hosts alias. Success prints the normalised
# name and returns 0; blank input returns 2; failure prints the stable error code
# and returns 1. Command substitution therefore preserves the reason without
# relying on subshell-side CFIP_HOSTS_ERROR assignments.
cfip_hosts_normalize_one() {
    local domain="${1:-}" label labels
    local LC_ALL=C
    cfip_hosts_normalize_error() {
        CFIP_HOSTS_ERROR="$1"
        printf '%s' "$1"
        return 1
    }
    CFIP_HOSTS_ERROR=""
    domain="${domain#"${domain%%[![:space:]]*}"}"
    domain="${domain%"${domain##*[![:space:]]}"}"
    [[ -n "$domain" ]] || return 2
    domain="${domain,,}"
    [[ "$domain" != *..* ]] || { cfip_hosts_normalize_error domain_syntax; return 1; }
    [[ "$domain" != *. ]] || domain="${domain%.}"
    ((${#domain}<=CFIP_HOSTS_MAX_LINE)) || { cfip_hosts_normalize_error domain_length; return 1; }
    [[ "$domain" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]] || { cfip_hosts_normalize_error domain_syntax; return 1; }
    labels="${domain//./ }"
    for label in $labels; do ((${#label}<=63)) || { cfip_hosts_normalize_error domain_length; return 1; }; done
    case "$domain" in
        localhost|local|invalid|test|example|example.com|example.net|example.org|*.localhost|*.local|*.invalid|*.test|*.example|*.example.com|*.example.net|*.example.org|*.onion)
            cfip_hosts_normalize_error reserved_domain; return 1 ;;
        # A named alias inside home.arpa is an ordinary local connect target;
        # the bare zone root and every other arpa/reverse name stay reserved.
        arpa|home.arpa)
            cfip_hosts_normalize_error reserved_domain; return 1 ;;
        *.home.arpa)
            : ;;
        *.arpa)
            cfip_hosts_normalize_error reserved_domain; return 1 ;;
    esac
    if cfip_is_ipv4 "$domain" || cfip_is_ipv6 "$domain"; then cfip_hosts_normalize_error ip_literal_not_domain; return 1; fi
    printf '%s' "$domain"
}

# Normalise an explicit domain -> retained-IP-count list. Input and output are
# arrays of {"domain":"…","count":"…"|"all"} objects; `count` stays a string so
# the historic `all` intent survives the whole pipeline. Duplicate names that
# ask for the same count collapse (the old list was deduplicated too); duplicates
# that disagree about the count are rejected instead of picking one arbitrarily.
cfip_hosts_normalize_bindings() {
    local input="$1" output="$2" historical="${3:-false}" staged domain count norm existing rc input_count significant_count
    local LC_ALL=C
    [[ -s "$input" && "$(wc -c <"$input")" -le 32768 ]] || { CFIP_HOSTS_ERROR=domain_input_size; return 1; }
    input_count="$(jq 'length' "$input" 2>/dev/null)" || { CFIP_HOSTS_ERROR=domain_count; return 1; }
    jq -e --argjson max "$CFIP_HOSTS_MAX_DOMAINS" '
        type=="array" and length<=$max and
        all(.[]; type=="object" and (.domain|type)=="string" and
                  ((.count|type)=="string" or (.count|type)=="number"))
    ' "$input" >/dev/null 2>&1 || { CFIP_HOSTS_ERROR=domain_count; return 1; }
    jq -e 'all(.[]; ((.domain|explode)|all(.[]; .>=32 and (. < 127 or . > 159))))' "$input" >/dev/null 2>&1 || { CFIP_HOSTS_ERROR=domain_syntax; return 1; }
    staged="$(mktemp "${output}.stage.XXXXXX")" || { CFIP_HOSTS_ERROR=temp_unavailable; return 1; }
    : >"$staged" || { rm -f "$staged"; CFIP_HOSTS_ERROR=temp_unavailable; return 1; }
    significant_count=0
    # \x01 is not IFS whitespace, so a leading separator keeps an empty domain
    # field empty instead of shifting the count into it.
    while IFS=$'\001' read -r domain count; do
        rc=0; norm="$(cfip_hosts_normalize_one "$domain")" || rc=$?
        if ((rc==2)); then continue; fi
        if ((rc!=0)); then CFIP_HOSTS_ERROR="$norm"; rm -f "$staged"; return 1; fi
        CFIP_HOSTS_ERROR=""
        significant_count=$((significant_count+1))
        count="${count#"${count%%[![:space:]]*}"}"
        count="${count%"${count##*[![:space:]]}"}"
        if [[ "$count" != all ]]; then
            # Bound the textual value before arithmetic: 10# on a very long
            # integer can overflow or fail under Bash. Leading zeroes are not
            # accepted here because the RPC/UI emits canonical positive counts.
            if [[ "$count" =~ ^[1-9][0-9]{1,9}$ && "$historical" == true ]]; then
                # Legacy per-domain values can predate the current 32-address
                # input bound. Keep them verbatim for correction in the UI;
                # planning clamps to the actual shared pool without truncating
                # or rewriting the saved intent.
                :
            elif [[ "$count" =~ ^[1-9][0-9]{0,2}$ ]] && ((10#$count >= 1 && 10#$count <= CFIP_HOSTS_MAX_COUNT)); then
                count="$((10#$count))"
            else
                rm -f "$staged"; CFIP_HOSTS_ERROR=invalid_ip_count; return 1
            fi
        fi
        # Bound is 32 entries, so a linear lookup is cheaper than a hash and
        # stays portable. A name may appear once: a repeat that agrees on the
        # count collapses (the old list was deduplicated too), a repeat that
        # disagrees is ambiguous and must be resolved by the user.
        existing="$(awk -F'\t' -v d="$norm" '$1==d{print $2; exit}' "$staged")"
        if [[ -n "$existing" ]]; then
            [[ "$existing" == "$count" ]] && continue
            rm -f "$staged"; CFIP_HOSTS_ERROR=duplicate_domain; return 1
        fi
        printf '%s\t%s\n' "$norm" "$count" >>"$staged" || { rm -f "$staged"; CFIP_HOSTS_ERROR=domain_input_size; return 1; }
    done < <(jq -r '.[] | "\(.domain)\u0001\(.count)"' "$input")
    # An array containing only blank rows is an accidental empty submission,
    # not the explicit [] sent by "delete every row and save".
    if ((input_count>0 && significant_count==0)); then
        rm -f "$staged"; CFIP_HOSTS_ERROR=empty_binding_list; return 1
    fi
    jq -R 'split("\t")|{domain:.[0],count:.[1]}' "$staged" | jq -s '.' >"$output" || { rm -f "$staged"; CFIP_HOSTS_ERROR=invalid_domains; return 1; }
    rm -f "$staged"
    [[ "$(jq 'length' "$output")" -le "$CFIP_HOSTS_MAX_DOMAINS" ]]
}

cfip_hosts_validate_selection() {
    local selected="$1" output="$2"
    jq -e 'type=="array" and length>0 and all(.[]; type=="object" and (.ip|type)=="string" and (.family=="ipv4" or .family=="ipv6"))' "$selected" >/dev/null 2>&1 || return 1
    : >"$output" || return 1
    local ip family
    declare -A seen_ips=()
    while IFS=$'\t' read -r family ip; do
        if [[ "$family" == ipv4 ]]; then cfip_is_ipv4 "$ip" || return 1
        else cfip_is_ipv6 "$ip" || return 1; fi
        [[ -z "${seen_ips[$ip]+x}" ]] || continue
        seen_ips[$ip]=1
        printf '%s\t%s\n' "$family" "$ip" >>"$output" || return 1
    done < <(jq -r '.[]|[.family,.ip]|@tsv' "$selected")
    [[ -s "$output" ]]
}

cfip_hosts_result_is_current() {
    local fp now at max_age
    [[ -f "$CFIP_HOSTS_RESULT_FILE" && ! -L "$CFIP_HOSTS_RESULT_FILE" ]] || return 1
    # schemaVersion 2 snapshots record the real targets the candidates were
    # verified against. Anything older may be a CFST-only ranking from the
    # retired standalone mode and is never treated as trustworthy evidence.
    jq -e --argjson schema "$CFIP_HOSTS_RESULT_SCHEMA" '
        type=="object" and .schemaVersion==$schema and (.runId|type)=="string"
        and (.ips|type)=="array" and (.ips|length)>0
        and (.contextFingerprint|type)=="string" and (.createdAt|type)=="number"
        and (.targetDomains|type)=="array" and (.targetDomains|length)>0
        and .verified==true' "$CFIP_HOSTS_RESULT_FILE" >/dev/null 2>&1 || return 1
    fp="$(cfip_reuse_config_fingerprint)" || return 1
    [[ "$(jq -r '.contextFingerprint' "$CFIP_HOSTS_RESULT_FILE")" == "$fp" ]] || return 1
    at="$(jq -r '.createdAt' "$CFIP_HOSTS_RESULT_FILE")"; now="$(date +%s)"
    # Reuse's full-optimize interval decides when a new measurement is due;
    # it is not the lifetime of the last verified Hosts snapshot. Otherwise a
    # valid manual Hosts sync becomes "no current result" between short reuse
    # intervals. Keep a separate, explicit and much wider snapshot bound.
    max_age="${CFIP_HOSTS_RESULT_MAX_AGE:-604800}"
    [[ "$max_age" =~ ^[1-9][0-9]*$ ]] || max_age=604800
    [[ "$at" =~ ^[0-9]+$ ]] && ((at>0 && at<=now && now-at<=max_age))
}

cfip_hosts_check_structure() {
    local file="$1" begins ends
    begins="$(grep -Fxc "$CFIP_HOSTS_BEGIN" "$file" 2>/dev/null || true)"
    ends="$(grep -Fxc "$CFIP_HOSTS_END" "$file" 2>/dev/null || true)"
    [[ "$begins" =~ ^[0-9]+$ && "$ends" =~ ^[0-9]+$ ]] || return 1
    ((begins==ends && begins<=1)) || return 1
    if ((begins==1)); then
        awk -v b="$CFIP_HOSTS_BEGIN" -v e="$CFIP_HOSTS_END" '($0==b){if(s)exit 2;s=1;next}($0==e){if(!s)exit 2;s=0;seen=1;next}END{if(s||!seen)exit 2}' "$file" || return 1
    fi
}

cfip_hosts_block_fingerprint() {
    local file="$1"
    awk -v b="$CFIP_HOSTS_BEGIN" -v e="$CFIP_HOSTS_END" '$0==b{s=1} s{print} $0==e{s=0}' "$file" | sha256sum | awk '{print $1}'
}

cfip_hosts_discard_journal() {
    rm -f "$CFIP_HOSTS_PREIMAGE_FILE" "$CFIP_HOSTS_PREIMAGE_META_FILE" "$CFIP_HOSTS_PENDING_FILE"
}

# Clear the whole transaction, including the pending-refresh marker. Only call
# this after the DNS refresh (or the decision that none is needed) is done.
cfip_hosts_discard_preimage() {
    cfip_hosts_discard_journal
    rm -f "$CFIP_HOSTS_REFRESH_FILE"
}

cfip_hosts_rollback_write() {
    local current_hash expected mode owner old_owner temp meta
    [[ -f "$CFIP_HOSTS_PREIMAGE_FILE" && ! -L "$CFIP_HOSTS_PREIMAGE_FILE" && -f "$CFIP_HOSTS_PREIMAGE_META_FILE" && ! -L "$CFIP_HOSTS_PREIMAGE_META_FILE" ]] || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    expected="$(cat "$CFIP_HOSTS_PREIMAGE_META_FILE")"
    [[ "$expected" =~ ^(none|[0-9a-f]{64})\ ([0-7]{3,4})\ ([0-9]+:[0-9]+)$ ]] || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    old_owner="${BASH_REMATCH[1]}"; mode="${BASH_REMATCH[2]}"; owner="${BASH_REMATCH[3]}"
    current_hash="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    [[ -n "$CFIP_HOSTS_POST_FINGERPRINT" && "$current_hash" == "$CFIP_HOSTS_POST_FINGERPRINT" ]] || { CFIP_HOSTS_ERROR=rollback_conflict; return 1; }
    temp="$(mktemp "${CFIP_HOSTS_FILE}.cfi-rollback.XXXXXX")" || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    cat "$CFIP_HOSTS_PREIMAGE_FILE" >"$temp" && chmod "$mode" "$temp" && chown "$owner" "$temp" || { rm -f "$temp"; CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    [[ ! -L "$CFIP_HOSTS_FILE" && "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$current_hash" ]] || { rm -f "$temp"; CFIP_HOSTS_ERROR=rollback_conflict; return 1; }
    mv -f "$temp" "$CFIP_HOSTS_FILE" || { rm -f "$temp"; CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    cmp -s "$CFIP_HOSTS_PREIMAGE_FILE" "$CFIP_HOSTS_FILE" || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    if [[ "$old_owner" == none ]]; then rm -f "$CFIP_HOSTS_OWNERSHIP_FILE" || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    else
        temp="$(mktemp "${CFIP_HOSTS_OWNERSHIP_FILE}.tmp.XXXXXX")" || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
        printf '%s\n' "$old_owner" >"$temp" && chmod 600 "$temp" && mv -f "$temp" "$CFIP_HOSTS_OWNERSHIP_FILE" || { rm -f "$temp"; CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    fi
    CFIP_HOSTS_FILE_ROLLED_BACK=true
    cfip_hosts_discard_preimage
}

cfip_hosts_external_conflicts() {
    local file="$1" bindings_json="$2" output="$3"
    awk -v b="$CFIP_HOSTS_BEGIN" -v e="$CFIP_HOSTS_END" '
      $0==b{s=1;next} $0==e{s=0;next} s{next}
      {
        line=$0
        sub(/#.*/, "", line)
        $0=line
        if (NF < 2) next
        for(i=2;i<=NF;i++){name=tolower($i);sub(/\.$/,"",name);print name}
      }
    ' "$file" | sort -u >"$output.external" || return 1
    jq --rawfile ext "$output.external" '
        . as $bindings
        | ($ext|split("\n")) as $all
        | $bindings | map(. as $b | select(($all|index($b.domain))!=null))
    ' "$bindings_json" >"$output" || return 1
    rm -f "$output.external"
}

# Build the exact (address, domain) plan for the current result pool. Every
# binding takes its own top-N slice from the one shared, already-ranked pool;
# the pool is never crossed with the domain list, so three bindings that ask for
# 1/3/2 addresses out of [A,B,C,D] produce six pairs, not twelve.
cfip_hosts_plan_from_pool() {
    local bindings_json="$1" selected="$2" output="$3" pool n domain count
    pool="$(jq 'length' "$selected")" || return 1
    : >"$output.tmp" || return 1
    while IFS=$'\001' read -r domain count; do
        [[ -n "$domain" ]] || continue
        if [[ "$count" == all ]]; then n="$pool"; else n=$((10#$count)); fi
        ((n>pool)) && n="$pool"
        ((n>0)) || continue
        jq -r --argjson n "$n" --arg domain "$domain" '.[0:$n][] | "\(.ip)\t\($domain)"' "$selected" >>"$output.tmp" || { rm -f "$output.tmp"; return 1; }
    done < <(jq -r '.[] | "\(.domain)\u0001\(.count)"' "$bindings_json")
    jq -R 'split("\t")|select(length==2)|{ip:.[0],domain:.[1]}' "$output.tmp" | jq -s '.' >"$output" || { rm -f "$output.tmp"; return 1; }
    rm -f "$output.tmp"
}

# Project the pairs that already exist in the live block onto the current
# binding list: deleted domains disappear, a reduced count truncates in file
# order, and addresses are never reused across domains.
cfip_hosts_plan_from_block() {
    local bindings_json="$1" old_pairs="$2" output="$3"
    jq -c --slurpfile bindings "$bindings_json" '
        . as $rows | $bindings[0] as $bindings
        | [ $bindings[]
            | . as $b
            | [ $rows[] | select(.domain == $b.domain) ]
            | (if $b.count == "all" then . else .[0:($b.count|tonumber)] end)
            | map({ip: .ip, domain: $b.domain}) ]
        | add // []
    ' "$old_pairs" >"$output"
}

cfip_hosts_render_block() {
    local pairs_json="$1" output="$2"
    {
        printf '%s\n' "$CFIP_HOSTS_BEGIN"
        jq -r '.[] | "\(.ip) \(.domain)"' "$pairs_json"
        printf '%s\n' "$CFIP_HOSTS_END"
    } >"$output"
}

cfip_hosts_read_metadata() {
    local file="$1" listing permissions owner group index char bit weight value mode special=0
    listing="$(LC_ALL=C ls -ldn "$file" 2>/dev/null)" || return 1
    permissions="$(printf '%s\n' "$listing" | awk '{print $1}')"
    owner="$(printf '%s\n' "$listing" | awk '{print $3}')"
    group="$(printf '%s\n' "$listing" | awk '{print $4}')"
    [[ "$permissions" =~ ^-[rwxStTs-]{9}$ && "$owner" =~ ^[0-9]+$ && "$group" =~ ^[0-9]+$ ]] || return 1
    value=0
    for index in 1 2 3 4 5 6 7 8 9; do
        char="${permissions:index:1}"
        bit=0
        case "$char" in
            r) bit=4 ;;
            w) bit=2 ;;
            x|s|t) bit=1 ;;
        esac
        case $(( (index-1)/3 )) in
            0) weight=64 ;;
            1) weight=8 ;;
            *) weight=1 ;;
        esac
        value=$((value+bit*weight))
        case "$index:$char" in
            3:s|3:S) special=$((special+4)) ;;
            6:s|6:S) special=$((special+2)) ;;
            9:t|9:T) special=$((special+1)) ;;
        esac
    done
    printf -v mode '%04o' "$((special*512+value))"
    CFIP_HOSTS_FILE_MODE="$mode"
    CFIP_HOSTS_FILE_OWNER="$owner:$group"
}

cfip_hosts_file_safe() {
    [[ "$CFIP_HOSTS_FILE" == /* && "$CFIP_HOSTS_FILE" != / && ! -L "$CFIP_HOSTS_FILE" && -f "$CFIP_HOSTS_FILE" ]] || return 1
    [[ "${CFIP_HOSTS_TESTING:-0}" == 1 || "$CFIP_HOSTS_FILE" == /etc/hosts ]] || return 1
    cfip_path_symlink_component "$CFIP_HOSTS_FILE" && return 1
    if [[ -r /proc/mounts ]] && awk -v path="$CFIP_HOSTS_FILE" '$2==path{found=1} END{exit !found}' /proc/mounts; then return 1; fi
    return 0
}

cfip_hosts_pending_write() {
    local pre="$1" post="$2" old_owner="$3" tmp
    mkdir -p "${CFIP_HOSTS_PENDING_FILE%/*}" || return 1
    tmp="$(mktemp "${CFIP_HOSTS_PENDING_FILE}.tmp.XXXXXX")" || return 1
    printf '%s %s %s\n' "$pre" "$post" "$old_owner" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$CFIP_HOSTS_PENDING_FILE" || { rm -f "$tmp"; return 1; }
}

# Record the hash of a committed replacement that still needs its DNS reload.
cfip_hosts_refresh_mark() {
    local hash="$1" tmp
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || { CFIP_HOSTS_ERROR=refresh_state_failed; return 1; }
    mkdir -p "${CFIP_HOSTS_REFRESH_FILE%/*}" || { CFIP_HOSTS_ERROR=refresh_state_failed; return 1; }
    tmp="$(mktemp "${CFIP_HOSTS_REFRESH_FILE}.tmp.XXXXXX")" || { CFIP_HOSTS_ERROR=refresh_state_failed; return 1; }
    printf '%s\n' "$hash" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$CFIP_HOSTS_REFRESH_FILE" || { rm -f "$tmp"; CFIP_HOSTS_ERROR=refresh_state_failed; return 1; }
}

# A pending refresh is only meaningful while the live file still has the hash
# that was committed. Anything else (missing, malformed, stale) is discarded so
# a normal sync never sends an extra HUP.
cfip_hosts_refresh_pending() {
    local hash current
    [[ -e "$CFIP_HOSTS_REFRESH_FILE" || -L "$CFIP_HOSTS_REFRESH_FILE" ]] || return 1
    if [[ ! -f "$CFIP_HOSTS_REFRESH_FILE" || -L "$CFIP_HOSTS_REFRESH_FILE" || ! -f "$CFIP_HOSTS_FILE" || -L "$CFIP_HOSTS_FILE" ]]; then
        rm -f "$CFIP_HOSTS_REFRESH_FILE"; return 1
    fi
    hash="$(cat "$CFIP_HOSTS_REFRESH_FILE" 2>/dev/null || true)"
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || { rm -f "$CFIP_HOSTS_REFRESH_FILE"; return 1; }
    current="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" || { rm -f "$CFIP_HOSTS_REFRESH_FILE"; return 1; }
    [[ "$current" == "$hash" ]] || { rm -f "$CFIP_HOSTS_REFRESH_FILE"; return 1; }
    return 0
}

# Finish the ownership half of a Hosts replacement that was interrupted, or
# discard a journal whose replacement never landed. Anything else is external
# interference and must not be overwritten.
cfip_hosts_recover_pending() {
    local pre post old_owner current block_fp existing
    [[ -e "$CFIP_HOSTS_PENDING_FILE" || -L "$CFIP_HOSTS_PENDING_FILE" ]] || return 0
    [[ -f "$CFIP_HOSTS_PENDING_FILE" && ! -L "$CFIP_HOSTS_PENDING_FILE" ]] || { CFIP_HOSTS_ERROR=transaction_recovery_failed; return 1; }
    read -r pre post old_owner <"$CFIP_HOSTS_PENDING_FILE" || { CFIP_HOSTS_ERROR=transaction_recovery_failed; return 1; }
    [[ "$pre" =~ ^[0-9a-f]{64}$ && "$post" =~ ^[0-9a-f]{64}$ && "$old_owner" =~ ^(none|[0-9a-f]{64})$ ]] || { CFIP_HOSTS_ERROR=transaction_recovery_failed; return 1; }
    current="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" || { CFIP_HOSTS_ERROR=transaction_recovery_failed; return 1; }
    if [[ "$current" == "$pre" ]]; then
        cfip_hosts_discard_preimage
        return 0
    fi
    [[ "$current" == "$post" ]] || { CFIP_HOSTS_ERROR=transaction_conflict; return 1; }
    cfip_hosts_check_structure "$CFIP_HOSTS_FILE" || { CFIP_HOSTS_ERROR=transaction_recovery_failed; return 1; }
    if grep -Fqx "$CFIP_HOSTS_BEGIN" "$CFIP_HOSTS_FILE"; then
        block_fp="$(cfip_hosts_block_fingerprint "$CFIP_HOSTS_FILE")"
        existing=""
        [[ -f "$CFIP_HOSTS_OWNERSHIP_FILE" && ! -L "$CFIP_HOSTS_OWNERSHIP_FILE" ]] && existing="$(cat "$CFIP_HOSTS_OWNERSHIP_FILE" 2>/dev/null || true)"
        if [[ "$existing" != "$block_fp" ]]; then
            local tmp
            tmp="$(mktemp "${CFIP_HOSTS_OWNERSHIP_FILE}.tmp.XXXXXX")" || { CFIP_HOSTS_ERROR=ownership_state_failed; return 1; }
            printf '%s\n' "$block_fp" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$CFIP_HOSTS_OWNERSHIP_FILE" || { rm -f "$tmp"; CFIP_HOSTS_ERROR=ownership_state_failed; return 1; }
        fi
    else
        rm -f "$CFIP_HOSTS_OWNERSHIP_FILE" || { CFIP_HOSTS_ERROR=ownership_state_failed; return 1; }
    fi
    # The replacement landed but its DNS reload may not have run. Keep a marker
    # so the next normal entry refreshes exactly once; the journal itself is done.
    cfip_hosts_refresh_mark "$post" || { CFIP_HOSTS_ERROR=refresh_state_failed; return 1; }
    cfip_hosts_refresh_pending || { CFIP_HOSTS_ERROR=refresh_state_failed; return 1; }
    CFIP_HOSTS_REFRESH_PENDING=true
    cfip_hosts_discard_journal
}

# Print the exact pairs in the live managed block. Return 0 only after the
# whole file was read and the JSON pipeline succeeded. Callers that need the
# list must use command substitution and inspect the return code in the same
# shell (`if mappings="$(...)"; then`); a global set inside $(...) cannot
# propagate through Bash's subshell.
cfip_hosts_block_mappings() {
    local file="${CFIP_HOSTS_FILE:-}" tmpdir awk_rc=0 structure_rc=0
    CFIP_HOSTS_MAPPINGS_KNOWN=false
    if [[ -z "$file" || ! -f "$file" || -L "$file" || ! -r "$file" ]]; then
        printf '[]\n'
        return 1
    fi
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-hosts-read.XXXXXX")" || { printf '[]\n'; return 1; }
    cfip_hosts_check_structure "$file" || structure_rc=$?
    awk -v b="$CFIP_HOSTS_BEGIN" -v e="$CFIP_HOSTS_END" '
      $0==b{s=1;next} $0==e{s=0;next}
      s && $0 !~ /^[[:space:]]*$/ && $0 !~ /^[[:space:]]*#/ {for(i=2;i<=NF;i++){name=tolower($i);sub(/\.$/,"",name);print $1 "\t" name}}
    ' "$file" >"$tmpdir/pairs.tsv" || awk_rc=$?
    if ((awk_rc!=0 || structure_rc!=0)); then
        rm -rf "$tmpdir"; printf '[]\n'; return 1
    fi
    if ! jq -R 'split("\t")|select(length==2)|{ip:.[0],domain:.[1]}' "$tmpdir/pairs.tsv" \
        | jq -s -e 'if type=="array" and all(.[];(.ip|type)=="string" and (.domain|type)=="string") then . else error("invalid mapping rows") end' >"$tmpdir/mappings.json" 2>/dev/null; then
        rm -rf "$tmpdir"; printf '[]\n'; return 1
    fi
    cat "$tmpdir/mappings.json"
    rm -rf "$tmpdir"
    CFIP_HOSTS_MAPPINGS_KNOWN=true
    return 0
}

# With no usable current result, still honour removals: keep only the exact
# (address, domain) pairs that already exist for a still-bound domain, drop
# deleted domains, and truncate a reduced count. Nothing is rebuilt from a
# global address pool, so one domain's addresses can never leak into another.
cfip_hosts_prune_stale_domains() {
    local bindings="$1" tempdir plan old mappings
    [[ -f "$CFIP_HOSTS_FILE" && ! -L "$CFIP_HOSTS_FILE" ]] || return 0
    grep -Fqx "$CFIP_HOSTS_BEGIN" "$CFIP_HOSTS_FILE" || return 0
    cfip_hosts_check_structure "$CFIP_HOSTS_FILE" || { CFIP_HOSTS_ERROR=managed_block_malformed; return 1; }
    if ! mappings="$(cfip_hosts_block_mappings)"; then
        CFIP_HOSTS_ERROR=hosts_read_failed; return 1
    fi
    tempdir="$(mktemp -d "${CFIP_RUNTIME_DIR:-/tmp/cf_ip}/hosts-prune.XXXXXX")" || { CFIP_HOSTS_ERROR=temp_unavailable; return 1; }
    old="$tempdir/old.json"
    printf '%s\n' "$mappings" >"$old" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    plan="$tempdir/plan.json"
    cfip_hosts_plan_from_block "$bindings" "$old" "$plan" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    jq -c '[.[]|{ip:.ip,family:(if (.ip|contains(":")) then "ipv6" else "ipv4" end)}]|unique_by(.ip)' "$plan" >"$tempdir/selected.json" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    cfip_hosts_update_file "$bindings" "$tempdir/selected.json" "$plan" || { rm -rf "$tempdir"; return 1; }
    rm -rf "$tempdir"
}

cfip_hosts_update_file() {
    local bindings_json="$1" selected="$2" plan_override="${3:-}" tempdir current next conflicts selection plan
    CFIP_HOSTS_FILE_CHANGED=false
    CFIP_HOSTS_REFRESH_PENDING=false
    CFIP_HOSTS_RECOVERY_STATE=not_attempted
    CFIP_HOSTS_BINDING_COUNT="$(jq 'length' "$bindings_json" 2>/dev/null || printf 0)"
    CFIP_HOSTS_CONFLICT_COUNT=0
    CFIP_HOSTS_ALLOWED_COUNT="$CFIP_HOSTS_BINDING_COUNT"
    CFIP_HOSTS_PLANNED_MAPPING_COUNT=""
    cfip_hosts_file_safe || { CFIP_HOSTS_ERROR=hosts_file_unsafe; return 1; }
    jq -e 'type=="array" and all(.[]; type=="object" and (.domain|type)=="string" and ((.count|type)=="string" or (.count|type)=="number"))' "$bindings_json" >/dev/null 2>&1 || { CFIP_HOSTS_ERROR=invalid_domains; return 1; }
    jq -e 'type=="array"' "$selected" >/dev/null 2>&1 || { CFIP_HOSTS_ERROR=result_invalid; return 1; }
    if [[ -n "$plan_override" ]]; then jq -e 'type=="array"' "$plan_override" >/dev/null 2>&1 || { CFIP_HOSTS_ERROR=result_invalid; return 1; }; fi
    cfip_hosts_recover_pending || return 1
    # A commit from a previous run may still owe a DNS reload.
    if cfip_hosts_refresh_pending; then CFIP_HOSTS_REFRESH_PENDING=true; fi
    tempdir="$(mktemp -d "${CFIP_RUNTIME_DIR:-/tmp/cf_ip}/hosts.XXXXXX")" || { CFIP_HOSTS_ERROR=temp_unavailable; return 1; }
    current="$tempdir/current"; next="$tempdir/next"; conflicts="$tempdir/conflicts"
    selection="$tempdir/selected.json"
    # Snapshot first: structure, ownership and metadata must all describe the
    # same bytes that were actually rendered and replaced.
    cp -p "$CFIP_HOSTS_FILE" "$current" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_read_failed; return 1; }
    cfip_hosts_check_structure "$current" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=managed_block_malformed; return 1; }
    local has_block=false prior_fingerprint current_fingerprint
    grep -Fqx "$CFIP_HOSTS_BEGIN" "$current" && has_block=true
    if [[ "$has_block" == true ]]; then
        [[ -f "$CFIP_HOSTS_OWNERSHIP_FILE" && ! -L "$CFIP_HOSTS_OWNERSHIP_FILE" ]] || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=managed_block_unowned; return 1; }
        prior_fingerprint="$(cat "$CFIP_HOSTS_OWNERSHIP_FILE" 2>/dev/null || true)"
        current_fingerprint="$(cfip_hosts_block_fingerprint "$current")"
        [[ "$prior_fingerprint" =~ ^[0-9a-f]{64}$ && "$prior_fingerprint" == "$current_fingerprint" ]] || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=managed_block_edited; return 1; }
    elif [[ -e "$CFIP_HOSTS_OWNERSHIP_FILE" || -L "$CFIP_HOSTS_OWNERSHIP_FILE" ]]; then
        rm -rf "$tempdir"; CFIP_HOSTS_ERROR=managed_block_missing; return 1
    fi
    if [[ "$(jq 'length' "$selected")" == 0 ]]; then
        printf '[]\n' >"$selection"
    else
        local selected_tsv="$tempdir/selected.tsv"
        cfip_hosts_validate_selection "$selected" "$selected_tsv" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=result_invalid; return 1; }
        jq -R 'split("\t")|{family:.[0],ip:.[1]}' "$selected_tsv" | jq -s '.' >"$selection" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=result_invalid; return 1; }
    fi
    cfip_hosts_external_conflicts "$current" "$bindings_json" "$conflicts" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=conflict_scan_failed; return 1; }
    # The status and the UI carry the conflicting names, not the binding records.
    CFIP_HOSTS_CONFLICTS="$(jq -c '[.[].domain]' "$conflicts")"
    CFIP_HOSTS_CONFLICT_COUNT="$(jq 'length' "$conflicts" 2>/dev/null || printf 0)"
    local allowed="$tempdir/allowed"
    jq --slurpfile conflicts "$conflicts" 'map(. as $b | select(([$conflicts[0][].domain]|index($b.domain))==null))' "$bindings_json" >"$allowed" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    CFIP_HOSTS_ALLOWED_COUNT="$(jq 'length' "$allowed" 2>/dev/null || printf 0)"
    plan="$tempdir/plan.json"
    if [[ -n "$plan_override" ]]; then
        # A pruned plan is an exact projection of the live block; it may only
        # drop rows, never invent an address for a domain.
        jq --slurpfile allowed "$allowed" '
            . as $plan
            | [$allowed[0][].domain] as $ok
            | $plan | map(. as $r | select(($ok|index($r.domain)) != null))
        ' "$plan_override" >"$plan" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    else
        cfip_hosts_plan_from_pool "$allowed" "$selection" "$plan" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    fi
    CFIP_HOSTS_PLANNED_MAPPING_COUNT="$(jq 'length' "$plan" 2>/dev/null || printf 0)"
    CFIP_HOSTS_PLANNED_DOMAIN_COUNT="$(jq '[.[].domain]|unique|length' "$plan" 2>/dev/null || printf 0)"
    cfip_hosts_render_block "$plan" "$tempdir/block" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    awk -v b="$CFIP_HOSTS_BEGIN" -v e="$CFIP_HOSTS_END" -v block="$tempdir/block" '
      $0==b {while ((getline line < block)>0) print line; close(block); s=1; next}
      $0==e {s=0; next}
      !s {print}
    ' "$current" >"$next" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    if [[ ! -s "$allowed" || "$(jq 'length' "$allowed")" == 0 ]]; then
        awk -v b="$CFIP_HOSTS_BEGIN" -v e="$CFIP_HOSTS_END" '$0==b{s=1;next}$0==e{s=0;next}!s{print}' "$current" >"$next" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    elif ! grep -Fqx "$CFIP_HOSTS_BEGIN" "$current"; then
        [[ ! -s "$next" || "$(tail -c1 "$next" | wc -l | tr -d ' ')" == 1 ]] || printf '\n' >>"$next"
        cat "$tempdir/block" >>"$next" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    fi
    if cmp -s "$current" "$next"; then
        rm -rf "$tempdir"
        cfip_hosts_dns_publish_from_live || return 1
        return 0
    fi
    local mode owner before after old_owner rollback_tmp meta_tmp staged_hash replacement
    cfip_hosts_read_metadata "$current" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_metadata_unavailable; return 1; }
    mode="$CFIP_HOSTS_FILE_MODE"; owner="$CFIP_HOSTS_FILE_OWNER"
    mkdir -p "${CFIP_HOSTS_PREIMAGE_FILE%/*}" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=backup_unavailable; return 1; }
    old_owner=none; [[ -f "$CFIP_HOSTS_OWNERSHIP_FILE" && ! -L "$CFIP_HOSTS_OWNERSHIP_FILE" ]] && old_owner="$(cat "$CFIP_HOSTS_OWNERSHIP_FILE")"
    rollback_tmp="$(mktemp "${CFIP_HOSTS_PREIMAGE_FILE}.tmp.XXXXXX")" && cat "$current" >"$rollback_tmp" && chmod 600 "$rollback_tmp" && cfip_hosts_own_preimage "$rollback_tmp" && mv -f "$rollback_tmp" "$CFIP_HOSTS_PREIMAGE_FILE" || { rm -f "${rollback_tmp:-}"; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=backup_unavailable; return 1; }
    meta_tmp="$(mktemp "${CFIP_HOSTS_PREIMAGE_META_FILE}.tmp.XXXXXX")" && printf '%s %s %s\n' "$old_owner" "$mode" "$owner" >"$meta_tmp" && chmod 600 "$meta_tmp" && mv -f "$meta_tmp" "$CFIP_HOSTS_PREIMAGE_META_FILE" || { rm -f "${meta_tmp:-}"; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=backup_unavailable; return 1; }
    # Compare against the snapshot that was actually rendered. Re-reading the
    # live file here would adopt a concurrent external edit as the baseline.
    before="$(sha256sum "$current" | awk '{print $1}')" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_fingerprint_failed; return 1; }
    [[ -f "$CFIP_HOSTS_FILE" && ! -L "$CFIP_HOSTS_FILE" ]] && [[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$before" ]] || { cfip_hosts_discard_journal; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_changed_concurrently; return 1; }
    chmod "$mode" "$next" && chown "$owner" "$next" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_metadata_failed; return 1; }
    staged_hash="$(sha256sum "$next" | awk '{print $1}')" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_fingerprint_failed; return 1; }
    replacement="$(mktemp "${CFIP_HOSTS_FILE}.cfi.XXXXXX")" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_stage_failed; return 1; }
    (umask 077; cat "$next" >"$replacement") && chmod "$mode" "$replacement" && chown "$owner" "$replacement" || { rm -f "$replacement"; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_stage_failed; return 1; }
    # The staged file must still be exactly the staged_hash we will publish.
    [[ "$(sha256sum "$replacement" | awk '{print $1}')" == "$staged_hash" ]] || { rm -f "$replacement"; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_stage_failed; return 1; }
    cfip_hosts_pending_write "$before" "$staged_hash" "$old_owner" || { rm -f "$replacement"; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=backup_unavailable; return 1; }
    [[ -f "$CFIP_HOSTS_FILE" && ! -L "$CFIP_HOSTS_FILE" ]] && [[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$before" ]] || { rm -f "$replacement"; cfip_hosts_discard_journal; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_changed_concurrently; return 1; }
    mv -f "$replacement" "$CFIP_HOSTS_FILE" || { rm -f "$replacement"; cfip_hosts_discard_journal; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_replace_failed; return 1; }
    after="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')"
    # Only the content we staged may authorise a rollback.
    CFIP_HOSTS_POST_FINGERPRINT="$staged_hash"
    if [[ "$after" != "$staged_hash" ]] || ! cmp -s "$next" "$CFIP_HOSTS_FILE"; then
        if cfip_hosts_rollback_write; then CFIP_HOSTS_ERROR=hosts_readback_failed; CFIP_HOSTS_RECOVERY_STATE=verified
        else CFIP_HOSTS_RECOVERY_STATE=failed; fi
        rm -rf "$tempdir"
        return 1
    fi
    if grep -Fqx "$CFIP_HOSTS_BEGIN" "$CFIP_HOSTS_FILE"; then
        local block_fingerprint ownership_tmp
        block_fingerprint="$(cfip_hosts_block_fingerprint "$next")"
        ownership_tmp="$(mktemp "${CFIP_HOSTS_OWNERSHIP_FILE}.tmp.XXXXXX")" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=ownership_state_failed; return 1; }
        printf '%s\n' "$block_fingerprint" >"$ownership_tmp" && chmod 600 "$ownership_tmp" && mv -f "$ownership_tmp" "$CFIP_HOSTS_OWNERSHIP_FILE" || { rm -f "$ownership_tmp"; CFIP_HOSTS_ERROR=ownership_state_failed; cfip_hosts_rollback_write || true; rm -rf "$tempdir"; return 1; }
    else
        rm -f "$CFIP_HOSTS_OWNERSHIP_FILE" || { CFIP_HOSTS_ERROR=ownership_state_failed; cfip_hosts_rollback_write || true; rm -rf "$tempdir"; return 1; }
    fi
    # Commit landed: remember that its DNS reload is still owed, then retire the
    # journal. The preimage is kept until the reload (or rollback) is handled.
    cfip_hosts_refresh_mark "$staged_hash" || { rm -rf "$tempdir"; return 1; }
    CFIP_HOSTS_REFRESH_PENDING=true
    rm -f "$CFIP_HOSTS_PENDING_FILE"
    rm -rf "$tempdir"
    CFIP_HOSTS_FILE_CHANGED=true
    cfip_hosts_dns_publish_from_live || {
        if cfip_hosts_dns_project_preimage_and_rollback; then
            CFIP_HOSTS_ERROR=dns_projection_failed
            CFIP_HOSTS_RECOVERY_STATE=verified
        else
            CFIP_HOSTS_RECOVERY_STATE=failed
        fi
        return 1
    }
}

CFIP_HOSTS_DNS_DAEMON_PID=""
CFIP_HOSTS_DNS_CMDLINE=""
CFIP_HOSTS_DNS_CONF=""
CFIP_HOSTS_DNS_CONF_DIR=""
CFIP_HOSTS_DNS_INTEGRATION_FILE=""
CFIP_HOSTS_DNS_RUNTIME_DIR=""
CFIP_HOSTS_DNS_USER_NO_HOSTS=false
CFIP_HOSTS_DNS_MANAGED=false
CFIP_HOSTS_DNS_OUTPUT_CHANGED=false
CFIP_HOSTS_DNS_NEEDS_RELOAD=false
CFIP_HOSTS_DNS_RESTART_REQUIRED_FILE="${CFIP_HOSTS_DNS_RESTART_REQUIRED_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/dnsmasq-restart-required}"

# Find the real daemon, not the ujail wrapper. A single instance is required
# before CFI changes global dnsmasq loading; unsupported topologies remain
# explicitly unverified instead of guessing which resolver owns the LAN.
cfip_hosts_dns_discover() {
    local pids pid count=0 argv0 prog cmdline conf=""
    CFIP_HOSTS_DNS_DAEMON_PID=""; CFIP_HOSTS_DNS_CMDLINE=""; CFIP_HOSTS_DNS_CONF=""; CFIP_HOSTS_DNS_CONF_DIR=""
    pids="$(pidof dnsmasq 2>/dev/null || true)"
    for pid in $pids; do
        [[ -r "/proc/$pid/cmdline" ]] || continue
        argv0="$(tr '\0' '\n' <"/proc/$pid/cmdline" 2>/dev/null | head -n 1)"
        prog="${argv0%% *}"
        [[ "${prog##*/}" == dnsmasq ]] || continue
        count=$((count+1)); CFIP_HOSTS_DNS_DAEMON_PID="$pid"
        CFIP_HOSTS_DNS_CMDLINE="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)"
    done
    if ((count>1)); then
        CFIP_HOSTS_DNS_DAEMON_PID=""; CFIP_HOSTS_DNS_CMDLINE=""
        CFIP_HOSTS_DNS_INTEGRATION=multiple_instances; return 1
    fi
    if ((count==1)); then
        cmdline="$CFIP_HOSTS_DNS_CMDLINE"
        conf="$(printf '%s\n' "$cmdline" | sed -n 's/.*--conf-file=\([^ ]*\).*/\1/p')"
        [[ -n "$conf" ]] || conf="$(printf '%s\n' "$cmdline" | sed -n 's/.* -C \([^ ]*\).*/\1/p')"
        CFIP_HOSTS_DNS_CONF="$conf"
    else
        # During early boot or a stopped resolver there is no PID. Still allow
        # boot reconciliation to stage files for the unique generated config.
        local candidate
        for candidate in /var/etc/dnsmasq.conf.*; do
            [[ -f "$candidate" && ! -L "$candidate" ]] || continue
            [[ -z "$conf" ]] || { conf=""; break; }
            conf="$candidate"
        done
        CFIP_HOSTS_DNS_CONF="$conf"
    fi
    # Disposable test roots cannot create /var/etc or /proc/<pid>/cmdline.
    # Production never reads these environment overrides from UCI/RPC.
    [[ -z "${CFIP_HOSTS_DNSMASQ_CONF:-}" ]] || conf="$CFIP_HOSTS_DNSMASQ_CONF"
    CFIP_HOSTS_DNS_CONF="$conf"
    [[ -n "$conf" && -r "$conf" ]] || { CFIP_HOSTS_DNS_INTEGRATION=unavailable; return 1; }
    if grep -Eq '^[[:space:]]*(no-hosts|no-hosts=1)[[:space:]]*$' "$conf"; then
        CFIP_HOSTS_DNS_USER_NO_HOSTS=true
    else
        CFIP_HOSTS_DNS_USER_NO_HOSTS=false
    fi
    if [[ -n "${CFIP_HOSTS_DNSMASQ_CONF_DIR:-}" ]]; then
        CFIP_HOSTS_DNS_CONF_DIR="$CFIP_HOSTS_DNSMASQ_CONF_DIR"
    else
        CFIP_HOSTS_DNS_CONF_DIR="$(sed -n 's/^[[:space:]]*conf-dir=\([^[:space:]]*\).*$/\1/p' "$conf" | head -n1)"
        CFIP_HOSTS_DNS_CONF_DIR="${CFIP_HOSTS_DNS_CONF_DIR%%,*}"
    fi
    [[ -n "$CFIP_HOSTS_DNS_CONF_DIR" ]] || { CFIP_HOSTS_DNS_INTEGRATION=unmanaged; return 1; }
    cfip_path_absolute_safe "$CFIP_HOSTS_DNS_CONF_DIR" || { CFIP_HOSTS_DNS_INTEGRATION=unsafe_confdir; return 1; }
    [[ ! -L "$CFIP_HOSTS_DNS_CONF_DIR" && -d "$CFIP_HOSTS_DNS_CONF_DIR" ]] || { CFIP_HOSTS_DNS_INTEGRATION=confdir_missing; return 1; }
    CFIP_HOSTS_DNS_INTEGRATION_FILE="$CFIP_HOSTS_DNS_CONF_DIR/50-cf_ip-hosts-only.conf"
    CFIP_HOSTS_DNS_RUNTIME_DIR="$CFIP_HOSTS_DNS_CONF_DIR/cf_ip-hosts"
    if grep -Eq '^[[:space:]]*(no-hosts|no-hosts=1)[[:space:]]*$' "$conf"; then
        CFIP_HOSTS_DNS_USER_NO_HOSTS=true
    else
        CFIP_HOSTS_DNS_USER_NO_HOSTS=false
    fi
    CFIP_HOSTS_DNS_INTEGRATION=managed
    return 0
}

cfip_hosts_dns_safe_runtime_dir() {
    local dir="${1:-}" parent
    [[ -n "$dir" && "$dir" == "$CFIP_HOSTS_DNS_CONF_DIR/cf_ip-hosts" ]] || return 1
    [[ ! -L "$dir" ]] || return 1
    if [[ -d "$dir" ]]; then
        cfip_path_owner_trusted "$dir" || return 1
        cfip_path_mode_private "$dir" || return 1
    fi
    parent="${dir%/*}"
    [[ ! -L "$parent" ]] || return 1
    cfip_path_owner_trusted "$parent" || return 1
}

# Project the committed /etc/hosts into one atomically replaced file. With
# normal dnsmasq Hosts semantics this is an exact copy. If the user already
# set no-hosts, preserve that choice and project only the CFI block. One output
# file avoids a cross-file partial commit and stale records in ujail's old
# /etc/hosts inode cannot be combined with the new addn-hosts generation.
cfip_hosts_dns_project() {
    local source="$1" dir="$2" tmp projected
    cfip_hosts_dns_safe_runtime_dir "$dir" || { CFIP_HOSTS_ERROR=dns_runtime_unsafe; return 1; }
    mkdir -p "$dir" || { CFIP_HOSTS_ERROR=dns_runtime_unavailable; return 1; }
    chmod 755 "$dir" 2>/dev/null || true
    tmp="$(mktemp "$dir/.hosts.XXXXXX")" || { CFIP_HOSTS_ERROR=dns_stage_failed; return 1; }
    if [[ "$CFIP_HOSTS_DNS_USER_NO_HOSTS" == true ]]; then
        awk -v b="$CFIP_HOSTS_BEGIN" -v e="$CFIP_HOSTS_END" '$0==b{s=1}s{print}$0==e{s=0}' "$source" >"$tmp"
    else
        cat "$source" >"$tmp"
    fi || { rm -f "$tmp"; CFIP_HOSTS_ERROR=dns_projection_failed; return 1; }
    chmod 644 "$tmp" || { rm -f "$tmp"; CFIP_HOSTS_ERROR=dns_stage_failed; return 1; }
    projected="$(sha256sum "$tmp" | awk '{print $1}')"
    if [[ -f "$dir/hosts" ]] && cmp -s "$tmp" "$dir/hosts"; then
        rm -f "$tmp"; CFIP_HOSTS_DNS_OUTPUT_CHANGED=false
    else
        mv -f "$tmp" "$dir/hosts" || { rm -f "$tmp"; CFIP_HOSTS_ERROR=dns_publish_failed; return 1; }
        [[ "$(sha256sum "$dir/hosts" | awk '{print $1}')" == "$projected" ]] || { CFIP_HOSTS_ERROR=dns_readback_failed; return 1; }
        CFIP_HOSTS_DNS_OUTPUT_CHANGED=true
    fi
    CFIP_HOSTS_DNS_NEEDS_RELOAD="$CFIP_HOSTS_DNS_OUTPUT_CHANGED"
}

# Called after every successful /etc/hosts commit and after rollback. In a
# non-OpenWrt/test environment without a generated conf-dir this is a no-op and
# the legacy direct-/etc/hosts behaviour remains available.
cfip_hosts_dns_publish_from_live() {
    local has_block=false
    CFIP_HOSTS_DNS_MANAGED=false
    CFIP_HOSTS_DNS_NEEDS_RELOAD=false
    cfip_hosts_dns_discover || {
        case "${CFIP_HOSTS_DNS_INTEGRATION:-}" in
            unmanaged|unavailable|multiple_instances|confdir_missing)
                CFIP_HOSTS_DNS_STATE=unverified; return 0 ;;
            *) return 1 ;;
        esac
    }
    CFIP_HOSTS_DNS_MANAGED=true
    cfip_hosts_dns_project "$CFIP_HOSTS_FILE" "$CFIP_HOSTS_DNS_RUNTIME_DIR" || return 1
    grep -Fqx "$CFIP_HOSTS_BEGIN" "$CFIP_HOSTS_FILE" 2>/dev/null && has_block=true
    if [[ (! -f "$CFIP_HOSTS_DNS_INTEGRATION_FILE" || -f "$CFIP_HOSTS_DNS_RESTART_REQUIRED_FILE") \
        && ( "$has_block" == true || -f "$CFIP_HOSTS_OWNERSHIP_FILE" || -f "$CFIP_HOSTS_REFRESH_FILE" ) ]]; then
        CFIP_HOSTS_DNS_NEEDS_RELOAD=true
    fi
}

# Rollback has to restore both sides when the runtime projection was already
# replaced. The preimage is read before rollback discards the journal.
cfip_hosts_dns_project_preimage_and_rollback() {
    CFIP_HOSTS_DNS_PROJECTION_ROLLBACK_FAILED=false
    if [[ "$CFIP_HOSTS_DNS_MANAGED" == true && -f "$CFIP_HOSTS_PREIMAGE_FILE" ]]; then
        cfip_hosts_dns_project "$CFIP_HOSTS_PREIMAGE_FILE" "$CFIP_HOSTS_DNS_RUNTIME_DIR" \
            || CFIP_HOSTS_DNS_PROJECTION_ROLLBACK_FAILED=true
    fi
    cfip_hosts_rollback_write
}

cfip_hosts_dns_reload_failed() {
    if cfip_hosts_dns_project_preimage_and_rollback; then
        CFIP_HOSTS_DNS_STATE=refresh_failed
        if [[ "$CFIP_HOSTS_DNS_PROJECTION_ROLLBACK_FAILED" == true ]]; then
            CFIP_HOSTS_ERROR=dns_projection_rollback_failed
        else
            CFIP_HOSTS_ERROR=dns_refresh_failed
        fi
    else
        CFIP_HOSTS_DNS_STATE=rollback_failed
        CFIP_HOSTS_ERROR="${CFIP_HOSTS_ERROR:-rollback_failed}"
    fi
    return 1
}

cfip_hosts_dns_dropin() {
    local action="${1:-activate}" tmp
    [[ -n "$CFIP_HOSTS_DNS_INTEGRATION_FILE" && -n "$CFIP_HOSTS_DNS_RUNTIME_DIR" ]] || return 1
    if [[ "$action" == deactivate ]]; then
        rm -f "$CFIP_HOSTS_DNS_INTEGRATION_FILE" || return 1
        return 0
    fi
    tmp="$(mktemp "${CFIP_HOSTS_DNS_CONF_DIR}/.cf_ip-dropin.XXXXXX")" || return 1
    {
        printf '# BEGIN CFI MANAGED DNSMASQ\n'
        [[ "$CFIP_HOSTS_DNS_USER_NO_HOSTS" == true ]] || printf 'no-hosts\n'
        printf 'addn-hosts=%s/hosts\n' "$CFIP_HOSTS_DNS_RUNTIME_DIR"
        printf '# END CFI MANAGED DNSMASQ\n'
    } >"$tmp" || { rm -f "$tmp"; return 1; }
    chmod 644 "$tmp" && mv -f "$tmp" "$CFIP_HOSTS_DNS_INTEGRATION_FILE" || { rm -f "$tmp"; return 1; }
}

cfip_hosts_dns_test_config() {
    local conf="$1" output rc
    command -v dnsmasq >/dev/null 2>&1 || return 0
    output="$(dnsmasq --test -C "$conf" 2>&1)"; rc=$?
    if ((rc!=0)); then CFIP_HOSTS_DNS_TEST_OUTPUT="$output"; fi
    return "$rc"
}

cfip_hosts_dns_restart() {
    local init="${CFIP_HOSTS_DNSMASQ_INIT:-/etc/init.d/dnsmasq}" pid before=""
    [[ -x "$init" ]] || { CFIP_HOSTS_ERROR=dns_init_unavailable; return 1; }
    [[ ! -f "$CFIP_HOSTS_DNS_RESTART_REQUIRED_FILE" ]] || before="$(cat "$CFIP_HOSTS_DNS_RESTART_REQUIRED_FILE" 2>/dev/null || true)"
    mkdir -p "${CFIP_HOSTS_DNS_RESTART_REQUIRED_FILE%/*}" || return 1
    printf '%s\n' "${before:-restart}" >"$CFIP_HOSTS_DNS_RESTART_REQUIRED_FILE" || return 1
    "$init" restart >/dev/null 2>&1 || { CFIP_HOSTS_ERROR=dns_restart_failed; return 1; }
    rm -f "$CFIP_HOSTS_DNS_RESTART_REQUIRED_FILE" || return 1
    CFIP_HOSTS_DNS_RELOAD=restarted
}

cfip_hosts_dns_reload() {
    local pid pids count=0 argv0 prog
    CFIP_HOSTS_DNS_RELOAD=skipped
    cfip_hosts_dns_discover || {
        if [[ "${CFIP_HOSTS_DNS_INTEGRATION:-}" == unmanaged || "${CFIP_HOSTS_DNS_INTEGRATION:-}" == unavailable ]]; then
            # Preserve the old single-instance HUP path for non-OpenWrt/test
            # fixtures; production OpenWrt always has a generated conf-dir.
            pids="$(pidof dnsmasq 2>/dev/null || true)"
            for pid in $pids; do
                [[ -r "/proc/$pid/cmdline" ]] || continue
                argv0="$(tr '\0' '\n' <"/proc/$pid/cmdline" 2>/dev/null | head -n1)"
                prog="${argv0%% *}"; [[ "${prog##*/}" == dnsmasq ]] || continue
                count=$((count+1)); CFIP_HOSTS_DNS_DAEMON_PID="$pid"
            done
            if ((count!=1)); then CFIP_HOSTS_DNS_STATE=unverified; return 0; fi
            if [[ -n "$CFIP_HOSTS_DNS_CONF" ]] && grep -Eq '^[[:space:]]*(no-hosts|no-hosts=1)[[:space:]]*$' "$CFIP_HOSTS_DNS_CONF"; then
                CFIP_HOSTS_DNS_STATE=unverified; return 0
            fi
            pid="$CFIP_HOSTS_DNS_DAEMON_PID"
            kill -HUP "$pid" 2>/dev/null || return 1
            CFIP_HOSTS_DNS_RELOAD=ok; return 0
        fi
        CFIP_HOSTS_DNS_STATE=unverified; return 0
    }
    pid="$CFIP_HOSTS_DNS_DAEMON_PID"
    if [[ ! -f "$CFIP_HOSTS_DNS_INTEGRATION_FILE" || -f "$CFIP_HOSTS_DNS_RESTART_REQUIRED_FILE" ]]; then
        cfip_hosts_dns_dropin activate || { CFIP_HOSTS_DNS_STATE=refresh_failed; CFIP_HOSTS_ERROR=dns_integration_failed; return 1; }
        if ! cfip_hosts_dns_test_config "$CFIP_HOSTS_DNS_CONF"; then
            cfip_hosts_dns_dropin deactivate || true
            CFIP_HOSTS_DNS_STATE=refresh_failed; CFIP_HOSTS_ERROR=dns_config_invalid; return 1
        fi
        cfip_hosts_dns_restart || { CFIP_HOSTS_DNS_STATE=refresh_failed; return 1; }
        return 0
    fi
    [[ -n "$pid" ]] || { CFIP_HOSTS_DNS_STATE=unverified; return 0; }
    kill -HUP "$pid" 2>/dev/null || return 1
    CFIP_HOSTS_DNS_RELOAD=ok
}

# Explicitly restore direct /etc/hosts loading when Hosts is disabled or the
# package is removed. This is the only disable path that may restart dnsmasq;
# ordinary optimization runs never reach it.
cfip_hosts_dns_deactivate() {
    local had_dropin=false
    [[ "$CFIP_HOSTS_DNS_MANAGED" == true ]] || return 0
    if [[ -f "$CFIP_HOSTS_DNS_INTEGRATION_FILE" ]]; then
        had_dropin=true
        cfip_hosts_dns_dropin deactivate || return 1
        if ! cfip_hosts_dns_test_config "$CFIP_HOSTS_DNS_CONF"; then
            cfip_hosts_dns_dropin activate || true
            CFIP_HOSTS_ERROR=dns_config_invalid; return 1
        fi
        cfip_hosts_dns_restart || return 1
    fi
    rm -f "$CFIP_HOSTS_DNS_RESTART_REQUIRED_FILE" || true
    # Remove only files CFI owns inside its dedicated directory. Unknown files
    # are left untouched and prevent rmdir from deleting the directory.
    if ! rm -f "$CFIP_HOSTS_DNS_RUNTIME_DIR/hosts" \
              "$CFIP_HOSTS_DNS_RUNTIME_DIR/system.hosts" \
              "$CFIP_HOSTS_DNS_RUNTIME_DIR/aliases.hosts"; then
        CFIP_HOSTS_ERROR=dns_runtime_cleanup_failed
        return 1
    fi
    rmdir "$CFIP_HOSTS_DNS_RUNTIME_DIR" 2>/dev/null || true
    [[ "$had_dropin" == true || -d "$CFIP_HOSTS_DNS_RUNTIME_DIR" ]] || return 0
    return 0
}

# Print only answer-section addresses. The first Address line belongs to the
# Server section and must never be treated as a DNS answer.
cfip_hosts_parse_nslookup_addresses() {
    awk '
      /^Server:/ {server=1; next}
      /^Address([[:space:]]+[0-9]+)?:/ {
        if (server) {server=0; next}
        line=$0
        sub(/^Address([[:space:]]+[0-9]+)?:[[:space:]]*/, "", line)
        sub(/[[:space:]].*$/, "", line)
        sub(/#.*$/, "", line)
        if (line != "") print line
      }
    '
}

cfip_hosts_nslookup_unavailable() {
    [[ -z "$1" ]] && return 0
    case "$1" in
        *"timed out"*|*"no servers could be reached"*|*"connection refused"*|*"read error"*|*"unrecognized option"*|*"invalid option"*) return 0 ;;
    esac
    return 1
}

# A genuine negative answer (NXDOMAIN / NODATA) is evidence, not a failed query.
cfip_hosts_nslookup_negative() {
    printf '%s\n' "$1" | grep -Eqi 'NXDOMAIN|NODATA|no answer|can.t find'
}

# Query with the timeout/retry options first; retry without them when the local
# nslookup (e.g. an old BusyBox build) rejects those options.
cfip_hosts_nslookup_query() {
    local domain="$1" family="$2" server="$3" timeout="$4" response rc
    response="$(nslookup -timeout="$timeout" -retry=1 -type="$family" "$domain" "$server" 2>&1)"; rc=$?
    if printf '%s\n' "$response" | grep -Eqi 'unrecognized option|invalid option'; then
        response="$(nslookup -type="$family" "$domain" "$server" 2>&1)"; rc=$?
    fi
    CFIP_HOSTS_NSLOOKUP_RESPONSE="$response"
    return "$rc"
}

# Compare the local resolver against the mapping that is actually in the live
# managed block. Expectations are per domain and per address family: a binding
# that requests three addresses is checked against its own three, and a family
# that a binding does not use is not claimed as verified for it.
cfip_hosts_mappings_fingerprint() {
    local mappings="$1"
    jq -c 'sort_by(.domain,.ip)' <<<"$mappings" | sha256sum | awk '{print $1}'
}

# Read-only runtime observation shared by --status and --hosts-status. Unlike
# the last-operation snapshot, this detects a projection removed from tmpfs or
# a jail that still sees a different file generation.
cfip_hosts_dns_observe_runtime() {
    CFIP_HOSTS_DNS_DROPIN_PRESENT=false
    CFIP_HOSTS_DNS_PROJECTION_PRESENT=false
    CFIP_HOSTS_DNS_JAIL_READBACK=unknown
    CFIP_HOSTS_DNS_RUNTIME_STATE=inactive
    CFIP_HOSTS_DNS_INTEGRATION="${CFIP_HOSTS_DNS_INTEGRATION:-unavailable}"
    if ! cfip_hosts_dns_discover >/dev/null 2>&1; then
        CFIP_HOSTS_DNS_RUNTIME_STATE=unavailable
        return 0
    fi
    CFIP_HOSTS_DNS_INTEGRATION=managed
    [[ ! -f "$CFIP_HOSTS_DNS_INTEGRATION_FILE" ]] || CFIP_HOSTS_DNS_DROPIN_PRESENT=true
    [[ ! -f "$CFIP_HOSTS_DNS_RUNTIME_DIR/hosts" ]] || CFIP_HOSTS_DNS_PROJECTION_PRESENT=true
    if [[ "$CFIP_HOSTS_DNS_DROPIN_PRESENT" != true ]]; then
        CFIP_HOSTS_DNS_RUNTIME_STATE=inactive
        return 0
    fi
    if [[ "$CFIP_HOSTS_DNS_PROJECTION_PRESENT" != true ]]; then
        CFIP_HOSTS_DNS_RUNTIME_STATE=missing
        return 0
    fi
    CFIP_HOSTS_DNS_RUNTIME_STATE=present
    local pid="$CFIP_HOSTS_DNS_DAEMON_PID" jailed
    if [[ -n "$pid" && -r "/proc/$pid/root$CFIP_HOSTS_DNS_RUNTIME_DIR/hosts" ]]; then
        jailed="/proc/$pid/root$CFIP_HOSTS_DNS_RUNTIME_DIR/hosts"
        if cmp -s "$CFIP_HOSTS_DNS_RUNTIME_DIR/hosts" "$jailed"; then
            CFIP_HOSTS_DNS_JAIL_READBACK=current
        else
            CFIP_HOSTS_DNS_JAIL_READBACK=stale
            CFIP_HOSTS_DNS_RUNTIME_STATE=stale
        fi
    fi
}

cfip_hosts_dns_jail_readback() {
    local pid="$CFIP_HOSTS_DNS_DAEMON_PID" jailed
    [[ "$CFIP_HOSTS_DNS_MANAGED" == true ]] || return 0
    if [[ -z "$pid" || ! -d "/proc/$pid/root" ]]; then
        cfip_hosts_dns_discover >/dev/null 2>&1 || return 0
        pid="$CFIP_HOSTS_DNS_DAEMON_PID"
    fi
    [[ -n "$pid" ]] || return 0
    jailed="/proc/$pid/root$CFIP_HOSTS_DNS_RUNTIME_DIR/hosts"
    [[ -r "$jailed" ]] || return 0
    if ! cmp -s "$CFIP_HOSTS_DNS_RUNTIME_DIR/hosts" "$jailed"; then
        CFIP_HOSTS_DNS_STATE=mismatch
        CFIP_HOSTS_ERROR=dns_jail_stale
        return 1
    fi
    return 0
}

cfip_hosts_dns_verify() {
    local bindings="${1:-/dev/null}" conflicts="${2:-[]}" server domain family response rc actual_v4 actual_v6
    local checked=0 total=0 completed=0 mismatch=false query_failed=false unverified=false failed_a failed_aaaa expected_v4 expected_v6 max_check timeout mappings fingerprint
    local -a domain_v4=() domain_v6=()
    CFIP_HOSTS_DNS_CHECKED=0; CFIP_HOSTS_DNS_COMPLETED=0; CFIP_HOSTS_DNS_UNMAPPED=0; CFIP_HOSTS_DNS_TOTAL=0; CFIP_HOSTS_DNS_CHECKED_AT=""; CFIP_HOSTS_DNS_MAPPING_FINGERPRINT=""
    server="${CFIP_HOSTS_DNS_SERVER:-$(awk '$1=="nameserver"{print $2;exit}' /etc/resolv.conf 2>/dev/null || true)}"
    [[ "$server" == 127.* || "$server" == ::1 ]] || { CFIP_HOSTS_DNS_STATE=unverified; return 0; }
    command -v nslookup >/dev/null 2>&1 || { CFIP_HOSTS_DNS_STATE=unverified; return 0; }
    if ! mappings="$(cfip_hosts_block_mappings)"; then
        CFIP_HOSTS_MAPPINGS_KNOWN=false
        CFIP_HOSTS_DNS_STATE=unverified; return 0
    fi
    [[ "$(jq 'length' <<<"$mappings")" != 0 ]] || { CFIP_HOSTS_DNS_STATE=unverified; return 0; }
    fingerprint="$(cfip_hosts_mappings_fingerprint "$mappings")" || { CFIP_HOSTS_DNS_STATE=unverified; return 0; }
    CFIP_HOSTS_DNS_MAPPING_FINGERPRINT="$fingerprint"
    cfip_hosts_dns_jail_readback || return 0
    max_check="${CFIP_HOSTS_DNS_MAX_CHECK:-8}"; [[ "$max_check" =~ ^[1-9][0-9]*$ ]] || max_check=8
    timeout="${CFIP_HOSTS_DNS_TIMEOUT:-2}"; [[ "$timeout" =~ ^[1-9][0-9]*$ ]] || timeout=2
    while IFS= read -r domain; do
        [[ -n "$domain" ]] || continue
        jq -e --arg domain "$domain" 'index($domain)!=null' <<<"$conflicts" >/dev/null 2>&1 && continue
        expected_v4="$(jq -r --arg domain "$domain" '[.[]|select(.domain==$domain)|.ip]|unique[]' <<<"$mappings" | while IFS= read -r ip; do if cfip_is_ipv4 "$ip"; then printf '%s\n' "$ip"; fi; done | sort -u)"
        expected_v6="$(jq -r --arg domain "$domain" '[.[]|select(.domain==$domain)|.ip]|unique[]' <<<"$mappings" | while IFS= read -r ip; do if cfip_is_ipv6 "$ip"; then cfip_expand_ipv6_hex "$ip"; fi; done | sort -u)"
        if [[ -z "$expected_v4$expected_v6" ]]; then
            CFIP_HOSTS_DNS_UNMAPPED=$((CFIP_HOSTS_DNS_UNMAPPED+1))
            continue
        fi
        total=$((total+1))
        ((checked < max_check)) || continue
        checked=$((checked+1)); domain_v4=(); domain_v6=(); failed_a=false; failed_aaaa=false
        for family in A AAAA; do
            case "$family" in
                A) [[ -n "$expected_v4" ]] || continue ;;
                AAAA) [[ -n "$expected_v6" ]] || continue ;;
            esac
            rc=0
            cfip_hosts_nslookup_query "$domain" "$family" "$server" "$timeout" || rc=$?
            response="$CFIP_HOSTS_NSLOOKUP_RESPONSE"
            if cfip_hosts_nslookup_unavailable "$response"; then
                query_failed=true
                case "$family" in A) failed_a=true ;; *) failed_aaaa=true ;; esac
                continue
            fi
            # A non-zero exit without a negative answer is a failed query, not a
            # real mismatch; keep it out of the comparison for this family.
            if [[ "$rc" != 0 ]] && ! cfip_hosts_nslookup_negative "$response"; then
                query_failed=true
                case "$family" in A) failed_a=true ;; *) failed_aaaa=true ;; esac
                continue
            fi
            if ! cfip_hosts_nslookup_negative "$response" \
                && ! printf '%s\n' "$response" | grep -Eq '^Name:' \
                && [[ -z "$(cfip_hosts_parse_nslookup_addresses <<<"$response")" ]]; then
                unverified=true
                case "$family" in A) failed_a=true ;; *) failed_aaaa=true ;; esac
                continue
            fi
            while IFS= read -r ip; do
                [[ -n "$ip" ]] || continue
                if [[ "$family" == A ]]; then
                    cfip_is_ipv4 "$ip" && domain_v4+=("$ip")
                else
                    cfip_is_ipv6 "$ip" && domain_v6+=("$ip")
                fi
            done < <(cfip_hosts_parse_nslookup_addresses <<<"$response")
        done
        local domain_completed=true
        if [[ -n "$expected_v4" && "$failed_a" == false ]]; then
            actual_v4="$(printf '%s\n' "${domain_v4[@]}" | sort -u)"
            [[ "$actual_v4" == "$expected_v4" ]] || mismatch=true
        elif [[ -n "$expected_v4" ]]; then domain_completed=false
        fi
        if [[ -n "$expected_v6" && "$failed_aaaa" == false ]]; then
            actual_v6="$(printf '%s\n' "${domain_v6[@]}" | while IFS= read -r ip; do [[ -n "$ip" ]] && cfip_expand_ipv6_hex "$ip"; done | sort -u)"
            [[ "$actual_v6" == "$expected_v6" ]] || mismatch=true
        elif [[ -n "$expected_v6" ]]; then domain_completed=false
        fi
        if [[ "$domain_completed" == true ]]; then completed=$((completed+1)); fi
    done < <(jq -r '.[].domain' "$bindings")
    CFIP_HOSTS_DNS_CHECKED="$checked"
    CFIP_HOSTS_DNS_COMPLETED="$completed"
    CFIP_HOSTS_DNS_TOTAL="$total"
    if ((checked==0)); then CFIP_HOSTS_DNS_STATE=unverified; return 0; fi
    CFIP_HOSTS_DNS_CHECKED_AT="$(date +%s)"
    if [[ "$mismatch" == true ]]; then CFIP_HOSTS_DNS_STATE=mismatch
    elif [[ "$query_failed" == true || "$unverified" == true || "$completed" -lt "$checked" ]]; then CFIP_HOSTS_DNS_STATE=unverified
    else CFIP_HOSTS_DNS_STATE=verified; fi
}

cfip_hosts_dns_verify_with_retry() {
    local domains="${1:-/dev/null}" conflicts="${2:-[]}" attempt max
    max="${CFIP_HOSTS_DNS_VERIFY_RETRIES:-3}"; [[ "$max" =~ ^[1-5]$ ]] || max=3
    for ((attempt=1; attempt<=max; attempt++)); do
        cfip_hosts_dns_verify "$domains" "$conflicts"
        [[ "$CFIP_HOSTS_DNS_STATE" != unverified ]] && return 0
        ((attempt==max)) && break
        sleep "$attempt"
    done
    return 0
}

cfip_hosts_dns_refresh() {
    local domains="${1:-/dev/null}" conflicts="${2:-[]}"
    cfip_hosts_dns_reload || return 1
    [[ "$CFIP_HOSTS_DNS_RELOAD" == ok || "$CFIP_HOSTS_DNS_RELOAD" == restarted ]] || return 0
    cfip_hosts_dns_verify_with_retry "$domains" "$conflicts"
}

# One status shape for every outcome. `mappings` is read back from the live
# managed block (an exact projection), never rebuilt as addresses x domains, and
# `mappedKnown` distinguishes "no mappings" from "the file could not be read".
cfip_hosts_status_payload() {
    local state="$1" error="${2:-}" conflicts="${3:-[]}" bindings="$4" mappings="${5:-[]}"
    local ips mapped rollback_failed=false mapping_fingerprint="" apply_state
    if [[ "$state" == failed ]]; then
        CFIP_HOSTS_APPLY_STATE=failed
        cfip_hosts_update_recovery_state 1
    elif [[ -n "${CFIP_HOSTS_OPERATION_STATE:-}" ]]; then
        cfip_hosts_classify_apply_state "${CFIP_HOSTS_ENABLED:-true}" "$CFIP_HOSTS_OPERATION_STATE" "${CFIP_HOSTS_APPLY_RC:-0}" >/dev/null 2>&1 || true
    elif [[ -z "${CFIP_HOSTS_APPLY_STATE:-}" || "$CFIP_HOSTS_APPLY_STATE" == not_attempted ]]; then
        CFIP_HOSTS_APPLY_STATE="$state"
    fi
    apply_state="${CFIP_HOSTS_APPLY_STATE:-not_attempted}"
    ips="$(jq -c '[.[].ip]|unique' <<<"$mappings" 2>/dev/null || printf '[]')"
    mapped="$(jq -c '[.[].domain]|unique' <<<"$mappings" 2>/dev/null || printf '[]')"
    mapping_fingerprint="$(cfip_hosts_mappings_fingerprint "$mappings")"
    case "$error" in rollback_failed|rollback_conflict) rollback_failed=true ;; esac
    jq -cn --arg state "$state" --arg error "$error" --argjson conflicts "$conflicts" \
      --slurpfile bindings "$bindings" \
      --arg updated "$(date +%s)" --argjson changed "${CFIP_HOSTS_FILE_CHANGED:-false}" --arg dns "${CFIP_HOSTS_DNS_STATE:-unverified}" \
      --argjson ips "$ips" --argjson mappedDomains "$mapped" --argjson mappings "$mappings" \
      --argjson mappedKnown "${CFIP_HOSTS_MAPPINGS_KNOWN:-true}" \
      --argjson checked "${CFIP_HOSTS_DNS_CHECKED:-0}" --argjson completed "${CFIP_HOSTS_DNS_COMPLETED:-0}" \
      --argjson unmapped "${CFIP_HOSTS_DNS_UNMAPPED:-0}" --argjson total "${CFIP_HOSTS_DNS_TOTAL:-0}" \
      --arg checkedAt "$CFIP_HOSTS_DNS_CHECKED_AT" --arg dnsFingerprint "${CFIP_HOSTS_DNS_MAPPING_FINGERPRINT:-}" \
      --arg lastSuccessAt "${CFIP_HOSTS_LAST_SUCCESS_AT:-}" \
      --argjson rolledBack "${CFIP_HOSTS_FILE_ROLLED_BACK:-false}" --argjson rollbackFailed "$rollback_failed" \
      --arg mappingFingerprint "$mapping_fingerprint" \
      --arg recoveryState "${CFIP_HOSTS_RECOVERY_STATE:-not_attempted}" --arg applyState "$apply_state" \
      '$bindings[0] as $bindings |
      {success:($state!="failed"),state:$state,applyState:$applyState,error:(if $error=="" then null else $error end),conflicts:$conflicts,
        recoveryState:($recoveryState // "not_attempted"),
        bindings:$bindings,domains:($bindings|map(.domain)),mappedDomains:$mappedDomains,ips:$ips,mappings:$mappings,
        actualIpCount:($ips|length),mappedKnown:$mappedKnown,fileChanged:$changed,rolledBack:$rolledBack,dnsState:$dns,
        dnsCheckedDomains:$checked,dnsCompletedDomains:$completed,dnsUnmappedDomains:$unmapped,
        dnsTotalDomains:$total,dnsCheckedAt:(if $checkedAt=="" then null else ($checkedAt|tonumber? // null) end),
        dnsMappingFingerprint:(if $dnsFingerprint=="" then null else $dnsFingerprint end),
        mappingFingerprint:$mappingFingerprint,rollbackFailed:$rollbackFailed,
        lastSuccessAt:(if $lastSuccessAt=="" then null else ($lastSuccessAt|tonumber? // null) end),
        updatedAt:($updated|tonumber)}'
}

cfip_hosts_render_status() {
    local state="$1" error="${2:-}" conflicts="${3:-[]}" bindings="$4"
    CFIP_HOSTS_ENABLED="${CFIP_HOSTS_OPERATION_ENABLED:-${CFIP_HOSTS_ENABLED:-false}}"
    local mappings='[]'
    if mappings="$(cfip_hosts_block_mappings)"; then
        CFIP_HOSTS_MAPPINGS_KNOWN=true
    else
        mappings='[]'
        CFIP_HOSTS_MAPPINGS_KNOWN=false
    fi
    [[ -n "$error" || "${CFIP_HOSTS_DNS_STATE:-}" != refresh_failed ]] || error=dns_refresh_failed
    cfip_hosts_status_payload "$state" "$error" "$conflicts" "$bindings" "$mappings" \
      | cfip_hosts_atomic_json "$CFIP_HOSTS_STATUS_FILE"
}

cfip_hosts_waiting_status() {
    local reason="$1" bindings="$2" previous='{}' mappings='[]' stale=0
    if [[ -s "$CFIP_HOSTS_STATUS_FILE" ]] && jq -e 'type=="object"' "$CFIP_HOSTS_STATUS_FILE" >/dev/null 2>&1; then
        previous="$(cat "$CFIP_HOSTS_STATUS_FILE")"
    fi
    # Derive the visible mappings from the actual managed block, not from an
    # older status snapshot that may still list a deleted domain. A read error
    # is unknown, not an empty block and not proof that stale mappings remain.
    if mappings="$(cfip_hosts_block_mappings)"; then
        CFIP_HOSTS_MAPPINGS_KNOWN=true
        stale="$(jq 'length' <<<"$mappings")"
    else
        mappings='[]'; CFIP_HOSTS_MAPPINGS_KNOWN=false; stale=0
    fi
    cfip_hosts_status_payload waiting "$reason" '[]' "$bindings" "$mappings" \
      | jq --argjson old "$previous" --argjson stale "$stale" \
          '. as $current | $old + $current + {mappingStale:($stale>0),canSync:false}' \
      | cfip_hosts_atomic_json "$CFIP_HOSTS_STATUS_FILE"
}

cfip_hosts_apply_config() {
    local bindings_json="$1" enabled="$2" selected="$3" tmp_bindings="$4" tmp_selected="$5" conflicts state previous_dns_state=unverified dns_rc=0
    CFIP_HOSTS_DNS_CHECKED=0; CFIP_HOSTS_DNS_TOTAL=0; CFIP_HOSTS_DNS_CHECKED_AT=""
    local previous_dns_fingerprint="" previous_completed=0 previous_unmapped=0 previous_success_at=""
    if [[ -s "$CFIP_HOSTS_STATUS_FILE" ]] && jq -e 'type=="object"' "$CFIP_HOSTS_STATUS_FILE" >/dev/null 2>&1; then
        previous_dns_state="$(jq -r '.dnsState // "unverified"' "$CFIP_HOSTS_STATUS_FILE" 2>/dev/null || printf unverified)"
        CFIP_HOSTS_DNS_CHECKED="$(jq -r '.dnsCheckedDomains // 0' "$CFIP_HOSTS_STATUS_FILE" 2>/dev/null || printf 0)"
        previous_completed="$(jq -r '.dnsCompletedDomains // 0' "$CFIP_HOSTS_STATUS_FILE" 2>/dev/null || printf 0)"
        previous_unmapped="$(jq -r '.dnsUnmappedDomains // 0' "$CFIP_HOSTS_STATUS_FILE" 2>/dev/null || printf 0)"
        CFIP_HOSTS_DNS_TOTAL="$(jq -r '.dnsTotalDomains // 0' "$CFIP_HOSTS_STATUS_FILE" 2>/dev/null || printf 0)"
        CFIP_HOSTS_DNS_CHECKED_AT="$(jq -r '.dnsCheckedAt // ""' "$CFIP_HOSTS_STATUS_FILE" 2>/dev/null || true)"
        previous_dns_fingerprint="$(jq -r '.dnsMappingFingerprint // ""' "$CFIP_HOSTS_STATUS_FILE" 2>/dev/null || true)"
        previous_success_at="$(jq -r '.lastSuccessAt // ""' "$CFIP_HOSTS_STATUS_FILE" 2>/dev/null || true)"
        CFIP_HOSTS_LAST_SUCCESS_AT="$previous_success_at"
    fi
    CFIP_HOSTS_ERROR=; CFIP_HOSTS_APPLY_WARNING=""; CFIP_HOSTS_FILE_CHANGED=false; CFIP_HOSTS_FILE_ROLLED_BACK=false; CFIP_HOSTS_REFRESH_PENDING=false; CFIP_HOSTS_DNS_STATE=unverified
    CFIP_HOSTS_RECOVERY_STATE=not_attempted
    CFIP_HOSTS_OPERATION_STATE=disabled
    CFIP_HOSTS_OPERATION_ENABLED="$enabled"
    CFIP_HOSTS_ENABLED="$enabled"
    CFIP_HOSTS_BINDING_COUNT="$(jq 'length' "$bindings_json" 2>/dev/null || printf 0)"
    CFIP_HOSTS_CONFLICT_COUNT=0; CFIP_HOSTS_ALLOWED_COUNT="$CFIP_HOSTS_BINDING_COUNT"; CFIP_HOSTS_PLANNED_DOMAIN_COUNT=0
    [[ "$enabled" == true ]] || {
        local has_managed_marker=false
        printf '[]\n' >"$tmp_bindings"; printf '[]\n' >"$tmp_selected"
        # A fresh install with Hosts disabled has nothing to clean. Avoid even
        # attempting a system-file transaction in that default-off state.
        if [[ -f "$CFIP_HOSTS_FILE" && ! -L "$CFIP_HOSTS_FILE" && ( "${CFIP_HOSTS_TESTING:-0}" == 1 || "$CFIP_HOSTS_FILE" == /etc/hosts ) ]] && grep -Fqx "$CFIP_HOSTS_BEGIN" "$CFIP_HOSTS_FILE"; then
            has_managed_marker=true
        fi
        cfip_hosts_dns_discover >/dev/null 2>&1 || true
        local had_dns_integration=false
        if [[ "$CFIP_HOSTS_DNS_INTEGRATION" == managed ]]; then
            # The drop-in may already have vanished from tmpfs while its
            # projection/journal remains. Deactivate whenever the instance is
            # manageable; deactivate() also cleans a drop-in-less projection
            # without restarting dnsmasq. A generic reload here would mistake
            # the missing drop-in for first activation and recreate it.
            had_dns_integration=true
            has_managed_marker=true
        fi
        if [[ -e "$CFIP_HOSTS_OWNERSHIP_FILE" || -L "$CFIP_HOSTS_OWNERSHIP_FILE" || -e "$CFIP_HOSTS_PENDING_FILE" || -e "$CFIP_HOSTS_REFRESH_FILE" || -L "$CFIP_HOSTS_REFRESH_FILE" || "$has_managed_marker" == true ]]; then
            cfip_hosts_update_file "$tmp_bindings" "$tmp_selected" || { cfip_hosts_error failed "$CFIP_HOSTS_ERROR"; return 1; }
        fi
        if [[ "$had_dns_integration" == true ]]; then
            CFIP_HOSTS_DNS_MANAGED=true
            cfip_hosts_dns_deactivate || dns_rc=$?
        elif [[ "$CFIP_HOSTS_FILE_CHANGED" == true || "$CFIP_HOSTS_REFRESH_PENDING" == true || "$CFIP_HOSTS_DNS_NEEDS_RELOAD" == true ]]; then
            cfip_hosts_dns_reload || { dns_rc=$?; if ((dns_rc!=0)); then cfip_hosts_dns_reload_failed; fi; }
        fi
        if ((dns_rc!=0)); then
            [[ "$CFIP_HOSTS_FILE_ROLLED_BACK" == true ]] && CFIP_HOSTS_FILE_CHANGED=false
            cfip_hosts_render_status failed "$CFIP_HOSTS_ERROR" '[]' "$tmp_bindings"
            return 1
        fi
        cfip_hosts_discard_preimage
        CFIP_HOSTS_DNS_CHECKED=0; CFIP_HOSTS_DNS_TOTAL=0; CFIP_HOSTS_DNS_CHECKED_AT=""
        cfip_hosts_render_status disabled '' '[]' "$tmp_bindings"
        return 0
    }
    cfip_hosts_normalize_bindings "$bindings_json" "$tmp_bindings" || { cfip_hosts_error failed "$CFIP_HOSTS_ERROR"; return 1; }
    CFIP_HOSTS_BINDING_COUNT="$(jq 'length' "$tmp_bindings")"
    CFIP_HOSTS_ALLOWED_COUNT="$CFIP_HOSTS_BINDING_COUNT"
    if [[ "$CFIP_HOSTS_BINDING_COUNT" == 0 ]]; then
        CFIP_HOSTS_OPERATION_STATE=empty
        printf '[]\n' >"$tmp_selected"
        cfip_hosts_update_file "$tmp_bindings" "$tmp_selected" || { cfip_hosts_error failed "$CFIP_HOSTS_ERROR"; return 1; }
        if [[ "$CFIP_HOSTS_FILE_CHANGED" == true || "$CFIP_HOSTS_REFRESH_PENDING" == true || "$CFIP_HOSTS_DNS_NEEDS_RELOAD" == true ]]; then
            cfip_hosts_dns_reload || { dns_rc=$?; cfip_hosts_dns_reload_failed; }
        fi
        if ((dns_rc!=0)); then
            [[ "$CFIP_HOSTS_FILE_ROLLED_BACK" == true ]] && CFIP_HOSTS_FILE_CHANGED=false
            cfip_hosts_render_status failed "$CFIP_HOSTS_ERROR" '[]' "$tmp_bindings"
            return 1
        fi
        cfip_hosts_discard_preimage
        CFIP_HOSTS_DNS_CHECKED=0; CFIP_HOSTS_DNS_TOTAL=0; CFIP_HOSTS_DNS_CHECKED_AT=""
        cfip_hosts_render_status waiting '' '[]' "$tmp_bindings"
        return 0
    fi
    if ! cfip_hosts_result_is_current; then
        CFIP_HOSTS_OPERATION_STATE=stale
        # A stale or context-mismatched snapshot cannot replace the last
        # validated mapping, but explicit removals still apply immediately.
        if ! cfip_hosts_prune_stale_domains "$tmp_bindings"; then
            # A stale result cannot replace mappings, but a failed removal must
            # never be reported as a successful waiting state.
            cfip_hosts_error failed "${CFIP_HOSTS_ERROR:-no_current_result}"
            return 1
        fi
        if [[ "$CFIP_HOSTS_FILE_CHANGED" == true || "$CFIP_HOSTS_REFRESH_PENDING" == true || "$CFIP_HOSTS_DNS_NEEDS_RELOAD" == true ]]; then
            cfip_hosts_dns_reload || { dns_rc=$?; if ((dns_rc!=0)); then cfip_hosts_dns_reload_failed; fi; }
            if ((dns_rc!=0)); then
                [[ "$CFIP_HOSTS_FILE_ROLLED_BACK" == true ]] && CFIP_HOSTS_FILE_CHANGED=false
                cfip_hosts_render_status failed "$CFIP_HOSTS_ERROR" '[]' "$tmp_bindings"
                return 1
            fi
        elif [[ "$CFIP_HOSTS_DNS_MANAGED" == true && -f "$CFIP_HOSTS_DNS_INTEGRATION_FILE" ]]; then
            cfip_hosts_dns_verify_with_retry "$tmp_bindings" '[]'
        fi
        cfip_hosts_discard_preimage
        cfip_hosts_waiting_status no_current_result "$tmp_bindings"
        return 0
    fi
    jq -c '.ips' "$CFIP_HOSTS_RESULT_FILE" >"$tmp_selected" || { cfip_hosts_error failed result_invalid; return 1; }
    local valid="$tmp_selected.valid"
    cfip_hosts_validate_selection "$tmp_selected" "$valid" || { rm -f "$valid"; cfip_hosts_error failed result_invalid; return 1; }
    jq -R 'split("\t")|{family:.[0],ip:.[1]}' "$valid" | jq -s '.' >"$tmp_selected" || { rm -f "$valid"; cfip_hosts_error failed result_invalid; return 1; }
    rm -f "$valid"
    CFIP_HOSTS_OPERATION_STATE=current
    cfip_hosts_update_file "$tmp_bindings" "$tmp_selected" || { cfip_hosts_error failed "$CFIP_HOSTS_ERROR"; return 1; }
    conflicts="${CFIP_HOSTS_CONFLICTS:-[]}"
    jq -e 'type=="array" and all(.[];type=="string")' <<<"$conflicts" >/dev/null 2>&1 || { cfip_hosts_error failed conflict_scan_failed; return 1; }
    if [[ "$CFIP_HOSTS_FILE_CHANGED" == true || "$CFIP_HOSTS_REFRESH_PENDING" == true || "$CFIP_HOSTS_DNS_NEEDS_RELOAD" == true ]]; then
        cfip_hosts_dns_reload || { dns_rc=$?; if ((dns_rc!=0)); then cfip_hosts_dns_reload_failed; fi; }
        if ((dns_rc==0)) && [[ "$CFIP_HOSTS_DNS_RELOAD" == ok || "$CFIP_HOSTS_DNS_RELOAD" == restarted ]]; then
            cfip_hosts_dns_verify_with_retry "$tmp_bindings" "$conflicts"
        fi
    elif [[ "${CFIP_HOSTS_FORCE_DNS_VERIFY:-false}" == true ]]; then
        cfip_hosts_dns_verify "$tmp_bindings" "$conflicts"
    else
        local live_mappings current_fp
        if live_mappings="$(cfip_hosts_block_mappings)"; then
            current_fp="$(cfip_hosts_mappings_fingerprint "$live_mappings")"
            if [[ "$current_fp" == "$previous_dns_fingerprint" ]]; then
                CFIP_HOSTS_DNS_STATE="$previous_dns_state"
                CFIP_HOSTS_DNS_COMPLETED="$previous_completed"
                CFIP_HOSTS_DNS_UNMAPPED="$previous_unmapped"
                CFIP_HOSTS_DNS_MAPPING_FINGERPRINT="$previous_dns_fingerprint"
            else
                # The live block changed (possibly externally). A previous DNS
                # sample belongs to different bytes and must not be reused.
                CFIP_HOSTS_DNS_STATE=unverified
                CFIP_HOSTS_DNS_CHECKED=0; CFIP_HOSTS_DNS_TOTAL=0
                CFIP_HOSTS_DNS_CHECKED_AT=""; CFIP_HOSTS_DNS_MAPPING_FINGERPRINT="$current_fp"
            fi
        else
            CFIP_HOSTS_MAPPINGS_KNOWN=false; CFIP_HOSTS_DNS_STATE=unverified
        fi
    fi
    if ((dns_rc!=0)); then
        [[ "$CFIP_HOSTS_FILE_ROLLED_BACK" == true ]] && CFIP_HOSTS_FILE_CHANGED=false
        cfip_hosts_render_status failed "$CFIP_HOSTS_ERROR" "$conflicts" "$tmp_bindings"
        return 1
    fi
    cfip_hosts_discard_preimage
    state=synced
    [[ "$(jq 'length' <<<"$conflicts")" == 0 ]] || state=conflict
    [[ "$state" == conflict || "$CFIP_HOSTS_DNS_STATE" != mismatch ]] || state=dns_mismatch
    [[ "$state" == conflict || "$CFIP_HOSTS_DNS_STATE" != verified ]] || state=verified
    if [[ "$state" == synced || "$state" == verified ]]; then
        CFIP_HOSTS_LAST_SUCCESS_AT="$(date +%s)"
    fi
    cfip_hosts_render_status "$state" '' "$conflicts" "$tmp_bindings"
}

# Decode one UCI option from a `uci show` snapshot into one value per line.
# A list may be printed as repeated lines or as `'a' 'b'` on one line. Reject
# malformed quoting instead of discarding an item. Sets PRESENT=1 when the key
# occurs at least once, even if its value list is empty.
cfip_hosts_uci_values() {
    local snapshot="$1" key="$2" output="$3" line raw rest value prefix
    prefix="${key}="
    CFIP_HOSTS_UCI_PRESENT=0
    : >"$output" || return 1
    while IFS= read -r line; do
        [[ "$line" == "$prefix"* ]] || continue
        CFIP_HOSTS_UCI_PRESENT=1
        raw="${line#*=}"
        if [[ "$raw" == \'* ]]; then
            rest="$raw"
            while [[ -n "$rest" ]]; do
                [[ "$rest" =~ ^\'([^\']*)\'(.*)$ ]] || return 2
                value="${BASH_REMATCH[1]}"; rest="${BASH_REMATCH[2]}"
                printf '%s\n' "$value" >>"$output" || return 1
                if [[ -n "$rest" ]]; then
                    [[ "$rest" == \ * ]] || return 2
                    rest="${rest# }"
                fi
            done
        else
            [[ "$raw" != *[\'[:space:]]* ]] || return 2
            printf '%s\n' "$raw" >>"$output" || return 1
        fi
    done <<<"$snapshot"
    return 0
}

cfip_hosts_read_configured_bindings() {
    local output="$1" snapshot values raw_count count count_lines=0
    # Read one complete UCI snapshot. `uci show` distinguishes an absent new
    # list from a present but malformed value; `uci get ... || ""` collapsed
    # both into the same fallback-to-empty path.
    snapshot="$(uci -q show cf_ip 2>/dev/null)" || { CFIP_HOSTS_ERROR=domain_read_failed; return 1; }
    [[ -n "$snapshot" ]] || { CFIP_HOSTS_ERROR=domain_read_failed; return 1; }
    values="${output}.uci-values"
    if ! cfip_hosts_uci_values "$snapshot" 'cf_ip.hosts.binding' "$values"; then
        rm -f "$values"; CFIP_HOSTS_ERROR=domain_config_invalid; return 1
    fi
    if [[ "$CFIP_HOSTS_UCI_PRESENT" == 0 ]]; then
        # Some lightweight UCI readers/test doubles expose get but an incomplete
        # show. The successful full show above proves the config is readable;
        # a successful non-empty get can therefore confirm this key exists.
        raw_count="$(uci -q get cf_ip.hosts.binding 2>/dev/null || true)"
        if [[ -n "$raw_count" ]]; then
            printf '%s\n' "$raw_count" | tr ' ' '\n' | sed '/^$/d' >"$values"
            CFIP_HOSTS_UCI_PRESENT=1
        fi
    fi
    if [[ "$CFIP_HOSTS_UCI_PRESENT" == 1 ]]; then
        # Every item must contain exactly one '=' and no whitespace. Convert
        # all items before normalization; no capture() can silently skip a
        # non-matching token. Domain/count semantics are checked by the same
        # normalizer used for RPC input before any write or apply.
        if ! jq -s -R 'split("\n") | map(select(length>0)) | map(
            (index("=") // -1) as $at
            | select($at > 0 and ($at < (length-1)))
            | {domain:.[0:$at],count:.[($at+1):]})' "$values" >"$output.json"; then
            rm -f "$values" "$output.json"; CFIP_HOSTS_ERROR=domain_read_failed; return 1
        fi
        if [[ "$(wc -l <"$values" | tr -d ' ')" != "$(jq 'length' "$output.json" 2>/dev/null || printf 0)" ]] \
            || grep -Eq '[[:space:]]|=.*=' "$values"; then
            rm -f "$values" "$output.json"; CFIP_HOSTS_ERROR=domain_config_invalid; return 1
        fi
        mv "$output.json" "$output" || { CFIP_HOSTS_ERROR=domain_read_failed; return 1; }
        rm -f "$values"
        if ! cfip_hosts_normalize_bindings "$output" "$output.norm" true; then return 1; fi
        mv "$output.norm" "$output" || { CFIP_HOSTS_ERROR=domain_read_failed; return 1; }
        return 0
    fi
    # No new binding field. Only a genuinely present legacy list may use the
    # read-only compatibility path; it is never mistaken for an explicit empty
    # list merely because decoding failed.
    if ! cfip_hosts_uci_values "$snapshot" 'cf_ip.hosts.domains' "$values"; then
        rm -f "$values"; CFIP_HOSTS_ERROR=domain_config_invalid; return 1
    fi
    if [[ "$CFIP_HOSTS_UCI_PRESENT" == 0 ]]; then
        raw_count="$(uci -q get cf_ip.hosts.domains 2>/dev/null || true)"
        if [[ -n "$raw_count" ]]; then
            printf '%s\n' "$raw_count" | tr ' ' '\n' | sed '/^$/d' >"$values"
            CFIP_HOSTS_UCI_PRESENT=1
        fi
    fi
    if [[ "$CFIP_HOSTS_UCI_PRESENT" == 1 && -s "$values" ]]; then
        count='1'
        if ! cfip_hosts_uci_values "$snapshot" 'cf_ip.hosts.ip_count' "${values}.count"; then
            rm -f "$values" "${values}.count"; CFIP_HOSTS_ERROR=domain_config_invalid; return 1
        fi
        if [[ ! -s "${values}.count" ]]; then
            raw_count="$(uci -q get cf_ip.hosts.ip_count 2>/dev/null || true)"
            [[ -z "$raw_count" ]] || printf '%s\n' "$raw_count" >"${values}.count"
        fi
        count_lines="$(wc -l <"${values}.count" | tr -d ' ')"
        if ((count_lines>1)); then
            rm -f "$values" "${values}.count"; CFIP_HOSTS_ERROR=legacy_count_invalid; return 1
        elif ((count_lines==1)); then count="$(cat "${values}.count")"; fi
        if [[ "$count_lines" == 0 && "$CFIP_HOSTS_UCI_PRESENT" == 1 ]]; then
            rm -f "$values" "${values}.count"; CFIP_HOSTS_ERROR=legacy_count_invalid; return 1
        fi
        if [[ "$count" != all && ! "$count" =~ ^[1-9][0-9]{0,9}$ ]]; then
            rm -f "$values" "${values}.count"; CFIP_HOSTS_ERROR=legacy_count_invalid; return 1
        fi
        jq -R --arg count "$count" 'select(length>0) | {domain:.,count:$count}' "$values" | jq -s '.' >"$output" \
            || { rm -f "$values" "${values}.count"; CFIP_HOSTS_ERROR=domain_read_failed; return 1; }
        rm -f "$values" "${values}.count"
        if ! cfip_hosts_normalize_bindings "$output" "$output.norm" true; then return 1; fi
        mv "$output.norm" "$output" || { CFIP_HOSTS_ERROR=domain_read_failed; return 1; }
        return 0
    fi
    rm -f "$values" "${values}.count"
    # Both options are truly absent: a fresh or explicitly empty Hosts config.
    printf '[]\n' >"$output" || { CFIP_HOSTS_ERROR=domain_read_failed; return 1; }
}

# Record the verified pool for the next Hosts apply. This happens whether or not
# Hosts is currently enabled: a disabled installation still keeps the validated
# evidence, and turning Hosts on later does not require a new speed test.
cfip_hosts_publish_final() {
    local selected="$1" run_id="$2" fingerprint="$3" target_domains="${4:-}" temp validated clean_selected apply_rc=0
    # Two outcomes are intentionally independent: the verified result snapshot
    # may be durable while applying it to /etc/hosts fails. Callers inspect
    # CFIP_HOSTS_SNAPSHOT_SAVED and CFIP_HOSTS_APPLY_RC instead of treating the
    # whole publication as one boolean.
    CFIP_HOSTS_SNAPSHOT_SAVED=false
    CFIP_HOSTS_APPLY_RC=0
    CFIP_HOSTS_APPLY_WARNING=""
    CFIP_HOSTS_RECOVERY_STATE=not_attempted
    CFIP_HOSTS_OPERATION_STATE=""
    CFIP_HOSTS_APPLY_STATE=not_attempted
    CFIP_HOSTS_BINDING_COUNT=""; CFIP_HOSTS_CONFLICT_COUNT=""; CFIP_HOSTS_ALLOWED_COUNT=""; CFIP_HOSTS_PLANNED_DOMAIN_COUNT=""
    temp="$(mktemp "${CFIP_HOSTS_RESULT_FILE}.tmp.XXXXXX")" || return 1
    validated="${temp}.validated"
    clean_selected="${validated}.json"
    jq -c '[.[]|{ip:.ip,family:.family}]' "$selected" >"$validated" && cfip_hosts_validate_selection "$validated" "${validated}.tsv" || { rm -f "$temp" "$validated" "$clean_selected" "${validated}.tsv"; return 1; }
    jq -R 'split("\t")|{family:.[0],ip:.[1]}' "${validated}.tsv" | jq -s '.' >"$clean_selected" || { rm -f "$temp" "$validated" "$clean_selected" "${validated}.tsv"; return 1; }
    [[ "$(cfip_reuse_config_fingerprint)" == "$fingerprint" ]] || { rm -f "$temp" "$validated" "$clean_selected" "${validated}.tsv"; return 1; }
    jq -c --arg runId "$run_id" --arg fp "$fingerprint" --argjson schema "$CFIP_HOSTS_RESULT_SCHEMA" \
        --arg targets "$target_domains" \
        '{schemaVersion:$schema,runId:$runId,contextFingerprint:$fp,createdAt:(now|floor),verified:true,
          targetDomains:($targets|split(",")|map(select(length>0))),ips:[.[]|{ip:.ip,family:.family}]}' \
        "$clean_selected" >"$temp" || { rm -f "$temp" "$validated" "$clean_selected" "${validated}.tsv"; return 1; }
    rm -f "$validated" "$clean_selected" "${validated}.tsv"
    chmod 600 "$temp" && mv -f "$temp" "$CFIP_HOSTS_RESULT_FILE" || { rm -f "$temp"; return 1; }
    CFIP_HOSTS_SNAPSHOT_SAVED=true
    [[ "${CFIP_HOSTS_ENABLED:-false}" == true ]] || return 0
    local cfg_bindings="$CFIP_RUNTIME_DIR/hosts-bindings.json" bindings="$CFIP_RUNTIME_DIR/hosts-bindings.normalized.json" chosen="$CFIP_RUNTIME_DIR/hosts-selected.json"
    if ! cfip_hosts_read_configured_bindings "$cfg_bindings"; then
        CFIP_HOSTS_APPLY_RC=1
        CFIP_HOSTS_APPLY_WARNING="${CFIP_HOSTS_ERROR:-domain_read_failed}"
        return 0
    fi
    cfip_hosts_apply_config "$cfg_bindings" true "$selected" "$bindings" "$chosen" || apply_rc=$?
    CFIP_HOSTS_APPLY_RC="$apply_rc"
    if [[ "${CFIP_HOSTS_FILE_ROLLED_BACK:-false}" == true ]]; then CFIP_HOSTS_RECOVERY_STATE=verified
    elif [[ "$CFIP_HOSTS_ERROR" == rollback_failed || "$CFIP_HOSTS_ERROR" == rollback_conflict || "$CFIP_HOSTS_ERROR" == transaction_recovery_failed || "$CFIP_HOSTS_ERROR" == transaction_conflict ]]; then CFIP_HOSTS_RECOVERY_STATE=failed
    elif [[ "$apply_rc" != 0 ]]; then CFIP_HOSTS_RECOVERY_STATE=unknown
    elif [[ "${CFIP_HOSTS_FILE_CHANGED:-false}" == true ]]; then CFIP_HOSTS_RECOVERY_STATE=not_required; fi
    if ((apply_rc!=0)); then
        CFIP_HOSTS_APPLY_WARNING="${CFIP_HOSTS_ERROR:-hosts_apply_failed}"
    elif [[ "${CFIP_HOSTS_DNS_STATE:-}" == mismatch ]]; then
        CFIP_HOSTS_APPLY_WARNING=dns_mismatch
    elif [[ "$(jq 'length' <<<"${CFIP_HOSTS_CONFLICTS:-[]}" 2>/dev/null || printf 0)" != 0 ]]; then
        CFIP_HOSTS_APPLY_WARNING=external_conflict
    elif [[ "${CFIP_HOSTS_FILE_CHANGED:-false}" == true && "${CFIP_HOSTS_DNS_STATE:-}" == unverified ]]; then
        # An unchanged block with no forced recheck legitimately retains its
        # previous DNS conclusion; only a new write with an unverified reload
        # is a new warning here.
        CFIP_HOSTS_APPLY_WARNING=dns_unverified
    fi
    # Snapshot persistence is success even when the file application failed.
    return 0
}

cfip_hosts_status_json() {
    local current=false snapshot
    if [[ -s "$CFIP_HOSTS_STATUS_FILE" ]] && jq -e 'type=="object"' "$CFIP_HOSTS_STATUS_FILE" >/dev/null 2>&1; then
        snapshot="$(cat "$CFIP_HOSTS_STATUS_FILE")"
    elif [[ "$CFIP_HOSTS_ENABLED" != true ]]; then
        snapshot='{"success":true,"state":"disabled","bindings":[],"domains":[],"ips":[],"mappings":[],"mappedKnown":false,"conflicts":[],"dnsState":"unverified","statusSource":"none"}'
    else
        snapshot='{"success":true,"state":"waiting","bindings":[],"domains":[],"ips":[],"mappings":[],"mappedKnown":false,"conflicts":[],"dnsState":"unverified","statusSource":"none"}'
    fi
    # The status file is a record of the last operation, not a live Hosts read.
    # Refresh only the cheap read-only mapping fields here; never reconcile,
    # recover journals, reload DNS or write UCI from a status request.
    local live_mappings='[]' live_known=false live_dns_state live_checked live_total live_checked_at
    local enabled_known=true enabled_json
    if command -v uci >/dev/null 2>&1; then
        local uci_enabled_raw
        if uci_enabled_raw="$(uci -q get cf_ip.hosts.enabled 2>/dev/null)"; then
            CFIP_HOSTS_ENABLED="$(cfip_bool "$uci_enabled_raw")"
        elif uci -q show cf_ip >/dev/null 2>&1; then
            # The config is readable and the option is absent: its normal default
            # is disabled. A failed config read stays unknown, not false/zero.
            CFIP_HOSTS_ENABLED=false
        else
            enabled_known=false
        fi
    fi
    if [[ "$enabled_known" == true ]]; then
        enabled_json="$([[ "$CFIP_HOSTS_ENABLED" == true ]] && printf true || printf false)"
    else
        enabled_json=null
    fi
    if live_mappings="$(cfip_hosts_block_mappings)"; then live_known=true; fi
    live_dns_state="$(jq -r '.dnsState // "unverified"' <<<"$snapshot" 2>/dev/null || printf unverified)"
    live_checked="$(jq -r '.dnsCheckedDomains // 0' <<<"$snapshot" 2>/dev/null || printf 0)"
    live_total="$(jq -r '.dnsTotalDomains // 0' <<<"$snapshot" 2>/dev/null || printf 0)"
    live_checked_at="$(jq -r '.dnsCheckedAt // empty' <<<"$snapshot" 2>/dev/null || true)"
    [[ "$CFIP_HOSTS_ENABLED" != true ]] || { cfip_hosts_result_is_current && current=true; }
    local live_fp=""
    if [[ "$live_known" == true ]]; then live_fp="$(cfip_hosts_mappings_fingerprint "$live_mappings")"; fi
    cfip_hosts_dns_observe_runtime
    local dns_integration="$CFIP_HOSTS_DNS_INTEGRATION" dns_projection=false dns_dropin=false dns_jail_readback="$CFIP_HOSTS_DNS_JAIL_READBACK" dns_runtime="$CFIP_HOSTS_DNS_RUNTIME_STATE"
    [[ "$CFIP_HOSTS_DNS_PROJECTION_PRESENT" != true ]] || dns_projection=true
    [[ "$CFIP_HOSTS_DNS_DROPIN_PRESENT" != true ]] || dns_dropin=true
    jq -c --argjson canSync "$current" --argjson known "$live_known" --argjson mappings "$live_mappings" \
       --arg dns "$live_dns_state" --argjson checked "$live_checked" --argjson total "$live_total" --arg checkedAt "$live_checked_at" \
       --arg mappingFp "$live_fp" --arg dnsIntegration "$dns_integration" --argjson dnsProjection "$dns_projection" \
       --argjson dnsDropin "$dns_dropin" --arg dnsJail "$dns_jail_readback" --arg dnsRuntime "$dns_runtime" \
       --argjson hostsEnabled "$enabled_json" --argjson hostsEnabledKnown "$enabled_known" '
        (.bindings // []) as $bindings
        | ($mappings // []) as $m
        | ($m|map(.ip)|unique) as $ips
        | ($known and (.mappingFingerprint // null) == $mappingFp) as $mapping_current
        | ($known and (.dnsMappingFingerprint // null) == $mappingFp) as $dns_current
        | ($hostsEnabled == true and $known and ($m|length)>0 and $dnsIntegration=="managed"
           and ($dnsRuntime == "inactive" or $dnsRuntime == "missing" or $dnsRuntime == "stale")) as $runtime_bad
        | ($dnsIntegration == "confdir_missing") as $dns_retry
        | (if $hostsEnabled != false or $hostsEnabledKnown != true then "not_requested"
           elif $dnsIntegration == "unmanaged" then "not_applicable"
           elif $dnsIntegration != "managed" then "unknown"
           elif $dnsDropin or $dnsProjection or $dnsJail == "stale" or $dnsRuntime == "missing" or $dnsRuntime == "stale" then "residual"
           else "clean" end) as $dns_cleanup
        | . + {canSync:$canSync,mappedKnown:$known,managedMappingCount:(if $known then ($m|length) else null end),
               hostsEnabled:$hostsEnabled,hostsEnabledKnown:$hostsEnabledKnown,dnsCleanupState:$dns_cleanup,
               mappingCurrent:$mapping_current,dnsCurrent:$dns_current,dnsRetryRequired:$dns_retry,mappings:(if $known then $m else [] end),
               ips:(if $known then $ips else [] end),actualIpCount:(if $known then ($ips|length) else null end),
               mappedDomains:(if $known then ($m|map(.domain)|unique) else [] end),
               statusSource:(if (.updatedAt != null) then "last-operation" else "none" end),
               dnsState:(if $runtime_bad then (if $dnsRuntime == "stale" then "mismatch"
                                               elif $dnsRuntime == "missing" then "failed" else "unverified" end)
                         elif $dns_current then $dns else "unverified" end),
               dnsCheckedDomains:(if $dns_current and ($dnsRuntime != "missing" and $dnsRuntime != "stale") then $checked else 0 end),
               dnsCompletedDomains:(if $dns_current and ($dnsRuntime != "missing" and $dnsRuntime != "stale") then (.dnsCompletedDomains // 0) else 0 end),
               dnsUnmappedDomains:(.dnsUnmappedDomains // 0),
               dnsTotalDomains:(if $dns_current and ($dnsRuntime != "missing" and $dnsRuntime != "stale") then $total else 0 end),
               dnsCheckedAt:(if $dns_current and ($dnsRuntime != "missing" and $dnsRuntime != "stale") and $checkedAt != "" then ($checkedAt|tonumber? // null) else null end),
               dnsIntegration:$dnsIntegration,dnsDropinPresent:$dnsDropin,dnsProjectionPresent:$dnsProjection,
               dnsJailReadback:$dnsJail,dnsRuntimeState:$dnsRuntime,
               mappingFingerprint:$mappingFp}' <<<"$snapshot"
}

cfip_hosts_reconcile() {
    local cfg_bindings="$CFIP_RUNTIME_DIR/hosts-bindings.json" bindings="$CFIP_RUNTIME_DIR/hosts-bindings.normalized.json" selected="$CFIP_RUNTIME_DIR/hosts-selected.json"
    mkdir -p "$CFIP_RUNTIME_DIR" || return 1
    load_config aux >/dev/null || true
    cfip_hosts_read_configured_bindings "$cfg_bindings" || { cfip_hosts_error failed "${CFIP_HOSTS_ERROR:-domain_read_failed}"; return 1; }
    CFIP_HOSTS_ENABLED="$(cfip_bool "$(uci -q get cf_ip.hosts.enabled 2>/dev/null || printf 0)")"
    cfip_hosts_apply_config "$cfg_bindings" "$CFIP_HOSTS_ENABLED" "$selected" "$bindings" "$selected"
}

# Persist the explicit domain -> count list. The list is replaced as a whole so
# a deletion, rename or count change can never leave a stale second record for
# the same normalised name behind, and the retired global fields are removed
# from the active configuration (the upgrade backup keeps the original bytes).
cfip_hosts_configure() {
    local input="$1" bindings="$2" enabled="$3" normalized="$4" selected="$5" applied_bindings entry
    CFIP_HOSTS_CONFIG_SAVED=false
    cfip_hosts_normalize_bindings "$input" "$normalized" || return 1
    uci -q set cf_ip.hosts=hosts || { CFIP_HOSTS_ERROR=config_write_failed; return 1; }
    uci -q delete cf_ip.hosts.binding || true
    while IFS= read -r entry; do
        [[ -n "$entry" ]] || continue
        uci add_list "cf_ip.hosts.binding=$entry" || { uci -q revert cf_ip 2>/dev/null || true; CFIP_HOSTS_ERROR=config_write_failed; return 1; }
    done < <(jq -r '.[] | "\(.domain)=\(.count)"' "$normalized")
    uci -q delete cf_ip.hosts.domains || true
    uci -q delete cf_ip.hosts.ip_count || true
    uci -q commit cf_ip || { uci -q revert cf_ip 2>/dev/null || true; CFIP_HOSTS_ERROR=config_commit_failed; return 1; }
    CFIP_HOSTS_CONFIG_SAVED=true
    load_config aux >/dev/null || true
    applied_bindings="${normalized}.applied"
    CFIP_HOSTS_ENABLED="$enabled" cfip_hosts_apply_config "$normalized" "$enabled" "$selected" "$applied_bindings" "$selected"
    local apply_rc=$?
    rm -f "$applied_bindings"
    return "$apply_rc"
}
