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

# Follow all local OUTPUT hooks, including jumps into third-party tables.
# Only a literal socket-group return can terminate inspection of that chain.
cfip_output_guard() {
    awk '
    $1=="table" { t=$2 SUBSEP $3; c=""; next }
    $1=="chain" { c=t SUBSEP $2; known[c]=1; next }
    $1=="}" { c=""; next }
    c!="" {
        sub(/[[:space:]]+comment .*/, "")
        gsub(/counter packets [0-9]+ bytes [0-9]+ /, "")
        sub(/^[[:space:]]+/, "")
        if (/ hook output /) active[c]=1
        if (done[c]) next
        if (/^meta skgid 65534 return[[:space:]]*$/) {
            done[c]=1
            if (c ~ /openclash_mangle_output(_v6)?$/) clash[c]=1
            next
        }
        if (/ dport 53 / && / redirect to :53$/) next
        if (/mark set|(^| )(dnat|redirect|tproxy|queue|fwd|dup)( |$)|vmap @/) unsafe[c]=1
        for (i=1;i<NF;i++) if ($i=="jump" || $i=="goto") {
            dest=t SUBSEP $(i+1)
            edge[c,++count[c]]=dest
            if ($(i+1) ~ /^openclash_mangle_output(_v6)?$/) require_group[dest]=1
        }
    }
    END {
        do {
            changed=0
            for (c in active) {
                if (seen[c]) continue
                seen[c]=1; changed=1
                if (!known[c] || unsafe[c] || (require_group[c] && !done[c])) exit 1
                if (done[c]) group=1
                if (clash[c]) oc=1
                for (i=1;i<=count[c];i++) active[edge[c,i]]=1
            }
        } while (changed)
        print (oc ? "openclash" : (group ? "exempt" : "standard"))
    }'
}

# Adapter over the Direct Path resolver: keeps the legacy guard vocabulary
# (standard/openclash/exempt/off/blocked) that reuse policy and status read,
# while the resolver decides with structured nftables analysis.
cfip_probe_guard_mode() {
    cfip_dp_resolve >/dev/null
    cfip_dp_legacy_mode
}


# Verify the HTTPS half of the selected measurement executor before CFST.
# Standard curl is used by Native/Identity; Mark uses the restricted adapter
# and its own SO_MARK preflight. No download or silent executor substitution.
cfip_https_executor_ready() {
    local mode="${CFIP_DP_MODE:-native}" curl_bin probe_exec
    probe_exec="${CFIP_PROBE_EXEC:-${CFIP_LIB_DIR:-/usr/libexec/cf-ip}/probe-exec}"
    [[ -n "$probe_exec" && -x "$probe_exec" ]] || return 1
    if [[ "$mode" == mark ]]; then
        curl_bin="$(cfip_mark_curl_bin 2>/dev/null)" || return 1
        CFIP_DP_MODE=mark CFIP_DP_MARK="${CFIP_DP_MARK:-}" CFIP_DP_MASK="${CFIP_DP_MASK:-}" \
            "$probe_exec" "$curl_bin" --cfip-preflight >/dev/null 2>&1 || return 1
    else
        if [[ -n "${CFIP_CURL_BIN:-}" ]]; then curl_bin="$CFIP_CURL_BIN"; else curl_bin="$(command -v curl 2>/dev/null || true)"; fi
        [[ -n "$curl_bin" && -x "$curl_bin" ]] || return 1
        if [[ "$mode" == identity ]] && declare -F cfip_dp_enforcement_ready >/dev/null 2>&1; then
            cfip_dp_enforcement_ready "${CFIP_DP_UID:-0}" "${CFIP_DP_GID:-}" || return 1
        fi
    fi
    return 0
}

