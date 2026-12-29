#!/usr/bin/env bash
# shellcheck shell=bash
# Generic validation targets: configuration contract, DNS anchors, smart
# coarse/review filtering, and read-only target auto-detection.
#
# The simple validation_domains option remains a supported input. When no
# custom validation rule is enabled, the simple probe path stays in charge; as
# soon as a custom rule is enabled, simple domains and custom rules are merged
# and every one of them must pass. Neither input is ever rewritten in UCI.

cfip_vt_lower() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }

CFIP_VT_SCHEMA_VERSION=1
CFIP_VT_MAX_TARGETS="${CFIP_VT_MAX_TARGETS:-32}"
CFIP_VT_REVIEW_EXTRA="${CFIP_VT_REVIEW_EXTRA:-2}"
CFIP_VT_SHORTLIST_MAX="${CFIP_VT_SHORTLIST_MAX:-12}"
CFIP_VT_FLAKY_RATIO="${CFIP_VT_FLAKY_RATIO:-0.35}"
CFIP_VT_DNS_ANCHOR_MAX="${CFIP_VT_DNS_ANCHOR_MAX:-32}"
CFIP_VT_TRANSPORT_PROOF_TIMEOUT="${CFIP_VT_TRANSPORT_PROOF_TIMEOUT:-30}"
CFIP_VALIDATION_TARGETS_JSON="[]"
CFIP_DNS_RESOLVER=""
: "${CFIP_VALIDATION_MODE:=legacy}"
CFIP_TARGETS_FINGERPRINT=""
CFIP_VT_LAST_ERROR=""
CFIP_VT_NORMALIZED_JSON=""

cfip_vt_is_ipv6_literal() {
    local ip="$1"
    if declare -F cfip_is_ipv6 >/dev/null 2>&1; then cfip_is_ipv6 "$ip" && return 0; return 1; fi
    [[ "$ip" == *:* && "$ip" != *[!0-9A-Fa-f:.]* ]] || return 1
    if [[ "$ip" == *.* ]]; then
        local colons="${ip//[^:]/}"
        (( ${#colons} >= 2 )) || return 1
    fi
    return 0
}
cfip_vt_is_ipv4_literal() {
    local ip="$1"
    if declare -F cfip_is_ipv4 >/dev/null 2>&1; then cfip_is_ipv4 "$ip" && return 0; return 1; fi
    [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

cfip_vt_is_ip_literal() {
    cfip_vt_is_ipv4_literal "$1" || cfip_vt_is_ipv6_literal "$1"
}

# Reject local/reserved Hosts aliases and reserved local names. A public
# hostname that also has a Hosts binding stays allowed: validation resolves it
# through the upstream DNS path and pins candidate addresses with --resolve
# instead of reading /etc/hosts.
cfip_vt_host_is_cfi_alias() {
    local host="$1" alias_list="${CFIP_HOSTS_MANAGED_ALIASES:-}"
    host="$(cfip_vt_lower "$host")"; host="${host%.}"
    case "$host" in
        cf-*.home.arpa) return 0 ;;
        *.*) ;;
        *) return 1 ;;
    esac
    case "$host" in
        *.arpa|*.local|*.localhost|*.lan|*.internal|*.home|*.invalid|*.onion|*.test|*.example) ;;
        *) return 1 ;;
    esac
    if [[ -z "$alias_list" ]] && command -v uci >/dev/null 2>&1; then
        alias_list="$(cfip_vt_hosts_alias_list)"
    fi
    local a
    for a in $alias_list; do
        [[ "$(cfip_vt_lower "$a")" == "$host" ]] && return 0
    done
    return 1
}

cfip_vt_ucode_bin() {
    local candidate="${CFIP_UCODE_BIN:-}"
    if [[ -n "$candidate" && -x "$candidate" ]]; then printf '%s' "$candidate"; return 0; fi
    candidate="$(command -v ucode 2>/dev/null || true)"
    if [[ -n "$candidate" && -x "$candidate" ]]; then printf '%s' "$candidate"; return 0; fi
    if [[ -x /usr/bin/ucode ]]; then printf '/usr/bin/ucode'; return 0; fi
    return 1
}

cfip_vt_hosts_alias_list() {
    local alias_list="${CFIP_HOSTS_MANAGED_ALIASES:-}"
    if [[ -z "$alias_list" ]] && command -v uci >/dev/null 2>&1; then
        # uci prints one list option per line as 'alias=count' tokens; keep every
        # binding, not just the first token on the line.
        alias_list="$(uci -q show cf_ip 2>/dev/null | sed -n "s/^cf_ip\.[^.]*\.binding=//p" | tr "'" '\n' | sed -n 's/=[^=]*$//p' | tr '\n' ' ')" || alias_list=""
    fi
    printf '%s' "$alias_list"
}

cfip_vt_cli() {
    local bin lib_dir name alias_list
    bin="$(cfip_vt_ucode_bin)" || { printf 'ucode is required for validation target operations'; return 1; }
    lib_dir="${CFIP_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)}"
    alias_list="$(cfip_vt_hosts_alias_list)"
    (
        if declare -F cfip_export_cfip_env >/dev/null 2>&1; then cfip_export_cfip_env; fi
        # Standalone callers (tests or early boot helpers) may not source
        # common.sh, so the ucode process still needs the module's runtime and
        # library roots explicitly exported.
        export CFIP_HOSTS_MANAGED_ALIASES="$alias_list"
        export CFIP_RUNTIME_DIR="${CFIP_RUNTIME_DIR:-/tmp/cf_ip}"
        export CFIP_LIB_DIR="$lib_dir"
        exec "$bin" "$lib_dir/cfip-report-cli.uc" "$@"
    )
}

# Runner for the cfip-validation ucode module (validation-targets-only JSON ops).
cfip_vt_vcli() {
    local bin lib_dir name alias_list
    bin="$(cfip_vt_ucode_bin)" || { printf 'ucode is required for validation target operations'; return 1; }
    lib_dir="${CFIP_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)}"
    alias_list="$(cfip_vt_hosts_alias_list)"
    (
        if declare -F cfip_export_cfip_env >/dev/null 2>&1; then cfip_export_cfip_env; fi
        # Standalone callers (tests or early boot helpers) may not source
        # common.sh, so the ucode process still needs the module's runtime and
        # library roots explicitly exported.
        export CFIP_HOSTS_MANAGED_ALIASES="$alias_list"
        export CFIP_RUNTIME_DIR="${CFIP_RUNTIME_DIR:-/tmp/cf_ip}"
        export CFIP_LIB_DIR="$lib_dir"
        exec "$bin" "$lib_dir/cfip-validation-cli.uc" "$@"
    )
}

# Normalize a JSON array of raw targets using the shared ucode implementation
# (cfip-core.uc) so the shell and status report share one normalization rule.
cfip_vt_normalize_targets() {
    local raw="${1:-[]}" out
    CFIP_VT_LAST_ERROR=""
    CFIP_VT_NORMALIZED_JSON=""
    if [[ -z "$raw" || "$raw" == "null" ]]; then raw='[]'; fi
    if ! out="$(printf '%s' "$raw" | cfip_vt_cli vt-normalize-targets 2>&1)"; then
        CFIP_VT_LAST_ERROR="$out"
        return 1
    fi
    CFIP_VT_NORMALIZED_JSON="$out"
    printf '%s' "$out"
}

# Legacy validation_domains is normalized into read-only HTTPS:443 targets.
cfip_vt_legacy_targets() {
    printf '%s' "${1:-}" | cfip_vt_cli vt-legacy-targets
}

# Merge simple validation domains and normalized custom rules.
cfip_vt_combine_targets() {
    local domains_csv="${1:-}" generic="${2:-[]}"
    cfip_vt_vcli vt-combine "$domains_csv" <<<"$generic"
}

# Returns normalized targets without credentials for UI/status output.
cfip_vt_redact_targets() {
    local targets="${1:-[]}" out
    out="$(printf '%s' "$targets" | cfip_vt_cli vt-redact-targets 2>/dev/null)" || { printf '[]'; return 0; }
    printf '%s' "$out"
}

# Canonical contract fingerprint (shared with cfip-core.uc).
cfip_vt_fingerprint() {
    local targets="${1:-[]}" resolver="${2:-}"
    cfip_vt_vcli vt-fingerprint "$resolver" <<<"$targets"
}

