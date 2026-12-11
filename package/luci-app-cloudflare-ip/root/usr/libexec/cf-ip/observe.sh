#!/usr/bin/env bash
# shellcheck shell=bash

cfip_csv_num() {
    local v="${1:-}"
    [[ "$v" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || { printf null; return; }
    awk -v x="$v" 'BEGIN{if (x==x && x<1e308 && x>-1e308) printf "%s",x; else printf "null"}'
}

# Parse one or more CFST CSVs into CandidateObservationV1-compatible JSON.
# Backward compatible specs: /path/result.csv:ipv4|ipv6|auto. A bare path uses auto family detection.
cfip_parse_cfst() {
    local output="$1" protocol="$2" limit="$3"; shift 3
    local tmp spec file family rank=0 line ip sent received loss latency download colo actual_family meta='{}' prefix_key trim_filter stage rc
    trim_filter="$(cfip_jq_trim_filter)" || return 1
    [[ ! -e "$output" && ! -L "$output" || -f "$output" && ! -L "$output" ]] || return 1
    stage="$(mktemp -d "${TMPDIR:-/tmp}/cfip-candidates.XXXXXX")" || return 1
    tmp="$stage/current.json"
    printf '[]' >"$tmp" || { rc=$?; rm -rf "$stage"; return "$rc"; }
    for spec in "$@"; do
        case "$spec" in *:ipv4|*:ipv6|*:auto) family="${spec##*:}"; file="${spec%:*}" ;; *) family=auto; file="$spec" ;; esac
        [[ -s "$file" ]] || continue
        while IFS=',' read -r ip sent received loss latency download colo _rest; do
            [[ -n "$ip" ]] || continue
            ip="${ip%$'\r'}"; ip="${ip#[}"; ip="${ip%]}"
            [[ "$ip" == IP || "$ip" == ip || "$ip" == IP地址 ]] && continue
            if [[ "$family" == auto ]]; then actual_family="$(cfip_ip_family "$ip" 2>/dev/null || true)"; [[ -n "$actual_family" ]] || continue
            else
                actual_family="$family"
                if [[ "$family" == ipv4 ]]; then cfip_is_ipv4 "$ip" || continue; else cfip_is_ipv6 "$ip" || continue; fi
            fi
            rank=$((rank+1)); ((rank <= limit)) || break 2
            local loss_json latency_json download_json sent_json received_json
            sent_json="$(cfip_csv_num "$sent")"; received_json="$(cfip_csv_num "$received")"
            loss_json="$(cfip_csv_num "$loss")"; latency_json="$(cfip_csv_num "$latency")"; download_json="$(cfip_csv_num "$download")"
            if [[ "$loss_json" != null ]] && awk -v x="$loss_json" 'BEGIN{exit !(x>1)}'; then loss_json="$(awk -v x="$loss_json" 'BEGIN{printf "%.8g",x/100}')"; fi
            meta='{}'
            if [[ -n "${CFIP_INPUT_POOL_FILE:-}" && -s "${CFIP_INPUT_POOL_FILE:-}" ]]; then
                meta="$(jq -c --arg ip "$ip" 'first(.[]|select(.ip==$ip)) // {}' "$CFIP_INPUT_POOL_FILE" 2>/dev/null || printf '{}')"
            fi
            prefix_key="$(cfip_prefix_key "$ip" 2>/dev/null || true)"
            jq -c --arg ip "$ip" --arg family "$actual_family" --arg protocol "$protocol" --arg colo "${colo%$'\r'}" \
                --arg prefixKey "$prefix_key" --argjson rank "$rank" --argjson sent "$sent_json" --argjson received "$received_json" \
                --argjson loss "$loss_json" --argjson latency "$latency_json" --argjson download "$download_json" --argjson meta "$meta" \
                "$trim_filter"'. + [{schemaVersion:1,candidateId:("cfst:"+$ip),ip:$ip,family:$family,cfstRank:$rank,
                       sent:$sent,received:$received,lossRate:$loss,avgLatencyMs:$latency,downloadMBps:$download,
                       colo:(if ($colo|cfip_trim)=="" then null else ($colo|cfip_trim) end),prefixKey:(if $prefixKey=="" then null else $prefixKey end),testProtocol:$protocol,
                       origin:($meta.origin//"unknown"),sources:($meta.sources//[]),sourceCount:($meta.sourceCount//0),sourceStale:($meta.stale//false)}]' "$tmp" >"$stage/next.json" || { rc=$?; rm -rf "$stage"; return "$rc"; }
            mv "$stage/next.json" "$tmp" || { rc=$?; rm -rf "$stage"; return "$rc"; }
        done <"$file"
    done
    cfip_atomic_write "$output" <"$tmp" || { rc=$?; rm -rf "$stage"; return "$rc"; }
    rm -rf "$stage"
}

cfip_probe_one() {
    local ip="$1" domain="$2" family="$3" timeout_s="${4:-5}" resolve_ip proto rc=0 raw remaining
    resolve_ip="$ip"
    remaining="$(cfip_deadline_remaining 2>/dev/null || printf 86400)"
    ((remaining>0)) || { jq -cn --arg ip "$ip" --arg domain "$domain" --arg family "$family" '{schemaVersion:1,ip:$ip,domain:$domain,family:$family,success:false,errorClass:"measurement_budget",curlExit:124,httpCode:0,connectMs:0,tlsMs:0,ttfbMs:0,totalMs:0,remoteIp:"",expectedIp:$ip,pathEvidence:"unavailable",pathInterventionSuspected:false}'; return 0; }
    ((timeout_s>remaining)) && timeout_s="$remaining"
    [[ "$family" == ipv6 ]] && resolve_ip="[$ip]"
    [[ "$family" == ipv6 ]] && proto=-6 || proto=-4
    # Every candidate is measured against the real validation target over HTTPS
    # with the address pinned by --resolve. An environment proxy would silently
    # turn that into "reachable through something else", so the common HTTP(S)
    # proxy variables are dropped for this command only.
    raw="$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY -u no_proxy -u NO_PROXY \
        curl -sS "$proto" --noproxy '*' --connect-timeout "$timeout_s" --max-time "$timeout_s" \
        --resolve "${domain}:443:${resolve_ip}" "https://${domain}/" -o /dev/null \
        -w '%{http_code},%{time_connect},%{time_appconnect},%{time_starttransfer},%{time_total},%{remote_ip}' 2>/dev/null)" || rc=$?
    local code=0 connect=0 tls=0 ttfb=0 total=0 remote_ip='' success=false err=none
    local path_evidence=unavailable path_blocked=false expected_ip="$ip" normalized_remote normalized_expected
    if [[ -n "$raw" ]]; then IFS=',' read -r code connect tls ttfb total remote_ip <<<"$raw"; fi
    if [[ -n "$remote_ip" ]]; then
        path_evidence=connected-address
        normalized_remote="$remote_ip"; normalized_expected="$expected_ip"
        if declare -F cfip_expand_ipv6_hex >/dev/null 2>&1; then
            normalized_remote="$(cfip_expand_ipv6_hex "$remote_ip" 2>/dev/null || printf '%s' "$remote_ip")"
            normalized_expected="$(cfip_expand_ipv6_hex "$expected_ip" 2>/dev/null || printf '%s' "$expected_ip")"
        else
            normalized_remote="$(printf '%s' "$remote_ip" | tr '[:upper:]' '[:lower:]')"
            normalized_expected="$(printf '%s' "$expected_ip" | tr '[:upper:]' '[:lower:]')"
        fi
        if [[ "$normalized_remote" != "$normalized_expected" ]]; then
            path_blocked=true
            success=false
            err=measurement_path_intervention
        fi
    fi
    if [[ "$path_blocked" != true ]] && ((rc == 0)) && [[ "$code" =~ ^[0-9]+$ ]] && ((code >= 200 && code < 500)); then success=true; elif [[ "$path_blocked" != true ]]; then
        case "$rc" in 6) err=dns ;; 7) err=connect ;; 28) err=timeout ;; 35|51|60) err=tls ;; 124) err=measurement_budget ;; *) err=http_or_transport ;; esac
    fi
    jq -cn --arg ip "$ip" --arg domain "$domain" --arg family "$family" --arg err "$err" \
      --arg remote_ip "$remote_ip" --arg expected_ip "$expected_ip" --arg path_evidence "$path_evidence" \
      --argjson path_blocked "$path_blocked" \
      --argjson success "$success" --argjson rc "$rc" --argjson code "${code:-0}" \
      --argjson connect "$(awk -v x="${connect:-0}" 'BEGIN{printf "%.3f",x*1000}')" \
      --argjson tls "$(awk -v x="${tls:-0}" 'BEGIN{printf "%.3f",x*1000}')" \
      --argjson ttfb "$(awk -v x="${ttfb:-0}" 'BEGIN{printf "%.3f",x*1000}')" \
      --argjson total "$(awk -v x="${total:-0}" 'BEGIN{printf "%.3f",x*1000}')" \
      '{schemaVersion:1,ip:$ip,domain:$domain,family:$family,success:$success,errorClass:$err,curlExit:$rc,httpCode:$code,
        connectMs:$connect,tlsMs:$tls,ttfbMs:$ttfb,totalMs:$total,remoteIp:$remote_ip,expectedIp:$expected_ip,
        pathEvidence:$path_evidence,pathInterventionSuspected:$path_blocked}'
}