cfip_probe_one() {
    local ip="$1" domain="$2" family="$3" timeout_s="${4:-5}" resolve_ip proto rc=0 raw='' remaining
    resolve_ip="$ip"
    remaining="$(cfip_deadline_remaining 2>/dev/null || printf 86400)"
    ((remaining>0)) || { jq -cn --arg ip "$ip" --arg domain "$domain" --arg family "$family" '{schemaVersion:1,ip:$ip,domain:$domain,family:$family,success:false,errorClass:"measurement_budget",curlExit:124,httpCode:0,connectMs:0,tlsMs:0,ttfbMs:0,totalMs:0,remoteIp:"",expectedIp:$ip,pathEvidence:"unavailable",pathInterventionSuspected:false}'; return 0; }
    ((timeout_s>remaining)) && timeout_s="$remaining"
    # Generic validation targets: every enabled target must pass and the
    # slowest target supplies latency. Legacy mode keeps the historical
    # single-domain curl implementation below untouched.
    if [[ "${CFIP_VALIDATION_MODE:-legacy}" == generic ]]; then
        cfip_vp_probe_targets "$ip" "$family" "$timeout_s" "${CFIP_TARGETS_JSON:-[]}"
        return 0
    fi
    [[ "$family" == ipv6 ]] && resolve_ip="[$ip]"
    [[ "$family" == ipv6 ]] && proto=-6 || proto=-4
    # Every candidate is measured against the real validation target over HTTPS
    # with the address pinned by --resolve. An environment proxy would silently
    # turn that into "reachable through something else", so the common HTTP(S)
    # proxy variables are dropped for this command only.
    local helper="${CFIP_PROBE_EXEC:-$(dirname "${BASH_SOURCE[0]}")/probe-exec}" curl_bin
    if [[ "${CFIP_DP_MODE:-}" == mark ]]; then
        # Only the packaged Mark client may perform a Mark measurement. There is
        # no fallback to the ordinary curl: that would measure a different path.
        curl_bin="$(cfip_mark_curl_bin 2>/dev/null)" || { curl_bin=""; rc=125; }
    else
        curl_bin="$(command -v curl 2>/dev/null || true)"
        [[ -n "$curl_bin" && -x "$curl_bin" ]] || rc=125
    fi
    if ((rc == 0)); then
        raw="$("$helper" "$curl_bin" -q -sS "$proto" --noproxy '*' --connect-timeout "$timeout_s" --max-time "$timeout_s" \
            --resolve "${domain}:443:${resolve_ip}" "https://${domain}/" -o /dev/null \
            -w '%{http_code},%{time_connect},%{time_appconnect},%{time_starttransfer},%{time_total},%{remote_ip}' 2>/dev/null)" || rc=$?
    fi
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
            normalized_remote="$(printf '%s' "$remote_ip" | tr 'A-Z' 'a-z')"
            normalized_expected="$(printf '%s' "$expected_ip" | tr 'A-Z' 'a-z')"
        fi
        if [[ "$normalized_remote" != "$normalized_expected" ]]; then
            path_blocked=true
            success=false
            err=measurement_path_intervention
        fi
    fi
    if [[ "$path_blocked" != true ]] && ((rc == 0)) && [[ "$code" =~ ^[0-9]+$ ]] && ((code >= 200 && code < 500)); then success=true; elif [[ "$path_blocked" != true ]]; then
        case "$rc" in 6) err=dns ;; 7) err=connect ;; 28) err=timeout ;; 35|51|60) err=tls ;; 124) err=measurement_budget ;; 125|126|127) err=measurement_executor_failed ;; *) err=http_or_transport ;; esac
    fi
    local executor_failure=false
    if ((rc==125 || rc==126 || rc==127)); then executor_failure=true; err=measurement_executor_failed; fi
    jq -cn --arg ip "$ip" --arg domain "$domain" --arg family "$family" --arg err "$err" \
      --arg remote_ip "$remote_ip" --arg expected_ip "$expected_ip" --arg path_evidence "$path_evidence" \
      --argjson path_blocked "$path_blocked" --argjson executor_failure "$executor_failure" \
      --argjson success "$success" --argjson rc "$rc" --argjson code "${code:-0}" \
      --argjson connect "$(awk -v x="${connect:-0}" 'BEGIN{printf "%.3f",x*1000}')" \
      --argjson tls "$(awk -v x="${tls:-0}" 'BEGIN{printf "%.3f",x*1000}')" \
      --argjson ttfb "$(awk -v x="${ttfb:-0}" 'BEGIN{printf "%.3f",x*1000}')" \
      --argjson total "$(awk -v x="${total:-0}" 'BEGIN{printf "%.3f",x*1000}')" \
      '{schemaVersion:1,ip:$ip,domain:$domain,family:$family,success:$success,errorClass:$err,curlExit:$rc,httpCode:$code,
        connectMs:$connect,tlsMs:$tls,ttfbMs:$ttfb,totalMs:$total,remoteIp:$remote_ip,expectedIp:$expected_ip,
        pathEvidence:$path_evidence,pathInterventionSuspected:$path_blocked,executorFailure:$executor_failure}'
}

