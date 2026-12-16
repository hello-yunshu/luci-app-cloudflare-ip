#!/usr/bin/env bash
# Candidate-scope evidence shared by status writes and read-only RPC.
# A stored array is not automatically a complete pool. Complete current-run
# evidence must carry raw/valid counts and match the active IP type and budget.

# One strict reading of the configuration basis, shared by the diagnostic-scope
# selector and the stored direct-path readback. jq's `//` treats false as
# absent, so `(.config.bypassEnabled // true)` turned an explicit
# "bypassEnabled": false into "true" and a record taken with proxy bypass
# switched off could still be reported as a current success. Every field is
# therefore type-checked before it is compared, and a missing or mistyped field
# is a mismatch rather than a default.
cfip_config_basis_matches() {
    local record="${1:-}" ip_type="${2:-ipv4}" budget="${3:-0}" bypass="${4:-1}"
    [ -n "$record" ] || record='{}'
    [[ "$record" == '{'* ]] || return 1
    jq -e --arg t "$ip_type" --argjson b "$budget" --argjson bp "$bypass" '
        def boolval:
            if type=="boolean" then .
            elif type=="string" then (if .=="true" or .=="1" then true
                                     elif .=="false" or .=="0" then false else null end)
            elif type=="number" then (.!=0)
            else null end;
        (.config | if type=="object" then . else {} end) as $c |
        (($c.ipType|type)=="string" and $c.ipType==$t) and
        (($c.budget|type)=="number" and $c.budget==$b) and
        (($c.bypassEnabled|boolval) == ($bp!=0))
    ' <<<"$record" >/dev/null 2>&1
}

cfip_candidate_scope_normalize() {
    local file="$1" ip_type="$2" budget="$3" mode="${4:-run_pool}"
    local ip canonical hex rows valid_count=0 invalid_count=0 raw_count=0 unique_count
    [[ -r "$file" ]] || return 1
    rows="$(mktemp "${TMPDIR:-/tmp}/cfip-scope.XXXXXX")" || return 1
    jq -e 'type=="array"' "$file" >/dev/null 2>&1 || { rm -f "$rows"; return 1; }
    raw_count="$(jq 'length' "$file" 2>/dev/null)" || { rm -f "$rows"; return 1; }
    while IFS= read -r ip; do
        # Candidate JSON may contain legacy leading-zero IPv4 text. Normalize
        # that textual form before applying the strict numeric validator; do
        # not change the resolver's acceptance rules for arbitrary literals.
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            ip="$(printf '%s' "$ip" | awk -F. '{printf "%d.%d.%d.%d",$1,$2,$3,$4}')" || ip=""
        fi
        if cfip_is_ipv4 "$ip"; then
            if [[ "$ip_type" == ipv6 ]]; then canonical=""; else canonical="$ip"; fi
        elif cfip_is_ipv6 "$ip"; then
            if [[ "$ip_type" == ipv4 ]]; then
                canonical=""
            else
                hex="$(cfip_expand_ipv6_hex "$ip" 2>/dev/null)" || hex=""
                canonical="$(cfip_ipv6_hex_to_full "$hex" 2>/dev/null)" || canonical=""
            fi
        else
            canonical=""
        fi
        if [ -n "$canonical" ]; then
            valid_count=$((valid_count+1))
            printf '%s\n' "$canonical" >>"$rows"
        else
            invalid_count=$((invalid_count+1))
        fi
    done < <(jq -r '.[]? | if type=="object" then (.ip // "") elif type=="string" then . else "" end' "$file" 2>/dev/null)
    sort -u "$rows" >"$rows.sorted" || { rm -f "$rows" "$rows.sorted"; return 1; }
    mv "$rows.sorted" "$rows" || { rm -f "$rows" "$rows.sorted"; return 1; }
    unique_count="$(wc -l <"$rows" | tr -d ' ')"
    jq -Rsc 'split("\n") | map(select(length>0))' "$rows" >"$rows.json" || { rm -f "$rows" "$rows.json"; return 1; }
    jq -cn --argjson rawCount "$raw_count" --argjson validCount "$valid_count" \
        --argjson invalidCount "$invalid_count" --slurpfile ips "$rows.json" \
        --argjson total "$unique_count" \
        --arg ipType "$ip_type" --argjson budget "$budget" --arg mode "$mode" '
        $ips[0] as $unique |
        ($validCount-$total) as $duplicates |
        ($total > 512 or $total > $budget) as $overflow |
        ($total >= 1 and $total <= 512 and $total <= $budget and $invalidCount==0 and $overflow==false) as $poolShapeOk |
        {schemaVersion:1,source:$mode,rawCount:$rawCount,validCount:$validCount,
         invalidCount:$invalidCount,duplicateCount:$duplicates,totalCount:$total,
         reportedTotalCount:$rawCount,overflow:$overflow,poolComplete:$poolShapeOk,
         scopeComplete:false,historyOnly:false,checkedCount:0,normalizedIps:$unique,authoritativeIps:[],
         config:{ipType:$ipType,budget:$budget},reasonCode:null}
    '
    local rc=$?
    rm -f "$rows" "$rows.json"
    return "$rc"
}