cfip_probe_record_path_blocked() {
    local record="$1" result
    result="$(jq -r '
      def intervention: .pathInterventionSuspected==true or .errorClass=="measurement_path_intervention";
      def inspectable: has("success") or has("pathEvidence") or has("pathInterventionSuspected") or
        has("remoteIp") or has("expectedIp") or has("curlExit") or has("httpCode") or has("errorClass");
      if type=="object" and intervention then true
      elif type=="object" and inspectable then false
      else error("invalid probe record") end' <<<"$record" 2>/dev/null)" || return 2
    [[ "$result" == true ]] && return 0
    [[ "$result" == false ]] && return 1
    return 2
}

# Return 0 when any record/probe reports intervention, 1 for valid JSON with
# no such report (including unavailable evidence), and 2 for a missing file,
# malformed JSON, or invalid record shape. Accept one probe, candidate arrays,
# and post-apply outcomes. Return 1 never proves the network path was direct.
cfip_probe_records_path_blocked() {
    local file="$1" result
    [[ -f "$file" ]] || return 2
    result="$(jq -r '
      def intervention: .pathInterventionSuspected==true or .errorClass=="measurement_path_intervention";
      def inspectable: has("success") or has("pathEvidence") or has("pathInterventionSuspected") or
        has("remoteIp") or has("expectedIp") or has("curlExit") or has("httpCode") or has("errorClass");
      def blocked:
        if type=="object" and intervention then true
        elif type=="object" and inspectable then false
        else error("invalid probe record") end;
      def record_blocked:
        if type!="object" then error("invalid candidate record")
        elif intervention then true
        elif has("probes") then
          if (.probes|type)!="array" then error("invalid probes")
          else [.probes[]|blocked]|any end
        elif inspectable then false
        elif has("ip") then false
        else error("unrecognizable probe record") end;
      if type=="array" then any(.[]; record_blocked) else record_blocked end' "$file" 2>/dev/null)" || return 2
    [[ "$result" == true ]] && return 0
    [[ "$result" == false ]] && return 1
    return 2
}

