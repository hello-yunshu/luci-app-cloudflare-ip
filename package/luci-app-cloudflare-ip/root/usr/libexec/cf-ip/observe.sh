#!/usr/bin/env bash
# shellcheck shell=bash

cfip_csv_num() {
    local v="${1:-}"
    [[ "$v" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || { printf null; return; }
    awk -v x="$v" 'BEGIN{if (x==x && x<1e308 && x>-1e308) printf "%s",x; else printf "null"}'
}

cfip_observe_cli() {
    local bin lib_dir _name
    if [[ -n "${CFIP_UCODE_BIN:-}" && -x "${CFIP_UCODE_BIN}" ]]; then
        bin="${CFIP_UCODE_BIN}"
    elif bin="$(command -v ucode 2>/dev/null)" && [[ -n "$bin" && -x "$bin" ]]; then
        :
    elif [[ -x /usr/bin/ucode ]]; then
        bin=/usr/bin/ucode
    else
        echo 'ucode is required for CFI JSON probe operations' >&2
        return 1
    fi
    lib_dir="${CFIP_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
    if declare -F cfip_export_cfip_env >/dev/null 2>&1; then cfip_export_cfip_env; fi
    "$bin" "$lib_dir/cfip-observe-cli.uc" "$@"
}

# Parse one or more CFST CSVs into CandidateObservationV1-compatible JSON.
# Backward compatible specs: /path/result.csv:ipv4|ipv6|auto. A bare path uses auto family detection.
cfip_parse_cfst() {
    local output="$1" protocol="$2" limit="$3"; shift 3
    local tmp spec file family rank=0 line ip sent received loss latency download colo actual_family meta='{}' prefix_key stage rc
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
                meta="$(cfip_observe_cli meta-lookup "$CFIP_INPUT_POOL_FILE" "$ip")"
            fi
            prefix_key="$(cfip_prefix_key "$ip" 2>/dev/null || true)"
            printf '%s' "$(cat "$tmp")" | cfip_observe_cli append-candidate "$ip" "$actual_family" "$protocol" "${colo%$'\r'}" "$prefix_key" "$rank" "$sent_json" "$received_json" "$loss_json" "$latency_json" "$download_json" "$meta" >"$stage/next.json" || { rc=$?; rm -rf "$stage"; return "$rc"; }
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
    ((remaining>0)) || { cfip_observe_cli budget-record "$ip" "$domain" "$family"; return 0; }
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
    cfip_observe_cli probe-record "$ip" "$domain" "$family" "$err" "$remote_ip" "$expected_ip" "$path_evidence" \
        "$path_blocked" "$executor_failure" "$success" "$rc" "${code:-0}" \
        "$(awk -v x="${connect:-0}" 'BEGIN{printf "%.3f",x*1000}')" \
        "$(awk -v x="${tls:-0}" 'BEGIN{printf "%.3f",x*1000}')" \
        "$(awk -v x="${ttfb:-0}" 'BEGIN{printf "%.3f",x*1000}')" \
        "$(awk -v x="${total:-0}" 'BEGIN{printf "%.3f",x*1000}')"
}

cfip_probe_records_executor_failed() {
    local file="$1"
    [[ -f "$file" ]] || return 2
    cfip_observe_cli executor-failed <"$file" 2>/dev/null
    case $? in 0) return 0;; 1) return 1;; *) return 2;; esac
}

cfip_probe_record_path_blocked() {
    local record="$1"
    printf '%s' "$record" | cfip_observe_cli record-path-blocked 2>/dev/null
    case $? in 0) return 0;; 1) return 1;; *) return 2;; esac
}

# Return 0 when any record/probe reports intervention, 1 for valid JSON with
# no such report (including unavailable evidence), and 2 for a missing file,
# malformed JSON, or invalid record shape. Accept one probe, candidate arrays,
# and post-apply outcomes. Return 1 never proves the network path was direct.
cfip_probe_records_path_blocked() {
    local file="$1"
    [[ -f "$file" ]] || return 2
    cfip_observe_cli records-path-blocked <"$file" 2>/dev/null
    case $? in 0) return 0;; 1) return 1;; *) return 2;; esac
}