cfip_probe_records_executor_failed() {
    local file="$1" result
    [[ -f "$file" ]] || return 2
    result="$(jq -r '
      def failed: type=="object" and ((.executorFailure==true) or (.errorClass=="measurement_executor_failed"));
      if type=="array" then [.[] | if type=="object" and (.probes|type)=="array" then (.probes[]|failed) else failed end] | any
      elif type=="object" and (.probes|type)=="array" then [.probes[]|failed] | any
      else failed end' "$file" 2>/dev/null)" || return 2
    [[ "$result" == true ]] && return 0
    [[ "$result" == false ]] && return 1
    return 2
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

# Candidate context is optional only for callers that truly have no address
# scope. In that case destination matches stay possible, never "unrelated".
cfip_measurement_candidate_context() {
    local raw="${1:-${CFIP_MEASUREMENT_CANDIDATE_IPS:-${CFIP_MEASUREMENT_CANDIDATES:-${CFIP_MEASUREMENT_CANDIDATE_IP:-}}}}"
    local file part
    local jq_ips='if type=="array" then . elif type=="object" and (.candidates|type)=="array" then .candidates else error("invalid candidates") end |
        .[] | if (.ip|type)=="string" and (.ip|length)>0 then .ip else "__INVALID_CANDIDATE_CONTEXT__" end'
    if [[ -n "$raw" ]]; then printf '%s' "$raw"; return 0; fi
    if [[ -n "${CFIP_MEASUREMENT_CANDIDATES_FILE:-}" ]]; then
        if [[ ! -f "$CFIP_MEASUREMENT_CANDIDATES_FILE" || ! -r "$CFIP_MEASUREMENT_CANDIDATES_FILE" ]] ||
           ! raw="$(jq -r "$jq_ips" "$CFIP_MEASUREMENT_CANDIDATES_FILE" 2>/dev/null)"; then
            printf '__INVALID_CANDIDATE_CONTEXT__'
        else
            printf '%s' "$raw"
        fi
        return 0
    fi
    # Runtime files are exact candidate sets for the current run. Union them:
    # if one source is broader, an exclusion must hold for every address.
    for file in "${CFIP_PROBE_INPUT_FILE:-}" "${CFIP_INPUT_POOL_FILE:-}" "${CFIP_SELECTED_FILE:-}" "${CFIP_PROBED_FILE:-}"; do
        [[ -n "$file" ]] || continue
        if [[ ! -e "$file" ]]; then continue; fi
        if [[ ! -f "$file" || ! -r "$file" ]]; then
            printf '__INVALID_CANDIDATE_CONTEXT__'
            return 0
        fi
        if ! part="$(jq -r "$jq_ips" "$file" 2>/dev/null)"; then
            printf '__INVALID_CANDIDATE_CONTEXT__'
            return 0
        fi
        [[ -z "$part" ]] || raw="${raw:+$raw }$part"
    done
    printf '%s' "$raw"
}

cfip_measurement_awk_common() {
    cat <<'AWK'
function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
function ipv4_value(ip,   a,n,i,v) {
    n=split(ip, a, ".")
    if (n!=4) return -1
    v=0
    for (i=1; i<=4; i++) {
        if (a[i] !~ /^[0-9]+$/ || a[i]+0>255) return -1
        v=v*256+a[i]+0
    }
    return v
}
function ip_family(ip) {
    if (ip ~ /:/) return 6
    return (ipv4_value(ip)>=0 ? 4 : 0)
}
# Only IPv4 literals/CIDRs are decoded here. IPv6 and named sets return -1,
# so callers retain the rule as possible rather than inventing an exclusion.
function ip_in_network(ip, net,   slash,addr,prefix,p,iv,nv,family,addr_family,shift) {
    slash=index(net,"/")
    if (slash) { addr=substr(net,1,slash-1); p=substr(net,slash+1); if (p !~ /^[0-9]+$/) return -1; prefix=p+0 }
    else { addr=net; prefix=32 }
    family=ip_family(ip); addr_family=ip_family(addr)
    if (!family || !addr_family || prefix>(addr_family==4 ? 32 : 128)) return -1
    if (family!=addr_family) return 0
    if (family!=4) return -1
    iv=ipv4_value(ip); nv=ipv4_value(addr)
    if (iv<0 || nv<0) return -1
    if (prefix==0) return 1
    shift=2^(32-prefix)
    return int(iv/shift)==int(nv/shift)
}
function prepare_candidates(   n,p,i,ip) {
    gsub(/\r?\n/, ",", candidate_csv)
    candidate_count=0; candidates_valid=1; candidate_has4=0; candidate_has6=0
    n=split(candidate_csv,p,/[,[:space:]]+/)
    for (i=1; i<=n; i++) {
        ip=trim(p[i]); if (ip=="") continue
        if (!ip_family(ip)) { candidates_valid=0; continue }
        candidate_count++; candidate_ip[candidate_count]=ip
        if (ip_family(ip)==4) candidate_has4=1; else candidate_has6=1
    }
    if (!candidate_count) candidates_valid=0
}
function context_ready() { return candidates_valid && candidate_count>0 }
function table_family_possible(family) {
    if (!context_ready()) return 1
    if (family=="ip") return candidate_has4
    if (family=="ip6") return candidate_has6
    return 1
}
function destination_excludes_all(line,   i,r) {
    if (!context_ready()) return 0
    for (i=1; i<=candidate_count; i++) {
        r=destination_may_match(line,candidate_ip[i])
        if (r!=0) return 0
    }
    return 1
}
function port_number(s) {
    if (s=="http") return 80
    if (s=="https") return 443
    if (s !~ /^[0-9]+$/ || s+0>65535) return -1
    return s+0
}
function port_range_match(spec, port,   sep,a,b,lo,hi) {
    if (index(spec,":")) sep=":"
    else if (index(spec,"-")) sep="-"
    if (sep!="") {
        a=substr(spec,1,index(spec,sep)-1); b=substr(spec,index(spec,sep)+1)
        lo=(a=="" ? 0 : port_number(a)); hi=(b=="" ? 65535 : port_number(b))
        if (lo<0 || hi<0 || lo>hi) return -1
    } else { lo=hi=port_number(spec); if (lo<0) return -1 }
    return (port>=lo && port<=hi)
}
function port_list_match(spec, port,   n,p,i,r,unknown) {
    n=split(spec,p,",")
    unknown=0
    for (i=1; i<=n; i++) {
        r=port_range_match(trim(p[i]),port)
        if (r==1) return 1
        if (r<0) unknown=1
    }
    return (unknown ? -1 : 0)
}
AWK
}

# Read-only, deliberately narrow check for local OUTPUT redirection that can
# affect HTTPS measurement even when curl's remote_ip remains the original
# candidate. Return 0 = a correlated rule was found or cannot be excluded,
# 1 = no such sign (NOT proof of a direct path), 2 = inventory was unreadable.
cfip_measurement_parse_iptables_nat() {
    local candidates
    candidates="$(cfip_measurement_candidate_context "${1:-}")" || candidates='__INVALID_CANDIDATE_CONTEXT__'
    candidates="${candidates//$'\r'/}"; candidates="${candidates//$'\n'/,}"
    awk -v candidate_csv="$candidates" "$(cfip_measurement_awk_common)"'
        function protocol_allows(line,   n,f,i,p,neg) {
            n=split(line,f,/[[:space:]]+/)
            for (i=1; i<=n; i++) {
                if (f[i]!="-p" && f[i]!="--protocol") continue
                neg=(i>1 && f[i-1]=="!")
                if (i+1<=n && f[i+1]=="!") { neg=1; i++ }
                if (i+1>n) return 1
                p=f[i+1]
                if (p=="tcp" || p=="6") { if (neg) return 0 }
                else if (neg) continue
                else if (p=="udp" || p=="17" || p=="icmp" || p=="1" || p=="icmpv6" || p=="58" || p=="sctp" || p=="132") return 0
            }
            return 1
        }
        function permits443(line,   n,f,i,j,neg,r,value) {
            if (!protocol_allows(line)) return 0
            n=split(line,f,/[[:space:]]+/)
            for (i=1; i<=n; i++) {
                if (f[i] ~ /^--dport=/) {
                    value=substr(f[i],9)
                    neg=(i>1 && f[i-1]=="!")
                    r=port_list_match(value,443)
                    if (r<0) continue
                    if (neg) r=(r ? 0 : 1)
                    if (!r) return 0
                    continue
                }
                if (f[i] ~ /^--dports=/) {
                    value=substr(f[i],10)
                    neg=(i>1 && f[i-1]=="!")
                    r=port_list_match(value,443)
                    if (r<0) continue
                    if (neg) r=(r ? 0 : 1)
                    if (!r) return 0
                    continue
                }
                if (f[i]!="--dport" && f[i]!="--dports") continue
                neg=(i>1 && f[i-1]=="!")
                j=i+1
                if (j<=n && f[j]=="!") { neg=1; j++ }
                if (j>n) return 1
                r=port_list_match(f[j],443)
                if (r<0) continue
                if (neg) r=(r ? 0 : 1)
                if (!r) return 0
                i=j
            }
            return 1
        }
        function destination_may_match(line, ip,   n,f,i,j,neg,net,r) {
            n=split(line,f,/[[:space:]]+/)
            for (i=1; i<=n; i++) {
                if (f[i]!="-d" && f[i]!="--destination") continue
                neg=(i>1 && f[i-1]=="!")
                j=i+1
                if (j<=n && f[j]=="!") { neg=1; j++ }
                if (j>n) return 1
                net=f[j]; sub(/,$/,"",net)
                r=ip_in_network(ip,net)
                if (r<0) return 1
                if (!neg && r==0) return 0
                if (neg && r==1) return 0
                i=j
            }
            return 1
        }
        function rule_applies(line) { return permits443(line) && !destination_excludes_all(line) }
        function redirects(line) {
            return line ~ /(^|[[:space:]])-j[= ]REDIRECT([[:space:]]|$)/ ||
                   line ~ /(^|[[:space:]])-j[= ]DNAT([[:space:]]|$)/
        }
        function jump_target(line,   i,n,f) {
            n=split(line,f,/[[:space:]]+/)
            for (i=1; i<n; i++)
                if (f[i]=="-j" || f[i]=="--jump" || f[i]=="jump" || f[i]=="goto") return f[i+1]
            return ""
        }
        BEGIN { prepare_candidates(); table="nat" }
        /^\*/ { table=substr($1,2); next }
        /^:/ { chain=substr($1,2); known[table SUBSEP chain]=1; next }
        /^-A[[:space:]]/ {
            chain=$2
            line=$0
            sub(/^-A[[:space:]]+[^[:space:]]+[[:space:]]*/, "", line)
            rn=rn+1; rtable[rn]=table; rchain[rn]=chain; rline[rn]=line
        }
        END {
            for (i=1; i<=rn; i++) {
                if (rtable[i]!="nat" || rchain[i]!="OUTPUT" || !table_family_possible("ip") || !rule_applies(rline[i])) continue
                if (redirects(rline[i])) { found=1; break }
                target=jump_target(rline[i]); key=rtable[i] SUBSEP target
                if (target!="" && known[key] && target!="OUTPUT") queued[++qn]=key
            }
            for (qi=1; qi<=qn && !found; qi++) {
                key=queued[qi]
                if (seen[key]++) continue
                split(key,k,SUBSEP); table=k[1]; chain=k[2]
                for (i=1; i<=rn; i++) {
                    if (rtable[i]!="nat" || rtable[i]!=table || rchain[i]!=chain || !rule_applies(rline[i])) continue
                    if (redirects(rline[i])) { found=1; break }
                    target=jump_target(rline[i]); nextkey=table SUBSEP target
                    if (target!="" && known[nextkey] && !seen[nextkey]) queued[++qn]=nextkey
                }
            }
            exit(found ? 0 : 1)
        }'
}

cfip_measurement_parse_nft_ruleset() {
    local candidates
    candidates="$(cfip_measurement_candidate_context "${1:-}")" || candidates='__INVALID_CANDIDATE_CONTEXT__'
    candidates="${candidates//$'\r'/}"; candidates="${candidates//$'\n'/,}"
    awk -v candidate_csv="$candidates" "$(cfip_measurement_awk_common)"'
        function protocol_allows(line,   n,f,i,p,neg,seen_tcp,seen_other) {
            n=split(line,f,/[[:space:]]+/)
            for (i=1; i<=n; i++) {
                if (f[i]!="tcp" && f[i]!="udp" && f[i]!="icmp" && f[i]!="icmpv6" && f[i]!="sctp") continue
                neg=(i>1 && (f[i-1]=="!=" || f[i-1]=="!"))
                p=f[i]
                if (p=="tcp") { if (neg) return 0; seen_tcp=1 }
                else if (neg) continue
                else if (p=="udp" || p=="icmp" || p=="icmpv6" || p=="sctp") seen_other=1
            }
            if (seen_tcp && seen_other) return 1
            return (seen_other ? 0 : 1)
        }
        function port_expr_match(f,n,j,   neg,open,k,spec,r,unknown,found) {
            neg=0
            if (j<=n && (f[j]=="!=" || f[j]=="!")) { neg=1; j++; if (f[j]=="=") j++ }
            if (j>n) return -1
            if (f[j]=="{") {
                open=j; unknown=0; found=0
                for (k=j+1; k<=n && f[k]!="}"; k++) {
                    spec=f[k]; gsub(/,$/,"",spec); if (spec=="") continue
                    r=port_range_match(spec,443)
                    if (r==1) found=1
                    else if (r<0) unknown=1
                }
                if (k>n) return -1
                if (found) r=1; else if (unknown) return -1; else r=0
            } else {
                spec=f[j]; gsub(/;$/,"",spec); gsub(/,$/,"",spec)
                r=port_range_match(spec,443)
            }
            if (r<0) return -1
            return (neg ? (r ? 0 : 1) : r)
        }
        function permits443(line,   n,f,i,r) {
            if (!protocol_allows(line)) return 0
            n=split(line,f,/[[:space:]]+/)
            for (i=1; i<=n; i++) {
                if (f[i]!="dport") continue
                r=port_expr_match(f,n,i+1)
                if (r<0) continue
                if (!r) return 0
            }
            return 1
        }
        function addr_set_match(f,n,j,ip,   k,spec,r,found,unknown) {
            found=0; unknown=0
            for (k=j+1; k<=n && f[k]!="}"; k++) {
                spec=f[k]; gsub(/,$/,"",spec); if (spec=="") continue
                if (index(spec,"-")) { unknown=1; continue }
                r=ip_in_network(ip,spec)
                if (r<0) unknown=1
                else if (r==1) found=1
            }
            if (found) return 1
            return (unknown ? -1 : 0)
        }
        function destination_may_match(line, ip,   n,f,i,j,neg,proto,r,k,spec) {
            n=split(line,f,/[[:space:]]+/)
            for (i=1; i+1<=n; i++) {
                if ((f[i]!="ip" && f[i]!="ip6") || f[i+1]!="daddr") continue
                proto=f[i]
                if ((proto=="ip" && ip_family(ip)!=4) || (proto=="ip6" && ip_family(ip)!=6)) return 0
                j=i+2; neg=0
                if (j<=n && (f[j]=="!=" || f[j]=="!")) { neg=1; j++; if (f[j]=="=") j++ }
                if (j>n) return 1
                if (f[j]=="{") r=addr_set_match(f,n,j,ip)
                else {
                    spec=f[j]; gsub(/;$/,"",spec); gsub(/,$/,"",spec)
                    if (substr(spec,1,1)=="@" || index(spec,"-")) r=-1
                    else r=ip_in_network(ip,spec)
                }
                if (r<0) return 1
                if (!neg && r==0) return 0
                if (neg && r==1) return 0
                i=j
            }
            return 1
        }
        function rule_applies(line) { return permits443(line) && !destination_excludes_all(line) }
        function redirects(line) { return line ~ /(^|[[:space:]])(redirect|dnat)([[:space:];]|$)/ }
        function jump_target(line,   i,n,f,target) {
            n=split(line,f,/[[:space:]]+/)
            for (i=1; i<n; i++)
                if (f[i]=="jump" || f[i]=="goto") {
                    target=f[i+1]; sub(/;$/, "", target); return target
                }
            return ""
        }
        BEGIN { prepare_candidates(); table_key=""; chain="" }
        /^table[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]*\{/ {
            table_family=$2; table_name=$3; table_key=table_family SUBSEP table_name
            table_families[table_key]=table_family; chain=""; next
        }
        /^[[:space:]]*chain[[:space:]]+[^[:space:]]+/ {
            chain=$2; chain_key=table_key SUBSEP chain; known[chain_key]=1
            if ($0 ~ /hook[[:space:]]+output/) output[chain_key]=1
            next
        }
        /hook[[:space:]]+output/ { if (chain!="") output[chain_key]=1 }
        /^[[:space:]]*\}/ { if (chain=="") table_key=""; else chain=""; next }
        chain!="" && table_key!="" {
            rn=rn+1; rtable[rn]=table_key; rchain[rn]=chain; rline[rn]=$0
        }
        END {
            for (i=1; i<=rn; i++) {
                if (!output[rtable[i] SUBSEP rchain[i]] ||
                    !table_family_possible(table_families[rtable[i]]) || !rule_applies(rline[i])) continue
                if (redirects(rline[i])) { found=1; break }
                target=jump_target(rline[i]); key=rtable[i] SUBSEP target
                if (target!="" && known[key]) reachable[key]=1
            }
            changed=1
            while (changed && !found) {
                changed=0
                for (key in reachable) {
                    if (seen[key]) continue
                    seen[key]=1; changed=1
                    split(key,k,SUBSEP)
                    walk_table=k[1] SUBSEP k[2]; walk_chain=k[3]
                    for (i=1; i<=rn; i++) {
                        if (rtable[i]!=walk_table || rchain[i]!=walk_chain || !rule_applies(rline[i])) continue
                        if (redirects(rline[i])) { found=1; break }
                        target=jump_target(rline[i]); nextkey=rtable[i] SUBSEP target
                        if (target!="" && known[nextkey] && !reachable[nextkey]) reachable[nextkey]=1
                    }
                }
            }
            exit(found ? 0 : 1)
        }'
}

cfip_measurement_path_rule_suspected() {
    local output rule_rc=0 attempted=0 failed=0
    # Test seams feed the real parsers; production never sets these from UCI.
    if [[ -n "${CFIP_MEASUREMENT_RULE_FIXTURE:-}" ]]; then
        if cfip_measurement_parse_iptables_nat <<<"$CFIP_MEASUREMENT_RULE_FIXTURE"; then rule_rc=0; else rule_rc=$?; fi
        ((rule_rc<=1)) || return 2
        return "$rule_rc"
    fi
    if [[ -n "${CFIP_MEASUREMENT_NFT_FIXTURE:-}" ]]; then
        if cfip_measurement_parse_nft_ruleset <<<"$CFIP_MEASUREMENT_NFT_FIXTURE"; then rule_rc=0; else rule_rc=$?; fi
        ((rule_rc<=1)) || return 2
        return "$rule_rc"
    fi
    if command -v nft >/dev/null 2>&1; then
        attempted=1
        if output="$(nft list ruleset 2>/dev/null)"; then
            if cfip_measurement_parse_nft_ruleset <<<"$output"; then rule_rc=0; else rule_rc=$?; fi
            if ((rule_rc==0)); then return 0; elif ((rule_rc>1)); then failed=1; fi
        else failed=1; fi
    fi
    if command -v iptables-save >/dev/null 2>&1; then
        attempted=1
        if output="$(iptables-save -t nat 2>/dev/null)"; then
            if cfip_measurement_parse_iptables_nat <<<"$output"; then rule_rc=0; else rule_rc=$?; fi
            if ((rule_rc==0)); then return 0; elif ((rule_rc>1)); then failed=1; fi
        else failed=1; fi
    fi
    if ((attempted && failed)); then return 2; fi
    return 1
}

cfip_probe_candidate_record() {
    local candidate="$1" domains_csv="$2" timeout_s="$3" output="$4" ip family probes='[]' p all_ok=true domain summary
    ip="$(jq -r '.ip' <<<"$candidate")"; family="$(jq -r '.family' <<<"$candidate")"
    if [[ "${CFIP_VALIDATION_MODE:-legacy}" == generic ]]; then
        cfip_vt_probe_candidate_record "$candidate" "$timeout_s" "$output"
        return $?
    fi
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
    local anchor_cols="${CFIP_ANCHOR_COLOS_JSON:-[]}"
    [[ "$anchor_cols" =~ ^\[.*\]$ ]] || anchor_cols='[]'
    jq --arg mode "${CFIP_VALIDATION_MODE:-legacy}" --argjson cols "$anchor_cols" --arg hard "${CFIP_SPEEDTEST_CFCOLO:-}" '
      if $mode == "generic" then
        ($hard | split(",") | map(ascii_upcase) | map(select(length>0))) as $hl |
        (($cols // []) | map(ascii_upcase) | unique) as $anchor |
        def ccolos: (((.colos // []) + ([.colo] | map(select(.!=null)))) | map(ascii_upcase) | unique);
        def hardok: (($hl|length)==0) or ([ccolos[] as $c | $hl[] | select(. == $c)] | length > 0);
        def matchcol: . as $cs | any($anchor[]; . as $ac | ($cs|index($ac)) != null);
        def wms: (.probeSummary.worstTotalMs // .probeSummary.totalMs // 1e18);
        def reviewClass: if .reviewed == true then (if .review.flaky == true then 1 else 0 end) else 2 end;
        ([.[] | select(.eligible == true and hardok)]) as $e |
        (($e | map(wms) | min) // 1e18) as $best |
        (if $best >= 1e18 then 1e18 else ($best * 1.15 + 30) end) as $win |
        ((($hl|length)==0) and (($anchor|length) > 0)) as $autoColo |
        ($e | map(. + {
            __cls: reviewClass,
            __wms: wms,
            __inwin: (if $autoColo and (wms <= $win) then 0 else 1 end),
            __match: (if $autoColo then (ccolos | matchcol) else false end)
          })
          | sort_by(.__cls, .__inwin, (if .__match then 0 else 1 end), .__wms,
                    (.probeSummary.ttfbMs // 1e18), (.probeSummary.failureRate // 0),
                    (-(.downloadMBps // 0)), .ip))
      else
        [.[] | select(.eligible == true)]
        | sort_by((if .probeSummary.stable == false then 1 else 0 end),(.probeSummary.totalMs // 1e18),(.probeSummary.ttfbMs // 1e18),(.lossRate // 1e18),(.avgLatencyMs // 1e18),-(.downloadMBps // 0),.cfstRank,.ip)
      end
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
    if [[ "${CFIP_VALIDATION_MODE:-legacy}" == generic ]]; then
        local g_ok=true g_count=0 g_observed_at g_primary_ip g_tmp g_reward_json
        while IFS=$'\t' read -r ip family; do
            [[ -n "$ip" ]] || continue
            g_count=$((g_count+1))
            candidate="$(jq -c --arg ip "$ip" '.[]|select((.ip|tostring)==$ip)' "$selected_json" 2>/dev/null | head -n1)"; [[ -n "$candidate" ]] || candidate='{}'
            loss="$(jq -r 'if (.lossRate|type)=="number" then .lossRate else null end' <<<"$candidate")"; throughput="$(jq -r '.downloadMBps // 0' <<<"$candidate")"
            p="$(cfip_vp_probe_targets "$ip" "$family" "$timeout_s" "${CFIP_TARGETS_JSON:-[]}")"
            probes="$(jq -cn --argjson a "$probes" --argjson p "$p" --argjson loss "$loss" --argjson throughput "$throughput" '$a+[$p+{lossRate:$loss,candidateLossRate:$loss,downloadMBps:$throughput}]')"
            [[ "$(jq -r '.success' <<<"$p")" == true ]] || g_ok=false
        done < <(jq -r '.[]|[.ip,.family]|@tsv' "$selected_json")
        ((g_count > 0)) || return 2
        g_observed_at="$(date +%s)"
        g_primary_ip="$(jq -r '.[0].ip // empty' "$selected_json")"
        g_tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-post-apply-outcome.XXXXXX")" || return 1
        jq -cn --arg runId "$CFIP_RUN_ID" --arg ip "$g_primary_ip" --arg decisionActionId "${CFIP_DECISION_ACTION_ID:-$g_primary_ip}" --argjson success "$g_ok" --argjson probes "$probes" --argjson observedAt "$g_observed_at" '
          ($probes|map(select(.success==true))) as $s |
          ($probes|map(select(.ip==$ip))) as $primary |
          ($primary|map(select(.success==true))) as $primary_ok |
          {schemaVersion:2,runId:$runId,validated:$success,candidateOutcome:(if (($primary|length)>0 and ($primary_ok|length)==($primary|length)) then "success" else "failure" end),hostOutcome:"success",censored:false,reason:(if $success then null else "candidate_probe_failed" end),observedAt:$observedAt,probes:$probes,
           ip:$ip,appliedIps:($probes|map(.ip)|unique),
           observedIp:$ip,decisionActionId:$decisionActionId,
           primaryValidated:(($primary|length)>0 and ($primary_ok|length)==($primary|length)),
           reward:(if (($primary|length)>0 and ($primary_ok|length)==($primary|length)) then ((1/(1+((($primary_ok|map(.totalMs)|add/($primary_ok|length))/1000))) + (1/(1+((($primary_ok|map(.ttfbMs)|add/($primary_ok|length))/1000)))))/2) else -1 end) }' >"$g_tmp"
        if declare -F cfip_rill_reward_json >/dev/null 2>&1; then
            g_reward_json="$(cfip_rill_reward_json "$g_tmp")" || g_reward_json='{}'
            jq --argjson reward "$g_reward_json" '. + {reward:$reward.reward,rewardVersion:$reward.rewardVersion,rewardComponents:$reward.components,worstDomain:$reward.worstDomain,rillShadowReward:$reward.reward,nativeCounterfactualReward:$reward.reward,rewardDelta:0,disagreement:false}' "$g_tmp" >"$g_tmp.next" && mv "$g_tmp.next" "$g_tmp"
        fi
        cat "$g_tmp" | cfip_atomic_write "$output"; local g_rc=$?; rm -f "$g_tmp"; [[ "$g_ok" == true ]] && return "$g_rc"; return 1
    fi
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