# Read-only, deliberately narrow check for local OUTPUT redirection that can
# affect HTTPS measurement even when curl's remote_ip remains the original
# candidate. Return 0 = a correlated rule was found, 1 = no such sign (this does
# NOT prove a direct path), 2 = a rule inventory was unreadable. Parsing is
# rule-local: a chain's dport-443 match and another rule's REDIRECT are never
# combined. OUTPUT jumps are followed only while every jump rule permits 443.
cfip_measurement_parse_iptables_nat() {
    awk '
        function permits443(line) {
            if (line ~ /(^|[[:space:]])-p[= ]udp([[:space:]]|$)/) return 0
            if (line ~ /--dport[= ]/) return (line ~ /--dport[= ]443([[:space:]]|$)/)
            if (line ~ /--dports[= ]/) {
                if (line ~ /--dports[= ]443([,[:space:]]|$)/) return 1
                if (line ~ /--dports[= ][^[:space:]]*,443([,[:space:]]|$)/) return 1
                return 0
            }
            return 1
        }
        function redirects(line) {
            return line ~ /(^|[[:space:]])-j[= ]REDIRECT([[:space:]]|$)/ ||
                   line ~ /(^|[[:space:]])-j[= ]DNAT([[:space:]]|$)/
        }
        function jump_target(line,   i, n, f) {
            n=split(line, f, /[[:space:]]+/)
            for (i=1; i<n; i++)
                if (f[i]=="-j" || f[i]=="--jump" || f[i]=="jump" || f[i]=="goto") return f[i+1]
            return ""
        }
        /^:/ { chain=substr($1, 2); known[chain]=1; next }
        /^-A[[:space:]]/ {
            chain=$2
            line=$0
            sub(/^-A[[:space:]]+[^[:space:]]+[[:space:]]*/, "", line)
            rule[++nr]=chain SUBSEP line
        }
        END {
            for (i=1; i<=nr; i++) {
                split(rule[i], parts, SUBSEP)
                if (parts[1]=="OUTPUT" && permits443(parts[2])) {
                    if (redirects(parts[2])) { found=1; break }
                    target=jump_target(parts[2])
                    if (target!="" && known[target] && target!="OUTPUT") queued[++qn]=target
                }
            }
            for (qi=1; qi<=qn && !found; qi++) {
                chain=queued[qi]
                if (seen[chain]++) continue
                for (i=1; i<=nr; i++) {
                    split(rule[i], parts, SUBSEP)
                    if (parts[1]!=chain || !permits443(parts[2])) continue
                    if (redirects(parts[2])) { found=1; break }
                    target=jump_target(parts[2])
                    if (target!="" && known[target] && !seen[target]) queued[++qn]=target
                }
            }
            exit(found ? 0 : 1)
        }'
}

