#!/usr/bin/env bash
# Candidate-scope evidence shared by status writes and read-only RPC.
# A stored array is not automatically a complete pool. Complete current-run
# evidence must carry raw/valid counts and match the active IP type and budget.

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
