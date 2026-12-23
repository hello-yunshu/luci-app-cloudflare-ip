#!/usr/bin/env bash
# Native adaptive measurement. It schedules probes only and never creates a
# Runtime/Rill learner or partition.
# shellcheck shell=bash

CFIP_ADAPTIVE_SCHEDULER_VERSION="${CFIP_ADAPTIVE_SCHEDULER_VERSION:-3}"
CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION="${CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION:-1}"
CFIP_ADAPTIVE_STATE_FILE="$CFIP_STATUS_DIR/adaptive-measurement-state.json"
CFIP_ADAPTIVE_EVIDENCE_FILE="$CFIP_STATUS_DIR/adaptive-measurement-evidence.json"
CFIP_ADAPTIVE_EVIDENCE_LIMIT="${CFIP_ADAPTIVE_EVIDENCE_LIMIT:-100}"
CFIP_ADAPTIVE_EVIDENCE_MAX_BYTES="${CFIP_ADAPTIVE_EVIDENCE_MAX_BYTES:-524288}"
CFIP_ADAPTIVE_RUN_SEQUENCE=0
CFIP_ADAPTIVE_READONLY="${CFIP_ADAPTIVE_READONLY:-false}"

# Bind qualification to the workload and probe policy. Mode, cadence and
# qualification thresholds do not change the plan being evaluated.
cfip_adaptive_context_fingerprint() {
    local payload digest
    payload="$(jq -cenS --arg domains "${CFIP_TARGET_DOMAINS:-${CFIP_VALIDATION_CONTEXT_KEY:-}}" \
      --arg family "${CFIP_IP_TYPE:-ipv4}" --arg protocol "${CFIP_SPEEDTEST_PROTOCOL:-tcp}" \
      --arg colo "${CFIP_SPEEDTEST_CFCOLO:-}" --arg bypass "${CFIP_BYPASS_PROXY:-1}" \
      --arg sources "${CFIP_BUILTIN_SOURCES:-}" --arg policy "${CFIP_SOURCE_POLICY:-balanced}" \
      --arg count "${CFIP_IP_COUNT:-4}" --arg budget "${CFIP_CANDIDATE_BUDGET:-128}" \
      --arg top "${CFIP_PROBE_TOP_COUNT:-8}" --arg timeout "${CFIP_PROBE_TIMEOUT:-8}" \
      --arg ratio "${CFIP_ADAPTIVE_TARGET_RATIO_PERCENT:-25}" --arg explore "${CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT:-10}" \
      --arg min "${CFIP_ADAPTIVE_MIN_PROBE_COUNT:-8}" --arg max "${CFIP_ADAPTIVE_MAX_PROBE_COUNT:-60}" \
      --arg batch "${CFIP_ADAPTIVE_EXPANSION_BATCH_SIZE:-8}" \
      --arg targets "${CFIP_VALIDATION_TARGETS_FINGERPRINT:-}" --arg resolver "${CFIP_DNS_RESOLVER:-}" \
      --arg validationMode "${CFIP_VALIDATION_MODE:-legacy}" '
      def names: ascii_downcase | explode |
        map(if .==44 or .==32 or (.>=9 and .<=13) then 32 else . end) |
        implode | split(" ") | map(select(length>0)) | unique;
      {version:2,domains:($domains|names),targets:$targets,resolver:$resolver,validationMode:$validationMode,
       family:$family,protocol:$protocol,colo:($colo|names),
       bypass:$bypass,sources:($sources|names),policy:$policy,count:$count,budget:$budget,
       top:$top,timeout:$timeout,ratio:$ratio,explore:$explore,min:$min,max:$max,batch:$batch}
      | select((.domains|length)>0 or (.targets|length)>0)')" || return 1
    digest="$(printf '%s' "$payload" | sha256sum)" || return 1
    digest="${digest%% *}"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s' "$digest"
}

# Rotate the skipped slots between blocks to cover different times of day.
cfip_adaptive_next_audit() {
    local count="$1" interval="${CFIP_ADAPTIVE_AUDIT_INTERVAL:-20}" quota="${CFIP_ADAPTIVE_AUDITS_PER_INTERVAL:-1}"
    local step index slot
    ((quota > interval)) && quota="$interval"
    if ((quota == 1)); then printf '%s' "$((interval-count%interval))"; return; fi
    for ((step=1; step<=2*interval; step++)); do
        index=$((count+step-1))
        slot=$(((index%interval+index/interval)%interval))
        if (( (slot+1)*quota/interval > slot*quota/interval )); then
            printf '%s' "$step"; return
        fi
    done
    return 1
}

cfip_adaptive_default_state_json() {
    jq -cn --argjson scheduler "$CFIP_ADAPTIVE_SCHEDULER_VERSION" --argjson contract "$CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION" \
      '{schemaVersion:1,requestedMode:"shadow",effectiveMode:"shadow",qualificationState:"insufficient",qualificationReason:"no_eligible_audit_evidence",evidenceCount:0,freshAt:null,contextFingerprint:null,lastContextFingerprint:null,schedulerVersion:$scheduler,featureContractVersion:$contract,targetRatioPercent:25,minProbeCount:8,explorationRatioPercent:10,selectedK:0,lastRunId:null,runCount:0,auditSequence:0,lastAuditAt:null,lastAuditDue:false,lastFallbackReason:null,lastExpansionCount:0,updatedAt:(now|floor)}'
}

cfip_adaptive_state_json() {
    if [[ -s "$CFIP_ADAPTIVE_STATE_FILE" ]] && jq -e --argjson v "$CFIP_ADAPTIVE_SCHEDULER_VERSION" 'type=="object" and .schemaVersion==1 and .schedulerVersion==$v' "$CFIP_ADAPTIVE_STATE_FILE" >/dev/null 2>&1; then
        cat "$CFIP_ADAPTIVE_STATE_FILE"
    else
        cfip_adaptive_default_state_json
    fi
}

cfip_adaptive_evidence_json() {
    local bytes=0
    [[ -e "$CFIP_ADAPTIVE_EVIDENCE_FILE" ]] && bytes="$(wc -c <"$CFIP_ADAPTIVE_EVIDENCE_FILE" 2>/dev/null || printf 0)"
    if [[ -s "$CFIP_ADAPTIVE_EVIDENCE_FILE" ]] && ((bytes <= CFIP_ADAPTIVE_EVIDENCE_MAX_BYTES)) && \
       jq -e --argjson limit "$CFIP_ADAPTIVE_EVIDENCE_LIMIT" 'type=="array" and length<=$limit' "$CFIP_ADAPTIVE_EVIDENCE_FILE" >/dev/null 2>&1; then
        cat "$CFIP_ADAPTIVE_EVIDENCE_FILE"
    else
        [[ "${CFIP_ADAPTIVE_READONLY:-false}" == true ]] || {
            [[ -s "$CFIP_ADAPTIVE_EVIDENCE_FILE" ]] && mv "$CFIP_ADAPTIVE_EVIDENCE_FILE" "$CFIP_ADAPTIVE_EVIDENCE_FILE.quarantine.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
        }
        printf '[]\n'
    fi
}

cfip_adaptive_contract_json() {
    jq -cn --argjson version "$CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION" \
      '{version:$version,fields:["cfstRank","family","sourceCount","sources","origin","sourceStale","sourceReliability","historyMedianTotalMs","historyP95TotalMs","historyEWMA","historyConsecutiveFailures","historyLastSeen","historyLastSuccess","prefixHistory","coloHistory","previousWinner","candidateId","ip","protected","dnsAnchor","anchorDomain","anchorResolver"],forbiddenFields:["probes","probeSummary","eligible","lossRate","avgLatencyMs","downloadMBps","sent","received","targetProbe","currentRunMetrics"],rule:"Only pre-probe fields may reach the adaptive scheduler."}'
}