cfip_measurement_parse_nft_ruleset() {
    awk '
        function permits443(line) {
            if (line ~ /(^|[[:space:]])udp([[:space:]]|$)/ && line !~ /tcp/) return 0
            if (line ~ /dport[[:space:]]/) {
                if (line ~ /dport[[:space:]]+443([^0-9]|$)/) return 1
                if (line ~ /dport[[:space:]]+\{[^}]*443([^0-9}]|$)/) return 1
                return 0
            }
            return 1
        }
        function redirects(line) { return line ~ /(^|[[:space:]])(redirect|dnat)([[:space:]]|$)/ }
        function jump_target(line,   i, n, f) {
            n=split(line, f, /[[:space:]]+/)
            for (i=1; i<n; i++)
                if (f[i]=="jump" || f[i]=="goto") return f[i+1]
            return ""
        }
        /chain[[:space:]]+[^[:space:]]+[[:space:]]*\{/ { chain=$2; known[chain]=1; next }
        /hook[[:space:]]+output/ { output[chain]=1; next }
        /^[[:space:]]*\}/ { chain=""; next }
        chain!="" { rule[++nr]=chain SUBSEP $0 }
        END {
            for (i=1; i<=nr; i++) {
                split(rule[i], parts, SUBSEP)
                if (!output[parts[1]] || !permits443(parts[2])) continue
                if (redirects(parts[2])) { found=1; break }
                target=jump_target(parts[2])
                if (target!="") reachable[target]=1
            }
            changed=1
            while (changed && !found) {
                changed=0
                for (chain in reachable) {
                    if (seen[chain]) continue
                    seen[chain]=1; changed=1
                    for (i=1; i<=nr; i++) {
                        split(rule[i], parts, SUBSEP)
                        if (parts[1]!=chain || !permits443(parts[2])) continue
                        if (redirects(parts[2])) { found=1; break }
                        target=jump_target(parts[2])
                        if (target!="" && !reachable[target]) reachable[target]=1
                    }
                }
            }
            exit(found ? 0 : 1)
        }'
}

cfip_measurement_path_rule_suspected() {
    local output rc=0 attempted=0 failed=0
    # Test seams feed the real parsers; production never sets these from UCI.
    if [[ -n "${CFIP_MEASUREMENT_RULE_FIXTURE:-}" ]]; then
        cfip_measurement_parse_iptables_nat <<<"$CFIP_MEASUREMENT_RULE_FIXTURE"
        return $?
    fi
    if [[ -n "${CFIP_MEASUREMENT_NFT_FIXTURE:-}" ]]; then
        cfip_measurement_parse_nft_ruleset <<<"$CFIP_MEASUREMENT_NFT_FIXTURE"
        return $?
    fi
    if command -v nft >/dev/null 2>&1; then
        attempted=1
        if output="$(nft list ruleset 2>/dev/null)"; then
            if cfip_measurement_parse_nft_ruleset <<<"$output"; then return 0; fi
        else failed=1; fi
    fi
    if command -v iptables-save >/dev/null 2>&1; then
        attempted=1
        if output="$(iptables-save -t nat 2>/dev/null)"; then
            if cfip_measurement_parse_iptables_nat <<<"$output"; then return 0; fi
        else failed=1; fi
    fi
    if ((attempted && failed)); then return 2; fi
    return 1
}