cfip_vt_validate_resolver() {
    local value="${1:-}" ip prefix iface
    CFIP_VT_RESOLVER_NORMALIZED=""
    value="$(printf '%s' "$value" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    if [[ -z "$value" || "$value" == auto ]]; then return 0; fi
    [[ "$value" != *[[:cntrl:]]* && "$value" != */* && "$value" != *@* ]] || return 1
    if cfip_vt_is_ipv4_literal "$value"; then
        case "$value" in 0.0.0.0|127.*|224.*|239.*|240.*|255.*) return 1 ;; esac
        local first; first="${value%%.*}"
        ((10#$first <= 223 && 10#$first >= 1)) || return 1
        CFIP_VT_RESOLVER_NORMALIZED="$value"; return 0
    fi
    if [[ "$value" == *%* ]]; then
        ip="${value%%\%*}"; iface="${value#*\%}"
        [[ -n "$iface" && "$iface" =~ ^[A-Za-z0-9_.:-]+$ ]] || return 1
    else
        ip="$value"
    fi
    cfip_vt_is_ipv6_literal "$ip" || return 1
    local lower; lower="$(cfip_vt_lower "$ip")"
    case "$lower" in ::|::1|ff*) return 1 ;; esac
    # Link-local unicast is usable only with an explicit interface scope;
    # an unscoped fe80::/10 address is ambiguous and rejected.
    if [[ "$lower" == fe80:* ]]; then
        [[ "$value" == *%* && -n "$iface" ]] || return 1
        CFIP_VT_RESOLVER_NORMALIZED="${lower}%${iface}"
        return 0
    fi
    CFIP_VT_RESOLVER_NORMALIZED="$value"
    return 0
}

# Read resolvers without changing configuration. Configured resolver wins; else
# WAN ubus DNS servers; else WAN resolv.conf.auto. Loopback is never used and
# there is no hard-coded public resolver fallback.
cfip_vt_resolvers_json() {
    local configured="${CFIP_DNS_RESOLVER:-}" resolver_json='[]' file line ip source fallback=false
    if [[ -n "$configured" ]]; then
        if cfip_vt_validate_resolver "$configured"; then
            local cip="$CFIP_VT_RESOLVER_NORMALIZED"
            local fam; fam="$( [[ "$cip" == *:* ]] && printf ipv6 || printf ipv4)"
            cfip_vt_vcli resolver-configured "$cip" "$fam"
            return 0
        fi
    fi
    # 1) Default WAN interface DNS from ubus, preserving interface order.
    if command -v ubus >/dev/null 2>&1; then
        local iface status dnslist dip dfam
        for iface in wan wan6; do
            status="$(ubus call "network.interface.${iface}" status 2>/dev/null || true)"
            [[ -n "$status" ]] || continue
            while IFS= read -r dip; do
                [[ -n "$dip" ]] || continue
                case "$dip" in 127.*|::1|0.0.0.0|::) continue ;; esac
                if cfip_vt_is_ipv4_literal "$dip" || cfip_vt_is_ipv6_literal "$dip"; then
                    dfam=ipv4; [[ "$dip" == *:* ]] && dfam=ipv6
                    resolver_json="$(cfip_vt_vcli resolver-add "$dip" "$dfam" "wan:$iface" <<<"$resolver_json")"
                fi
            done < <(cfip_vt_vcli resolver-dns-servers <<<"$status")
        done
    fi
    # 2) Fallback: WAN resolv.conf.auto. Never use loopback or a local listener.
    local resolver_count=0
    resolver_count="$(cfip_vt_vcli v-count <<<"$resolver_json")" || resolver_count=0
    if [[ "$resolver_count" -eq 0 ]]; then
        local -a conf_files=()
        read -r -a conf_files <<<"${CFIP_VT_RESOLV_CONF_AUTO:-/tmp/resolv.conf.auto}"
        for file in "${conf_files[@]}"; do
            [[ -r "$file" ]] || continue
            while read -r ip _; do
                [[ -n "$ip" ]] || continue
                case "$ip" in 127.*|::1|0.0.0.0|::) continue ;; esac
                if cfip_vt_is_ipv4_literal "$ip" || cfip_vt_is_ipv6_literal "$ip"; then
                    local fam2; fam2="$( [[ "$ip" == *:* ]] && printf ipv6 || printf ipv4)"
                    resolver_json="$(cfip_vt_vcli resolver-add "$ip" "$fam2" "wan" <<<"$resolver_json")"
                fi
            done < <(sed -n 's/^[[:space:]]*nameserver[[:space:]]\+\([^[:space:]]*\).*/\1/p' "$file" 2>/dev/null)
        done
    fi
    cfip_vt_vcli resolver-wrap "$resolver_json" "$fallback" <<<"$resolver_json"
}

cfip_vt_parse_nslookup_addresses() {
    if declare -F cfip_hosts_parse_nslookup_addresses >/dev/null 2>&1; then
        cfip_hosts_parse_nslookup_addresses
    else
        awk '
          /^Server:/ {server=1; next}
          /^Address([[:space:]]+[0-9]+)?:/ {
            if (server) {server=0; next}
            line=$0
            sub(/^Address([[:space:]]+[0-9]+)?:[[:space:]]*/, "", line)
            sub(/[[:space:]].*$/, "", line)
            sub(/#.*$/, "", line)
            if (line != "") print line
          }'
    fi
}

# Query DNS through an explicitly proven resolver. Both UDP and TCP 53 are
# proven before the query so a truncated UDP answer falling back to TCP is
# still covered; a partial proof skips the anchor.
cfip_dns_query_json() {
    local domain="$1" resolver="$2" family="$3" timeout="${4:-2}" transport_mode="${5:-native}" uid="${6:-0}" gid="${7:-0}"
    local qtype response rc=0 out addresses='[]' state invalid=""
    qtype=A; [[ "$family" == ipv6 ]] && qtype=AAAA
    if ! command -v nslookup >/dev/null 2>&1; then
        cfip_vt_vcli dns-unavailable "$domain" "$resolver" "$family"
        return 0
    fi
    local helper
    helper="$(cfip_vp_probe_exec 2>/dev/null || true)"
    if [[ "$transport_mode" == identity && -n "$helper" ]]; then
        response="$( export CFIP_DP_MODE=identity CFIP_DP_UID="$uid" CFIP_DP_GID="$gid"; cfip_vp_run nslookup -timeout="$timeout" -retry=1 -type="$qtype" "$domain" "$resolver" 2>&1 )" || rc=$?
    else
        response="$(cfip_vp_run nslookup -timeout="$timeout" -retry=1 -type="$qtype" "$domain" "$resolver" 2>&1)" || rc=$?
    fi
    if printf '%s\n' "$response" | grep -Eqi 'unrecognized option|invalid option'; then
        response="$(cfip_vp_run nslookup -type="$qtype" "$domain" "$resolver" 2>&1)" || rc=$?
    fi
    if cfip_vp_probe_exec >/dev/null 2>&1; then :; fi
    if printf '%s\n' "$response" | grep -Eqi 'timed out|no servers could be reached|connection refused|read error'; then
        state=timeout
    elif printf '%s\n' "$response" | grep -Eqi 'NXDOMAIN|NODATA|no answer|can.t find'; then
        state=negative
    else
        addresses="$(cfip_vt_parse_nslookup_addresses <<<"$response" | while read -r a; do
            [[ -n "$a" ]] || continue
            if [[ "$family" == ipv6 ]]; then cfip_vt_is_ipv6_literal "$a" && printf '%s\n' "$a"
            else cfip_vt_is_ipv4_literal "$a" && printf '%s\n' "$a"; fi
        done | cfip_vt_vcli lines-unique)"
        local addr_count=0
        addr_count="$(cfip_vt_vcli v-count <<<"$addresses")" || addr_count=0
        if [[ "$addr_count" -gt 0 ]]; then state=resolved
        elif (( rc != 0 )); then state=unavailable
        else state=negative; fi
    fi
    cfip_vt_vcli dns-result "$domain" "$resolver" "$family" "$state" "$transport_mode" "$rc" <<<"$addresses"
}

# Prove UDP/53 and TCP/53 to the resolver through the parameterized nft/route
# checker. Returns JSON; proven only when both transports are proven with the
# same execution mode. Mark needs a dedicated DNS helper and is skipped here.
_cfip_vt_dns_path_prove_live() {
    local resolver="$1" family="$2" expected_mode="${3:-}" rc_udp=0 rc_tcp=0
    local udp_json tcp_json mode_udp mode_tcp reason_udp reason_tcp result proven=false mode="" reason=""
    CFIP_DP_TARGET_MODE=""; CFIP_DP_TARGET_PROVEN=false
    local udp_out tcp_out
    if ! declare -F cfip_dp_prove_protocol_path >/dev/null 2>&1; then
        cfip_vt_vcli prove-unsupported "$resolver" "$family"
        return 0
    fi
    local famnum=4; [[ "$family" == ipv6 ]] && famnum=6
    if cfip_dp_prove_protocol_path udp 53 "$resolver" "$famnum"; then rc_udp=0; else rc_udp=$?; fi
    udp_out="$(cfip_dp_protocol_proof_json udp 53 "$resolver" "$famnum")"
    mode_udp="$CFIP_DP_TARGET_MODE"; reason_udp="$CFIP_DP_TARGET_REASON"
    if [[ "$mode_udp" != mark && "$mode_udp" != unsupported ]]; then
        if cfip_dp_prove_protocol_path tcp 53 "$resolver" "$famnum"; then rc_tcp=0; else rc_tcp=$?; fi
        tcp_out="$(cfip_dp_protocol_proof_json tcp 53 "$resolver" "$famnum")"
        mode_tcp="$CFIP_DP_TARGET_MODE"; reason_tcp="$CFIP_DP_TARGET_REASON"
    else
        mode_tcp="$mode_udp"; reason_tcp="$reason_udp"
        tcp_out="$(cfip_vt_vcli prove-tcp-placeholder tcp 53 "$resolver" "$famnum" "$mode_tcp" "$reason_tcp")"
    fi
    if [[ "$mode_udp" == native || "$mode_udp" == identity || "$mode_udp" == mark ]] \
       && [[ "$mode_tcp" == "$mode_udp" ]] && (( rc_udp == 0 && rc_tcp == 0 )); then
        if [[ "$mode_udp" == mark ]]; then
            if declare -F cfip_mark_dns_bin >/dev/null 2>&1 && cfip_mark_dns_bin >/dev/null 2>&1; then
                proven=true; mode=mark; reason=socket_mark_exempt
            else
                proven=false; mode=unsupported; reason=dns_mark_executor_unavailable
            fi
        else
            proven=true; mode="$mode_udp"
            if [[ "$mode" == native ]]; then reason=direct_egress; else reason=identity_exempt; fi
        fi
    else
        proven=false; mode=unsupported
        if [[ "$mode_udp" == unsupported ]]; then reason="$reason_udp"
        elif [[ "$mode_tcp" == unsupported ]]; then reason="$reason_tcp"
        elif [[ "$mode_udp" != "$mode_tcp" ]]; then reason=transport_mode_mismatch
        else reason=rule_semantics_uncertain; fi
    fi
    if [[ -n "$expected_mode" && "$expected_mode" != none && "$proven" == true && "$mode" != "$expected_mode" ]]; then
        proven=false; reason=path_mode_mismatch; mode=unsupported
    fi
    if [[ "$proven" == true && "$mode" == identity ]]; then
        mode="identity"
    fi
    cfip_vt_vcli prove-result "$resolver" "$family" "$proven" "$mode" "$reason" "$udp_out" "$tcp_out"
}

# Short-lived cache for proven DNS 53 direct-path results. Auto-detection is
# read-only and interactive; repeating the nft/route proof for the same
# resolver within the TTL adds ~1.5s without changing the validation contract.
# Only proven=true results are cached; failures are always re-evaluated. Set
# CFIP_VT_DNS_PROOF_CACHE_SEC=0 to disable, or point
# CFIP_VT_DNS_PROOF_CACHE_DIR elsewhere.
cfip_vt_dns_path_prove() {
    local resolver="$1" family="$2" expected_mode="${3:-}"
    local ttl="${CFIP_VT_DNS_PROOF_CACHE_SEC:-30}"
    [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=30
    (( ttl > 300 )) && ttl=300
    if (( ttl <= 0 )); then
        _cfip_vt_dns_path_prove_live "$@"
        return $?
    fi
    local cache_dir="${CFIP_VT_DNS_PROOF_CACHE_DIR:-${CFIP_RUNTIME_DIR:-/tmp/cf_ip}/dns-proof-cache}"
    local key="${resolver}|${family}|${expected_mode:-none}|${CFIP_BYPASS_PROXY:-1}|${CFIP_DP_MODE:-}|${CFIP_MEASUREMENT_RULE_FIXTURE:-}"
    local safe_key
    safe_key="$(printf '%s' "$key" | tr -c 'A-Za-z0-9._-' '_')"
    local cache_file="$cache_dir/$safe_key"
    local now issued_at cached
    now="$(date +%s)"
    if [[ -f "$cache_file" ]]; then
        IFS= read -r issued_at <"$cache_file" 2>/dev/null || issued_at=""
        if [[ "$issued_at" =~ ^[0-9]+$ ]] && (( now >= issued_at && now - issued_at <= ttl )); then
            cached="$(tail -n +2 "$cache_file" 2>/dev/null || true)"
            if [[ -n "$cached" ]]; then
                printf '%s' "$cached"
                return 0
            fi
        fi
    fi
    local result rc=0
    result="$(_cfip_vt_dns_path_prove_live "$@")" || rc=$?
    if [[ "$rc" -eq 0 && "$(cfip_vt_vcli v-get proven false <<<"$result" 2>/dev/null)" == true ]]; then
        if mkdir -p "$cache_dir" 2>/dev/null; then
            local tmp="$cache_file.$$.tmp"
            if printf '%s\n%s\n' "$now" "$result" >"$tmp" 2>/dev/null; then
                mv -f "$tmp" "$cache_file" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
            else
                rm -f "$tmp" 2>/dev/null || true
            fi
        fi
    fi
    printf '%s' "$result"
    return "$rc"
}

# Turn a resolved, public address into a protected DNS Anchor candidate. Only
# addresses actually returned by the verified upstream resolver are used; no
# neighbouring addresses are synthesized.
cfip_vt_expand_anchor() {
    local anchor="$1" family="$2" domain="$3" resolver="$4"
    if declare -F cfip_is_public_candidate >/dev/null 2>&1; then
        cfip_is_public_candidate "$anchor" || { printf '[]'; return 0; }
    fi
    cfip_vt_vcli anchor-expand "$anchor" "$family" "$domain" "$resolver"
}

# Discover DNS anchors for domain-type targets. Never throws away the target
# validation: a skipped/failed anchor is a recorded diagnostic, not an error.
cfip_vt_dns_anchor_collect() {
    local targets="${1:-${CFIP_TARGETS_JSON:-[]}}" timeout="${2:-2}"
    local resolvers_json resolvers resolver resolver_family resolver_mode=""
    local domain family result state addresses anchor_json='[]' summary_domains='[]' summary_resolvers='[]'
    local total=0 any_proven=false transport_proven_details='[]'
    local ip_type="${CFIP_IP_TYPE:-both}"
    local want4=false want6=false
    case "$ip_type" in ipv4) want4=true ;; ipv6) want6=true ;; *) want4=true; want6=true ;; esac
    if ! cfip_vt_vcli anchor-has-targets <<<"$targets" >/dev/null 2>&1; then
        cfip_vt_vcli anchor-skipped
        return 0
    fi

    resolvers_json="$(cfip_vt_resolvers_json)"
    resolvers="$(cfip_vt_vcli anchor-resolvers <<<"$resolvers_json")"
    local expected_mode="${CFIP_DP_MODE:-}"
    [[ "$expected_mode" == unsupported || "$expected_mode" == disabled ]] && expected_mode=""

    while IFS= read -r resolver; do
        [[ -n "$resolver" ]] || continue
        local rip rfam proof proven mode reason
        rip="$(cfip_vt_vcli v-get ip "" <<<"$resolver")"; rfam="$(cfip_vt_vcli v-get family "" <<<"$resolver")"
        if [[ "$rfam" == ipv6 && "$want6" != true ]] || [[ "$rfam" == ipv4 && "$want4" != true ]]; then
            # Still prove/report the path? A family excluded by ip_type is not
            # used for resolution; record skipped.
            summary_resolvers="$(cfip_vt_vcli summary-resolver-excluded "$rip" "$rfam" <<<"$summary_resolvers")"
            continue
        fi
        proof="$(cfip_vt_dns_path_prove "$rip" "$rfam" "$expected_mode" 2>/dev/null || printf '{}')"
        proven="$(cfip_vt_vcli v-get proven false <<<"$proof")"
        mode="$(cfip_vt_vcli v-get mode unsupported <<<"$proof")"
        reason="$(cfip_vt_vcli v-get reason unknown <<<"$proof")"
        transport_proven_details="$(cfip_vt_vcli v-arr-push "$proof" <<<"$transport_proven_details")"
        if [[ "$proven" != true ]]; then
            summary_resolvers="$(cfip_vt_vcli summary-resolver-skipped "$proof" <<<"$summary_resolvers")"
            continue
        fi
        any_proven=true; resolver_mode="$mode"
        local resolver_mode_local="$mode"
        local identities='null'
        if [[ "$mode" == identity ]]; then identities="$(cfip_vt_vcli v-get transports.udp.identity null <<<"$proof")"; fi
        local uid=0 gid=0
        if [[ "$identities" != null ]]; then uid="$(cfip_vt_vcli v-get uid "" <<<"$identities")"; gid="$(cfip_vt_vcli v-get gid "" <<<"$identities")"; fi
        local dproof="$proof"

        # Unique DNS-capable hostnames from enabled targets.
        while IFS= read -r domain; do
            [[ -n "$domain" ]] || continue
            while IFS= read -r family; do
                [[ -n "$family" ]] || continue
                local qfamily=ipv4; [[ "$family" == "6" ]] && qfamily=ipv6
                result="$(cfip_dns_query_json "$domain" "$rip" "$qfamily" "$timeout" "$mode" "$uid" "$gid" 2>/dev/null || printf '{}')"
                state="$(cfip_vt_vcli v-get state unavailable <<<"$result")"
                result="$(cfip_vt_vcli anchor-result-merge "$dproof" "$domain" <<<"$result")"
                summary_domains="$(cfip_vt_vcli v-arr-push "$result" <<<"$summary_domains")"
                if [[ "$state" == resolved ]]; then
                    while IFS= read -r addr; do
                        [[ -n "$addr" ]] || continue
                        if [[ "$qfamily" == ipv4 && "$want4" != true ]] || [[ "$qfamily" == ipv6 && "$want6" != true ]]; then continue; fi
                        local expanded
                        expanded="$(cfip_vt_expand_anchor "$addr" "$qfamily" "$domain" "$rip")"
                        anchor_json="$(cfip_vt_vcli anchor-merge "$expanded" <<<"$anchor_json")"
                    done < <(cfip_vt_vcli v-field-lines addresses <<<"$result")
                fi
            done < <(if [[ "$want4" == true ]]; then printf '4\n'; fi; if [[ "$want6" == true ]]; then printf '6\n'; fi)
        done < <(cfip_vt_vcli anchor-target-hosts <<<"$targets" 2>/dev/null | while IFS= read -r h; do
            [[ -n "$h" ]] || continue
            if cfip_vt_is_ipv4_literal "$h" || cfip_vt_is_ipv6_literal "$h"; then continue; fi
            printf '%s\n' "$h"
        done | sort -u)
        total="$(cfip_vt_vcli v-count <<<"$anchor_json")"
        summary_resolvers="$(cfip_vt_vcli summary-resolver-used "$proof" <<<"$summary_resolvers")"
        if (( total >= CFIP_VT_DNS_ANCHOR_MAX )); then break; fi
    done < <(cfip_vt_vcli v-lines <<<"$resolvers")

    anchor_json="$(cfip_vt_vcli anchor-truncate "$CFIP_VT_DNS_ANCHOR_MAX" <<<"$anchor_json")"
    local dom_state=positive skip_reason=""
    local resolver_count=0; resolver_count="$(cfip_vt_vcli v-count <<<"$resolvers")"
    local anchor_count=0; anchor_count="$(cfip_vt_vcli v-count <<<"$anchor_json")"
    if [[ "$resolver_count" -eq 0 ]]; then
        dom_state=skipped; skip_reason=no_dns_resolver
    elif [[ "$any_proven" != true ]]; then dom_state=skipped
    elif [[ "$anchor_count" -eq 0 ]]; then
        if cfip_vt_vcli anchor-any-state resolved <<<"$summary_domains" >/dev/null 2>&1; then dom_state=empty
        elif cfip_vt_vcli anchor-any-state "timeout,unavailable" <<<"$summary_domains" >/dev/null 2>&1; then dom_state=transport_failure
        else dom_state=negative; fi
    fi
    local fallback_flag
    fallback_flag="$(cfip_vt_vcli v-get fallback false <<<"$resolvers_json")"
    cfip_vt_vcli anchor-final "$anchor_json" "$summary_domains" "$summary_resolvers" "$fallback_flag" "$dom_state" "$skip_reason" "$anchor_count" "$transport_proven_details"
}