# Candidate context is optional only for callers that truly have no address
# scope. In that case destination matches stay possible, never "unrelated".
cfip_measurement_candidate_context() {
    local raw="${1:-${CFIP_MEASUREMENT_CANDIDATE_IPS:-${CFIP_MEASUREMENT_CANDIDATES:-${CFIP_MEASUREMENT_CANDIDATE_IP:-}}}}"
    local file part
    if [[ -n "$raw" ]]; then printf '%s' "$raw"; return 0; fi
    if [[ -n "${CFIP_MEASUREMENT_CANDIDATES_FILE:-}" ]]; then
        if [[ ! -f "$CFIP_MEASUREMENT_CANDIDATES_FILE" || ! -r "$CFIP_MEASUREMENT_CANDIDATES_FILE" ]] ||
           ! part="$(cfip_observe_cli candidate-context "$CFIP_MEASUREMENT_CANDIDATES_FILE" 2>/dev/null)"; then
            printf '__INVALID_CANDIDATE_CONTEXT__'
        else
            printf '%s' "$part"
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
        if ! part="$(cfip_observe_cli candidate-context "$file" 2>/dev/null)"; then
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

# Firewall inventory probes can block in kernel netlink calls on hosts without
# privileges; keep them bounded while still running same-shell test stubs.
cfip_observe_inventory_cmd() {
    local limit="${CFIP_INVENTORY_TIMEOUT_S:-2}"
    [[ "$limit" =~ ^[1-9][0-9]+$ ]] || limit=2
    if declare -F "$1" >/dev/null 2>&1 || ! declare -F cfip_run_with_timeout >/dev/null 2>&1; then
        "$@"
    else
        cfip_run_with_timeout "$limit" "$@"
    fi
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
        if output="$(cfip_observe_inventory_cmd nft list ruleset 2>/dev/null)"; then
            if cfip_measurement_parse_nft_ruleset <<<"$output"; then rule_rc=0; else rule_rc=$?; fi
            if ((rule_rc==0)); then return 0; elif ((rule_rc>1)); then failed=1; fi
        else failed=1; fi
    fi
    if command -v iptables-save >/dev/null 2>&1; then
        attempted=1
        if output="$(cfip_observe_inventory_cmd iptables-save -t nat 2>/dev/null)"; then
            if cfip_measurement_parse_iptables_nat <<<"$output"; then rule_rc=0; else rule_rc=$?; fi
            if ((rule_rc==0)); then return 0; elif ((rule_rc>1)); then failed=1; fi
        else failed=1; fi
    fi
    if ((attempted && failed)); then return 2; fi
    return 1
}

cfip_probe_candidate_record() {
    local candidate="$1" domains_csv="$2" timeout_s="$3" output="$4" ip family probes='[]' p all_ok=true domain summary
    ip="$(cfip_observe_cli get ip <<<"$candidate")"; family="$(cfip_observe_cli get family <<<"$candidate")"
    if [[ "${CFIP_VALIDATION_MODE:-legacy}" == generic ]]; then
        cfip_vt_probe_candidate_record "$candidate" "$timeout_s" "$output"
        return $?
    fi
    IFS=',' read -r -a domains <<<"$domains_csv"
    for domain in "${domains[@]}"; do
        p="$(cfip_probe_one "$ip" "$domain" "$family" "$timeout_s")"
        probes="$(printf '%s' "$probes" | cfip_observe_cli probes-concat "$p")"
        [[ "$(cfip_observe_cli get success <<<"$p")" == true ]] || all_ok=false
    done
    summary="$(printf '%s' "$probes" | cfip_observe_cli summary)"
    printf '%s' "$candidate" | cfip_observe_cli candidate-record "$probes" "$all_ok" "$summary" | cfip_atomic_write "$output"
}

cfip_probe_candidates() {
    local input="$1" output="$2" domains_csv="$3" timeout_s="$4" concurrency="${CFIP_PROBE_CONCURRENCY:-4}" tmpdir idx=0 candidate pid f rows_source
    local -a pids=()
    [[ "$concurrency" =~ ^[1-9][0-9]*$ ]] || concurrency=4
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-probes.XXXXXX")" || return 1
    if [[ "$input" == "-" ]]; then
        rows_source="$(cat | cfip_observe_cli rows)"
    else
        rows_source="$(cfip_observe_cli rows <"$input")"
    fi
    while IFS= read -r candidate; do
        idx=$((idx+1)); cfip_probe_candidate_record "$candidate" "$domains_csv" "$timeout_s" "$tmpdir/$idx.json" & pids+=("$!")
        if ((${#pids[@]} >= concurrency)); then for pid in "${pids[@]}"; do wait "$pid" || true; done; pids=(); fi
    done <<<"$rows_source"
    if ((${#pids[@]})); then
        for pid in "${pids[@]}"; do wait "$pid" || true; done
    fi
    if ((idx==0)); then printf '[]' | cfip_atomic_write "$output"; rm -rf "$tmpdir"; return 0; fi
    for ((f=1;f<=idx;f++)); do [[ -s "$tmpdir/$f.json" ]] || printf '{}' >"$tmpdir/$f.json"; done
    cfip_observe_cli aggregate-files "$tmpdir"/*.json | cfip_atomic_write "$output"
    rm -rf "$tmpdir"
}

cfip_probe_candidates_batched() {
    local input="$1" output="$2" domains_csv="$3" timeout_s="$4" required="${5:-1}" batch_size="${6:-4}" max_count="${7:-}" tmpdir total offset=0 take part probed_json aggregate='[]' batches=0 early=false start end remaining best_rank safe_count candidates_considered probed_count avoided
    [[ -s "$input" ]] || { printf '[]\n' | cfip_atomic_write "$output"; return 0; }
    total="$(cfip_observe_cli length <"$input")"; [[ "$max_count" =~ ^[1-9][0-9]*$ ]] || max_count="$total"
    ((max_count < total)) && total="$max_count"
    [[ "$batch_size" =~ ^[1-9][0-9]*$ ]] || batch_size=4
    [[ "$required" =~ ^[1-9][0-9]*$ ]] || required=1
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-probe-batches.XXXXXX")" || return 1
    start="$(date +%s)"
    while ((offset < total)); do
        if declare -F cfip_deadline_remaining >/dev/null 2>&1; then remaining="$(cfip_deadline_remaining)"; ((remaining > 0)) || break; fi
        take="$batch_size"; ((offset+take > total)) && take=$((total-offset))
        cat "$input" | cfip_observe_cli slice "$offset" "$take" >"$tmpdir/input-$batches.json"
        probed_json="$tmpdir/probed-$batches.json"
        cfip_probe_candidates "$tmpdir/input-$batches.json" "$probed_json" "$domains_csv" "$timeout_s" || true
        aggregate="$(printf '%s' "$aggregate" | cfip_observe_cli aggregate-concat "$probed_json")"
        offset=$((offset+take)); batches=$((batches+1))
        safe_count="$(printf '%s' "$aggregate" | cfip_observe_cli safe-count)"
        best_rank="$(printf '%s' "$aggregate" | cfip_observe_cli best-rank)"
        if [[ "${CFIP_EARLY_STOP_ENABLED:-true}" == true ]] && ((safe_count >= required)); then
            if ((offset >= total)); then early=true
            else
                remaining="$(cat "$input" | cfip_observe_cli slice "$offset" "$((total-offset))")"
                if [[ "$(printf '%s' "$remaining" | cfip_observe_cli rank-within "$best_rank")" == 0 ]]; then early=true; fi
            fi
        fi
        [[ "$early" == true ]] && break
    done
    candidates_considered="$(cfip_observe_cli length <"$input")"; probed_count="$(printf '%s' "$aggregate" | cfip_observe_cli length)"; avoided=$((candidates_considered-probed_count)); end="$(date +%s)"
    printf '%s\n' "$aggregate" | cfip_atomic_write "$output"
    if [[ -n "${CFIP_PROBE_METRICS_FILE:-}" ]]; then
        cfip_observe_cli batch-metrics "$candidates_considered" "$probed_count" "$batches" "$avoided" "$((end-start))" "$early" | cfip_atomic_write "$CFIP_PROBE_METRICS_FILE"
    fi
    rm -rf "$tmpdir"
    ((probed_count > 0))
}

cfip_native_rank() {
    local input="$1" output="$2" cols_file="${CFIP_ANCHOR_COLOS_FILE:-}" tmp=""
    # Anchor colos are passed to ucode through a temporary file, never as an
    # environment JSON blob. Keep accepting the shell variable for existing
    # callers/tests, but only materialize it locally.
    if [[ -z "$cols_file" && -n "${CFIP_ANCHOR_COLOS_JSON:-}" && "${CFIP_ANCHOR_COLOS_JSON}" =~ ^\[.*\]$ ]]; then
        tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-anchor-colos.XXXXXX")" || return 1
        printf '%s' "$CFIP_ANCHOR_COLOS_JSON" >"$tmp" || { rm -f "$tmp"; return 1; }
        cols_file="$tmp"
    fi
    if [[ -n "$cols_file" ]]; then
        cat "$input" | cfip_observe_cli native-rank "$cols_file" | cfip_atomic_write "$output"
    else
        cat "$input" | cfip_observe_cli native-rank | cfip_atomic_write "$output"
    fi
    local rc=$?
    [[ -z "$tmp" ]] || rm -f "$tmp"
    return "$rc"
}

# Authoritative re-verification of the exact addresses about to be published.
# There is no intermediate service any more, so the outcome is decided by one
# round of real HTTPS probes against every configured validation target.
cfip_post_apply_probe() {
    cfip_post_apply_probe_once "$@"
}

cfip_post_apply_probe_once() {
    local selected_json="$1" domains_csv="$2" timeout_s="$3" output="$4" ip family domain probes='[]' ok=true p observed_at count=0 candidate loss throughput tmp reward_json
    [[ "$(cfip_observe_cli length <"$selected_json" 2>/dev/null || printf 0)" -gt 0 ]] || return 2
    if [[ "${CFIP_VALIDATION_MODE:-legacy}" == generic ]]; then
        local g_ok=true g_count=0 g_observed_at g_primary_ip g_tmp g_reward_json
        while IFS=$'\t' read -r ip family; do
            [[ -n "$ip" ]] || continue
            g_count=$((g_count+1))
            candidate="$(cat "$selected_json" | cfip_observe_cli lookup "$ip")"; [[ -n "$candidate" ]] || candidate='{}'
            loss="$(cfip_observe_cli loss-of "$candidate")"; throughput="$(cfip_observe_cli throughput-of "$candidate")"
            p="$(cfip_vp_probe_targets "$ip" "$family" "$timeout_s" "${CFIP_TARGETS_JSON:-[]}")"
            probes="$(printf '%s' "$probes" | cfip_observe_cli probes-concat "$p" "$loss" "$throughput")"
            [[ "$(cfip_observe_cli get success <<<"$p")" == true ]] || g_ok=false
        done < <(cfip_observe_cli tsv-rows <"$selected_json")
        ((g_count > 0)) || return 2
        g_observed_at="$(date +%s)"
        g_primary_ip="$(cat "$selected_json" | cfip_observe_cli first-ip)"
        g_tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-post-apply-outcome.XXXXXX")" || return 1
        cfip_observe_cli outcome "$CFIP_RUN_ID" "$g_primary_ip" "${CFIP_DECISION_ACTION_ID:-$g_primary_ip}" "$g_ok" "$g_observed_at" <<<"$probes" >"$g_tmp"
        if declare -F cfip_rill_reward_json >/dev/null 2>&1; then
            g_reward_json="$(cfip_rill_reward_json "$g_tmp")" || g_reward_json='{}'
            cat "$g_tmp" | cfip_observe_cli reward-patch "$g_reward_json" >"$g_tmp.next" && mv "$g_tmp.next" "$g_tmp"
        fi
        cat "$g_tmp" | cfip_atomic_write "$output"; local g_rc=$?; rm -f "$g_tmp"; [[ "$g_ok" == true ]] && return "$g_rc"; return 1
    fi
    IFS=',' read -r -a domains <<<"$domains_csv"
    while IFS=$'\t' read -r ip family; do
        [[ -n "$ip" ]] || continue
        count=$((count+1))
        candidate="$(cat "$selected_json" | cfip_observe_cli lookup "$ip")"; [[ -n "$candidate" ]] || candidate='{}'
        loss="$(cfip_observe_cli loss-of "$candidate")"; throughput="$(cfip_observe_cli throughput-of "$candidate")"
        for domain in "${domains[@]}"; do
            p="$(cfip_probe_one "$ip" "$domain" "$family" "$timeout_s")"
            probes="$(printf '%s' "$probes" | cfip_observe_cli probes-concat "$p" "$loss" "$throughput")"
            [[ "$(cfip_observe_cli get success <<<"$p")" == true ]] || ok=false
        done
    done < <(cfip_observe_cli tsv-rows <"$selected_json")
    ((count > 0)) || return 2
    observed_at="$(date +%s)"
    local primary_ip
    primary_ip="$(cat "$selected_json" | cfip_observe_cli first-ip)"
    tmp="$(mktemp "${TMPDIR:-/tmp}/cfip-post-apply-outcome.XXXXXX")" || return 1
    cfip_observe_cli outcome "$CFIP_RUN_ID" "$primary_ip" "${CFIP_DECISION_ACTION_ID:-$primary_ip}" "$ok" "$observed_at" <<<"$probes" >"$tmp"
    if declare -F cfip_rill_reward_json >/dev/null 2>&1; then
        reward_json="$(cfip_rill_reward_json "$tmp")" || reward_json='{}'
        cat "$tmp" | cfip_observe_cli reward-patch "$reward_json" >"$tmp.next" && mv "$tmp.next" "$tmp"
    fi
    cat "$tmp" | cfip_atomic_write "$output"; local rc=$?; rm -f "$tmp"; [[ "$ok" == true ]] && return "$rc"; return 1
}

# Explain a failed post-apply validation in one line: how many probes failed,
# which target refused first, and the timeout that applied. The machine reason
# stays in the transaction record; this string only feeds the run error so the
# UI and the log do not reduce everything to "validation failed".
cfip_post_apply_failure_summary() {
    local outcome="$1" limit="${2:-}" summary
    [[ -s "$outcome" && -f "$outcome" && ! -L "$outcome" ]] || return 0
    summary="$(cfip_observe_cli failure-summary <"$outcome" 2>/dev/null)" || return 0
    [[ -n "$summary" ]] || return 0
    [[ "$limit" =~ ^[1-9][0-9]*$ ]] && summary="$summary (limit ${limit}s)"
    printf '%s' "$summary"
}