cfip_probe_candidate_record() {
    local candidate="$1" domains_csv="$2" timeout_s="$3" output="$4" ip family probes='[]' p all_ok=true domain summary
    ip="$(jq -r '.ip' <<<"$candidate")"; family="$(jq -r '.family' <<<"$candidate")"
    IFS=',' read -r -a domains <<<"$domains_csv"
    for domain in "${domains[@]}"; do
        p="$(cfip_probe_one "$ip" "$domain" "$family" "$timeout_s")"
        probes="$(jq -cn --argjson a "$probes" --argjson p "$p" '$a+[$p]')"
        [[ "$(jq -r '.success' <<<"$p")" == true ]] || all_ok=false
    done
    summary="$(jq -cn --argjson p "$probes" '($p|map(select(.success==true))) as $s |
      {successCount:($s|length),probeCount:($p|length),
       connectMs:(if ($s|length)>0 then ($s|map(.connectMs)|add/length) else null end),
       tlsMs:(if ($s|length)>0 then ($s|map(.tlsMs)|add/length) else null end),
       ttfbMs:(if ($s|length)>0 then ($s|map(.ttfbMs)|add/length) else null end),
       totalMs:(if ($s|length)>0 then ($s|map(.totalMs)|add/length) else null end)}')"
    jq -cn --argjson c "$candidate" --argjson probes "$probes" --argjson summary "$summary" --argjson eligible "$all_ok" '$c + {eligible:$eligible,probes:$probes,probeSummary:$summary}' | cfip_atomic_write "$output"
}