# Add the declared history/source names before the scheduler sees a candidate.
# Probe outcomes are deliberately not read here; the scheduler is pre-probe.
cfip_adaptive_enrich_preprobe() {
    local input="$1" output="$2" history='{}' prefix_history='{}' colo_history='{}' now
    [[ -s "$input" ]] || { printf '[]\n' | cfip_atomic_write "$output"; return 0; }
    declare -F cfip_rill_history_json >/dev/null 2>&1 && history="$(cfip_rill_history_json)"
    declare -F cfip_rill_prefix_history_json >/dev/null 2>&1 && prefix_history="$(cfip_rill_prefix_history_json)"
    declare -F cfip_rill_colo_history_json >/dev/null 2>&1 && colo_history="$(cfip_rill_colo_history_json)"
    now="$(date +%s)"
    jq --slurpfile _h <(printf '%s' "$history") --slurpfile _ph <(printf '%s' "$prefix_history") --slurpfile _ch <(printf '%s' "$colo_history") --argjson now "$now" '
      ($_h[0]) as $history | ($_ph[0]) as $prefixHistory | ($_ch[0]) as $coloHistory |
      map(. as $candidate |
        ($history[($candidate.ip|tostring)] // {}) as $h |
        ($prefixHistory[($candidate.prefixKey // "")] // {}) as $p |
        ($coloHistory.entries[(($candidate.colo // "")|tostring)] // {}) as $co |
        . + {
          historyMedianTotalMs:($h.medianTotalMs // null),
          historyP95TotalMs:($h.p95TotalMs // null),
          historyEWMA:($h.ewmaTotalMs // null),
          historyConsecutiveFailures:($h.consecutiveFailures // 0),
          historyLastSeen:($h.lastSeen // 0),
          historyLastSuccess:($h.lastSuccess // 0),
          prefixHistory:($p|if type=="object" and ((.samples//0)>0) then {samples:(.samples//0),successRate:(.successRate//0.5),p95TotalMs:(.p95TotalMs//null),lastSeen:(.lastSeen//0),consecutiveFailures:(.consecutiveFailures//0)} else null end),
          coloHistory:($co|if type=="object" and ((.samples//0)>0) then {samples:(.samples//0),successRate:(.successRate//0.5),lastSeen:(.lastSeen//0)} else null end),
          previousWinner:($h.lastSelected == true)
        })
    ' "$input" | cfip_atomic_write "$output"
}

cfip_adaptive_orders_json() {
    local input="$1"
    [[ -s "$input" ]] || return 1
    jq -cn --argjson scheduler "$CFIP_ADAPTIVE_SCHEDULER_VERSION" --argjson contract "$CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION" --argjson now "${CFIP_ADAPTIVE_NOW:-$(date +%s)}" --slurpfile source "$input" '
      ($source[0] | if type=="array" then . else [] end) as $candidates |
      ($candidates|map({candidateId:(.candidateId // (if .protected==true then ("protected:" + (.ip|tostring)) else ("cfst:" + (.ip|tostring)) end)),ip:(.ip|tostring),family:(.family // "unknown"),cfstRank:(.cfstRank // 999999),sourceCount:(.sourceCount // 0),sources:(.sources // []),origin:(.origin // "unknown"),sourceStale:(.sourceStale // false),sourceReliability:(.sourceReliability // 0.5),historyMedianTotalMs:(.historyMedianTotalMs // null),historyP95TotalMs:(.historyP95TotalMs // null),historyEWMA:(.historyEWMA // null),historyConsecutiveFailures:(.historyConsecutiveFailures // 0),historyLastSeen:(.historyLastSeen // 0),historyLastSuccess:(.historyLastSuccess // 0),prefixHistory:(.prefixHistory // null),coloHistory:(.coloHistory // null),previousWinner:(.previousWinner // false),protected:(.protected // false),dnsAnchor:(.dnsAnchor // false),anchorDomain:(.anchorDomain // null),anchorResolver:(.anchorResolver // null)})) as $raw |
      (reduce $raw[] as $candidate ([]; if any(.[]; .ip==$candidate.ip) then . else .+[$candidate] end)) as $c |
      ($c|sort_by(.cfstRank,.ip)) as $cfst |
      def fresh: type=="number" and .>0 and .<=$now and .>=($now-604800);
      def reliability: if (.lastSeen|fresh) then ((.successRate // 0.5)-0.5) else 0 end;
      ($c|map(
        ([.historyEWMA,.historyEWMA,.historyMedianTotalMs,.historyP95TotalMs]
          |map(select(type=="number" and .>0))|if length>0 then add/length else null end) as $ms |
        (if (.historyLastSuccess|fresh) then $ms else null end) as $recent |
        . + {hasRecentLatency:($recent!=null),adaptiveScore:(
          40/(1+(.cfstRank|tonumber)/4)
          + (if $recent then 60*(500/(500+$recent)-0.5) else 0 end)
          + 8*(.prefixHistory|reliability) + 4*(.coloHistory|reliability)
          + 8*(.sourceReliability|tonumber) + (if .sourceStale then 0 else 2 end)
          + (if .previousWinner then 5 else 0 end)
          - (if (.historyLastSeen|fresh) then 10*.historyConsecutiveFailures else 0 end)
        )})) as $scored |
      ($scored|sort_by(-.adaptiveScore,.cfstRank,.ip)) as $adaptive |
      {schemaVersion:1,schedulerVersion:$scheduler,featureContractVersion:$contract,candidateCount:($c|length),baselineOrder:($c|map(.ip)),cfstOrder:($cfst|map(.ip)),adaptiveOrder:($adaptive|map(.ip)),candidates:$c,scoredCandidates:$adaptive}'
}

cfip_adaptive_write_plan() {
    local input="$1" output="$2" orders candidates n ratio min max explore_ratio explore_count k planned_k selected remaining anchors anchor previous family ip
    local tail exploration ranked_fill seed hash rotation boundary run_sequence candidates_file orders_file selected_file remaining_file anchors_file exploration_file ranked_file
    local protected_count protected_ips max_allowed expanded=false
    orders="$(cfip_adaptive_orders_json "$input")" || return 1
    candidates="$(jq -c '.candidates' <<<"$orders")"; n="$(jq 'length' <<<"$candidates")"
    candidates_file="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-candidates.XXXXXX")" || return 1
    printf '%s\n' "$candidates" >"$candidates_file"
    ratio="${CFIP_ADAPTIVE_TARGET_RATIO_PERCENT:-25}"; min="${CFIP_ADAPTIVE_MIN_PROBE_COUNT:-8}"; max="${CFIP_ADAPTIVE_MAX_PROBE_COUNT:-60}"; explore_ratio="${CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT:-10}"
    [[ "$ratio" =~ ^[0-9]+$ ]] || ratio=25; [[ "$min" =~ ^[1-9][0-9]*$ ]] || min=8; [[ "$max" =~ ^[1-9][0-9]*$ ]] || max=60; [[ "$explore_ratio" =~ ^[0-9]+$ ]] || explore_ratio=10
    k="$(jq -nr --argjson n "$n" --argjson ratio "$ratio" --argjson min "$min" --argjson max "$max" --argjson required "${CFIP_IP_COUNT:-1}" '([$required,(($n*$ratio+99)/100|floor),$min]|max) as $v|[$v,$n,$max]|min')"
    ((k < ${CFIP_IP_COUNT:-1})) && k="${CFIP_IP_COUNT:-1}"; ((k > n)) && k="$n"
    # Widen small cold pools while retaining at least 20% potential savings.
    if ((n > k && n <= 32 && k >= 8)) && jq -e '([.scoredCandidates[]|select(.hasRecentLatency)]|length)*2 < .candidateCount' <<<"$orders" >/dev/null; then
        local wider=$((n*4/5))
        ((wider > max)) && wider="$max"
        ((wider > k)) && k="$wider"
    fi
    planned_k="$k"
    protected_ips="$(jq -c '[.candidates[]|select(.protected==true)|.ip]' <<<"$orders")"
    protected_count="$(jq 'length' <<<"$protected_ips")"
    max_allowed="$max"; ((max_allowed > n)) && max_allowed="$n"
    if (( protected_count > max_allowed )); then
        # Never silently truncate protected candidates. Record every protected
        # item that cannot fit even after expanding k to the hard cap.
        jq -cn --slurpfile o <(printf '%s\n' "$orders") --argjson plannedK "$planned_k" --argjson max "$max" --argjson cap "$max_allowed" --argjson p "$protected_ips" '
          {schemaVersion:1,success:false,error:"protected_candidates_unplaced",
           plannedK:$plannedK,requestedK:$plannedK,maxProbeCount:$max,effectiveMax:$cap,
           protectedCount:($p|length),protectedUnplaced:($p[$cap:]),
           selectedIps:[],candidateCount:$o[0].candidateCount}' | cfip_atomic_write "$output"
        rm -f "$candidates_file"
        return 1
    fi
    if (( protected_count > k )); then
        k="$protected_count"
        expanded=true
    fi
    if [[ "$expanded" == true ]]; then
        anchors="$(jq -cn --argjson p "$protected_ips" '$p')"
    else
        anchors='[]'
    fi
    previous="$(jq -r 'first(.scoredCandidates[]|select(.previousWinner==true)|.ip) // empty' <<<"$orders")"
    [[ -n "$previous" ]] && anchors="$(jq -cn --argjson a "$anchors" --arg ip "$previous" 'reduce ($a+[$ip])[] as $v ([];if index($v) then . else .+[$v] end)')"
    if [[ "${CFIP_IP_TYPE:-ipv4}" == both ]]; then
        for family in ipv4 ipv6; do
            ip="$(jq -r --arg family "$family" 'first(.scoredCandidates[]|select(.family==$family)|.ip) // empty' <<<"$orders")"
            [[ -n "$ip" ]] && anchors="$(jq -cn --argjson a "$anchors" --arg ip "$ip" 'reduce ($a+[$ip])[] as $v ([];if index($v) then . else .+[$v] end)')"
        done
    fi
    while IFS= read -r source; do
        [[ -n "$source" ]] || continue
        ip="$(jq -r --arg source "$source" 'first(.scoredCandidates[]|select((.sources|index($source))!=null)|.ip) // empty' <<<"$orders")"
        [[ -n "$ip" ]] && anchors="$(jq -cn --argjson a "$anchors" --arg ip "$ip" 'reduce ($a+[$ip])[] as $v ([];if index($v) then . else .+[$v] end)')"
    done < <(jq -r '.scoredCandidates[].sources[]?' <<<"$orders" | sort -u)
    # History objects are statistics, not distinct network identities.
    anchor="$(jq -r '.baselineOrder[0] // empty' <<<"$orders")"
    [[ -n "$anchor" ]] && anchors="$(jq -cn --argjson a "$anchors" --arg ip "$anchor" 'reduce ($a+[$ip])[] as $v ([];if index($v) then . else .+[$v] end)')"
    # Protected candidates always lead mandatory anchors, so even if other
    # legacy anchors exceed k the protected set is never sliced away.
    if (( protected_count > 0 )); then
        anchors="$(jq -cn --argjson p "$protected_ips" --argjson a "$anchors" 'reduce ($p+$a)[] as $v ([];if index($v) then . else .+[$v] end)')"
    fi
    run_sequence="${CFIP_ADAPTIVE_RUN_SEQUENCE:-0}"; [[ "$run_sequence" =~ ^[0-9]+$ ]] || run_sequence=0
    seed="${CFIP_ADAPTIVE_CONTEXT_FINGERPRINT:-none}:$run_sequence"
    hash="$(printf '%s' "$seed" | sha256sum | cut -c1-16)"
    rotation=$((16#${hash:0:8}))
    boundary=$((16#${hash:8:8} % 2))
    explore_count=$(((k*explore_ratio+99)/100))
    local free_slots=$((k-$(jq length <<<"$anchors")))
    ((explore_count > free_slots)) && explore_count="$free_slots"
    ((explore_count < 0 || k == n)) && explore_count=0
    tail="$(jq -c '.adaptiveOrder|reverse' <<<"$orders")"
    # Use a separate hash word for close calls. Run parity aliases periodic audits.
    exploration="$(jq -cn --argjson tail "$tail" --argjson anchors "$anchors" --argjson e "$explore_count" --argjson offset "$rotation" --argjson k "$k" --argjson boundary "$boundary" --argjson scored "$(jq -c ' .scoredCandidates|map({key:.ip,value:.adaptiveScore})|from_entries' <<<"$orders")" '
      [$tail[] as $ip | select(($anchors|index($ip)) == null) | $ip] as $free |
      ($free[0:([0,($tail|length)-$k+$e]|max)]) as $pool |
      (if $e==1 and $boundary==1 and ($free|length)>($pool|length) and ($pool|length)>0
           and ($scored[$free[$pool|length]] - $scored[$pool[-1]]) <= 1
       then ($pool|length)-1 else $offset end) as $offset |
      if ($pool|length)==0 or $e==0 then [] else [range(0; ([$e,($pool|length)]|min)) as $i | $pool[(($offset+$i)%($pool|length))]] end')"
    # Ordinary candidates are filled in bounded strata (CFST source, Rill /
    # exploration, other origins) round-robin so one source cannot occupy all
    # remaining slots; adaptive order is retained inside each stratum.
    ranked_fill="$(jq -cn --argjson order "$(jq -c '.adaptiveOrder' <<<"$orders")" --slurpfile c "$candidates_file" --argjson anchors "$anchors" --argjson exploration "$exploration" '
      ($c[0] | map({key:.ip, value:.}) | from_entries) as $byip |
      def stratum:
        . as $c |
        if ([ $c.sources[]? | tostring | ascii_downcase
              | select(contains("rill") or contains("recommend") or contains("explor")) ] | length > 0) then "rill"
        else (($c.sources[0] // $c.origin // "cfst") | tostring | ascii_downcase) end;
      ([$order[] as $ip | select(($anchors|index($ip)) == null and ($exploration|index($ip)) == null) | $byip[$ip]]
       | map(select(. != null)) | group_by(stratum)) as $groups |
      ([ $groups[] | length ] | max // 0) as $maxlen |
      [range(0; $maxlen) as $i | $groups[] | .[$i] | select(. != null) | .ip]')"
    selected="$(jq -cn --argjson a "$anchors" --argjson e "$exploration" --argjson r "$ranked_fill" --argjson k "$k" --argjson prot "$protected_ips" 'reduce ($prot+$a+$e+$r)[] as $ip ([];if index($ip) then . else .+[$ip] end)|.[0:$k]')"
    remaining="$(jq -cn --slurpfile c "$candidates_file" --argjson selected "$selected" '$c[0]|map(select((.ip as $ip|$selected|index($ip))==null))')" || { rm -f "$candidates_file"; return 1; }
    orders_file="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-orders.XXXXXX")" || { rm -f "$candidates_file"; return 1; }
    selected_file="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-selected.XXXXXX")" || { rm -f "$candidates_file" "$orders_file"; return 1; }
    remaining_file="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-remaining.XXXXXX")" || { rm -f "$candidates_file" "$orders_file" "$selected_file"; return 1; }
    anchors_file="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-anchors.XXXXXX")" || { rm -f "$candidates_file" "$orders_file" "$selected_file" "$remaining_file"; return 1; }
    exploration_file="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-exploration.XXXXXX")" || { rm -f "$candidates_file" "$orders_file" "$selected_file" "$remaining_file" "$anchors_file"; return 1; }
    ranked_file="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-ranked.XXXXXX")" || { rm -f "$candidates_file" "$orders_file" "$selected_file" "$remaining_file" "$anchors_file" "$exploration_file"; return 1; }
    printf '%s\n' "$orders" >"$orders_file"; printf '%s\n' "$selected" >"$selected_file"; printf '%s\n' "$remaining" >"$remaining_file"; printf '%s\n' "$anchors" >"$anchors_file"; printf '%s\n' "$exploration" >"$exploration_file"; printf '%s\n' "$ranked_fill" >"$ranked_file"
    jq -cn --slurpfile orders "$orders_file" --slurpfile selected "$selected_file" --slurpfile remaining "$remaining_file" --slurpfile anchors "$anchors_file" --slurpfile exploration "$exploration_file" --slurpfile ranked "$ranked_file" --argjson k "$k" --argjson plannedK "$planned_k" --argjson prot "$protected_ips" --argjson expanded "$expanded" --argjson offset "$rotation" --argjson run "$run_sequence" --arg mode "${CFIP_ADAPTIVE_EFFECTIVE_MODE:-shadow}" --argjson ratio "$ratio" --argjson min "$min" --argjson max "$max" \
      '$orders[0]+{success:true,selectedK:$k,plannedK:$plannedK,selectedIps:$selected[0],remainingCandidates:$remaining[0],mandatoryAnchorIps:$anchors[0],protectedIps:$prot,protectedCount:($prot|length),protectedExpanded:$expanded,protectedUnplaced:[],explorationIps:$exploration[0],rankedFillIps:$ranked[0],explorationOffset:$offset,runSequence:$run,effectiveMode:$mode,targetRatioPercent:$ratio,minProbeCount:$min,maxProbeCount:$max,mandatoryAnchors:$anchors[0]}' | cfip_atomic_write "$output"
    rm -f "$candidates_file" "$orders_file" "$selected_file" "$remaining_file" "$anchors_file" "$exploration_file" "$ranked_file"
}

# Read the same bounded, fresh sample for qualification, execution and status.
cfip_adaptive_window() {
    jq -c --arg ctx "$1" --argjson now "${CFIP_ADAPTIVE_NOW:-$(date +%s)}" \
      --argjson age "${CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS:-604800}" \
      --argjson window "${CFIP_ADAPTIVE_EVIDENCE_WINDOW:-100}" \
      --argjson scheduler "$CFIP_ADAPTIVE_SCHEDULER_VERSION" --argjson contract "$CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION" '
      map(select(type=="object" and ($ctx|explode|any(.>32))
        and (.runId|type)=="string" and (.runId|explode|any(.>32)) and .fullAudit==true and .auditComplete==true and .auditCensored==false
        and .contextFingerprint==$ctx and .schedulerVersion==$scheduler and .featureContractVersion==$contract
        and (.at|type)=="number" and .at>0 and .at<=$now and .at>=($now-$age)
        and ([.winnerRecall,.topNRecall,.severeMiss,.eligibleInsufficiencyRate,.probeSavings]
             |all(type=="number" and .>=0 and .<=1))))
      | unique_by(.runId) | sort_by(.at) | .[-$window:]'
}

cfip_adaptive_assessment() {
    jq -c --argjson min "${CFIP_ADAPTIVE_MIN_EVIDENCE:-50}" '
      def mean: add/length;
      length as $n |
      (if $n==0 then "insufficient_evidence"
       elif $n>=$min and (map(.winnerRecall)|mean)>=0.98 and (map(.topNRecall)|mean)>=0.95
         and (map(.severeMiss)|mean)<=0.01 and (map(.eligibleInsufficiencyRate)|mean)<=0.01
         and (map(.probeSavings)|mean)>=0.20 then "thresholds_met"
       elif (map(.severeMiss)|mean)>0.05 or (map(.winnerRecall)|mean)<0.90 then "negative_evidence"
       else "insufficient_evidence" end) as $reason |
      {qualificationState:(if $reason=="thresholds_met" then "qualified" else "insufficient" end),
       qualificationReason:$reason,evidenceCount:$n,freshAt:(.[-1].at // null)}'
}

cfip_adaptive_qualification_is_usable() {
    local state fresh now max context
    state="$(cfip_adaptive_state_json)"
    [[ "$(jq -r '.qualificationState // "insufficient"' <<<"$state")" == qualified ]] || return 1
    fresh="$(jq -r '.freshAt // 0' <<<"$state")"; now="${CFIP_ADAPTIVE_NOW:-$(date +%s)}"; max="${CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS:-604800}"
    [[ "$fresh" =~ ^[0-9]+$ && "$max" =~ ^[1-9][0-9]*$ ]] || return 1; ((fresh <= now && now-fresh <= max)) || return 1
    context="${CFIP_ADAPTIVE_CONTEXT_FINGERPRINT:-}"
    [[ -n "$context" && "$context" == "$(jq -r '.contextFingerprint // ""' <<<"$state")" ]] || return 1
    [[ "$(jq -r '.schedulerVersion // 0' <<<"$state")" == "$CFIP_ADAPTIVE_SCHEDULER_VERSION" && "$(jq -r '.featureContractVersion // 0' <<<"$state")" == "$CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION" ]] || return 1
    cfip_adaptive_evidence_json | cfip_adaptive_window "$context" | cfip_adaptive_assessment |
        jq -e '.qualificationState=="qualified"' >/dev/null
}

cfip_adaptive_effective_mode() {
    [[ "${CFIP_ADAPTIVE_MEASUREMENT_ENABLED:-false}" == true && "${CFIP_ADAPTIVE_MEASUREMENT_MODE:-off}" != off ]] || { printf off; return; }
    if [[ "$CFIP_ADAPTIVE_MEASUREMENT_MODE" == guarded ]]; then
        if cfip_adaptive_qualification_is_usable; then printf guarded; return; fi
        local state fresh now max
        state="$(cfip_adaptive_state_json)"; fresh="$(jq -r '.freshAt // 0' <<<"$state")"; now="${CFIP_ADAPTIVE_NOW:-$(date +%s)}"; max="${CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS:-604800}"
        if [[ "$(jq -r '.qualificationState // ""' <<<"$state")" == qualified && "$fresh" =~ ^[0-9]+$ && "$max" =~ ^[1-9][0-9]*$ ]] && ((now-fresh > max)); then
            [[ "${CFIP_ADAPTIVE_READONLY:-false}" == true ]] || \
                jq --argjson now "$now" '.+{qualificationState:"stale",qualificationReason:"evidence_stale",lastFallbackReason:"evidence_stale",updatedAt:$now}' <<<"$state" | cfip_atomic_write "$CFIP_ADAPTIVE_STATE_FILE" object
        fi
    fi
    printf shadow
}

# The plan contains only pre-probe features. Join its IPs back to the
# authoritative input so CFST loss, throughput and provenance survive.
cfip_adaptive_probe_rows() {
    jq -ce --slurpfile plan "$2" '
      $plan[0].selectedIps as $ips |
      reduce .[] as $row ({selected:[],remaining:[],seen:{}};
        if .seen[$row.ip] then . else
          .seen[$row.ip]=true |
          if ($ips|index($row.ip))!=null then .selected+=[$row] else .remaining+=[$row] end
        end) |
      select((.selected|length)==($ips|length) and (.selected|length)>0) |
      del(.seen)' "$1"
}

cfip_adaptive_prepare_probe_input() {
    local input="$1" output="$2" plan="$3" enriched merged effective protected="${CFIP_PROTECTED_CANDIDATES_JSON:-[]}"
    effective="$(cfip_adaptive_effective_mode)"; CFIP_ADAPTIVE_EFFECTIVE_MODE="$effective"
    [[ "$protected" =~ ^\[.*\]$ ]] || protected='[]'
    merged="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-merged.XXXXXX")" || return 1
    enriched="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-merged.XXXXXX")" || { rm -f "$merged"; return 1; }
    if jq -e 'length > 0' <<<"$protected" >/dev/null 2>&1; then
        if ! jq -cn --slurpfile cur "$input" --argjson prot "$protected" '
          (($cur[0] // []) | if type=="array" then . else [] end) as $base |
          ($base + [ $prot[] | {
              ip:.ip, family:(.family // (if (.ip|contains(":")) then "ipv6" else "ipv4" end)),
              cfstRank:999999, sourceCount:0, sources:[(.origin // "protected")],
              origin:(.origin // "protected"), sourceStale:false, sourceReliability:0.5,
              protected:true, dnsAnchor:(.dnsAnchor // (.origin=="dns-anchor")),
              anchorDomain:(.anchorDomain // null), anchorResolver:(.anchorResolver // null)
            } ])
          | reduce .[] as $c ([]; if any(.[]; .ip==$c.ip) then
              map(if .ip==$c.ip then . + (if $c.protected==true then {protected:true,
                  dnsAnchor:(.dnsAnchor==true or $c.dnsAnchor==true),
                  anchorDomain:(.anchorDomain // $c.anchorDomain),
                  anchorResolver:(.anchorResolver // $c.anchorResolver)} else {} end) else . end)
            else .+[$c] end)
          | sort_by((if .protected==true then 0 else 1 end), .cfstRank, .ip)' >"$merged" 2>/dev/null; then
            rm -f "$merged" "$enriched"; return 1
        fi
    elif ! cp "$input" "$merged"; then
        rm -f "$merged" "$enriched"; return 1
    fi
    if ! cfip_adaptive_enrich_preprobe "$merged" "$enriched"; then rm -f "$merged" "$enriched"; return 1; fi
    if ! cfip_adaptive_write_plan "$enriched" "$plan"; then rm -f "$merged" "$enriched"; return 1; fi
    rm -f "$enriched"
    if [[ "$effective" != guarded ]]; then cfip_atomic_write "$output" array <"$merged"; local rc=$?; rm -f "$merged"; return "$rc"; fi
    local rows
    rows="$(cfip_adaptive_probe_rows "$merged" "$plan")" || { rm -f "$merged"; return 1; }
    jq -c '.selected' <<<"$rows" | cfip_atomic_write "$output"
    rm -f "$merged"
}

cfip_adaptive_note_run() {
    local state count due now context last_context
    state="$(cfip_adaptive_state_json)"; count="$(jq -r '.runCount // 0' <<<"$state")"; now="${CFIP_ADAPTIVE_NOW:-$(date +%s)}"; context="${CFIP_ADAPTIVE_CONTEXT_FINGERPRINT:-}"; last_context="$(jq -r '.lastContextFingerprint // empty' <<<"$state")"
    [[ -n "${context//[[:space:]]/}" ]] || return 1
    if [[ "$last_context" != "$context" ]]; then count=0; state="$(cfip_adaptive_default_state_json)"; fi
    [[ "$count" =~ ^[0-9]+$ ]] || count=0
    due=false; [[ "$(cfip_adaptive_next_audit "$count")" == 1 ]] && due=true
    count=$((count+1)); CFIP_ADAPTIVE_RUN_SEQUENCE="$count"
    jq --argjson count "$count" --argjson now "$now" --argjson due "$due" --arg run "${CFIP_RUN_ID:-}" --arg context "$context" '.+{runCount:$count,lastRunId:$run,lastAuditDue:$due,lastContextFingerprint:$context,updatedAt:$now}' <<<"$state" | cfip_atomic_write "$CFIP_ADAPTIVE_STATE_FILE" object
    [[ "$due" == true ]]
}

cfip_adaptive_unique_json() {
    jq 'reduce .[] as $candidate ([]; if any(.[]; .ip == $candidate.ip) then . else .+[$candidate] end)'
}

cfip_adaptive_make_audit_record() {
    local plan="$1" native="$2" full="$3" output="$4" probe_rc="${5:-0}"
    local candidate_count actual_count unique_count winner topn planned candidate_ips probed_ips production_probed production_selected k inside top_inside quality severe insuff savings subset_safe_count k25 k40 k60 audit_complete audit_censored censor_reason full_json native_json metrics='{}'
    [[ -s "$plan" ]] || return 1
    full_json='[]'; if [[ -s "$full" ]] && jq -e 'type=="array"' "$full" >/dev/null 2>&1; then full_json="$(<"$full")"; else probe_rc=1; fi
    native_json='[]'; if [[ -s "$native" ]] && jq -e 'type=="array"' "$native" >/dev/null 2>&1; then native_json="$(<"$native")"; fi
    candidate_count="$(jq -r '.candidateCount // 0' "$plan")"; actual_count="$(jq 'length' <<<"$full_json")"; unique_count="$(cfip_adaptive_unique_json <<<"$full_json" | jq 'length')"
    candidate_ips="$(jq -c '(.candidates // [])|map(.ip)|unique|sort' "$plan")"; probed_ips="$(jq -c 'map(.ip)|unique|sort' <<<"$full_json")"
    winner="$(jq -r '.[0].ip // empty' <<<"$native_json" 2>/dev/null || true)"; topn="$(jq -c --argjson n "${CFIP_IP_COUNT:-3}" '.[0:$n]|map(.ip)' <<<"$native_json" 2>/dev/null || printf '[]')"
    planned="$(jq -c '.selectedIps // []' "$plan")"; k="$(jq -r '.selectedK // 0' "$plan")"
    audit_complete=false; censor_reason=""
    [[ "$probe_rc" == 0 ]] || censor_reason="probe_infrastructure"
    [[ "$candidate_count" =~ ^[1-9][0-9]*$ && "$actual_count" == "$candidate_count" && "$unique_count" == "$candidate_count" && "$candidate_ips" == "$probed_ips" ]] || censor_reason="${censor_reason:-missing_or_duplicate_candidate_result}"
    if [[ -z "$censor_reason" ]] && ! jq -e --arg generic "$([[ "${CFIP_VALIDATION_MODE:-legacy}" == generic ]] && printf true || printf false)" 'all(.[]; (.ip|type)=="string" and (.probes|type)=="array" and (.probeSummary|type)=="object" and (($generic=="true") or (.probeSummary.probeCount == (.probes|length))) and all(.probes[]; (.errorClass // "") != "measurement_budget" and (.errorClass // "") != "probe_infrastructure" and (.errorClass // "") != "partial_batch"))' <<<"$full_json" >/dev/null 2>&1; then censor_reason="incomplete_probe_result"; fi
    [[ -z "$censor_reason" ]] && audit_complete=true; audit_censored=true; [[ "$audit_complete" == true ]] && audit_censored=false
    production_probed="$(jq -c 'map(.ip)' <<<"$full_json" 2>/dev/null || printf '[]')"
    production_selected="$(jq -c --argjson n "${CFIP_IP_COUNT:-3}" '.[0:$n]|map(.ip)' <<<"$native_json" 2>/dev/null || printf '[]')"
    [[ -s "${CFIP_PROBE_METRICS_FILE:-}" ]] && metrics="$(jq -c 'if type=="object" then . else {} end' "$CFIP_PROBE_METRICS_FILE" 2>/dev/null || printf '{}')"
    inside=false; [[ -n "$winner" ]] && jq -e --arg winner "$winner" '.[]|select(.==$winner)' <<<"$planned" >/dev/null 2>&1 && inside=true
    top_inside="$(jq -nr --argjson top "$topn" --argjson selected "$planned" 'if ($top|length)==0 then 0 else ([$top[] as $ip|select($selected|index($ip))]|length)/($top|length) end')"
    subset_safe_count="$(jq -nr --slurpfile full <(printf '%s\n' "$full_json") --argjson planned "$planned" '[ $full[0][] | select(.ip as $ip | ($planned|index($ip))) | select(.eligible==true and ((.probeSummary.totalMs // 1e18)<=5000) and ((.probeSummary.ttfbMs // 1e18)<=3000) and ((.probeSummary.lossRate // .lossRate // 1)<=0.25)) ] | unique_by(.ip) | length')"
    insuff=1; ((subset_safe_count >= ${CFIP_IP_COUNT:-1})) && insuff=0
    k25="$(jq -nr --argjson order "$(jq -c '.adaptiveOrder' "$plan")" --arg winner "$winner" --argjson top "$topn" --argjson n "$candidate_count" 'def metric($pct): (((($n*$pct+99)/100)|floor) as $raw|if $raw<1 then 1 else $raw end) as $k|($order[0:$k]) as $p|{selectedK:$k,winnerRecall:(if ($p|index($winner)) then 1 else 0 end),topNRecall:(if ($top|length)==0 then 0 else ([$top[] as $ip|select($p|index($ip))]|length)/($top|length) end)}; metric(25)')"
    k40="$(jq -nr --argjson order "$(jq -c '.adaptiveOrder' "$plan")" --arg winner "$winner" --argjson top "$topn" --argjson n "$candidate_count" 'def metric($pct): (((($n*$pct+99)/100)|floor) as $raw|if $raw<1 then 1 else $raw end) as $k|($order[0:$k]) as $p|{selectedK:$k,winnerRecall:(if ($p|index($winner)) then 1 else 0 end),topNRecall:(if ($top|length)==0 then 0 else ([$top[] as $ip|select($p|index($ip))]|length)/($top|length) end)}; metric(40)')"
    k60="$(jq -nr --argjson order "$(jq -c '.adaptiveOrder' "$plan")" --arg winner "$winner" --argjson top "$topn" --argjson n "$candidate_count" 'def metric($pct): (((($n*$pct+99)/100)|floor) as $raw|if $raw<1 then 1 else $raw end) as $k|($order[0:$k]) as $p|{selectedK:$k,winnerRecall:(if ($p|index($winner)) then 1 else 0 end),topNRecall:(if ($top|length)==0 then 0 else ([$top[] as $ip|select($p|index($ip))]|length)/($top|length) end)}; metric(60)')"
    quality=0; severe=0
    if [[ "$inside" != true ]]; then
        # Compare the first retained native choice with the full winner.
        local comparison
        comparison="$(jq -r --slurpfile ranked <(printf '%s\n' "$native_json") --argjson chosen "$planned" '
          (map(select(.eligible==true)) | INDEX(.ip)) as $byIp |
          ($ranked[0][0].ip // "") as $best |
          (first($ranked[0][].ip | select(. as $ip | $chosen|index($ip))) // "") as $alt |
          $byIp[$best].probeSummary.totalMs as $a | $byIp[$alt].probeSummary.totalMs as $b |
          if ([$a,$b]|all(type=="number" and .>0)) then
            ([0,($b-$a)]|max) as $delta |
            [$delta, (if $delta>=50 and $delta>=0.2*$a then 1 else 0 end)] | @tsv
          else "null 1" end' <<<"$full_json")" || return 1
        read -r quality severe <<<"$comparison"
    fi
    savings=0; ((candidate_count > 0)) && savings="$(jq -nr --argjson n "$candidate_count" --argjson k "$k" '1-($k/$n)')"
    jq -cn --arg runId "${CFIP_RUN_ID:-}" --arg fp "${CFIP_ADAPTIVE_CONTEXT_FINGERPRINT:-}" --argjson at "${CFIP_ADAPTIVE_NOW:-0}" --argjson count "$candidate_count" --argjson actual "$actual_count" --argjson baseline "$(jq -c '.baselineOrder' "$plan")" --argjson cfst "$(jq -c '.cfstOrder' "$plan")" --argjson adaptive "$(jq -c '.adaptiveOrder' "$plan")" --argjson planned "$planned" --argjson probed "$production_probed" --argjson production "$production_selected" --argjson metrics "$metrics" --arg winner "$winner" --argjson topn "$topn" --argjson k "$k" --argjson inside "$inside" --argjson topInside "$top_inside" --argjson quality "$quality" --argjson severe "$severe" --argjson insuff "$insuff" --argjson subsetSafe "$subset_safe_count" --argjson savings "$savings" --argjson complete "$audit_complete" --argjson censored "$audit_censored" --arg censor "$censor_reason" --argjson scheduler "$CFIP_ADAPTIVE_SCHEDULER_VERSION" --argjson contract "$CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION" --argjson k25 "$k25" --argjson k40 "$k40" --argjson k60 "$k60" \
      '{schemaVersion:1,fullAudit:true,auditRun:true,auditComplete:$complete,auditCensored:$censored,censorReason:(if $censor=="" then null else $censor end),runId:$runId,at:$at,contextFingerprint:$fp,candidateCount:$count,actualProbeCount:$actual,uniqueProbeCount:($probed|length),baselineOrder:$baseline,cfstOrder:$cfst,adaptiveOrder:$adaptive,adaptivePlannedCandidates:$planned,productionProbedCandidates:$probed,nativeSelectedCandidates:$production,productionSelectedCandidates:[],finalSelectedCandidates:[],appliedCandidates:[],transactionApplied:false,candidateDecisionMode:null,candidateAuthority:null,fullNativeWinner:(if $winner=="" then null else $winner end),fullNativeTopN:$topn,selectedK:$k,plannedK:$k,adaptivePlannedCandidateRecall:(if $inside then 1 else 0 end),bestCandidateWithinK:$inside,winnerRecall:(if $inside then 1 else 0 end),topNRecall:$topInside,appliedCandidateRecall:null,qualityDeltaUnit:"ms",qualityDeltaToFullWinner:$quality,severeMiss:$severe,subsetSafeCount:$subsetSafe,eligibleInsufficiency:($insuff==1),eligibleInsufficiencyRate:$insuff,probeSavings:$savings,measurementDurationMs:($metrics.measurementDurationMs//null),schedulerDurationMs:($metrics.schedulerDurationMs//null),probeDurationMs:($metrics.probeDurationMs//null),fullCandidateCount:($metrics.fullCandidateCount//$count),actualUniqueProbeCount:($metrics.actualUniqueProbeCount//($probed|length)),expansionCount:($metrics.expansionCount//0),fallbackUsed:($metrics.fallbackUsed//false),effectiveAdaptiveMode:($metrics.effectiveAdaptiveMode//null),K25:$k25,K40:$k40,K60:$k60,schedulerVersion:$scheduler,featureContractVersion:$contract}' | cfip_atomic_write "$output"
}

cfip_adaptive_safe_count() {
    cfip_adaptive_unique_json | jq '[.[]|select(.eligible==true and ((.probeSummary.totalMs // 1e18)<=5000) and ((.probeSummary.ttfbMs // 1e18)<=3000) and ((.probeSummary.lossRate // .lossRate // 1)<=0.25))]|length'
}

cfip_adaptive_update_runtime() {
    local reason="$1" selected="$2" expansion="$3" state
    state="$(cfip_adaptive_state_json)"
    jq --arg reason "$reason" --argjson selected "$selected" --argjson expansion "$expansion" '.+{lastFallbackReason:(if $reason=="" then null else $reason end),selectedK:$selected,lastExpansionCount:$expansion,updatedAt:(now|floor)}' <<<"$state" | cfip_atomic_write "$CFIP_ADAPTIVE_STATE_FILE" object
}

cfip_adaptive_record_run_metrics() {
    local plan="$1" probed="$2" output="${3:-${CFIP_PROBE_METRICS_FILE:-}}" current='{}' actual=0 full=0 planned=0 expansion=0 fallback=false
    [[ -n "$output" ]] || return 0
    [[ -s "$output" ]] && current="$(jq -c 'if type=="object" then . else {} end' "$output" 2>/dev/null || printf '{}')"
    [[ -s "$probed" ]] && actual="$(jq 'map(.ip)|unique|length' "$probed" 2>/dev/null || printf 0)"
    [[ -s "${CFIP_INPUT_POOL_FILE:-}" ]] && full="$(jq 'length' "$CFIP_INPUT_POOL_FILE" 2>/dev/null || printf 0)"
    [[ -s "$plan" ]] && planned="$(jq '.selectedK // 0' "$plan" 2>/dev/null || printf 0)"
    expansion="$(jq -r '.expansionCount // 0' <<<"$current" 2>/dev/null || printf 0)"
    fallback="$(jq -r '.adaptiveFallback // false' <<<"$current" 2>/dev/null || printf false)"
    jq -cn --argjson current "$current" --argjson actual "$actual" --argjson full "$full" --argjson planned "$planned" --argjson expansion "$expansion" --argjson fallback "$fallback" --arg mode "${CFIP_ADAPTIVE_EFFECTIVE_MODE:-off}" --arg candidate "${CFIP_RILL_MODE:-off}" --argjson audit "${CFIP_ADAPTIVE_AUDIT_DUE:-false}" --argjson measurement "${CFIP_MEASUREMENT_DURATION_MS:-0}" --argjson scheduler "${CFIP_ADAPTIVE_SCHEDULER_DURATION_MS:-0}" --argjson probe "${CFIP_ADAPTIVE_PROBE_DURATION_MS:-0}" \
      '$current + {schemaVersion:1,measurementDurationMs:$measurement,schedulerDurationMs:$scheduler,probeDurationMs:$probe,fullCandidateCount:$full,plannedK:$planned,actualUniqueProbeCount:$actual,expansionCount:$expansion,fallbackUsed:$fallback,auditRun:$audit,effectiveAdaptiveMode:$mode,effectiveCandidateMode:$candidate}' | cfip_atomic_write "$output"
}

cfip_adaptive_patch_final_selection() {
    local audit="$1" selected="$2" decision="$3" applied="${4:-false}" selected_json='[]' mode='native' authority='native'
    [[ -s "$audit" && -s "$selected" ]] || return 1
    selected_json="$(jq -c 'if type=="array" then . else [] end' "$selected" 2>/dev/null || printf '[]')"
    if [[ -s "$decision" ]]; then
        mode="$(jq -r '.effectiveMode // "native"' "$decision" 2>/dev/null || printf native)"
        [[ "$mode" == assisted ]] && authority=rill
    fi
    jq -cn --slurpfile a "$audit" --argjson selected "$selected_json" --argjson applied "$applied" --arg mode "$mode" --arg authority "$authority" \
      '($a[0] + {productionSelectedCandidates:($selected|map(.ip)),finalSelectedCandidates:($selected|map(.ip)),appliedCandidates:(if $applied then ($selected|map(.ip)) else [] end),transactionApplied:$applied,candidateDecisionMode:$mode,candidateAuthority:$authority,appliedCandidateRecall:(if (($a[0].fullNativeWinner // null) != null and (($selected|map(.ip))|index($a[0].fullNativeWinner))) then 1 else 0 end)})' | cfip_atomic_write "$audit"
}

cfip_adaptive_probe() {
    local input="$1" output="$2" domains="$3" timeout="$4" required="$5" batch_size="$6" max_count="$7" plan="$8" metrics="$9" effective="${10}"
    local selected remaining batch result merged probed='[]' selected_count=0 take fallback=false expansion_count=0
    if [[ "$effective" != guarded ]]; then
        cfip_probe_candidates_batched "$input" "$output" "$domains" "$timeout" "$required" "$batch_size" "${CFIP_MAX_PROBE_COUNT:-$max_count}"
        return $?
    fi
    local rows
    if [[ -s "$plan" ]] && rows="$(cfip_adaptive_probe_rows "$input" "$plan")"; then
        selected="$(jq -c '.selected' <<<"$rows")"
        remaining="$(jq -c '.remaining' <<<"$rows")"
        result="$(mktemp /tmp/cfip-adaptive-probed.XXXXXX)" || return 1
        printf '%s\n' "$selected" | cfip_probe_candidates - "$result" "$domains" "$timeout" 2>/dev/null || fallback=true
        [[ "$fallback" == true ]] || probed="$(cfip_adaptive_unique_json <"$result")"
        rm -f "$result"; selected_count="$(jq 'length' <<<"$probed")"
        while [[ "$fallback" == false ]] && (( $(printf '%s\n' "$probed" | cfip_adaptive_safe_count) < required )) && ((selected_count < max_count)); do
            [[ "$(jq 'length' <<<"$remaining")" -gt 0 ]] || break
            take="$batch_size"; ((selected_count+take > max_count)) && take=$((max_count-selected_count)); ((take > 0)) || break
            batch="$(jq --argjson n "$take" '.[0:$n]' <<<"$remaining")"; remaining="$(jq --argjson n "$take" '.[ $n: ]' <<<"$remaining")"
            result="$(mktemp /tmp/cfip-adaptive-expand.XXXXXX)" || { fallback=true; break; }
            printf '%s\n' "$batch" | cfip_probe_candidates - "$result" "$domains" "$timeout" 2>/dev/null || fallback=true
            if [[ "$fallback" == false ]]; then
                if merged="$(jq -e --slurpfile b "$result" '.+$b[0]' <<<"$probed")"; then
                    probed="$(cfip_adaptive_unique_json <<<"$merged")" || fallback=true
                else
                    fallback=true
                fi
            fi
            rm -f "$result"; selected_count="$(jq 'length' <<<"$probed")"; expansion_count=$((expansion_count+1))
        done
        (( $(printf '%s\n' "$probed" | cfip_adaptive_safe_count) >= required )) || fallback=true
    else
        fallback=true
    fi
    if [[ "$fallback" == true ]]; then
        cfip_probe_candidates_batched "$input" "$output" "$domains" "$timeout" "$required" "$batch_size" "$max_count" || return $?
        cfip_adaptive_update_runtime "unqualified_or_probe_error" 0 "$expansion_count"
        [[ -n "$metrics" ]] && jq -cn --argjson expansion "$expansion_count" '{adaptiveFallback:true,reason:"unqualified_or_probe_error",expansionCount:$expansion}' | cfip_atomic_write "$metrics"
        return 0
    fi
    printf '%s\n' "$probed" | cfip_atomic_write "$output"
    cfip_adaptive_update_runtime "" "$(jq '.selectedK' "$plan")" "$expansion_count"
    [[ -n "$metrics" ]] && jq -cn --argjson selected "$(jq '.selectedK' "$plan")" --argjson probed "$selected_count" --argjson expansion "$expansion_count" '{adaptiveSelectedK:$selected,adaptiveProbed:$probed,adaptiveFallback:false,expansionCount:$expansion}' | cfip_atomic_write "$metrics"
}

cfip_adaptive_status_json() {
    local state evidence current aggregate last_audit next_due context context_policy='{}'
    state="$(cfip_adaptive_state_json)"; evidence="$(cfip_adaptive_evidence_json)"
    context="${CFIP_ADAPTIVE_CONTEXT_FINGERPRINT:-}"
    if [[ -z "$context" || "$context" != "$(jq -r '.lastContextFingerprint // .contextFingerprint // empty' <<<"$state")" ]]; then
        state="$(cfip_adaptive_default_state_json)"
    fi
    current="$(cfip_adaptive_window "$context" <<<"$evidence")" || return 1
    local assessment effective
    effective="$(CFIP_ADAPTIVE_CONTEXT_FINGERPRINT="$context" CFIP_ADAPTIVE_READONLY=true cfip_adaptive_effective_mode)"
    assessment="$(cfip_adaptive_assessment <<<"$current")" || return 1
    state="$(jq -c --argjson assessment "$assessment" --argjson min "${CFIP_ADAPTIVE_MIN_EVIDENCE:-50}" \
      --argjson age "${CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS:-604800}" --argjson interval "${CFIP_ADAPTIVE_AUDIT_INTERVAL:-20}" \
      --argjson quota "${CFIP_ADAPTIVE_AUDITS_PER_INTERVAL:-1}" --arg ctx "$context" '
      ([$interval,$quota]|min) as $q |
      . + $assessment + {contextFingerprint:(if $ctx=="" then null else $ctx end),
        qualificationReason:(if $ctx=="" then "context_unavailable" else $assessment.qualificationReason end),
        samplingRequirements:{minimumAudits:$min,windowSeconds:$age,auditsPerInterval:$q,interval:$interval,
        scheduledRunsNeeded:($min*$interval/$q|ceil),averageRunsPerDayNeeded:($min*$interval*86400/($age*$q))}}' <<<"$state")"
    aggregate="$(jq -c '. as $e | if ($e|length)==0 then {available:false,reason:"insufficient"} else {available:true,winnerRecall:([$e[].winnerRecall]|add/length),topNRecall:([$e[].topNRecall]|add/length),eligibleInsufficiencyRate:([$e[].eligibleInsufficiencyRate]|add/length),severeMissRate:([$e[].severeMiss]|add/length),estimatedProbeSavings:([$e[].probeSavings]|add/length),measurementWallClockSaving:null,sampleCount:($e|length)} end' <<<"$current")"
    declare -F cfip_context_policy_json >/dev/null 2>&1 && context_policy="$(cfip_context_policy_json 2>/dev/null || printf '{}')"
    last_audit="$(jq -c 'sort_by(.at)|last // null' <<<"$current")"
    next_due="$(cfip_adaptive_next_audit "$(jq '.runCount//0' <<<"$state")")"
    jq -cn --argjson last "$last_audit" --argjson next "$next_due" --argjson policy "$context_policy" --arg requested "${CFIP_ADAPTIVE_MEASUREMENT_MODE:-off}" --arg effective "$effective" \
      --slurpfile _st <(printf '%s' "$state") --slurpfile _ev <(printf '%s' "$current") --slurpfile _agg <(printf '%s' "$aggregate") \
      "(\$_st[0]) as \$state | (\$_ev[0]) as \$evidence | (\$_agg[0]) as \$aggregate | \$state+{requestedMode:\$requested,effectiveMode:\$effective,evidenceWindowSize:(\$evidence|length),evidenceFreshAt:([\$evidence[]|.at]|max // null),available:true,partition:\"native-adaptive-measurement\",aggregate:\$aggregate,contextPolicy:\$policy,lastFullAudit:\$last,nextAuditInRuns:\$next}"
}

cfip_adaptive_write_evidence() {
    local input="$1" max_bytes="$CFIP_ADAPTIVE_EVIDENCE_MAX_BYTES" tmp next bytes count
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-evidence.XXXXXX")" || return 1
    cat "$input" >"$tmp" || { rm -f "$tmp"; return 1; }
    while :; do
        bytes="$(wc -c <"$tmp" 2>/dev/null || printf 0)"; ((bytes <= max_bytes)) && break
        count="$(jq 'length' "$tmp" 2>/dev/null || printf 0)"
        ((count > 1)) || { rm -f "$tmp"; return 1; }
        next="$(mktemp "${TMPDIR:-/tmp}/cfip-adaptive-evidence-next.XXXXXX")" || { rm -f "$tmp"; return 1; }
        jq '.[1:]' "$tmp" >"$next" || { rm -f "$tmp" "$next"; return 1; }; mv "$next" "$tmp"
    done
    cat "$tmp" | cfip_atomic_write "$CFIP_ADAPTIVE_EVIDENCE_FILE" array; local rc=$?; rm -f "$tmp"; return "$rc"
}

cfip_adaptive_record_audit() {
    local record="$1" current next persisted state context now assessment
    context="${CFIP_ADAPTIVE_CONTEXT_FINGERPRINT:-}"
    [[ -n "${context//[[:space:]]/}" ]] || return 1
    now="${CFIP_ADAPTIVE_NOW:-$(date +%s)}"
    local item
    item="$(jq -cs 'select(length==1)' "$record" | cfip_adaptive_window "$context" | jq -ce '.[0]')" || return 1
    current="$(cfip_adaptive_evidence_json)"
    # A retried finalization is idempotent and cannot refresh the original timestamp.
    if jq -e --argjson item "$item" 'any(.[]; .runId==$item.runId)' <<<"$current" >/dev/null; then return 0; fi
    next="$(jq -e --argjson item "$item" --argjson limit "$CFIP_ADAPTIVE_EVIDENCE_LIMIT" '.+[$item]|.[-$limit:]' <<<"$current")" || return 1
    printf '%s\n' "$next" >"${record}.next"; cfip_adaptive_write_evidence "${record}.next" || { rm -f "${record}.next"; return 1; }; rm -f "${record}.next"
    persisted="$(cfip_adaptive_evidence_json)"
    assessment="$(cfip_adaptive_window "$context" <<<"$persisted" | cfip_adaptive_assessment)" || return 1
    state="$(cfip_adaptive_state_json)"
    jq --argjson now "$now" --arg ctx "$context" --argjson result "$assessment" '
      . + $result + {contextFingerprint:$ctx,auditSequence:((.auditSequence // 0)+1),
        lastAuditAt:$result.freshAt,updatedAt:$now}' <<<"$state" | cfip_atomic_write "$CFIP_ADAPTIVE_STATE_FILE" object
}