cfip_vt_verify_transport_paths() {
    local candidates_json="$1" targets="${2:-${CFIP_TARGETS_JSON:-[]}}"
    local -a ports=()
    local ports_json port fam result='[]' cand famnum ip
    ports_json="$(cfip_vt_vcli verify-ports <<<"$targets" 2>/dev/null || printf '[]')"
    [[ "$(cfip_vt_vcli v-count <<<"$ports_json")" -gt 0 ]] || { printf '{"success":true,"checked":0,"transports":[]}'; return 0; }
    local global_mode="${CFIP_DP_MODE:-native}" nft_snapshot="" nft_file=""
    while IFS= read -r port; do
        [[ -n "$port" ]] || continue
        while IFS= read -r ip; do
            [[ -n "$ip" ]] || continue
            if cfip_vt_is_ipv6_literal "$ip"; then famnum=6; fam=ipv6; else famnum=4; fam=ipv4; fi
            if CFIP_DP_PROBE_PROTO=tcp CFIP_DP_PROBE_PORT="$port" cfip_dp_prove_protocol_path tcp "$port" "$ip" "$famnum"; then :; fi
            result="$(cfip_vt_vcli v-arr-push "$(cfip_dp_protocol_proof_json tcp "$port" "$ip" "$famnum")" <<<"$result")"
            if [[ "${CFIP_DP_TARGET_PROVEN:-false}" != true || "${CFIP_DP_TARGET_MODE:-}" != "$global_mode" ]]; then
                cfip_vt_vcli verify-failure "$result" "$port" "${CFIP_DP_TARGET_MODE:-unsupported}" "${CFIP_DP_TARGET_REASON:-unknown}" "$global_mode"
                return 1
            fi
        done < <(cfip_vt_vcli verify-ips <<<"$candidates_json" 2>/dev/null)
    done < <(cfip_vt_vcli v-lines-raw <<<"$ports_json")
    cfip_vt_vcli verify-success "$result"
}

# ---------------------------------------------------------------------------
# Smart filtering: coarse pass over every selected candidate, then re-review of
# a colo-prioritized shortlist with extra samples and median aggregation.
# ---------------------------------------------------------------------------

cfip_vt_probe_summary_from_targets() {
    local aggregate="$1"
    cfip_vt_vcli probe-summary <<<"$aggregate"
}

cfip_vt_probe_candidate_record() {
    local candidate="$1" timeout_s="$2" output="$3"
    local ip family aggregate summary eligible
    ip="$(cfip_vt_vcli v-get ip "" <<<"$candidate")"; family="$(cfip_vt_vcli v-get family "" <<<"$candidate")"
    [[ "$family" == ipv6 ]] || family=ipv4
    aggregate="$(cfip_vp_probe_targets "$ip" "$family" "$timeout_s")"
    summary="$(cfip_vt_probe_summary_from_targets "$aggregate")"
    eligible="$(cfip_vt_vcli v-get success "" <<<"$aggregate")"
    cfip_vt_vcli candidate-record "$candidate" "$aggregate" "$summary" "$eligible" | cfip_atomic_write "$output"
}