cfip_probe_candidates() {
    local input="$1" output="$2" domains_csv="$3" timeout_s="$4" concurrency="${CFIP_PROBE_CONCURRENCY:-4}" tmpdir idx=0 candidate pid f
    local -a pids=()
    [[ "$concurrency" =~ ^[1-9][0-9]*$ ]] || concurrency=4
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-probes.XXXXXX")" || return 1
    while IFS= read -r candidate; do
        idx=$((idx+1)); cfip_probe_candidate_record "$candidate" "$domains_csv" "$timeout_s" "$tmpdir/$idx.json" & pids+=("$!")
        if ((${#pids[@]} >= concurrency)); then for pid in "${pids[@]}"; do wait "$pid" || true; done; pids=(); fi
    done < <(jq -c '.[]' "$input")
    if ((${#pids[@]})); then
        for pid in "${pids[@]}"; do wait "$pid" || true; done
    fi
    if ((idx==0)); then printf '[]' | cfip_atomic_write "$output"; rm -rf "$tmpdir"; return 0; fi
    for ((f=1;f<=idx;f++)); do [[ -s "$tmpdir/$f.json" ]] || printf '{}' >"$tmpdir/$f.json"; done
    jq -s '[.[]|select(type=="object" and has("ip"))] | reduce .[] as $candidate ([]; if any(.[]; .ip == $candidate.ip) then . else .+[$candidate] end)' "$tmpdir"/*.json | cfip_atomic_write "$output"
    rm -rf "$tmpdir"
}

cfip_probe_candidates_batched() {
    local input="$1" output="$2" domains_csv="$3" timeout_s="$4" required="${5:-1}" batch_size="${6:-4}" max_count="${7:-}" tmpdir total offset=0 take part probed_json aggregate='[]' batches=0 early=false start end remaining best_rank safe_count candidates_considered probed_count avoided
    [[ -s "$input" ]] || { printf '[]\n' | cfip_atomic_write "$output"; return 0; }
    total="$(jq 'length' "$input")"; [[ "$max_count" =~ ^[1-9][0-9]*$ ]] || max_count="$total"
    ((max_count < total)) && total="$max_count"
    [[ "$batch_size" =~ ^[1-9][0-9]*$ ]] || batch_size=4
    [[ "$required" =~ ^[1-9][0-9]*$ ]] || required=1
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-probe-batches.XXXXXX")" || return 1
    start="$(date +%s)"
    while ((offset < total)); do
        if declare -F cfip_deadline_remaining >/dev/null 2>&1; then remaining="$(cfip_deadline_remaining)"; ((remaining > 0)) || break; fi
        take="$batch_size"; ((offset+take > total)) && take=$((total-offset))
        jq --argjson start "$offset" --argjson take "$take" '.[$start:($start+$take)]' "$input" >"$tmpdir/input-$batches.json"
        probed_json="$tmpdir/probed-$batches.json"
        cfip_probe_candidates "$tmpdir/input-$batches.json" "$probed_json" "$domains_csv" "$timeout_s" || true
        aggregate="$(printf '%s' "$aggregate" > "$tmpdir/agg.json"; jq -cn --slurpfile _all "$tmpdir/agg.json" --slurpfile _next <(cat "$probed_json" 2>/dev/null || printf '[]') '($_all[0])+($_next[0]) | reduce .[] as $candidate ([]; if any(.[]; .ip == $candidate.ip) then . else .+[$candidate] end)')"
        offset=$((offset+take)); batches=$((batches+1))
        safe_count="$(jq --argjson required "$required" '[.[]|select(.eligible==true and ((.probeSummary.lossRate // .lossRate // 0)<=0.25) and ((.probeSummary.ttfbMs // 0)<=3000) and ((.probeSummary.totalMs // 0)<=5000))]|unique_by(.ip)|length' <<<"$aggregate")"
        best_rank="$(jq -r '[.[]|select(.eligible==true)|(.cfstRank//999999)]|min // 999999' <<<"$aggregate")"
        if [[ "${CFIP_EARLY_STOP_ENABLED:-true}" == true ]] && ((safe_count >= required)); then
            if ((offset >= total)); then early=true
            else
                remaining="$(jq --argjson start "$offset" --argjson max "$total" '.[$start:$max]' "$input")"
                if [[ "$(jq --argjson rank "$best_rank" '[.[]|select((.cfstRank//999999)<=($rank+3))]|length' <<<"$remaining")" == 0 ]]; then early=true; fi
            fi
        fi
        [[ "$early" == true ]] && break
    done
    candidates_considered="$(jq 'length' "$input")"; probed_count="$(jq 'length' <<<"$aggregate")"; avoided=$((candidates_considered-probed_count)); end="$(date +%s)"
    printf '%s\n' "$aggregate" | cfip_atomic_write "$output"
    if [[ -n "${CFIP_PROBE_METRICS_FILE:-}" ]]; then
        jq -cn --argjson considered "$candidates_considered" --argjson probed "$probed_count" --argjson batches "$batches" --argjson avoided "$avoided" --argjson seconds "$((end-start))" --argjson early "$early" '{schemaVersion:1,candidatesConsidered:$considered,candidatesProbed:$probed,probeBatches:$batches,avoidedProbes:$avoided,totalProbeTimeSeconds:$seconds,earlyStopHit:$early}' | cfip_atomic_write "$CFIP_PROBE_METRICS_FILE"
    fi
    rm -rf "$tmpdir"
    ((probed_count > 0))
}

cfip_native_rank() {
    local input="$1" output="$2"
    jq '[.[] | select(.eligible == true)]
      | sort_by((.probeSummary.totalMs // 1e18),(.probeSummary.ttfbMs // 1e18),(.lossRate // 1e18),(.avgLatencyMs // 1e18),-(.downloadMBps // 0),.cfstRank,.ip)
      | to_entries | map(.value + {nativeRank:(.key+1)})' "$input" | cfip_atomic_write "$output"
}

# Authoritative re-verification of the exact addresses about to be published.
# There is no intermediate service any more, so the outcome is decided by one
# round of real HTTPS probes against every configured validation target.
cfip_post_apply_probe() {
    cfip_post_apply_probe_once "$@"
}

cfip_post_apply_probe_once() {
    local selected_json="$1" domains_csv="$2" timeout_s="$3" output="$4" ip family domain probes='[]' ok=true p observed_at count=0 candidate loss throughput tmp reward_json
    [[ "$(jq 'length' "$selected_json" 2>/dev/null || printf 0)" -gt 0 ]] || return 2
    IFS=',' read -r -a domains <<<"$domains_csv"
    while IFS=$'\t' read -r ip family; do
        [[ -n "$ip" ]] || continue
        count=$((count+1))
        candidate="$(jq -c --arg ip "$ip" '.[]|select((.ip|tostring)==$ip)' "$selected_json" 2>/dev/null | head -n1)"; [[ -n "$candidate" ]] || candidate='{}'
        loss="$(jq -r 'if (.lossRate|type)=="number" then .lossRate else null end' <<<"$candidate")"; throughput="$(jq -r '.downloadMBps // 0' <<<"$candidate")"
        for domain in "${domains[@]}"; do
            p="$(cfip_probe_one "$ip" "$domain" "$family" "$timeout_s")"
            probes="$(jq -cn --argjson a "$probes" --argjson p "$p" --argjson loss "$loss" --argjson throughput "$throughput" '$a+[$p+{lossRate:$loss,candidateLossRate:$loss,downloadMBps:$throughput}]')"
            [[ "$(jq -r '.success' <<<"$p")" == true ]] || ok=false
        done
    done < <(jq -r '.[]|[.ip,.family]|@tsv' "$selected_json")
    ((count > 0)) || return 2
    observed_at="$(date +%s)"
    local primary_ip
    primary_ip="$(jq -r '.[0].ip // empty' "$selected_json")"
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-post-apply-outcome.XXXXXX")" || return 1
    jq -cn --arg runId "$CFIP_RUN_ID" --arg ip "$primary_ip" --arg decisionActionId "${CFIP_DECISION_ACTION_ID:-$primary_ip}" --argjson success "$ok" --argjson probes "$probes" --argjson observedAt "$observed_at" '
      ($probes|map(select(.success==true))) as $s |
      ($probes|map(select(.ip==$ip))) as $primary |
      ($primary|map(select(.success==true))) as $primary_ok |
      {schemaVersion:2,runId:$runId,validated:$success,candidateOutcome:(if (($primary|length)>0 and ($primary_ok|length)==($primary|length)) then "success" else "failure" end),hostOutcome:"success",censored:false,reason:(if $success then null else "candidate_probe_failed" end),observedAt:$observedAt,probes:$probes,
       ip:$ip,appliedIps:($probes|map(.ip)|unique),
       observedIp:$ip,decisionActionId:$decisionActionId,
       primaryValidated:(($primary|length)>0 and ($primary_ok|length)==($primary|length)),
       reward:(if (($primary|length)>0 and ($primary_ok|length)==($primary|length)) then ((1/(1+((($primary_ok|map(.totalMs)|add/($primary_ok|length))/1000))) + (1/(1+((($primary_ok|map(.ttfbMs)|add/($primary_ok|length))/1000)))))/2) else -1 end) }' >"$tmp"
    if declare -F cfip_rill_reward_json >/dev/null 2>&1; then
        reward_json="$(cfip_rill_reward_json "$tmp")" || reward_json='{}'
        jq --argjson reward "$reward_json" '. + {reward:$reward.reward,rewardVersion:$reward.rewardVersion,rewardComponents:$reward.components,worstDomain:$reward.worstDomain,rillShadowReward:$reward.reward,nativeCounterfactualReward:$reward.reward,rewardDelta:0,disagreement:false}' "$tmp" >"$tmp.next" && mv "$tmp.next" "$tmp"
    fi
    cat "$tmp" | cfip_atomic_write "$output"; local rc=$?; rm -f "$tmp"; [[ "$ok" == true ]] && return "$rc"; return 1
}

# Explain a failed post-apply validation in one line: how many probes failed,
# which target refused first, and the timeout that applied. The machine reason
# stays in the transaction record; this string only feeds the run error so the
# UI and the log do not reduce everything to "validation failed".
cfip_post_apply_failure_summary() {
    local outcome="$1" limit="${2:-}" total failed detail summary
    [[ -s "$outcome" && -f "$outcome" && ! -L "$outcome" ]] || return 0
    total="$(jq -r 'if (.probes|type)=="array" then (.probes|length) else 0 end' "$outcome" 2>/dev/null)" || return 0
    failed="$(jq -r '[.probes[]?|select(.success!=true)]|length' "$outcome" 2>/dev/null)" || return 0
    [[ "$total" =~ ^[0-9]+$ && "$failed" =~ ^[0-9]+$ ]] || return 0
    ((total>0 && failed>0)) || return 0
    detail="$(jq -r '[.probes[]|select(.success!=true)][0:2]|map(.ip+" -> "+.domain+" ("+(.errorClass//"probe_failed")+")")|join("; ")' "$outcome" 2>/dev/null)" || detail=''
    summary="$failed/$total probes failed"
    [[ -z "$detail" ]] || summary="$summary: $detail"
    [[ "$limit" =~ ^[1-9][0-9]*$ ]] && summary="$summary (limit ${limit}s)"
    printf '%s' "$summary"
}