# Merge run-pool evidence into the status object. The caller supplies the
# already normalized scope array and input count so large status files are not
# parsed twice by write_status.
cfip_candidate_scope_run_json() {
    local pool_file="$1" ip_type="$2" budget="$3" checked="${4:-false}" normalized
    normalized="$(cfip_candidate_scope_normalize "$pool_file" "$ip_type" "$budget" run_pool 2>/dev/null)" || {
        jq -cn --arg ipType "$ip_type" --argjson budget "$budget" '{schemaVersion:1,source:"run_pool",
          rawCount:null,validCount:0,invalidCount:null,duplicateCount:null,totalCount:null,
          reportedTotalCount:null,overflow:null,poolComplete:false,scopeComplete:false,
          historyOnly:false,checkedCount:0,authoritativeIps:[],config:{ipType:$ipType,budget:$budget},
          reasonCode:"invalid_pool"}'
        return 0
    }
    jq -c --argjson checked "$checked" '. as $s | . + {
            poolComplete:(.rawCount==0 or (.poolComplete and .totalCount>=1 and .totalCount<=512)),
            scopeComplete:($checked and .poolComplete and .totalCount>=1 and .totalCount<=512),
            checkedCount:(if ($checked and .poolComplete) then .totalCount else 0 end),
            normalizedIps:((.normalizedIps // [])[:512]),
            authoritativeIps:(if ($checked and .poolComplete) then (.normalizedIps // []) else [] end),
            reasonCode:(if .rawCount==0 then "empty_pool" elif (.totalCount>512) then "pool_over_512" elif .overflow then "pool_over_budget" elif .invalidCount>0 then "invalid_address"
                        elif (.poolComplete|not) then "incomplete_pool"
                        elif ($checked|not) then "authority_not_checked" else null end)
        }' <<<"$normalized"
}

# Read-side fragment for an existing status file. Only explicit, internally
# consistent current-run evidence is authoritative. Legacy arrays remain
# visible as limited history but can never unlock whole-scope installation.
cfip_status_candidate_scope_fragment() {
    local file="$1" ip_type="$2" budget="$3"
    jq -c --arg ipType "$ip_type" --argjson budget "$budget" '
        def ips: if (.measurementScope|type)=="array" and (.measurementScope|length)>0 then .measurementScope
                 elif (.best_ips|type)=="array" then .best_ips
                 elif (.measurementScope|type)=="array" then .measurementScope else [] end;
        ips as $ips |
        ((.measurementScope|type)=="array" and (.measurementScope|length)>0) as $hasScope |
        (.candidateScope // null) as $prior |
        ((.measurementScopeComplete==true) and ($prior|type)=="object" and
         $prior.scopeComplete==true and $prior.poolComplete==true and
         $prior.source=="run_pool" and ($prior.totalCount == (.measurementScopeTotal // -1)) and
         ($prior.validCount == $prior.rawCount) and ($prior.invalidCount == 0) and
         (($prior.totalCount + ($prior.duplicateCount // 0)) == $prior.validCount) and
         ($prior.config.ipType == .ip_type) and ($prior.config.budget == .candidate_budget)) as $hasProof |
        ((.ip_type // null) == $ipType and (.candidate_budget // null) == $budget) as $configMatches |
        ($hasProof and $configMatches and (.measurementScopeTotal == ($ips|length)) and
         (.measurementScopeCheckedCount == ($ips|length)) and
         ($prior.totalCount == ($ips|length)) and ($prior.checkedCount == ($ips|length)) and
         ($prior.validCount == $prior.rawCount) and ($prior.invalidCount == 0) and
         ($prior.authoritativeIps == $ips)) as $complete |
        {measurementScope:$ips,
         measurementScopeTotal:(if $complete then .measurementScopeTotal else null end),
         measurementScopeCheckedCount:(if $complete then ($ips|length) else 0 end),
         measurementScopeComplete:$complete,
         measurementScopePoolComplete:($complete and (.measurementScopePoolComplete != false)),
         measurementScopeLimitedHistory:($complete|not),
         measurementScopeConfigMatches:$configMatches,
         measurementScopeCheckedAt:(.measurementScopeCheckedAt // .last_run // .ts // .updatedAt // null),
         candidateScope:(if $complete then $prior + {
             checkedCount:($ips|length),totalCount:($ips|length),
             authoritativeIps:$ips,config:{ipType:$ipType,budget:$budget},
             configMatches:true,historyOnly:false,reasonCode:null}
           else ($prior // {}) + {
             schemaVersion:1,source:(if ($prior.source? // null)=="run_pool" then "run_pool"
                                     elif $hasScope then "legacy_status" else "selected_best_ips" end),
             rawCount:(if ($prior|type)=="object" then $prior.rawCount else ($ips|length) end),
             validCount:(if ($prior|type)=="object" then $prior.validCount else null end),
             invalidCount:(if ($prior|type)=="object" then $prior.invalidCount else null end),
             duplicateCount:(if ($prior|type)=="object" then $prior.duplicateCount else null end),
             reportedTotalCount:(if ($prior|type)=="object" then ($prior.reportedTotalCount // .measurement_input_count // null)
                                 else (.measurement_input_count // null) end),
             overflow:(if ($prior|type)=="object" then $prior.overflow else null end),
             totalCount:null,checkedCount:0,poolComplete:false,scopeComplete:false,
             historyOnly:true,authoritativeIps:[],
             config:{ipType:$ipType,budget:$budget},configMatches:$configMatches,
             reasonCode:(if ($configMatches|not) then "config_changed"
                         elif ($prior.reasonCode? // null)!=null then $prior.reasonCode
                         elif ($ips|length)==0 then "empty_history"
                         else "legacy_incomplete_scope" end)
           } end)}
    ' "$file"
}

# One diagnostic-scope contract shared by status, mark-info, the confirmation
# token and the pre-transaction recheck.
#
# Selection order is deliberate: an explicit diagnostic record (mark-path.json,
# written by --path-check or a run that stopped for the missing component) wins
# over the last completed run's scope, and a rejected explicit record never
# silently falls back to older history. Otherwise status.json's validated
# current-run evidence is used. Best-IPs selections never become a complete
# scope.
#
# The selected range is evidence for installing the optional component and for
# describing the current condition. It never authorises measurement, learning
# or publishing; those still re-check the live pool.
CFIP_SCOPE_FRESHNESS_TTL="${CFIP_SCOPE_FRESHNESS_TTL:-86400}"
CFIP_SCOPE_MAX_COUNT="${CFIP_SCOPE_MAX_COUNT:-512}"
# A check time cannot be later than the clock that reads it. Allow only the
# small skew two readings of the same clock can produce.
CFIP_SCOPE_CLOCK_SKEW="${CFIP_SCOPE_CLOCK_SKEW:-300}"

cfip_scope_select() {
    local status_file="${1:-}" mark_file="${2:-}" ip_type="${3:-ipv4}" budget="${4:-128}" bypass="${5:-1}"
    local now ttl rec="" state="" reason="" checked="0" scope_complete=false
    local explicit=false config_matches=true valid=true count=0 unique=0
    local source="" complete=false stale=false scope_key="" scope_id="" hist='{}'
    local ip status_json='null'
    local -a kept=()

    now="$(date +%s)"
    ttl="$CFIP_SCOPE_FRESHNESS_TTL"
    [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=86400
    [[ "$budget" =~ ^[0-9]+$ ]] || budget=128
    [[ "$ip_type" == ipv4 || "$ip_type" == ipv6 ]] || ip_type=both
    [[ "$bypass" =~ ^[0-9]+$ ]] || bypass=1

    if [[ -n "$mark_file" && -s "$mark_file" ]]; then
        rec="$(jq -c 'if (type=="object") and (.schemaVersion==1) then
            {state:(.state//"unknown"),reasonCode:(.reasonCode//""),checkedAt:(.checkedAt//0),
             scopeComplete:(.scopeComplete==true),
             addresses:(if (.addresses|type)=="array" then .addresses else [] end),
             config:(.config//{})} else empty end' "$mark_file" 2>/dev/null)" || rec=""
        # An unreadable or superseded diagnostic record still counts as an
        # explicit record: the last check may have been run precisely because
        # the older run history was rejected, so silently answering with that
        # history would re-authorise a range nobody checked.
        explicit=true
        [[ -n "$rec" ]] || rec='{"state":"scope_unavailable","reasonCode":"path_check_record_invalid","checkedAt":0,"scopeComplete":false,"addresses":[],"config":{}}'
    fi

    if [[ "$explicit" == true ]]; then
        state="$(jq -r '.state' <<<"$rec")"
        # The record's own reason explains the diagnosis (why the component is
        # needed, why the source was unavailable). It is only a scope-validity
        # reason when the record could not produce a range at all; otherwise it
        # must not mask scope_time_unknown / config_changed / shape problems.
        if [[ "$state" == scope_unavailable ]]; then reason="$(jq -r '.reasonCode' <<<"$rec")"; fi
        checked="$(jq -r '.checkedAt' <<<"$rec")"
        scope_complete="$(jq -r 'if .scopeComplete then "true" else "false" end' <<<"$rec")"
        config_matches=true
        cfip_config_basis_matches "$rec" "$ip_type" "$budget" "$bypass" || config_matches=false
        while IFS= read -r ip; do
            [[ -n "$ip" ]] || continue
            case "$ip_type" in
                ipv4) cfip_is_ipv4 "$ip" || valid=false ;;
                ipv6) cfip_is_ipv6 "$ip" >/dev/null 2>&1 || valid=false ;;
                *) cfip_is_ipv4 "$ip" || cfip_is_ipv6 "$ip" >/dev/null 2>&1 || valid=false ;;
            esac
            kept+=("$ip")
        done < <(jq -r '.addresses[]? | tostring' <<<"$rec")
        count="${#kept[@]}"
        unique="$(printf '%s\n' "${kept[@]}" | sed '/^$/d' | sort -u | wc -l | tr -d ' ')"
        if [[ "$bypass" == 0 ]]; then
            complete=false; reason=bypass_disabled
        elif [[ "$state" == scope_unavailable ]]; then
            # An explicit record that could not produce a range is reported as
            # such; its configuration basis is irrelevant because there is no
            # range to compare, and a config change must not mask the reason.
            complete=false; [[ -n "$reason" ]] || reason=candidate_source_unavailable
        elif [[ "$config_matches" != true ]]; then
            complete=false; reason=config_changed
        elif [[ "$scope_complete" != true ]]; then
            complete=false; [[ -n "$reason" ]] || reason=scope_incomplete
        elif (( count < 1 )) || (( count > CFIP_SCOPE_MAX_COUNT )) || (( count > budget )); then
            complete=false; reason=scope_shape_invalid
        elif [[ "$unique" != "$count" ]] || [[ "$valid" != true ]]; then
            complete=false; reason=scope_address_invalid
        else
            complete=true; source=path_check
        fi
        if [[ -n "$checked" && "$checked" =~ ^[0-9]+$ ]] && (( checked > 0 )); then
            if (( checked > now + CFIP_SCOPE_CLOCK_SKEW )); then
                # A check cannot be taken later than the clock reading it. A
                # future timestamp means the record or the clock is wrong, so it
                # is never evidence for the current basis.
                complete=false; stale=false
                [[ -n "$reason" ]] || reason=scope_time_invalid
            elif (( now - checked > ttl )); then
                stale=true
            fi
        else
            checked=0
            complete=false
            [[ -n "$reason" ]] || reason=scope_time_unknown
        fi
    elif [[ -n "$status_file" && -s "$status_file" ]]; then
        hist="$(cfip_status_candidate_scope_fragment "$status_file" "$ip_type" "$budget" 2>/dev/null)" || hist='{}'
        if [[ "$(jq -r '.measurementScopeComplete // false' <<<"$hist" 2>/dev/null)" == true ]]; then
            complete=true; source=run_pool
            checked="$(jq -r '.measurementScopeCheckedAt // 0' <<<"$hist" 2>/dev/null)" || checked=0
            [[ "$checked" =~ ^[0-9]+$ ]] || checked=0
            while IFS= read -r ip; do
                [[ -n "$ip" ]] || continue
                kept+=("$ip")
            done < <(jq -r '.candidateScope.authoritativeIps[]? | tostring' <<<"$hist" 2>/dev/null)
            count="${#kept[@]}"
            (( count < 1 )) && complete=false
            if [[ "$checked" =~ ^[0-9]+$ ]] && (( checked > 0 )); then
                if (( checked > now + CFIP_SCOPE_CLOCK_SKEW )); then
                    complete=false; stale=false
                    [[ -n "$reason" ]] || reason=scope_time_invalid
                elif (( now - checked > ttl )); then
                    stale=true
                fi
            else
                # A complete range with no time cannot be shown as fresh; the
                # operator checks again before installing anything.
                checked=0
                stale=true
                [[ -n "$reason" ]] || reason=scope_time_unknown
            fi
        else
            reason="$(jq -r '.candidateScope.reasonCode // "candidate_scope_pending"' <<<"$hist" 2>/dev/null)" || reason=candidate_scope_pending
            while IFS= read -r ip; do
                [[ -n "$ip" ]] || continue
                kept+=("$ip")
            done < <(jq -r '.measurementScope[]? | tostring' <<<"$hist" 2>/dev/null)
            count="${#kept[@]}"
        fi
    else
        reason=candidate_scope_pending
    fi

    if [[ "$complete" == true ]]; then
        scope_key="$(printf '%s|%s|%s|%s|%s' "$source" "$checked" "$ip_type" "$budget" \
            "$(printf '%s\n' "${kept[@]}" | sed '/^$/d' | sort -u | tr '\n' ',')")"
        scope_id="$(printf '%s' "$scope_key" | sha256sum | awk '{print $1}')"
    elif [[ -z "$reason" ]]; then
        reason=candidate_scope_pending
    fi

    jq -cn --arg source "$source" --argjson complete "$complete" --argjson stale "$stale" \
        --argjson checked "$checked" --arg reason "$reason" --argjson explicit "$explicit" \
        --argjson configMatches "$config_matches" --arg ipType "$ip_type" --argjson budget "$budget" \
        --argjson total "$count" --arg scopeId "$scope_id" --argjson now "$now" \
        --argjson scope "$(printf '%s\n' "${kept[@]}" | jq -Rsc 'split("\n") | map(select(length>0))')" '
        {measurementScope:$scope,
         measurementScopeTotal:(if $complete then $total else null end),
         measurementScopeCheckedCount:(if $complete then $total else 0 end),
         measurementScopeComplete:$complete,
         measurementScopePoolComplete:$complete,
         measurementScopeLimitedHistory:($complete|not),
         measurementScopeConfigMatches:$configMatches,
         measurementScopeSource:(if $source=="" then null else $source end),
         measurementScopeCheckedAt:(if $checked>0 then $checked else null end),
         measurementScopeAgeSeconds:(if $checked>0 then ($now-$checked) else null end),
         measurementScopeStale:$stale,
         measurementScopeId:(if $scopeId=="" then null else $scopeId end),
         measurementScopeExplicitDiagnostic:$explicit,
         measurementScopeReason:$reason,
         candidateScope:{schemaVersion:1,
           source:(if $source=="" then "none" else $source end),
           totalCount:(if $complete then $total else null end),
           checkedCount:(if $complete then $total else 0 end),
           poolComplete:$complete,scopeComplete:$complete,historyOnly:($complete|not),
           authoritativeIps:(if $complete then $scope else [] end),
           config:{ipType:$ipType,budget:$budget},configMatches:$configMatches,
           checkedAt:(if $checked>0 then $checked else null end),
           stale:$stale,
           scopeId:(if $scopeId=="" then null else $scopeId end),
           reasonCode:$reason}}'
}