cfip_vt_coarse_probe() {
    local input="$1" output="$2" timeout_s="${3:-5}" concurrency="${4:-${CFIP_PROBE_CONCURRENCY:-4}}"
    local tmpdir idx=0 candidate pid f reserve start_remaining
    local -a pids=()
    [[ -s "$input" ]] || { printf '[]\n' | cfip_atomic_write "$output"; return 0; }
    [[ "$concurrency" =~ ^[1-9][0-9]*$ ]] || concurrency=4
    local review_extra="${CFIP_VT_REVIEW_EXTRA:-2}"
    [[ "$review_extra" =~ ^[0-9]+$ ]] || review_extra=2
    reserve="${CFIP_VT_REVIEW_RESERVE_SEC:-0}"
    [[ "$reserve" =~ ^[0-9]+$ ]] || reserve="$timeout_s"
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-vt-coarse.XXXXXX")" || return 1
    start_remaining="$(cfip_vp_remaining_seconds)"
    while IFS= read -r candidate; do
        [[ -n "$candidate" ]] || continue
        if declare -F cfip_deadline_remaining >/dev/null 2>&1 && (( ${CFIP_MEASUREMENT_DEADLINE:-0} > 0 )); then
            local rem; rem="$(cfip_deadline_remaining)"
            (( rem > reserve )) || break
        fi
        idx=$((idx+1))
        cfip_vt_probe_candidate_record "$candidate" "$timeout_s" "$tmpdir/$idx.json" </dev/null & pid=$!
        pids+=("$pid")
        if (( ${#pids[@]} >= concurrency )); then
            for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
            pids=()
        fi
    done < <(cfip_vt_vcli v-lines <"$input" 2>/dev/null)
    for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
    if (( idx == 0 )); then rm -rf "$tmpdir"; printf '[]\n' | cfip_atomic_write "$output"; return 0; fi
    for ((f=1;f<=idx;f++)); do [[ -s "$tmpdir/$f.json" ]] || printf '{}' >"$tmpdir/$f.json"; done
    cfip_vt_vcli coarse-merge "$tmpdir"/*.json | cfip_atomic_write "$output"
    rm -rf "$tmpdir"
    (( idx > 0 ))
}

cfip_vt_inject_protected() {
    local input="$1" output="$2" protected_json="$3" budget="${4:-${CFIP_CANDIDATE_BUDGET:-128}}"
    [[ "$budget" =~ ^[1-9][0-9]*$ ]] || budget=128
    local current='[]'
    [[ -s "$input" ]] && current="$(cat "$input" 2>/dev/null || printf '[]')"
    cfip_vt_vcli inject-protected "${protected_json:-[]}" "$budget" <<<"$current" | cfip_atomic_write "$output"
}

cfip_vt_shortlist_size() {
    local ip_count="${1:-1}" want
    [[ "$ip_count" =~ ^[1-9][0-9]*$ ]] || ip_count=1
    # min(max(2 * ip_count, 4), 6)
    want=$((ip_count * 2))
    (( want < 4 )) && want=4
    (( want > 6 )) && want=6
    printf '%s' "$want"
}

cfip_vt_select_shortlist() {
    local probed_json="$1" size="$2" anchor_colos="${3:-${CFIP_ANCHOR_COLOS_JSON:-[]}}"
    [[ "$anchor_colos" =~ ^\[.*\]$ ]] || anchor_colos='[]'
    cfip_vt_vcli select-shortlist "$size" "$anchor_colos" <<<"$probed_json" 2>/dev/null
}

# Only CF-RAY colos observed this round on successful DNS Anchor candidates.
# Never read status.json, Rill or any cached colo value here.
cfip_vt_anchor_colos() {
    local probed_json="$1"
    cfip_vt_vcli anchor-colos <<<"$probed_json" 2>/dev/null || printf '[]'
}

cfip_vt_review_shortlist() {
    local coarse_file="$1" shortlist_json="$2" timeout_s="$3" output="$4"
    local extra="${CFIP_VT_REVIEW_EXTRA:-2}" flaky_ratio="${CFIP_VT_FLAKY_RATIO:-0.35}"
    [[ "$extra" =~ ^[0-9]+$ ]] || extra=2
    [[ "$flaky_ratio" =~ ^[0-9]+([.][0-9]+)?$ ]] || flaky_ratio=0.35
    local tmpdir idx=0 ip candidate f concurrency="${CFIP_PROBE_CONCURRENCY:-4}" pid remaining
    local -a pids=()
    [[ "$concurrency" =~ ^[1-9][0-9]*$ ]] || concurrency=4
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-vt-review.XXXXXX")" || return 1
    while IFS= read -r ip; do
        [[ -n "$ip" ]] || continue
        candidate="$(cfip_vt_vcli review-find "$coarse_file" "$ip" 2>/dev/null)"
        [[ -n "$candidate" ]] || continue
        remaining="$(cfip_vp_remaining_seconds)"
        # Do not start a review that cannot fit its extra probes in the shared
        # measurement deadline; it stays a low-confidence unreviewed result.
        if (( remaining <= 0 || remaining <= timeout_s )); then continue; fi
        idx=$((idx+1))
        {
            local samples='[]' s agg extra_done=0
            samples="$(cfip_vt_vcli review-samples-init <<<"$candidate")"
            local fam
            fam="$(cfip_vt_vcli v-get family "" <<<"$candidate")"
            for ((s=1; s<=extra; s++)); do
                remaining="$(cfip_vp_remaining_seconds)"
                (( remaining > 0 )) || break
                agg="$(cfip_vp_probe_targets "$ip" "$fam" "$timeout_s")"
                samples="$(cfip_vt_vcli review-samples-push "$agg" <<<"$samples")"
                extra_done=$((extra_done+1))
            done
            if (( extra_done < extra )); then
                cfip_vt_vcli review-partial "$candidate" "$samples" "$flaky_ratio" "$extra" "$extra_done" | cfip_atomic_write "$tmpdir/$idx.json"
            else
                cfip_vt_vcli review-full "$candidate" "$samples" "$flaky_ratio" "$extra" | cfip_atomic_write "$tmpdir/$idx.json"
            fi
        } </dev/null & pid=$!
        pids+=("$pid")
        if (( ${#pids[@]} >= concurrency )); then
            for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
            pids=()
        fi
    done < <(cfip_vt_vcli v-lines-raw <<<"$shortlist_json" 2>/dev/null)
    for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
    local reviewed='[]'
    local coarse_content='[]'
    for ((f=1; f<=idx; f++)); do
        [[ -s "$tmpdir/$f.json" ]] && reviewed="$(cfip_vt_vcli v-arr-push "$(cat "$tmpdir/$f.json")" <<<"$reviewed")"
    done
    # Only candidates reviewed in this round can be final results. Every other
    # coarse-pass survivor is preserved as an unreviewed low-confidence
    # fallback instead of being dropped or misrepresented as reviewed.
    printf '%s\n' "$reviewed" > "$tmpdir/reviewed.json"
    if [[ -f "$coarse_file" ]]; then coarse_content="$(cat "$coarse_file" 2>/dev/null || printf '[]')"; else coarse_content='[]'; fi
    cfip_vt_vcli review-finalize "$reviewed" <<<"$coarse_content" | cfip_atomic_write "$output"
    rm -rf "$tmpdir"
}

# Mark flaky reviewed candidates so ranking puts stable ones first without
# dropping usable capacity when no stable candidate exists.
cfip_vt_apply_flaky_penalty() {
    local input="$1" output="$2"
    cfip_vt_vcli flaky-penalty <<<"$(cat "$input" 2>/dev/null || printf '[]')" | cfip_atomic_write "$output"
}

# ---------------------------------------------------------------------------
# Read-only target auto-detection.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Read-only auto-detection. Parses a user address into a structured target,
# resolves it through a path-proven upstream resolver, then derives the
# smallest contract that is stable across the target, root and random paths.
# No configuration is written and no sensitive response header is echoed.
# ---------------------------------------------------------------------------
cfip_vt_autodetect_parse() {
    local raw="$1" text scheme="" rest idx slash authority path host port_text="" port default_port adapter=""
    text="$raw"
    text="${text#"${text%%[![:space:]]*}"}"; text="${text%"${text##*[![:space:]]}"}"
    if [[ -z "$text" ]]; then cfip_vt_vcli parse-fail invalid_input "input is required"; return 0; fi
    if [[ "$text" == *[[:space:][:cntrl:]]* ]]; then
        cfip_vt_vcli parse-fail invalid_input "input contains whitespace or control characters"; return 0
    fi
    case "$text" in *@*|*\?*|*\#*) cfip_vt_vcli parse-fail invalid_input "credentials, query strings and fragments are not accepted"; return 0 ;; esac
    if [[ "$text" == *"://"* ]]; then
        scheme="${text%%://*}"; scheme="$(cfip_vt_lower "$scheme")"
        case "$scheme" in http|https|ws|wss|grpc|grpcs) ;; *) cfip_vt_vcli parse-fail invalid_scheme "unsupported scheme"; return 0 ;; esac
        rest="${text#*://}"
    else
        rest="$text"
    fi
    authority="${rest%%/*}"
    if [[ "$rest" == */* ]]; then path="/${rest#*/}"; else path="/"; fi
    if [[ -z "$authority" ]] || (( ${#path} > 1024 )); then cfip_vt_vcli parse-fail invalid_input "host is required and path must be at most 1024 characters"; return 0; fi
    if [[ "$authority" == \[* ]]; then
        if [[ "$authority" != *"]"* ]]; then cfip_vt_vcli parse-fail invalid_host "invalid IPv6 literal"; return 0; fi
        host="${authority#\[}"; host="${host%%\]*}"
        local after="${authority#*\]}"
        if [[ -n "$after" ]]; then
            [[ "$after" == :* ]] || { cfip_vt_vcli parse-fail invalid_port "port must follow the host"; return 0; }
            port_text="${after#:}"
        fi
        if ! cfip_vt_is_ipv6_literal "$host"; then cfip_vt_vcli parse-fail invalid_host "invalid IPv6 literal"; return 0; fi
        host="$(cfip_vt_lower "$host")"
    else
        if [[ "$authority" == *:* ]]; then
            [[ "${authority#*:}" != *:* ]] || { cfip_vt_vcli parse-fail invalid_host "IPv6 addresses must use brackets"; return 0; }
            host="${authority%%:*}"; port_text="${authority#*:}"
        else
            host="$authority"
        fi
        host="$(cfip_vt_lower "$host")"; host="${host%.}"
        if [[ -z "$host" ]] || (( ${#host} > 253 )); then cfip_vt_vcli parse-fail invalid_host "host must be a valid hostname or IP literal"; return 0; fi
        if ! cfip_vt_is_ipv4_literal "$host"; then
            if [[ ! "$host" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]]; then
                cfip_vt_vcli parse-fail invalid_host "host must be a valid hostname or IP literal"; return 0
            fi
        fi
    fi
    if cfip_vt_host_is_cfi_alias "$host"; then
        cfip_vt_vcli parse-fail cfi_hosts_alias "CFI Hosts aliases cannot be validation targets"; return 0
    fi
    case "$host" in
        localhost|*.localhost|*.local|*.invalid|*.onion|*.arpa)
            cfip_vt_vcli parse-fail reserved_host "reserved local domain cannot be a validation target"; return 0 ;;
    esac
    case "$scheme" in http|ws|grpc) default_port=80 ;; *) default_port=443 ;; esac
    if [[ -n "$port_text" ]]; then
        [[ "$port_text" =~ ^[0-9]{1,5}$ ]] || { cfip_vt_vcli parse-fail invalid_port "port must be 1-65535"; return 0; }
        port="$((10#$port_text))"
    else
        port="$default_port"
    fi
    (( port >= 1 && port <= 65535 )) || { cfip_vt_vcli parse-fail invalid_port "port must be 1-65535"; return 0; }
    case "$scheme" in ws|wss|grpc|grpcs) adapter="$scheme" ;; esac
    cfip_vt_vcli parse-result "$host" "$port" "$path" "$adapter" "$scheme" "${host}:${port}${path}"
}

cfip_vt_autodetect() {
    local args="$1" parsed="" raw_input host port path forced_adapter="" scheme="" family sni resolver_arg timeout_s
    local total_budget deadline start_ts
    local samples='[]' samples_file='' notes='[]' dns_summary='{}' addresses='[]' resolved_mode=""
    local host_is_literal=false
    raw_input="$(cfip_vt_vcli v-get input "" <<<"$args")"
    if [[ -n "$raw_input" ]]; then
        parsed="$(cfip_vt_autodetect_parse "$raw_input")"
    else
        local h p pa ad sch prefix
        h="$(cfip_vt_vcli v-get host "" <<<"$args")"; p="$(cfip_vt_vcli v-get port 443 <<<"$args")"
        pa="$(cfip_vt_vcli v-get path / <<<"$args")"; ad="$(cfip_vt_vcli v-get adapter "" <<<"$args")"
        sch="$(cfip_vt_vcli v-get scheme "" <<<"$args")"
        local hfmt="$h"
        if [[ "$hfmt" == *:* && "$hfmt" != \[* ]]; then hfmt="[$hfmt]"; fi
        if [[ -n "$ad" ]]; then prefix="$ad://"
        elif [[ -n "$sch" ]]; then prefix="$sch://"
        else prefix=""
        fi
        parsed="$(cfip_vt_autodetect_parse "${prefix}${hfmt}:${p}${pa}" 2>/dev/null || printf '{}')"
        if [[ "$(cfip_vt_vcli v-get ok false <<<"$parsed" 2>/dev/null)" != true && -z "$ad" && -z "$sch" ]]; then
            parsed="$(cfip_vt_autodetect_parse "${hfmt}:${p}${pa}" 2>/dev/null || printf '{}')"
        fi
    fi
    if [[ "$(cfip_vt_vcli v-get ok false <<<"$parsed" 2>/dev/null)" != true ]]; then
        cfip_vt_vcli parse-error-passthrough <<<"$parsed" 2>/dev/null || printf '{"success":false,"errorCode":"invalid_input","error":"invalid input"}\n'
        return 0
    fi
    host="$(cfip_vt_vcli v-get host "" <<<"$parsed")"; port="$(cfip_vt_vcli v-get port "" <<<"$parsed")"
    path="$(cfip_vt_vcli v-get path "" <<<"$parsed")"; forced_adapter="$(cfip_vt_vcli v-get adapter "" <<<"$parsed")"
    scheme="$(cfip_vt_vcli v-get scheme "" <<<"$parsed")"
    family="$(cfip_vt_vcli v-get ipFamily "" <<<"$args")"
    if [[ -z "$family" ]]; then family="$(cfip_vt_vcli v-get family "" <<<"$args")"; fi
    [[ -z "$family" ]] && family=auto
    case "$family" in ipv4|ipv6|auto) ;; *) family=auto ;; esac
    sni="$(cfip_vt_vcli v-get sni "" <<<"$args")"; sni="$(cfip_vt_lower "$sni")"; sni="${sni%.}"
    if [[ -n "$sni" ]]; then
        if [[ "$sni" == *:* ]] || [[ ! "$sni" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]]; then
            printf '{"success":false,"errorCode":"invalid_sni","error":"sni must be a DNS hostname"}\n'; return 0
        fi
    fi
    timeout_s="$(cfip_vt_vcli v-get timeoutSec 4 <<<"$args")"
    [[ "$timeout_s" =~ ^[0-9]+$ ]] && (( timeout_s >= 1 && timeout_s <= 30 )) || timeout_s=4
    local max_total="${CFIP_VT_AUTODETECT_TOTAL_SEC:-30}"
    [[ "$max_total" =~ ^[0-9]+$ ]] && (( max_total >= 1 && max_total <= 60 )) || max_total=30
    start_ts="$(date +%s)"; deadline=$(( start_ts + max_total ))
    samples_file="$(mktemp "${TMPDIR:-/tmp}/cfip-autodetect.XXXXXX")" || { printf '{"success":false,"errorCode":"measurement_executor_failed","error":"temp file unavailable"}\n'; return 0; }
    : >"$samples_file"

    _cfip_auto_rem() {
        local now r=$(( deadline - $(date +%s) ))
        (( r < 0 )) && r=0
        printf '%s' "$r"
    }
    _cfip_auto_add_sample() {
        local phase="$1" rec="$2"
        [[ -n "$rec" ]] || return 0
        cfip_vt_vcli auto-sample-add "$phase" <<<"$rec" >>"$samples_file" 2>/dev/null || true
    }
    _cfip_auto_load_samples() {
        samples="$(cfip_vt_vcli auto-load-samples "$samples_file" 2>/dev/null || printf '[]')"
    }
    _cfip_auto_safe() {
        local json="$1"
        cfip_vt_vcli auto-safe-record <<<"$json"
    }
    _cfip_auto_fail() {
        local code="$1" msg="$2" tls_avail="${3:-false}" uncertain="${4:-false}" suggestion="null"
        if [[ -n "$host" ]]; then
            suggestion="$(cfip_vt_vcli auto-suggestion "$host" "$port" "$path" "$scheme" "$family")"
        fi
        local safe_samples
        [[ -n "$samples_file" ]] && _cfip_auto_load_samples
        safe_samples="$(cfip_vt_vcli auto-safe-samples <<<"$samples")"
        local out
        out="$(cfip_vt_vcli auto-fail "$code" "$msg" "$tls_avail" "$uncertain" "$host" "$port" "$path" "$dns_summary" "$suggestion" "$safe_samples" "$notes")"
        [[ -n "$samples_file" ]] && rm -f "$samples_file"
        printf '%s\n' "$out"
    }
    host_is_literal=false
    if cfip_vt_is_ip_literal "$host"; then host_is_literal=true; fi

    # --- Resolver selection and explicit, path-proven direct DNS queries. ---
    local resolver_valid=true resolver_used="" resolver_source="" resolver_explicit=false
    resolver_arg="$(cfip_vt_vcli v-get resolver "" <<<"$args")"
    [[ -z "$resolver_arg" ]] && resolver_arg="${CFIP_DNS_RESOLVER:-}"
    [[ -z "$resolver_arg" ]] && resolver_arg="$(cfip_vt_vcli v-get dnsResolver "" <<<"$args")"
    resolver_arg="${resolver_arg#"${resolver_arg%%[![:space:]]*}"}"; resolver_arg="${resolver_arg%"${resolver_arg##*[![:space:]]}"}"
    if [[ "$resolver_arg" == auto ]]; then resolver_arg=""; fi
    if [[ -n "$resolver_arg" ]]; then
        resolver_explicit=true
        if cfip_vt_validate_resolver "$resolver_arg"; then
            resolver_used="$CFIP_VT_RESOLVER_NORMALIZED"; resolver_source=configured
        else
            resolver_valid=false
            _cfip_auto_fail invalid_resolver "the configured upstream DNS resolver is invalid"
            return 0
        fi
    fi
    local expected_mode="${CFIP_DP_MODE:-}"
    [[ "$expected_mode" == unsupported || "$expected_mode" == disabled ]] && expected_mode=""
    if [[ "$host_is_literal" == true ]]; then
        local lfam=ipv4; [[ "$host" == *:* ]] && lfam=ipv6
        if [[ "$family" != auto && "$family" != "$lfam" ]]; then
            _cfip_auto_fail resolution_failed "host family does not match the requested IP family"
            return 0
        fi
        family="$lfam"
        addresses="$(cfip_vt_vcli auto-literal-addresses "$host" "$lfam")"
        dns_summary="$(cfip_vt_vcli auto-literal-summary "$host" <<<"$addresses")"
    else
        local candidates='[]' dns_proofs='[]' dns_domains='[]' chosen_proof='null'
        if [[ "$resolver_explicit" == true ]]; then
            local rfam=ipv4; [[ "$resolver_used" == *:* ]] && rfam=ipv6
            candidates="$(cfip_vt_vcli auto-configured-candidates "$resolver_used" "$rfam")"
        else
            candidates="$(cfip_vt_vcli anchor-resolvers <<<"$(cfip_vt_resolvers_json 2>/dev/null || printf '[]')")"
        fi
        local cand_count=0; cand_count="$(cfip_vt_vcli v-count <<<"$candidates")"
        if [[ "$cand_count" -eq 0 ]]; then
            dns_summary='{"literal":false,"state":"unavailable","error":"no_dns_resolver","resolvers":[],"queries":[]}'
            _cfip_auto_fail resolution_failed "no upstream DNS resolver is configured or provided by the WAN"
            return 0
        fi
        local want4=true want6=true
        case "$family" in ipv4) want6=false ;; ipv6) want4=false ;; esac
        local resolver_entry rip rfam proof proven mode uid gid addrs_state query_failed=false any_negative=false
        while IFS= read -r resolver_entry; do
            [[ -n "$resolver_entry" ]] || continue
            rip="$(cfip_vt_vcli v-get ip "" <<<"$resolver_entry")"; rfam="$(cfip_vt_vcli v-get family ipv4 <<<"$resolver_entry")"
            if [[ "$rfam" == ipv6 && "$want6" != true ]] || [[ "$rfam" == ipv4 && "$want4" != true ]]; then continue; fi
            if (( $(_cfip_auto_rem) <= 0 )); then query_failed=true; continue; fi
            proof="$(cfip_vt_dns_path_prove "$rip" "$rfam" "$expected_mode" 2>/dev/null || printf '{}')"
            proven="$(cfip_vt_vcli v-get proven false <<<"$proof")"
            mode="$(cfip_vt_vcli v-get mode unsupported <<<"$proof")"
            dns_proofs="$(cfip_vt_vcli v-arr-push "$proof" <<<"$dns_proofs")"
            if [[ "$proven" != true ]]; then
                if [[ "$resolver_explicit" == true ]]; then
                    dns_summary="$(cfip_vt_vcli auto-proof-failed-summary <<<"$proof")"
                    _cfip_auto_fail dns_path_unsupported "unable to resolve through direct DNS: UDP/TCP 53 path is not proven"
                    return 0
                fi
                continue
            fi
            uid=0; gid=0
            if [[ "$mode" == identity ]]; then
                uid="$(cfip_vt_vcli v-get transports.udp.identity.uid "" <<<"$proof")"
                gid="$(cfip_vt_vcli v-get transports.udp.identity.gid "" <<<"$proof")"
                [[ "$uid" == "" ]] && uid="$(cfip_vt_vcli v-get identity.uid 0 <<<"$proof")"
                [[ "$gid" == "" ]] && gid="$(cfip_vt_vcli v-get identity.gid 0 <<<"$proof")"
            fi
            local fam_list='[]' qfam qres qstate raw_addresses filtered state=negative
            [[ "$want4" == true ]] && fam_list="$(cfip_vt_vcli v-arr-push '{"family":"ipv4","qtype":"A"}' <<<"$fam_list")"
            [[ "$want6" == true ]] && fam_list="$(cfip_vt_vcli v-arr-push '{"family":"ipv6","qtype":"AAAA"}' <<<"$fam_list")"
            local queries='[]' addr_json='[]' any_query_success=false any_negative=false any_filtered=false all_failed=true
            local -a addr_items=() dns_q_pids=()
            local addr_seen='|'
            local qdir=''
            qdir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-dnsq.XXXXXX" 2>/dev/null || true)"
            if [[ -z "$qdir" ]]; then
                dns_summary='{"literal":false,"state":"unavailable","error":"measurement_executor_failed","resolvers":[],"queries":[]}'
                _cfip_auto_fail measurement_executor_failed "temp directory unavailable for DNS queries"
                return 0
            fi
            # A and AAAA are independent; launch both at once and collect in
            # the original ipv4 -> ipv6 order.
            while IFS=$'\t' read -r qfam _qtype; do
                [[ -n "$qfam" ]] || continue
                local rem; rem="$(_cfip_auto_rem)"
                if (( rem <= 0 )); then
                    cfip_vt_vcli auto-budget-query "$host" >"$qdir/$qfam.json" 2>/dev/null || printf '{}' >"$qdir/$qfam.json"
                else
                    local qt="$timeout_s"; (( qt > rem )) && qt="$rem"; (( qt < 1 )) && qt=1
                    (
                        local qres_local
                        qres_local="$(cfip_dns_query_json "$host" "$rip" "$qfam" "$qt" "$mode" "$uid" "$gid" 2>/dev/null || printf '{}')"
                        printf '%s' "$qres_local" >"$qdir/$qfam.json"
                    ) &
                    dns_q_pids+=("$!")
                fi
            done < <(cfip_vt_vcli v-lines-tsv "family,qtype" <<<"$fam_list")
            local qpid
            for qpid in "${dns_q_pids[@]}"; do wait "$qpid" 2>/dev/null || true; done
            while IFS=$'\t' read -r qfam _qtype; do
                [[ -n "$qfam" ]] || continue
                qres="$(cat "$qdir/$qfam.json" 2>/dev/null || true)"
                [[ -n "$qres" ]] || qres='{}'
                qstate="$(cfip_vt_vcli v-get state unavailable <<<"$qres")"
                queries="$(cfip_vt_vcli v-arr-push "$qres" <<<"$queries")"
                if [[ "$qstate" == resolved ]]; then
                    all_failed=false; any_query_success=true
                    raw_addresses="$(cfip_vt_vcli v-field-lines addresses <<<"$qres")"
                    while IFS= read -r a; do
                        [[ -n "$a" ]] || continue
                        if declare -F cfip_is_public_candidate >/dev/null 2>&1 && ! cfip_is_public_candidate "$a"; then
                            any_filtered=true; continue
                        fi
                        if [[ "$addr_seen" == *"|$a|"* ]]; then continue; fi
                        addr_seen+="$a|"
                        addr_items+=("$(printf '{"ip":"%s","family":"%s","origin":"resolved","protected":true}' "$a" "$qfam")")
                    done <<<"$raw_addresses"
                elif [[ "$qstate" == negative ]]; then
                    all_failed=false; any_negative=true
                elif [[ "$qstate" == timeout || "$qstate" == unavailable ]]; then
                    :
                fi
            done < <(cfip_vt_vcli v-lines-tsv "family,qtype" <<<"$fam_list")
            rm -rf "$qdir" 2>/dev/null || true
            local addr_count="${#addr_items[@]}"
            if (( addr_count > 0 )); then
                local addr_joined
                addr_joined="$(IFS=,; printf '%s' "${addr_items[*]}")"
                addr_json="[$addr_joined]"
            fi
            if [[ "$any_query_success" == true && "$addr_count" -eq 0 && "$any_filtered" == true ]]; then state=filtered
            elif [[ "$addr_count" -gt 0 ]]; then state=resolved
            elif [[ "$any_negative" == true ]]; then state=negative
            elif [[ "$all_failed" == true ]]; then state=unavailable
            else state=unavailable; fi
            local domain_summary
            domain_summary="$(cfip_vt_vcli auto-domain-summary "$host" "$rip" "$state" <<<"$queries")"
            dns_domains="$(cfip_vt_vcli v-arr-push "$domain_summary" <<<"$dns_domains")"
            if [[ "$state" == resolved ]]; then
                addresses="$addr_json"; resolver_used="$rip"; resolver_source="$(cfip_vt_vcli v-get source wan <<<"$resolver_entry")"
                resolved_mode="$mode"; chosen_proof="$proof"
                all_failed=false
                break
            fi
            if [[ "$state" == negative ]]; then
                dns_summary="$(cfip_vt_vcli auto-negative-summary "$host" "$queries" "$dns_proofs" "$rip" "$mode")"
                _cfip_auto_fail resolution_failed "upstream DNS returned a negative answer for the target host"
                return 0
            fi
            if [[ "$state" == filtered ]]; then
                dns_summary="$(cfip_vt_vcli auto-filtered-summary "$host" "$queries" "$dns_proofs" "$rip" "$mode")"
                if [[ "$resolver_explicit" == true ]]; then
                    _cfip_auto_fail resolution_failed "all resolved addresses were rejected as non-public"
                    return 0
                fi
            fi
        done < <(cfip_vt_vcli v-lines <<<"$candidates")
        local addr_total=0; addr_total="$(cfip_vt_vcli v-count <<<"$addresses")"
        if [[ "$addr_total" -eq 0 ]]; then
            local existing_state; existing_state="$(cfip_vt_vcli v-get state "" <<<"$dns_summary")"
            if [[ "$existing_state" == "" ]]; then
                dns_summary="$(cfip_vt_vcli auto-unavailable-summary "$host" "$dns_domains" "$dns_proofs" "$resolver_used")"
            fi
            _cfip_auto_fail resolution_failed "target host could not be resolved through the verified resolver"
            return 0
        fi
        dns_summary="$(cfip_vt_vcli auto-resolved-summary "$host" "$dns_domains" "$dns_proofs" "$resolver_used" "$resolver_source" "$resolved_mode" <<<"$addresses")"
    fi

    local base_sni="$sni"
    if [[ -z "$base_sni" ]] && [[ "$host_is_literal" == false ]]; then base_sni="$host"; fi
    local mk_base mk_dns_anchor=true
    [[ "$host_is_literal" == true ]] && mk_dns_anchor=false
    mk_base="$(cfip_vt_vcli auto-mk-base "$host" "$base_sni" "$port" "$family" "$mk_dns_anchor")"

    local forced="$forced_adapter"
    local base_tls=true
    case "$forced" in ws|grpc) base_tls=false ;; wss|grpcs) base_tls=true ;; *)
        if [[ "$scheme" == http ]]; then base_tls=false; elif [[ "$scheme" == https ]]; then base_tls=true; fi ;;
    esac

    local -a reachable_ips=() reachable_fams=() cand_ips=() cand_fams=()
    local max_ips="${CFIP_VT_AUTODETECT_IPS:-4}" tried=0
    local _aip _afam
    while IFS=$'\t' read -r _aip _afam; do
        [[ -n "$_aip" ]] || continue
        cand_ips+=("$_aip"); cand_fams+=("$_afam")
    done < <(cfip_vt_vcli v-lines-tsv "ip,family" <<<"$addresses")
    local cand_idx=0 cand_total="${#cand_ips[@]}" budget_expired=false
    local tcp_t
    tcp_t="$(cfip_vt_vcli auto-target tcp "" / "" "" "[]" "" tcp <<<"$mk_base")"
    while (( cand_idx < cand_total && tried < max_ips && ${#reachable_ips[@]} < 2 )); do
        if (( $(_cfip_auto_rem) <= 0 )); then
            _cfip_auto_fail measurement_budget "auto-detection exceeded its total time budget"
            return 0
        fi
        local batch_end=$(( cand_idx + 2 ))
        (( batch_end > cand_total )) && batch_end=$cand_total
        local cap_left=$(( max_ips - tried ))
        (( batch_end - cand_idx > cap_left )) && batch_end=$(( cand_idx + cap_left ))
        local tcp_dir
        tcp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-tcpq.XXXXXX" 2>/dev/null || true)"
        if [[ -z "$tcp_dir" ]]; then
            _cfip_auto_fail measurement_executor_failed "temp directory unavailable for TCP checks"
            return 0
        fi
        local -a tcp_pids=()
        local j="$cand_idx"
        while (( j < batch_end )); do
            local bip="${cand_ips[$j]}" bfam="${cand_fams[$j]}"
            local rrem tcp_to="$timeout_s"
            rrem="$(_cfip_auto_rem)"
            if (( rrem <= 0 )); then budget_expired=true; batch_end="$j"; break; fi
            (( tcp_to > rrem )) && tcp_to="$rrem"; (( tcp_to < 1 )) && tcp_to=1
            (
                local trec
                trec="$(CFIP_VP_CAPTURE_HEADERS=0 cfip_vp_probe_target "$bip" "$bfam" "$tcp_t" "$tcp_to")"
                printf '%s' "$trec" >"$tcp_dir/$j.json"
            ) &
            tcp_pids+=("$!")
            j=$(( j + 1 ))
        done
        local tcp_pid
        for tcp_pid in "${tcp_pids[@]}"; do wait "$tcp_pid" 2>/dev/null || true; done
        local rec
        j="$cand_idx"
        while (( j < batch_end )); do
            rec="$(cat "$tcp_dir/$j.json" 2>/dev/null || true)"
            _cfip_auto_add_sample tcp "$rec"
            tried=$(( tried + 1 ))
            if [[ "$(cfip_vt_vcli v-get success "" <<<"$rec")" == true ]]; then
                if (( ${#reachable_ips[@]} < 2 )); then
                    reachable_ips+=("${cand_ips[$j]}"); reachable_fams+=("${cand_fams[$j]}")
                fi
            fi
            j=$(( j + 1 ))
        done
        rm -rf "$tcp_dir" 2>/dev/null || true
        cand_idx=$batch_end
        if [[ "$budget_expired" == true ]]; then
            _cfip_auto_fail measurement_budget "auto-detection exceeded its total time budget"
            return 0
        fi
    done
    if (( ${#reachable_ips[@]} == 0 )); then
        _cfip_auto_fail tcp_unreachable "no resolved address accepted a TCP connection"
        return 0
    fi
    local chosen_ip="${reachable_ips[0]}" chosen_family="${reachable_fams[0]}"

    _cfip_auto_probe_record() {
        local ip="$1" fam="$2" target="$3" timeout="$4" rem rec_to rec
        rem="$(_cfip_auto_rem)"
        if (( rem <= 0 )); then
            local t_adapter t_level
            t_adapter="$(cfip_vt_vcli v-get adapter "" <<<"$target")"
            t_level="$(cfip_vt_vcli v-get validationLevel "" <<<"$target")"
            rec="$(cfip_vp_record_json "$ip" "$fam" "$host" autodetect "$host" "$t_adapter" "$host" "$port" false measurement_budget 124 0 0 0 0 0 "" "$ip" unavailable false false "" "" "$t_level")"
        else
            rec_to="$timeout"; (( rec_to > rem )) && rec_to="$rem"; (( rec_to < 1 )) && rec_to=1
            rec="$(CFIP_VP_CAPTURE_HEADERS=1 cfip_vp_probe_target "$ip" "$fam" "$target" "$rec_to")"
        fi
        printf '%s' "$rec"
    }
    _cfip_auto_probe() {
        local ip="$1" fam="$2" target="$3" timeout="$4" phase="$5" rec
        rec="$(_cfip_auto_probe_record "$ip" "$fam" "$target" "$timeout")"
        _cfip_auto_add_sample "$phase" "$rec"
        printf '%s' "$rec"
    }
    local auto_par_dir=''
    local -a auto_pids=()
    _cfip_auto_par_init() {
        auto_pids=()
        auto_par_dir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-autodetect-par.XXXXXX")" || return 1
        return 0
    }
    _cfip_auto_par_launch() {
        local key="$1" ip="$2" fam="$3" target="$4" to="$5"
        local out="$auto_par_dir/$key.json"
        ( _cfip_auto_probe_record "$ip" "$fam" "$target" "$to" >"$out" 2>/dev/null ) &
        auto_pids+=("$!")
    }
    _cfip_auto_par_wait() {
        local pid
        if (( ${#auto_pids[@]} > 0 )); then
            for pid in "${auto_pids[@]}"; do wait "$pid" 2>/dev/null || true; done
        fi
        auto_pids=()
    }
    _cfip_auto_par_take() {
        local key="$1" rec=''
        [[ -s "$auto_par_dir/$key.json" ]] && rec="$(cat "$auto_par_dir/$key.json")"
        printf '%s' "$rec"
    }
    _cfip_auto_par_cleanup() {
        if [[ -n "$auto_par_dir" ]]; then rm -rf "$auto_par_dir" 2>/dev/null || true; fi
        auto_par_dir=''
    }
    _cfip_auto_sig() {
        cfip_vt_vcli auto-sig <<<"$1"
    }
    _cfip_auto_marks_tls() {
        # A response that arrived after the TLS layer proves the handshake
        # completed, even when the higher-level protocol did not match.
        if [[ "$(cfip_vt_vcli v-get success false <<<"$1")" == true ]]; then return 0; fi
        case "$(cfip_vt_vcli v-get errorClass "" <<<"$1")" in
            http_status_mismatch|ws_upgrade_missing|ws_accept_mismatch|http2_unsupported|grpc_no_response|http2_required|header_mismatch|content_type_mismatch|redirect_mismatch) return 0 ;;
        esac
        return 1
    }

    local tls_available=false http_adapter= grpc_adapter= ws_adapter=
    if [[ "$base_tls" == true ]]; then http_adapter=https; grpc_adapter=grpcs; ws_adapter=wss
    else http_adapter=http; grpc_adapter=grpc; ws_adapter=ws; fi

    local miss_path="/cfi-probe-$(date +%s)-$RANDOM"
    local b_target='{}' b_root='{}' b_miss='{}' effective_http="$http_adapter" effective_tls="$base_tls"
    local baseline_ok=false baseline_distinct=false
    local detected_adapter="" detected_path="$path" detected_status='[]' detected_ctp="" detected_method="GET" detected_httpv="1.1"
    local detected_level="http-status" last_record='{}'; local grpc_failed_code="" grpc_no_response=false grpc_catch_all=false ws_catch_all=false
    local grpc_rec='{}' ws_rec='{}' ws_catch='{}' grpc_catch='{}'
    _cfip_auto_tls_probe() {
        (( $(_cfip_auto_rem) > 0 )) || return 0
        local tr to="$timeout_s" t; tr="$(_cfip_auto_rem)"; (( to > tr )) && to="$tr"; (( to < 1 )) && to=1
        local tls_t tls_rec
        tls_t="$(cfip_vt_vcli auto-target tls "$port" / "" "" "[]" "" tls <<<"$mk_base")"
        tls_rec="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$tls_t" "$to" tls)"
        [[ "$(cfip_vt_vcli v-get success "" <<<"$tls_rec")" == true ]] && tls_available=true
        return 0
    }

    # --- Staged bounded parallel protocol detection. ---
    # DNS/TCP are prerequisites; the protocol probes then run in two bounded
    # rounds (max 3 concurrent connections). The first round asks the cheap
    # protocol questions; the confirmed branch runs its missing-path and
    # second-IP checks together in the second round, and all other probes are
    # skipped.
    local ws_needed=false
    case "$forced" in ws|wss) ws_needed=true ;; '') ws_needed=true ;; esac
    local baseline_allowed=true
    case "$forced" in ws|wss|grpc|grpcs) baseline_allowed=false ;; esac
    local grpc_needed=false
    case "$forced" in grpc|grpcs) grpc_needed=true ;; '') grpc_needed=true ;; esac

    local auto_ws_target='' auto_http_target='' auto_grpc_target=''
    if [[ "$ws_needed" == true ]]; then
        auto_ws_target="$(cfip_vt_vcli auto-target "$ws_adapter" "$port" "$path" GET 1.1 '[101]' "" ws-upgrade <<<"$mk_base")"
    fi
    if [[ "$baseline_allowed" == true ]]; then
        auto_http_target="$(cfip_vt_vcli auto-target "$http_adapter" "" "$path" GET 1.1 '["100-599"]' "" http-status <<<"$mk_base")"
    fi
    if [[ "$grpc_needed" == true ]]; then
        auto_grpc_target="$(cfip_vt_vcli auto-target "$grpc_adapter" "$port" "$path" POST "" '[200]' application/grpc grpc-h2 <<<"$mk_base")"
    fi

    if ! _cfip_auto_par_init; then
        _cfip_auto_fail measurement_executor_failed "temp directory unavailable" false
        return 0
    fi
    if [[ "$ws_needed" == true ]]; then
        _cfip_auto_par_launch r1_ws "$chosen_ip" "$chosen_family" "$auto_ws_target" "$timeout_s"
    fi
    if [[ "$baseline_allowed" == true ]]; then
        _cfip_auto_par_launch r1_http "$chosen_ip" "$chosen_family" "$auto_http_target" "$timeout_s"
    fi
    if [[ "$grpc_needed" == true ]]; then
        _cfip_auto_par_launch r1_grpc "$chosen_ip" "$chosen_family" "$auto_grpc_target" "$timeout_s"
    fi
    _cfip_auto_par_wait
    local r1_ws='{}' r1_http='{}' r1_grpc='{}'
    [[ "$ws_needed" == true ]] && r1_ws="$(_cfip_auto_par_take r1_ws)"
    [[ "$baseline_allowed" == true ]] && r1_http="$(_cfip_auto_par_take r1_http)"
    [[ "$grpc_needed" == true ]] && r1_grpc="$(_cfip_auto_par_take r1_grpc)"
    _cfip_auto_par_cleanup

    local ws_selected=false grpc_selected=false
    local ws_stab_rec='' ws_stab_phase='' grpc_stab_rec='' grpc_stab_phase=''
    local http_stab_rec='' http_stab_phase='' http_stab_target=''
    local ws_stab_multi=false grpc_stab_multi=false http_stab_multi=false

    # --- WebSocket branch (Round 2 runs missing-path + stability together). ---
    if [[ "$ws_needed" == true ]]; then
        ws_rec="$r1_ws"
        _cfip_auto_add_sample ws "$ws_rec"
        if [[ "$ws_adapter" == wss ]] && _cfip_auto_marks_tls "$ws_rec"; then tls_available=true; fi
        if [[ "$(cfip_vt_vcli v-get success "" <<<"$ws_rec")" == true ]]; then
            local auto_ws_miss_target auto_ws_final_target
            auto_ws_miss_target="$(cfip_vt_vcli auto-target "$ws_adapter" "$port" "$miss_path" GET 1.1 '[101]' "" ws-upgrade <<<"$mk_base")"
            auto_ws_final_target="$(cfip_vt_vcli auto-target "$ws_adapter" "$port" "$path" GET 1.1 '[101]' "" ws-upgrade <<<"$mk_base")"
            if ! _cfip_auto_par_init; then
                _cfip_auto_fail measurement_executor_failed "temp directory unavailable" false
                return 0
            fi
            _cfip_auto_par_launch r2_ws_miss "$chosen_ip" "$chosen_family" "$auto_ws_miss_target" "$timeout_s"
            if (( ${#reachable_ips[@]} >= 2 )); then
                ws_stab_multi=true; ws_stab_phase='stability-second-ip'
                _cfip_auto_par_launch r2_ws_stab "${reachable_ips[1]}" "${reachable_fams[1]}" "$auto_ws_final_target" "$timeout_s"
            else
                ws_stab_phase='stability-repeat'
                _cfip_auto_par_launch r2_ws_stab "$chosen_ip" "$chosen_family" "$auto_ws_final_target" "$timeout_s"
            fi
            _cfip_auto_par_wait
            ws_catch="$(_cfip_auto_par_take r2_ws_miss)"
            ws_stab_rec="$(_cfip_auto_par_take r2_ws_stab)"
            _cfip_auto_par_cleanup
            _cfip_auto_add_sample ws-missing "$ws_catch"
            local wcatch_code; wcatch_code="$(cfip_vt_vcli v-get httpCode 0 <<<"$ws_catch")"
            if [[ "$(cfip_vt_vcli v-get success "" <<<"$ws_catch")" == true || "$wcatch_code" == 101 ]]; then
                ws_catch_all=true
                notes="$(cfip_vt_vcli v-arr-push-str ws_catch_all_101 <<<"$notes")"
            else
                _cfip_auto_add_sample "$ws_stab_phase" "$ws_stab_rec"
                local wok; wok="$(cfip_vt_vcli v-get success "" <<<"$ws_stab_rec")"
                if [[ "$ws_stab_multi" == true ]]; then
                    if [[ "$wok" != true ]]; then
                        local werr; werr="$(cfip_vt_vcli v-get errorClass "" <<<"$ws_stab_rec")"
                        if [[ "$werr" == measurement_budget || "$werr" == timeout ]]; then
                            _cfip_auto_fail measurement_budget "the second resolved IP could not be verified within the time budget" "$tls_available" true
                        else
                            _cfip_auto_fail multi_ip_mismatch "the validation contract did not match on a second resolved IP" "$tls_available" true
                        fi
                        return 0
                    fi
                elif [[ "$wok" != true ]]; then
                    _cfip_auto_fail unstable "the validation contract was not stable on repeat confirmation" "$tls_available" true
                    return 0
                fi
                detected_adapter="$ws_adapter"; detected_level="ws-upgrade"; detected_status='[101]'; detected_method="GET"; detected_httpv="1.1"; detected_ctp=""; last_record="$ws_rec"
                ws_selected=true
            fi
        elif [[ "$forced" == ws || "$forced" == wss ]]; then
            local wserr; wserr="$(cfip_vt_vcli v-get errorClass ws_upgrade_missing <<<"$ws_rec")"
            [[ "$ws_adapter" == wss ]] && _cfip_auto_tls_probe
            _cfip_auto_fail "$wserr" "the forced WebSocket adapter did not complete a 101 Upgrade handshake" "$tls_available"
            return 0
        fi
    fi
    if [[ "$ws_selected" != true && "$ws_catch_all" == true && ( "$forced" == ws || "$forced" == wss ) ]]; then
        _cfip_auto_fail path_indistinguishable "random paths also return 101; the target path cannot be distinguished" "$tls_available" true
        return 0
    fi

    # --- gRPC branch (Round 2 runs missing-path + stability together). ---
    if [[ "$ws_selected" != true && "$grpc_needed" == true ]]; then
        if [[ "$(cfip_vt_vcli v-get success "" <<<"$r1_grpc")" == true ]]; then
            grpc_rec="$r1_grpc"
            _cfip_auto_add_sample grpc "$grpc_rec"
            if [[ "$grpc_adapter" == grpcs ]] && _cfip_auto_marks_tls "$grpc_rec"; then tls_available=true; fi
            local auto_grpc_miss_target auto_grpc_final_target
            auto_grpc_miss_target="$(cfip_vt_vcli auto-target "$grpc_adapter" "$port" "$miss_path" POST "" '[200]' application/grpc grpc-h2 <<<"$mk_base")"
            auto_grpc_final_target="$(cfip_vt_vcli auto-target "$grpc_adapter" "$port" "$path" POST "" '[200]' application/grpc grpc-h2 <<<"$mk_base")"
            if ! _cfip_auto_par_init; then
                _cfip_auto_fail measurement_executor_failed "temp directory unavailable" false
                return 0
            fi
            _cfip_auto_par_launch r2_grpc_miss "$chosen_ip" "$chosen_family" "$auto_grpc_miss_target" "$timeout_s"
            if (( ${#reachable_ips[@]} >= 2 )); then
                grpc_stab_multi=true; grpc_stab_phase='stability-second-ip'
                _cfip_auto_par_launch r2_grpc_stab "${reachable_ips[1]}" "${reachable_fams[1]}" "$auto_grpc_final_target" "$timeout_s"
            else
                grpc_stab_phase='stability-repeat'
                _cfip_auto_par_launch r2_grpc_stab "$chosen_ip" "$chosen_family" "$auto_grpc_final_target" "$timeout_s"
            fi
            _cfip_auto_par_wait
            grpc_catch="$(_cfip_auto_par_take r2_grpc_miss)"
            grpc_stab_rec="$(_cfip_auto_par_take r2_grpc_stab)"
            _cfip_auto_par_cleanup
            _cfip_auto_add_sample grpc-missing "$grpc_catch"
            if [[ "$(cfip_vt_vcli v-get success "" <<<"$grpc_catch")" == true ]]; then
                grpc_catch_all=true
                notes="$(cfip_vt_vcli v-arr-push-str grpc_catch_all_200 <<<"$notes")"
                _cfip_auto_fail path_indistinguishable "random paths also return a gRPC response; the target path cannot be distinguished" "$tls_available" true
                return 0
            fi
            _cfip_auto_add_sample "$grpc_stab_phase" "$grpc_stab_rec"
            local gok; gok="$(cfip_vt_vcli v-get success "" <<<"$grpc_stab_rec")"
            local gmatch=true
            if [[ "$grpc_stab_multi" == true ]]; then
                local g2_ct; g2_ct="$(cfip_vt_vcli v-get 'responseHeaders.content-type' "" <<<"$grpc_stab_rec" | tr 'A-Z' 'a-z')"
                [[ "$g2_ct" == application/grpc* ]] || gmatch=false
                if [[ "$gok" != true || "$gmatch" != true ]]; then
                    local gerr; gerr="$(cfip_vt_vcli v-get errorClass "" <<<"$grpc_stab_rec")"
                    if [[ "$gok" != true && ( "$gerr" == measurement_budget || "$gerr" == timeout ) ]]; then
                        _cfip_auto_fail measurement_budget "the second resolved IP could not be verified within the time budget" "$tls_available" true
                    else
                        _cfip_auto_fail multi_ip_mismatch "the validation contract did not match on a second resolved IP" "$tls_available" true
                    fi
                    return 0
                fi
            elif [[ "$gok" != true ]]; then
                _cfip_auto_fail unstable "the validation contract was not stable on repeat confirmation" "$tls_available" true
                return 0
            fi
            detected_adapter="$grpc_adapter"; detected_level="grpc-h2"; detected_status='[200]'; detected_method="POST"; detected_httpv="2"; detected_ctp="application/grpc"; last_record="$grpc_rec"
            grpc_selected=true
        else
            grpc_failed_code="$(cfip_vt_vcli v-get errorClass "" <<<"$r1_grpc")"
            if [[ "$grpc_failed_code" == grpc_no_response ]]; then grpc_no_response=true; notes="$(cfip_vt_vcli v-arr-push-str grpc_no_response <<<"$notes")"; fi
            if [[ "$forced" == grpc || "$forced" == grpcs ]]; then
                _cfip_auto_add_sample grpc "$r1_grpc"
                [[ "$grpc_adapter" == grpcs ]] && _cfip_auto_tls_probe
                if [[ "$grpc_failed_code" == http2_unsupported || "$grpc_failed_code" == http2_required || "$grpc_failed_code" == adapter_unsupported ]]; then
                    _cfip_auto_fail http2_unsupported "HTTP/2 support is required for the forced gRPC adapter" "$tls_available"
                elif [[ "$grpc_failed_code" == grpc_no_response || "$grpc_failed_code" == timeout ]]; then
                    _cfip_auto_fail grpc_no_response "gRPC returned no response headers within the budget" "$tls_available" true
                else
                    _cfip_auto_fail "${grpc_failed_code:-http_status_mismatch}" "the forced gRPC adapter did not return HTTP/2 200 application/grpc" "$tls_available"
                fi
                return 0
            fi
        fi
    fi

    # --- HTTP branch and fallback when no protocol feature was confirmed. ---
    if [[ "$ws_selected" != true && "$grpc_selected" != true && "$baseline_allowed" == true ]]; then
        b_target="$r1_http"
        _cfip_auto_add_sample baseline-target "$b_target"
        local btarget_code; btarget_code="$(cfip_vt_vcli v-get httpCode 0 <<<"$b_target")"
        local http_target_ok=false
        if [[ "$(cfip_vt_vcli v-get success "" <<<"$b_target")" == true && "$btarget_code" -ge 100 ]]; then http_target_ok=true; fi
        if [[ "$http_target_ok" == true ]]; then
            if ! _cfip_auto_par_init; then
                _cfip_auto_fail measurement_executor_failed "temp directory unavailable" false
                return 0
            fi
            if [[ "$path" == "/" ]]; then b_root="$b_target"; else
                local auto_http_root_target
                auto_http_root_target="$(cfip_vt_vcli auto-target "$http_adapter" "$port" / GET 1.1 '["100-599"]' "" http-status <<<"$mk_base")"
                _cfip_auto_par_launch r2_http_root "$chosen_ip" "$chosen_family" "$auto_http_root_target" "$timeout_s"
            fi
            local auto_http_miss_target
            auto_http_miss_target="$(cfip_vt_vcli auto-target "$http_adapter" "$port" "$miss_path" GET 1.1 '["100-599"]' "" http-status <<<"$mk_base")"
            _cfip_auto_par_launch r2_http_miss "$chosen_ip" "$chosen_family" "$auto_http_miss_target" "$timeout_s"
            http_stab_target="$(cfip_vt_vcli auto-target "$http_adapter" "$port" "$path" GET 1.1 "[$btarget_code]" "" http-status <<<"$mk_base")"
            if (( ${#reachable_ips[@]} >= 2 )); then
                http_stab_multi=true; http_stab_phase='stability-second-ip'
                _cfip_auto_par_launch r2_http_stab "${reachable_ips[1]}" "${reachable_fams[1]}" "$http_stab_target" "$timeout_s"
            else
                http_stab_phase='stability-repeat'
                _cfip_auto_par_launch r2_http_stab "$chosen_ip" "$chosen_family" "$http_stab_target" "$timeout_s"
            fi
            _cfip_auto_par_wait
            if [[ "$path" != "/" ]]; then b_root="$(_cfip_auto_par_take r2_http_root)"; fi
            b_miss="$(_cfip_auto_par_take r2_http_miss)"
            http_stab_rec="$(_cfip_auto_par_take r2_http_stab)"
            _cfip_auto_par_cleanup
            if [[ "$path" != "/" ]]; then _cfip_auto_add_sample baseline-root "$b_root"; fi
            _cfip_auto_add_sample baseline-missing "$b_miss"
        fi
        if [[ "$grpc_needed" == true ]]; then
            _cfip_auto_add_sample grpc "$r1_grpc"
        fi
        # If no scheme was forced and HTTPS transport was unavailable on an
        # explicit port, try plaintext HTTP on that same port once.
        if [[ -z "$scheme" && "$scheme" != http && "$base_tls" == true ]] && [[ "$(cfip_vt_vcli v-get success "" <<<"$b_target")" != true ]]; then
            local berr; berr="$(cfip_vt_vcli v-get errorClass "" <<<"$b_target")"
            if [[ "$berr" == tls_handshake_failed || "$berr" == certificate_invalid || "$berr" == http_or_transport || "$berr" == timeout ]]; then
                local hb
                hb="$(cfip_vt_vcli auto-target http "$port" "$path" GET 1.1 '["100-599"]' "" http-status <<<"$mk_base")"
                local httprec; httprec="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$hb" 2 plain-http-fallback)"
                if [[ "$(cfip_vt_vcli v-get success "" <<<"$httprec")" == true ]]; then
                    effective_http=http; effective_tls=false; http_adapter=http; grpc_adapter=grpc; ws_adapter=ws
                    b_target="$httprec"
                    local hroot
                    hroot="$(cfip_vt_vcli auto-target http "$port" / GET 1.1 '["100-599"]' "" http-status <<<"$mk_base")"
                    if [[ "$path" == "/" ]]; then b_root="$b_target"; else b_root="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$hroot" 2 baseline-root-http)"; fi
                    local hmiss
                    hmiss="$(cfip_vt_vcli auto-target http "$port" "$miss_path" GET 1.1 '["100-599"]' "" http-status <<<"$mk_base")"
                    b_miss="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$hmiss" 2 baseline-missing-http)"
                    http_stab_rec=''
                fi
            fi
        fi
        btarget_code="$(cfip_vt_vcli v-get httpCode 0 <<<"$b_target")"
        if [[ "$(cfip_vt_vcli v-get success "" <<<"$b_target")" == true && "$btarget_code" -ge 100 ]]; then baseline_ok=true; fi
        if [[ "$effective_http" == https && "$(cfip_vt_vcli v-get success "" <<<"$b_target")" == true ]]; then tls_available=true; fi
        local sig_t sig_r sig_m
        sig_t="$(_cfip_auto_sig "$b_target")"; sig_r="$(_cfip_auto_sig "$b_root")"; sig_m="$(_cfip_auto_sig "$b_miss")"
        if [[ "$baseline_ok" == true ]]; then
            if [[ "$path" == "/" ]]; then
                [[ "$sig_t" != "$sig_m" ]] && baseline_distinct=true
            else
                [[ "$sig_t" != "$sig_r" && "$sig_t" != "$sig_m" ]] && baseline_distinct=true
            fi
        fi
        last_record="$b_target"
        if [[ "$(cfip_vt_vcli v-get errorClass "" <<<"$r1_grpc")" == http2_unsupported || "$grpc_failed_code" == http2_unsupported || "$grpc_failed_code" == adapter_unsupported ]]; then
            if [[ "$forced" != ws && "$forced" != wss ]]; then
                _cfip_auto_fail http2_unsupported "the active measurement executor does not provide HTTP/2 support"
                return 0
            fi
        fi
        if [[ "$grpc_catch_all" == true ]]; then
            _cfip_auto_fail path_indistinguishable "random paths also return a gRPC response; the target path cannot be distinguished" "$tls_available" true
            return 0
        fi
        if [[ -z "$detected_adapter" ]]; then
            if [[ "$baseline_ok" == true && "$baseline_distinct" == true ]]; then
                local code; code="$(cfip_vt_vcli v-get httpCode "" <<<"$b_target")"
                detected_adapter="$effective_http"; detected_level="http-status"; detected_status="[$code]"; detected_method="GET"; detected_httpv="1.1"; detected_ctp=""; last_record="$b_target"
            elif [[ "$grpc_no_response" == true ]]; then
                if [[ "$baseline_ok" == true && "$baseline_distinct" == true ]]; then
                    local code; code="$(cfip_vt_vcli v-get httpCode "" <<<"$b_target")"
                    detected_adapter="$effective_http"; detected_level="http-status"; detected_status="[$code]"; detected_method="GET"; detected_httpv="1.1"; detected_ctp=""; last_record="$b_target"
                else
                    [[ "$base_tls" == true && "$tls_available" != true ]] && _cfip_auto_tls_probe
                    _cfip_auto_fail grpc_no_response "gRPC returned no response headers and the HTTP baseline did not confirm a rule" "$tls_available" true
                    return 0
                fi
            elif [[ "$baseline_ok" == true && "$baseline_distinct" != true ]]; then
                _cfip_auto_fail path_indistinguishable "the target path returns the same fallback response as the root and random paths" "$tls_available" true
                return 0
            else
                local tls_t tls_rec
                tls_t="$(cfip_vt_vcli auto-target tls "$port" / "" "" "[]" "" tls <<<"$mk_base")"
                tls_rec="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$tls_t" "$timeout_s" tls)"
                [[ "$(cfip_vt_vcli v-get success "" <<<"$tls_rec")" == true ]] && tls_available=true
                _cfip_auto_fail path_indistinguishable "the target path could not be distinguished from the fallback responses" "$tls_available" true
                return 0
            fi
        fi
        if [[ -n "$http_stab_rec" && "$detected_adapter" == "$http_adapter" ]]; then
            _cfip_auto_add_sample "$http_stab_phase" "$http_stab_rec"
            local hok hmatch=true
            hok="$(cfip_vt_vcli v-get success "" <<<"$http_stab_rec")"
            local f2_code lr_code
            f2_code="$(cfip_vt_vcli v-get httpCode 0 <<<"$http_stab_rec")"; lr_code="$(cfip_vt_vcli v-get httpCode 0 <<<"$last_record")"
            [[ "$f2_code" == "$lr_code" ]] || hmatch=false
            if [[ "$http_stab_multi" == true ]]; then
                if [[ "$hok" != true || "$hmatch" != true ]]; then
                    local herr; herr="$(cfip_vt_vcli v-get errorClass "" <<<"$http_stab_rec")"
                    if [[ "$hok" != true && ( "$herr" == measurement_budget || "$herr" == timeout ) ]]; then
                        _cfip_auto_fail measurement_budget "the second resolved IP could not be verified within the time budget" "$tls_available" true
                    else
                        _cfip_auto_fail multi_ip_mismatch "the validation contract did not match on a second resolved IP" "$tls_available" true
                    fi
                    return 0
                fi
            elif [[ "$hok" != true ]]; then
                _cfip_auto_fail unstable "the validation contract was not stable on repeat confirmation" "$tls_available" true
                return 0
            fi
        fi
    fi
    if [[ -z "$detected_adapter" ]]; then
        _cfip_auto_fail path_indistinguishable "no validation contract could be confirmed" "$tls_available" true
        return 0
    fi

    # --- Stability fallback for contracts detected outside the staged branches. ---
    if [[ "$ws_selected" != true && "$grpc_selected" != true && -z "$http_stab_rec" ]]; then
        local final_target final_rec second_ip
        final_target="$(cfip_vt_vcli auto-target "$detected_adapter" "$port" "$detected_path" "$detected_method" "$detected_httpv" "$detected_status" "$detected_ctp" "$detected_level" <<<"$mk_base")"
        if (( ${#reachable_ips[@]} >= 2 )); then
            second_ip="${reachable_ips[1]}"
            local final_rec2; final_rec2="$(_cfip_auto_probe "$second_ip" "${reachable_fams[1]}" "$final_target" "$timeout_s" stability-second-ip)"
            local ok2; ok2="$(cfip_vt_vcli v-get success "" <<<"$final_rec2")"
            local match2=true
            if [[ "$detected_adapter" == http || "$detected_adapter" == https ]]; then
                local f2_code lr_code
                f2_code="$(cfip_vt_vcli v-get httpCode 0 <<<"$final_rec2")"; lr_code="$(cfip_vt_vcli v-get httpCode 0 <<<"$last_record")"
                [[ "$f2_code" == "$lr_code" ]] || match2=false
            elif [[ "$detected_adapter" == grpc || "$detected_adapter" == grpcs ]]; then
                local f2_ct; f2_ct="$(cfip_vt_vcli v-get 'responseHeaders.content-type' "" <<<"$final_rec2" | tr 'A-Z' 'a-z')"
                [[ "$f2_ct" == application/grpc* ]] || match2=false
            fi
            if [[ "$ok2" != true || "$match2" != true ]]; then
                local second_err; second_err="$(cfip_vt_vcli v-get errorClass "" <<<"$final_rec2")"
                if [[ "$ok2" != true && ( "$second_err" == measurement_budget || "$second_err" == timeout ) ]]; then
                    _cfip_auto_fail measurement_budget "the second resolved IP could not be verified within the time budget" "$tls_available" true
                else
                    _cfip_auto_fail multi_ip_mismatch "the validation contract did not match on a second resolved IP" "$tls_available" true
                fi
                return 0
            fi
        else
            local final_rec_rep
            final_rec_rep="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$final_target" "$timeout_s" stability-repeat)"
            if [[ "$(cfip_vt_vcli v-get success "" <<<"$final_rec_rep")" != true ]]; then
                _cfip_auto_fail unstable "the validation contract was not stable on repeat confirmation" "$tls_available" true
                return 0
            fi
        fi
    fi

    local config_json cfg_final err_code="" validated="" median_latency sample_count sample_successes
    config_json="$(cfip_vt_vcli auto-config "$detected_adapter" "$detected_path" "$detected_status" "$detected_ctp" "$detected_method" "$detected_httpv" "$detected_level" <<<"$mk_base")"
    # Call directly (not in a command substitution): CFIP_VT_LAST_ERROR is set
    # inside cfip_vt_normalize_targets and must survive into this shell so the
    # failure reason is not replaced by the generic derived_config_invalid.
    if cfip_vt_normalize_targets "$(cfip_vt_vcli auto-wrap-array <<<"$config_json")" >/dev/null; then
        validated="$CFIP_VT_NORMALIZED_JSON"
    else
        err_code="${CFIP_VT_LAST_ERROR:-derived_config_invalid}"
    fi
    if [[ -n "$err_code" || -z "$validated" ]]; then
        _cfip_auto_fail derived_config_invalid "${err_code:-derived_config_invalid}" "$tls_available"
        return 0
    fi
    cfg_final="$(cfip_vt_vcli auto-cfg-final <<<"$validated")"
    _cfip_auto_load_samples
    local stats_json
    stats_json="$(cfip_vt_vcli auto-sample-stats "$detected_adapter" <<<"$samples")"
    sample_successes="$(cfip_vt_vcli v-get successes 0 <<<"$stats_json")"
    sample_count="$(cfip_vt_vcli v-get count 0 <<<"$stats_json")"
    median_latency="$(cfip_vt_vcli v-get median "" <<<"$stats_json")"
    local safe_headers
    safe_headers="$(cfip_vt_vcli auto-safe-headers <<<"$last_record" 2>/dev/null || printf '{}')"
    local safe_samples
    safe_samples="$(cfip_vt_vcli auto-safe-samples <<<"$samples")"
    local elapsed=$(( $(_cfip_auto_rem) ))
    elapsed=$(( max_total - elapsed ))
    local summary_resolver="$resolver_used" summary_resolver_source="$resolver_source"
    if [[ "$host_is_literal" == true ]]; then summary_resolver=""; summary_resolver_source="literal"; fi
    [[ -n "$samples_file" ]] && rm -f "$samples_file"
    local cfg_final_port
    cfg_final_port="$(cfip_vt_vcli v-get port "$port" <<<"$cfg_final")"
    local latency_arg="$median_latency"; [[ -z "$latency_arg" ]] && latency_arg="null"
    cfip_vt_vcli auto-final "$cfg_final" "$detected_adapter" "$detected_level" "$safe_samples" "$b_miss" "$notes" "$dns_summary" "$latency_arg" "$summary_resolver" "$summary_resolver_source" "$sample_count" "$sample_successes" "$chosen_ip" "$cfg_final_port" "$safe_headers" "$elapsed" "$tls_available"
}
cfip_vt_status_summary_json() {
    local targets="${1:-${CFIP_TARGETS_JSON:-[]}}" mode="${2:-${CFIP_VALIDATION_MODE:-legacy}}" resolver="${3:-${CFIP_DNS_RESOLVER:-}}"
    local fp="${CFIP_VALIDATION_TARGETS_FINGERPRINT:-${CFIP_TARGETS_FINGERPRINT:-}}"
    printf '%s' "$(cfip_vt_redact_targets "$targets")" | cfip_vt_vcli status-summary "$mode" "$resolver" "$fp"
}