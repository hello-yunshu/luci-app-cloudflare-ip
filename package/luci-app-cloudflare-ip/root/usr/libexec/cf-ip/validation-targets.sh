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

# Reject CFI's own Hosts aliases and reserved local names. CFI-Hosts aliases
# are identifiable from the documented cf-*.home.arpa convention and from any
# configured Hosts binding list; both are read only.
cfip_vt_host_is_cfi_alias() {
    local host="$1" alias_list="${CFIP_HOSTS_MANAGED_ALIASES:-}"
    host="$(cfip_vt_lower "$host")"; host="${host%.}"
    case "$host" in
        cf-*.home.arpa) return 0 ;;
    esac
    if [[ -z "$alias_list" ]] && declare -F uci >/dev/null 2>&1; then
        alias_list="$(uci -q show cf_ip 2>/dev/null | sed -n "s/^cf_ip\.[^.]*\.binding='\\([^=]*\\)=.*/\\1/p" | tr '\\n' ' ')" || alias_list=""
    fi
    local a
    for a in $alias_list; do
        [[ "$(cfip_vt_lower "$a")" == "$host" ]] && return 0
    done
    return 1
}

cfip_vt_normalize_program() {
    cat <<'JQ'
def oneof($a): . as $x | any($a[]; .==$x);
def isnum: type=="number";
def intlike: isnum and .==floor;
def digits: type=="string" and ((explode) as $c | ($c|length)>0 and all($c[]; .>=48 and .<=57));
def token: type=="string" and ((explode) as $c | ($c|length)>0 and ($c|length)<=64 and
    all($c[]; (.>=48 and .<=57) or (.>=65 and .<=90) or (.>=97 and .<=122) or .==45));
def printable: type=="string" and ((explode) as $c | all($c[]; .>=32 and .!=127));
def ishexchars: type=="string" and ((explode) as $c | all($c[]; (.>=48 and .<=57) or (.>=65 and .<=70) or (.>=97 and .<=102)));
def ipv4_ok:
    type=="string" and ((split(".")) as $p
    | ($p|length)==4 and all($p[]; digits and (length<=3) and (tonumber<=255)));
def ipv6_shape:
    type=="string" and length>=2 and length<=64 and contains(":")
    and (split("::")|length)<=2;
def hostname_ok:
    type=="string" and length>=1 and length<=253 and (endswith(".")|not)
    and ((explode) | all(.[]; (.>=48 and .<=57) or (.>=97 and .<=122) or .==45 or .==46))
    and ((split(".")) | all(.[]; length>=1 and length<=63 and (.[0:1]!="-") and (.[(length-1):]!="-")));
def host_ok:
    if type!="string" then false
    else
      ascii_downcase as $h
      | if ($h|length)<1 or ($h|length)>253 then false
        elif (($h|explode|all(.[]; (.>=48 and .<=57) or (.>=97 and .<=122) or .==45 or .==46 or .==58))|not) then false
        elif ipv4_ok then true
        elif ipv6_shape then true
        elif hostname_ok then true
        else false end
    end;
def status_entry_ok:
    if isnum then (intlike and .>=100 and .<=599)
    elif type=="string" then
        (.=="1xx" or .=="2xx" or .=="3xx" or .=="4xx" or .=="5xx")
        or (length==3 and (explode|all(.[]; .>=48 and .<=57)) and (tonumber>=100 and tonumber<=599))
        or ((split("-")) as $p | ($p|length)==2 and ($p[0]|digits) and ($p[1]|digits)
            and ($p[0]|length)==3 and ($p[1]|length)==3
            and ($p[0]|tonumber)>=100 and ($p[1]|tonumber)<=599
            and ($p[0]|tonumber)<=($p[1]|tonumber))
    else false end;
def header_name_ok: token and ((ascii_downcase) | oneof(["host","connection","upgrade","content-length","transfer-encoding","authorization","proxy-authorization","cookie","set-cookie","x-api-key","api-key","x-auth-token","sec-websocket-key","sec-websocket-version","te"]) | not);

. as $in
| if ($in|type)!="object" then {ok:false,error:"target must be an object"} else
  (if has("enabled") then (.enabled == true) else true end) as $enabled
  | ((.adapter // "https") | if type=="string" then ascii_downcase else "" end) as $adapter
  | ($adapter | oneof(["http","https","ws","wss","grpc","grpcs","tls","tcp"])) as $adapter_ok
  | ((.adapter // "https") | if type=="string" then ascii_downcase else "" end) as $adapter_l
  | (if $adapter_l=="http" or $adapter_l=="ws" or $adapter_l=="grpc" then 80 else 443 end) as $def_port
  | (.port // $def_port) as $port_raw
  | (if ($port_raw|type)=="string" and ($port_raw|digits) then ($port_raw|tonumber) else $port_raw end) as $port
  | ((.host // "") | if type=="string" then (ascii_downcase | if endswith(".") then .[0:(length-1)] else . end) else "" end) as $host
  | ((.path // "/") | tostring) as $path_raw
  | (if ($adapter_l=="tcp" or $adapter_l=="tls") then "/" else (if $path_raw=="" then "/" else $path_raw end) end) as $path
  | ((.method // (if $adapter_l=="grpc" or $adapter_l=="grpcs" then "POST" elif $adapter_l=="ws" or $adapter_l=="wss" then "GET" else "GET" end)) | tostring | ascii_upcase) as $method_raw
  | (if ($adapter_l=="tcp" or $adapter_l=="tls") then "" else $method_raw end) as $method
  | ((.ipFamily // "auto") | tostring | ascii_downcase) as $family
  | ((.httpVersion // "auto") | tostring | ascii_downcase) as $httpv
  | ((.expectedStatus) // (if $adapter_l=="http" or $adapter_l=="https" then ["200-499"]
        elif $adapter_l=="ws" or $adapter_l=="wss" then [101]
        elif $adapter_l=="grpc" or $adapter_l=="grpcs" then [200] else [] end)) as $expected
  | (if has("expectContentTypePrefix") then (.expectContentTypePrefix | if .==null then "" else tostring end)
     else (if $adapter_l=="grpc" or $adapter_l=="grpcs" then "application/grpc" else "" end) end) as $ctp_raw
  | ((.sni // "") | if type=="string" then (ascii_downcase | if endswith(".") then .[0:(length-1)] else . end) else "" end) as $sni_raw
  | (if has("timeoutSec") and .timeoutSec!=null then .timeoutSec else null end) as $timeout
  | ((.auth // {"mode":"none"}) | if type=="object" then . else {} end) as $auth
  | (($auth.mode // "none") | tostring | ascii_downcase) as $auth_mode
  | ((.headers // {}) | if type=="object" then (. as $h | reduce keys[] as $k ({}; . + {($k): ($h[$k]|tostring)})) else null end) as $headers
  | ((.expectHeader // null)) as $eh
  | (if has("dnsAnchor") then (.dnsAnchor == true) else (($host|ipv4_ok|not) and ($host|ipv6_shape|not)) end) as $dns_anchor
  | ((.alpn // []) | if type=="array" then map(tostring) else [] end) as $alpn
  | ((.subprotocol // "") | if type=="string" then . else "" end) as $subprotocol
  | (if has("name") and (.name!=null) and ((.name|tostring|length)>0) then (.name|tostring) else ($host + ":" + ($port|tostring)) end) as $name_raw
  | ([
      (if $adapter_ok then null else "adapter must be one of http, https, ws, wss, grpc, grpcs, tls, tcp" end),
      (if ($host|host_ok) then null else "host must be a valid hostname or IP literal" end),
      (if ($port|isnum and intlike and .>=1 and .<=65535) then null else "port must be 1-65535" end),
      (if ($family|oneof(["auto","ipv4","ipv6"])) then null else "ipFamily must be auto, ipv4 or ipv6" end),
      (if ($path|length)>=1 and ($path|length)<=1024 and ($path[0:1]=="/") and ($path|printable) and (($path|explode)|all(.[]; .!=32)) then null else "path must start with / and contain no spaces/control characters" end),
      (if ($adapter_l=="tcp" or $adapter_l=="tls") then null
       elif (($adapter_l=="ws" or $adapter_l=="wss") and $method=="GET") then null
       elif (($adapter_l=="grpc" or $adapter_l=="grpcs") and $method=="POST") then null
       elif (($adapter_l=="http" or $adapter_l=="https") and ($method|oneof(["GET","HEAD","POST","PUT","OPTIONS"]))) then null
       else "method is not supported for this adapter" end),
      (if ($httpv|oneof(["auto","1.1","2"])) then null else "httpVersion must be auto, 1.1 or 2" end),
      (if ($expected|type)!="array" or ($expected|length)>8 or all($expected[]; status_entry_ok)|not then "expectedStatus contains an invalid status or range"
       elif ($expected|length)==0 and ($adapter_l|oneof(["http","https","ws","wss","grpc","grpcs"])) then "expectedStatus must contain at least one status or range"
       else null end),
      (if ($ctp_raw|length)<=64 and ($ctp_raw|printable) then null else "expectContentTypePrefix is invalid" end),
      (if ($timeout==null) then null
       elif (($timeout|isnum) and ($timeout|intlike) and $timeout>=1 and $timeout<=30) then null
       else "timeoutSec must be an integer between 1 and 30" end),
      (if ($sni_raw=="") then null
       elif ($sni_raw|hostname_ok) and (($sni_raw|ipv4_ok)|not) then null
       else "sni must be a valid DNS hostname" end),
      (if ($headers|type)=="object" then
         if (($headers|length)<=16 and all($headers|keys[]; .|header_name_ok) and all($headers[]; printable and length<=512)) then null else "headers contain a forbidden name or invalid value" end
       else "headers must be an object" end),
      (if $eh==null then null
       elif ($eh|type)=="object" and (($eh.name//"")|tostring|token) and (($eh.contains//"")|tostring|printable) then null
       else "expectHeader requires a token name and printable contains" end),
      (if ($alpn|all(.[]; oneof(["h2","http/1.1"]))) then null else "alpn may only contain h2 and http/1.1" end),
      (if ($subprotocol=="" or (($subprotocol|length)<=128 and ($subprotocol|printable))) then null else "subprotocol is invalid" end),
      (if $auth_mode=="none" then null
       elif (($auth_mode=="basic" or $auth_mode=="digest")
             and (($auth.username // "")|type)=="string" and (($auth.username // "")|length)>=1 and (($auth.username // "")|length)<=128
             and (($auth.username // "")|printable) and (($auth.username // "")|contains(":")|not)
             and (($auth.password // "")|type)=="string" and (($auth.password // "")|printable) and (($auth.password // "")|length)<=256) then null
       else "auth mode basic/digest requires username and printable password" end),
      (if ($name_raw|length)>=1 and ($name_raw|length)<=64 and ($name_raw|printable) then null else "name is invalid" end)
    ] | map(select(.!=null))) as $errors
  | if ($errors|length)>0 then {ok:false,error:$errors[0]} else
      {
        ok:true,
        target: {
          id: (if ($in.id|type)=="string" then $in.id else "" end),
          name: $name_raw,
          enabled: $enabled,
          host: $host,
          port: $port,
          adapter: $adapter_l,
          ipFamily: $family,
          path: $path,
          method: (if $method=="" then null else $method end),
          httpVersion: (if ($adapter_l=="http" or $adapter_l=="https") then $httpv else null end),
          expectedStatus: ($expected | map(if type=="string" then (if length==3 and (explode|all(.[]; .>=48 and .<=57)) then tonumber else . end) else . end)),
          expectContentTypePrefix: (if $ctp_raw=="" then null else $ctp_raw end),
          expectHeader: (if $eh==null then null else {name:($eh.name|tostring),contains:(($eh.contains//"")|tostring)} end),
          headers: $headers,
          sni: (if $sni_raw=="" then (if (($host|hostname_ok) and ($host|ipv4_ok|not) and ($host|ipv6_shape|not)) then $host else null end) else $sni_raw end),
          alpn: ($alpn | unique),
          timeoutSec: $timeout,
          dnsAnchor: $dns_anchor,
          subprotocol: (if $subprotocol=="" then null else $subprotocol end),
          auth: (if $auth_mode=="none" then {mode:"none"}
                 else {mode:$auth_mode,username:$auth.username,password:($auth.password // "")} end),
          validationLevel: (if $adapter_l=="tcp" then "tcp"
                            elif $adapter_l=="tls" then "tls"
                            elif $adapter_l=="ws" or $adapter_l=="wss" then "ws-upgrade"
                            elif $adapter_l=="grpc" or $adapter_l=="grpcs" then "grpc-h2"
                            else "http-status" end)
        }
      }
    end
end
JQ
}

cfip_vt_valid_id() {
    local id="$1"
    [[ "$id" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]
}

cfip_vt_auto_id() {
    local target="$1" key
    key="$(jq -c '{host,port,adapter,path,ipFamily}' <<<"$target" | sha256sum | awk '{print substr($1,1,8)}')"
    printf 't-%s' "$key"
}

# Normalize a JSON array of raw targets. Duplicate or missing ids get a
# deterministic id derived from the contract (never from a mutable label).
cfip_vt_normalize_targets() {
    local raw="${1:-[]}" program out='[]' item norm out_count=0 n
    CFIP_VT_LAST_ERROR=""
    CFIP_VT_NORMALIZED_JSON=""
    if [[ -z "$raw" || "$raw" == "null" ]]; then raw='[]'; fi
    if ! jq -e 'type=="array"' <<<"$raw" >/dev/null 2>&1; then
        CFIP_VT_LAST_ERROR="validation_targets must be a JSON array"; return 1
    fi
    n="$(jq 'length' <<<"$raw")" || { CFIP_VT_LAST_ERROR="validation_targets is unreadable"; return 1; }
    if (( n > CFIP_VT_MAX_TARGETS )); then
        CFIP_VT_LAST_ERROR="validation_targets supports at most ${CFIP_VT_MAX_TARGETS} targets"; return 1
    fi
    program="$(cfip_vt_normalize_program)"
    local seen_ids=" "
    while IFS= read -r item; do
        [[ -n "$item" ]] || continue
        norm="$(jq -c "$program" <<<"$item" 2>/dev/null)" || { CFIP_VT_LAST_ERROR="target could not be parsed"; return 1; }
        if [[ "$(jq -r '.ok' <<<"$norm")" != true ]]; then
            CFIP_VT_LAST_ERROR="target #$((out_count+1)): $(jq -r '.error' <<<"$norm")"; return 1
        fi
        norm="$(jq -c '.target' <<<"$norm")"
        local host id
        host="$(jq -r '.host' <<<"$norm")"
        if [[ "$host" == *:* ]] && ! cfip_vt_is_ipv6_literal "$host"; then
            CFIP_VT_LAST_ERROR="target #$((out_count+1)): host is not a valid IPv6 literal"; return 1
        fi
        if [[ "$host" != *:* ]] && ! cfip_vt_is_ipv4_literal "$host"; then
            if cfip_vt_host_is_cfi_alias "$host"; then
                CFIP_VT_LAST_ERROR="target #$((out_count+1)): host must not be a CFI Hosts alias"; return 1
            fi
            case "$host" in
                localhost|*.localhost|*.local|*.invalid|*.onion|*.arpa)
                    CFIP_VT_LAST_ERROR="target #$((out_count+1)): reserved local domain is not a valid remote validation host"; return 1 ;;
            esac
        fi
        # SNI must not be an IP literal either (checked in jq for IPv4; check v6 here).
        local sni
        sni="$(jq -r '.sni // ""' <<<"$norm")"
        if [[ -n "$sni" ]] && [[ "$sni" == *:* ]]; then
            CFIP_VT_LAST_ERROR="target #$((out_count+1)): sni must be a DNS hostname"; return 1
        fi
        id="$(jq -r '.id' <<<"$norm")"
        if [[ -z "$id" ]]; then id="$(cfip_vt_auto_id "$norm")"; fi
        if ! cfip_vt_valid_id "$id"; then
            CFIP_VT_LAST_ERROR="target #$((out_count+1)): id must match [a-z0-9][a-z0-9-]{0,31}"; return 1
        fi
        local base="$id" suffix=2
        while [[ "$seen_ids" == *" $id "* ]]; do id="${base}-${suffix}"; suffix=$((suffix+1)); done
        seen_ids="$seen_ids$id "
        norm="$(jq -c --arg id "$id" '. + {id:$id, origin:"generic"}' <<<"$norm")"
        out="$(jq -cn --argjson a "$out" --argjson t "$norm" '$a+[$t]')"
        out_count=$((out_count+1))
    done < <(jq -c '.[]' <<<"$raw")
    CFIP_VT_NORMALIZED_JSON="$out"
    printf '%s' "$out"
}

# Legacy validation_domains is normalized into read-only HTTPS:443 targets.
# The IDs and origin make it clear these were migrated, not user-configured.
cfip_vt_legacy_targets() {
    local domains_csv="$1" out='[]' d
    local -a domains=()
    IFS=',' read -r -a domains <<<"$domains_csv"
    for d in "${domains[@]}"; do
        [[ -n "$d" ]] || continue
        local rec id
        rec="$(jq -cn --arg host "$d" '{name:($host+":443"),enabled:true,host:$host,port:443,adapter:"https",ipFamily:"auto",path:"/",method:"GET",httpVersion:"auto",expectedStatus:["200-499"],expectContentTypePrefix:null,expectHeader:null,headers:{},sni:$host,alpn:[],timeoutSec:null,dnsAnchor:false,subprotocol:null,auth:{mode:"none"},validationLevel:"http-status"}')" || continue
        id="legacy-$(printf '%s' "https://$d:443/" | sha256sum | awk '{print substr($1,1,8)}')"
        out="$(jq -cn --argjson a "$out" --argjson t "$(jq -c --arg id "$id" '.+{id:$id,origin:"legacy"}' <<<"$rec")" '$a+[$t]')"
    done
    printf '%s' "$out"
}

# Merge simple validation domains and normalized custom rules. Simple domains
# keep their fixed HTTPS:443 contract and always participate; custom rules are
# appended as additional rules. Legacy ids are adjusted only if a user rule
# already uses the same id.
cfip_vt_combine_targets() {
    local domains_csv="${1:-}" generic="${2:-[]}" legacy item item_id base suffix used out='[]'
    legacy="$(cfip_vt_legacy_targets "$domains_csv")" || return 1
    used="$(jq -c '[.[].id]' <<<"$generic")"
    while IFS= read -r item; do
        [[ -n "$item" ]] || continue
        base="$(jq -r '.id' <<<"$item")"
        item_id="$base"; suffix=2
        while jq -e --arg id "$item_id" 'index($id) != null' >/dev/null 2>&1 <<<"$used"; do
            item_id="${base}-${suffix}"; suffix=$((suffix+1))
        done
        used="$(jq -c --arg id "$item_id" '. + [$id]' <<<"$used")"
        item="$(jq -c --arg id "$item_id" '. + {id:$id}' <<<"$item")"
        out="$(jq -cn --argjson a "$out" --argjson t "$item" '$a+[$t]')"
    done < <(jq -c '.[]' <<<"$legacy")
    jq -cn --argjson legacy "$out" --argjson generic "$generic" '$legacy + $generic'
}

# Returns normalized targets without credentials for UI/status output.
cfip_vt_redact_targets() {
    local targets="${1:-[]}"
    jq '[.[] | ((.auth.password // "")|length>0) as $hp | del(.auth.password, .auth.username) | .auth = (((.auth // {mode:"none"}) | del(.password, .username)) + {hasPassword:$hp})]' \
        <<<"$targets" 2>/dev/null || printf '[]'
}

# Canonical contract fingerprint. Names, ids, enabled and origin are display
# concerns; every contract field (including the password through the hash) and
# dns_resolver affects invalidation.
cfip_vt_fingerprint() {
    local targets="${1:-[]}" resolver="$2" payload
    payload="$(jq -cS --arg resolver "$resolver" '
      [ .[] | select(.enabled != false) | {
        host,port,adapter,ipFamily,path,method,httpVersion,expectedStatus,
        expectContentTypePrefix,expectHeader,headers,sni,alpn,timeoutSec,dnsAnchor,subprotocol,auth,validationLevel
      } ] | {version:1,rulesVersion:1,dnsResolver:(if $resolver=="" then null else $resolver end),targets:.}' <<<"$targets" 2>/dev/null)" || return 1
    printf '%s' "$payload" | sha256sum | awk '{print $1}'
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
            jq -cn --arg ip "$cip" --arg fam "$( [[ "$cip" == *:* ]] && printf ipv6 || printf ipv4)" \
              '{resolvers:[{ip:$ip,server:$ip,family:$fam,source:"configured"}],fallback:false}'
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
                    resolver_json="$(jq -cn --argjson a "$resolver_json" --arg ip "$dip" --arg fam "$dfam" --arg iface "$iface" \
                        '[$a[] | select(.ip!=$ip)] + [{ip:$ip,server:$ip,family:$fam,source:("wan:"+$iface)}]')"
                fi
            done < <(printf '%s' "$status" | jq -r '(.["dns-server"] // [])[]' 2>/dev/null)
        done
    fi
    # 2) Fallback: WAN resolv.conf.auto. Never use loopback or a local listener.
    if [[ "$(jq 'length' <<<"$resolver_json")" -eq 0 ]]; then
        local -a conf_files=()
        read -r -a conf_files <<<"${CFIP_VT_RESOLV_CONF_AUTO:-/tmp/resolv.conf.auto}"
        for file in "${conf_files[@]}"; do
            [[ -r "$file" ]] || continue
            while read -r ip _; do
                [[ -n "$ip" ]] || continue
                case "$ip" in 127.*|::1|0.0.0.0|::) continue ;; esac
                if cfip_vt_is_ipv4_literal "$ip" || cfip_vt_is_ipv6_literal "$ip"; then
                    resolver_json="$(jq -cn --argjson a "$resolver_json" --arg ip "$ip" --arg fam "$( [[ "$ip" == *:* ]] && printf ipv6 || printf ipv4)" \
                        '[$a[] | select(.ip!=$ip)] + [{ip:$ip,server:$ip,family:$fam,source:"wan"}]')"
                fi
            done < <(sed -n 's/^[[:space:]]*nameserver[[:space:]]\+\([^[:space:]]*\).*/\1/p' "$file" 2>/dev/null)
        done
    fi
    jq -cn --argjson a "$resolver_json" --argjson fb "$fallback" '{resolvers:$a,fallback:$fb}'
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
        jq -cn --arg domain "$domain" --arg resolver "$resolver" --arg family "$family" \
          '{domain:$domain,resolver:$resolver,family:$family,state:"unavailable",error:"nslookup_unavailable",addresses:[]}'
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
        done | jq -R . | jq -s 'unique')"
        if [[ "$(jq 'length' <<<"$addresses")" -gt 0 ]]; then state=resolved
        elif (( rc != 0 )); then state=unavailable
        else state=negative; fi
    fi
    jq -cn --arg domain "$domain" --arg resolver "$resolver" --arg family "$family" \
      --arg state "$state" --argjson addresses "$addresses" --arg transport "$transport_mode" \
      --argjson rc "$rc" \
      '{domain:$domain,resolver:$resolver,family:$family,state:$state,addresses:$addresses,
        queryTransport:"udp+tcp",queryExecutor:"nslookup",transportVerified:["udp","tcp"],
        transportProof:"udp53_direct+tcp53_direct_same_mode",resolverMode:$transport,exitCode:$rc}'
}

# Prove UDP/53 and TCP/53 to the resolver through the parameterized nft/route
# checker. Returns JSON; proven only when both transports are proven with the
# same execution mode. Mark needs a dedicated DNS helper and is skipped here.
cfip_vt_dns_path_prove() {
    local resolver="$1" family="$2" expected_mode="${3:-}" rc_udp=0 rc_tcp=0
    local udp_json tcp_json mode_udp mode_tcp reason_udp reason_tcp result proven=false mode="" reason=""
    CFIP_DP_TARGET_MODE=""; CFIP_DP_TARGET_PROVEN=false
    local udp_out tcp_out
    if ! declare -F cfip_dp_prove_protocol_path >/dev/null 2>&1; then
        jq -cn --arg resolver "$resolver" --arg family "$family" \
          '{resolver:$resolver,family:$family,proven:false,mode:"unsupported",reason:"direct_path_resolver_unavailable",transports:{}}'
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
        tcp_out="$(jq -cn --arg proto tcp --argjson port 53 --arg daddr "$resolver" --argjson family "$famnum" \
            --arg mode "$mode_tcp" --arg reason "$reason_tcp" '{protocol:$proto,port:$port,destination:$daddr,family:$family,mode:$mode,reason:$reason,proven:false}')"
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
    jq -cn --arg resolver "$resolver" --arg family "$family" --argjson proven "$proven" \
      --arg mode "$mode" --arg reason "$reason" --argjson udp "$udp_out" --argjson tcp "$tcp_out" \
      '{resolver:$resolver,family:$family,proven:$proven,mode:$mode,reason:$reason,
        transports:{udp:$udp,tcp:$tcp}}'
}

# Turn a resolved, public address into a protected DNS Anchor candidate. Only
# addresses actually returned by the verified upstream resolver are used; no
# neighbouring addresses are synthesized.
cfip_vt_expand_anchor() {
    local anchor="$1" family="$2" domain="$3" resolver="$4"
    if declare -F cfip_is_public_candidate >/dev/null 2>&1; then
        cfip_is_public_candidate "$anchor" || { printf '[]'; return 0; }
    fi
    jq -cn --arg ip "$anchor" --arg family "$family" --arg domain "$domain" --arg resolver "$resolver" \
      '[{ip:$ip,family:$family,origin:"dns-anchor",protected:true,dnsAnchor:true,anchorDomain:$domain,anchorResolver:$resolver}]'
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
    if ! jq -e '[.[] | select(.enabled!=false and .dnsAnchor==true and ((.host|contains(":")|not)))] | length > 0' <<<"$targets" >/dev/null 2>&1; then
        jq -cn '{anchors:[],dnsAnchor:{state:"skipped",reason:"no_dns_anchor_targets",count:0,fallbackResolvers:false,resolvers:[],domains:[],proofs:[]}}'
        return 0
    fi

    resolvers_json="$(cfip_vt_resolvers_json)"
    resolvers="$(jq -c '.resolvers // []' <<<"$resolvers_json")"
    local expected_mode="${CFIP_DP_MODE:-}"
    [[ "$expected_mode" == unsupported || "$expected_mode" == disabled ]] && expected_mode=""

    while IFS= read -r resolver; do
        [[ -n "$resolver" ]] || continue
        local rip rfam proof proven mode reason
        rip="$(jq -r '.ip' <<<"$resolver")"; rfam="$(jq -r '.family' <<<"$resolver")"
        if [[ "$rfam" == ipv6 && "$want6" != true ]] || [[ "$rfam" == ipv4 && "$want4" != true ]]; then
            # Still prove/report the path? A family excluded by ip_type is not
            # used for resolution; record skipped.
            summary_resolvers="$(jq -cn --argjson a "$summary_resolvers" --arg ip "$rip" --arg fam "$rfam" \
              '$a + [{ip:$ip,family:$fam,state:"skipped",reason:"family_excluded_by_ip_type"}]')"
            continue
        fi
        proof="$(cfip_vt_dns_path_prove "$rip" "$rfam" "$expected_mode" 2>/dev/null || printf '{}')"
        proven="$(jq -r '.proven // false' <<<"$proof")"
        mode="$(jq -r '.mode // "unsupported"' <<<"$proof")"
        reason="$(jq -r '.reason // "unknown"' <<<"$proof")"
        transport_proven_details="$(jq -cn --argjson a "$transport_proven_details" --argjson p "$proof" '$a+[$p]')"
        if [[ "$proven" != true ]]; then
            summary_resolvers="$(jq -cn --argjson a "$summary_resolvers" --argjson p "$proof" \
              '$a + [{ip:$p.resolver,family:$p.family,state:"skipped",mode:$p.mode,reason:$p.reason,transports:$p.transports}]')"
            continue
        fi
        any_proven=true; resolver_mode="$mode"
        local resolver_mode_local="$mode"
        local identities='null'
        if [[ "$mode" == identity ]]; then identities="$(jq -c '.transports.udp.identity // null' <<<"$proof")"; fi
        local uid=0 gid=0
        if [[ "$identities" != null ]]; then uid="$(jq -r '.uid' <<<"$identities")"; gid="$(jq -r '.gid' <<<"$identities")"; fi
        local dproof="$proof"

        # Unique DNS-capable hostnames from enabled targets.
        while IFS= read -r domain; do
            [[ -n "$domain" ]] || continue
            while IFS= read -r family; do
                [[ -n "$family" ]] || continue
                local qfamily=ipv4; [[ "$family" == "6" ]] && qfamily=ipv6
                result="$(cfip_dns_query_json "$domain" "$rip" "$qfamily" "$timeout" "$mode" "$uid" "$gid" 2>/dev/null || printf '{}')"
                state="$(jq -r '.state // "unavailable"' <<<"$result")"
                result="$(jq -cn --argjson r "$result" --argjson proof "$dproof" --arg domain "$domain" \
                  '$r + {domain:$domain,dnsPathProof:{mode:$proof.mode,reason:$proof.reason,transports:($proof.transports|{udp:{mode:.udp.mode,reason:.udp.reason},tcp:{mode:.tcp.mode,reason:.tcp.reason}})}}')"
                summary_domains="$(jq -cn --argjson a "$summary_domains" --argjson r "$result" '$a+[$r]')"
                if [[ "$state" == resolved ]]; then
                    while IFS= read -r addr; do
                        [[ -n "$addr" ]] || continue
                        if [[ "$qfamily" == ipv4 && "$want4" != true ]] || [[ "$qfamily" == ipv6 && "$want6" != true ]]; then continue; fi
                        local expanded
                        expanded="$(cfip_vt_expand_anchor "$addr" "$qfamily" "$domain" "$rip")"
                        anchor_json="$(jq -cn --argjson a "$anchor_json" --argjson b "$expanded" '$a + $b | unique_by(.ip)')"
                    done < <(jq -r '.addresses[]?' <<<"$result")
                fi
            done < <(if [[ "$want4" == true ]]; then printf '4\n'; fi; if [[ "$want6" == true ]]; then printf '6\n'; fi)
        done < <(jq -r '.[] | select(.enabled!=false and .dnsAnchor==true) | .host' <<<"$targets" 2>/dev/null | while IFS= read -r h; do
            [[ -n "$h" ]] || continue
            if cfip_vt_is_ipv4_literal "$h" || cfip_vt_is_ipv6_literal "$h"; then continue; fi
            printf '%s\n' "$h"
        done | sort -u)
        total="$(jq 'length' <<<"$anchor_json")"
        summary_resolvers="$(jq -cn --argjson a "$summary_resolvers" --argjson p "$proof" --argjson resolved "$(jq 'length' <<<"$summary_domains")" \
          '$a + [{ip:$p.resolver,family:$p.family,state:"used",mode:$p.mode,reason:$p.reason,transports:$p.transports}]')"
        if (( total >= CFIP_VT_DNS_ANCHOR_MAX )); then break; fi
    done < <(jq -c '.[]' <<<"$resolvers")

    anchor_json="$(jq --argjson max "$CFIP_VT_DNS_ANCHOR_MAX" '.[0:$max]' <<<"$anchor_json")"
    local dom_state=positive skip_reason=""
    if [[ "$(jq 'length' <<<"$resolvers")" -eq 0 ]]; then
        dom_state=skipped; skip_reason=no_dns_resolver
    elif [[ "$any_proven" != true ]]; then dom_state=skipped
    elif [[ "$(jq 'length' <<<"$anchor_json")" -eq 0 ]]; then
        if jq -e 'any(.[]; .state=="resolved")' <<<"$summary_domains" >/dev/null 2>&1; then dom_state=empty
        elif jq -e 'any(.[]; .state=="timeout" or .state=="unavailable")' <<<"$summary_domains" >/dev/null 2>&1; then dom_state=transport_failure
        else dom_state=negative; fi
    fi
    jq -cn --argjson anchors "$anchor_json" --argjson domains "$summary_domains" \
      --argjson resolvers "$summary_resolvers" --argjson fallback "$(jq -r '.fallback // false' <<<"$resolvers_json")" \
      --arg state "$dom_state" --arg skipReason "$skip_reason" --argjson count "$(jq 'length' <<<"$anchor_json")" \
      --argjson proofs "$transport_proven_details" \
      '{anchors:$anchors,dnsAnchor:(({state:$state,count:$count,fallbackResolvers:$fallback,resolvers:$resolvers,domains:$domains,proofs:$proofs}) + (if $skipReason=="" then {} else {reason:$skipReason} end))}'
}

cfip_vt_verify_transport_paths() {
    local candidates_json="$1" targets="${2:-${CFIP_TARGETS_JSON:-[]}}"
    local -a ports=()
    local ports_json port fam result='[]' cand famnum ip
    ports_json="$(jq -c '[.[] | select(.enabled!=false) | .port] | unique' <<<"$targets" 2>/dev/null || printf '[]')"
    [[ "$(jq 'length' <<<"$ports_json")" -gt 0 ]] || { printf '{"success":true,"checked":0,"transports":[]}'; return 0; }
    local global_mode="${CFIP_DP_MODE:-native}" nft_snapshot="" nft_file=""
    while IFS= read -r port; do
        [[ -n "$port" ]] || continue
        while IFS= read -r ip; do
            [[ -n "$ip" ]] || continue
            if cfip_vt_is_ipv6_literal "$ip"; then famnum=6; fam=ipv6; else famnum=4; fam=ipv4; fi
            if CFIP_DP_PROBE_PROTO=tcp CFIP_DP_PROBE_PORT="$port" cfip_dp_prove_protocol_path tcp "$port" "$ip" "$famnum"; then :; fi
            result="$(jq -cn --argjson a "$result" --argjson p "$(cfip_dp_protocol_proof_json tcp "$port" "$ip" "$famnum")" '$a+[$p]')"
            if [[ "${CFIP_DP_TARGET_PROVEN:-false}" != true || "${CFIP_DP_TARGET_MODE:-}" != "$global_mode" ]]; then
                jq -cn --argjson r "$result" --argjson port "$port" --arg targetMode "${CFIP_DP_TARGET_MODE:-unsupported}" \
                  --arg targetReason "${CFIP_DP_TARGET_REASON:-unknown}" --arg globalMode "$global_mode" \
                  '{success:false,checked:($r|length),transports:$r,failure:{port:$port,expectedMode:$globalMode,provenMode:$targetMode,reason:$targetReason}}'
                return 1
            fi
        done < <(jq -r '.[].ip' <<<"$candidates_json" 2>/dev/null | sort -u)
    done < <(jq -r '.[]' <<<"$ports_json")
    jq -cn --argjson r "$result" '{success:true,checked:($r|length),transports:$r}'
}

# ---------------------------------------------------------------------------
# Smart filtering: coarse pass over every selected candidate, then re-review of
# a colo-prioritized shortlist with extra samples and median aggregation.
# ---------------------------------------------------------------------------

cfip_vt_probe_summary_from_targets() {
    local aggregate="$1"
    jq -c '
      {successCount:(.successCount // 0), probeCount:(.targetCount // .probeCount // 0),
       connectMs:(.connectMs // 0), tlsMs:(.tlsMs // 0), ttfbMs:(.ttfbMs // 0),
       totalMs:(.totalMs // 0), worstTotalMs:(.totalMs // 0), worstTtfbMs:(.ttfbMs // 0),
       failureRate:(if (.targetCount // .probeCount // 0) > 0
         then (((.targetCount // .probeCount // 0) - (.successCount // 0)) / (.targetCount // .probeCount // 0)) else 1 end),
       validator:"multi-target"}' <<<"$aggregate"
}

cfip_vt_probe_candidate_record() {
    local candidate="$1" timeout_s="$2" output="$3"
    local ip family aggregate summary eligible
    ip="$(jq -r '.ip' <<<"$candidate")"; family="$(jq -r '.family' <<<"$candidate")"
    [[ "$family" == ipv6 ]] || family=ipv4
    aggregate="$(cfip_vp_probe_targets "$ip" "$family" "$timeout_s")"
    summary="$(cfip_vt_probe_summary_from_targets "$aggregate")"
    eligible="$(jq -r '.success' <<<"$aggregate")"
    jq -cn --argjson c "$candidate" --argjson aggregate "$aggregate" --argjson summary "$summary" --argjson eligible "$eligible" \
      '$c + {eligible:$eligible,colo:($aggregate.colo // null),colos:($aggregate.colos // []),
             probes:[$aggregate],probeSummary:$summary,targetResults:($aggregate.targetResults // [])}' | cfip_atomic_write "$output"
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
        if declare -F cfip_deadline_remaining >/dev/null 2>&1 && (( CFIP_MEASUREMENT_DEADLINE > 0 )); then
            local rem; rem="$(cfip_deadline_remaining)"
            (( rem > reserve )) || break
        fi
        idx=$((idx+1))
        cfip_vt_probe_candidate_record "$candidate" "$timeout_s" "$tmpdir/$idx.json" & pid=$!
        pids+=("$pid")
        if (( ${#pids[@]} >= concurrency )); then
            for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
            pids=()
        fi
    done < <(jq -c '.[]' "$input" 2>/dev/null)
    for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
    if (( idx == 0 )); then rm -rf "$tmpdir"; printf '[]\n' | cfip_atomic_write "$output"; return 0; fi
    for ((f=1;f<=idx;f++)); do [[ -s "$tmpdir/$f.json" ]] || printf '{}' >"$tmpdir/$f.json"; done
    jq -s '[.[]|select(type=="object" and has("ip"))] | reduce .[] as $c ([]; if any(.[]; .ip==$c.ip) then . else .+[$c] end)' "$tmpdir"/*.json | cfip_atomic_write "$output"
    rm -rf "$tmpdir"
    (( idx > 0 ))
}

cfip_vt_inject_protected() {
    local input="$1" output="$2" protected_json="$3" budget="${4:-${CFIP_CANDIDATE_BUDGET:-128}}"
    [[ "$budget" =~ ^[1-9][0-9]*$ ]] || budget=128
    local current='[]'
    [[ -s "$input" ]] && current="$(jq -c 'if type=="array" then . else [] end' "$input" 2>/dev/null || printf '[]')"
    jq -cn --argjson cur "$current" --argjson prot "${protected_json:-[]}" --argjson budget "$budget" '
      ([$cur[]] + [ $prot[] | {
          ip:.ip, family:(.family // (if (.ip|contains(":")) then "ipv6" else "ipv4" end)),
          origin:(.origin // "protected"), sources:[(.origin // "protected")],
          sourceClass:(.origin // "protected"), sourceCount:0, stale:false,
          protected:true, dnsAnchor:(.dnsAnchor // (.origin=="dns-anchor")),
          anchorDomain:(.anchorDomain // null), anchorResolver:(.anchorResolver // null)
        } ])
      | reduce .[] as $c ([]; if any(.[]; .ip==$c.ip) then
            map(if .ip==$c.ip then . + (if $c.protected==true then {protected:true,
                dnsAnchor:(.dnsAnchor==true or $c.dnsAnchor==true),
                anchorDomain:(.anchorDomain // $c.anchorDomain),
                anchorResolver:(.anchorResolver // $c.anchorResolver)} else {} end) else . end)
          else .+[$c] end)
      | map(. as $c | if any($prot[]; .ip==$c.ip) then $c + {protected:true} else $c end)
      | ([.[]|select(.protected==true)]) as $p
      | ([.[]|select(.protected!=true)]) as $n
      | $p + $n[0:([0,($budget-($p|length))]|max)]' | cfip_atomic_write "$output"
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
    jq -c --argjson size "$size" --argjson cols "$anchor_colos" '
      def ccolos: (((.colos // []) + ([.colo] | map(select(.!=null)))) | map(ascii_upcase) | unique);
      def wms: (.probeSummary.worstTotalMs // .probeSummary.totalMs // 1e18);
      def matchcol: . as $cs | any($cols[]; . as $ac | ($cs|index($ac)) != null);
      ([.[] | select(.eligible==true)]) as $elig
      | (($elig | map(wms) | min) // 1e18) as $best
      | (if $best >= 1e18 then 1e18 else ($best * 1.15 + 30) end) as $win
      | ($elig | map(. + {__wms: wms, __match: (if ($cols|length)>0 then (ccolos|matchcol) else false end),
            __protected: (.protected==true), __inwin: (wms <= $win)})
          | sort_by((if .__protected then 0 else 1 end),
                    (if .__inwin then 0 else 1 end),
                    (if .__match then 0 else 1 end),
                    .__wms, (.probeSummary.ttfbMs // 1e18), .ip))
      | .[0:$size] | map(.ip)' <<<"$probed_json" 2>/dev/null
}

# Only CF-RAY colos observed this round on successful DNS Anchor candidates.
# Never read status.json, Rill or any cached colo value here.
cfip_vt_anchor_colos() {
    local probed_json="$1"
    jq -c '
      [.[] | select(.eligible==true and ((.origin=="dns-anchor") or (.dnsAnchor==true)
            or (.anchorDomain != null)))
        | (((.colos // []) + ([.colo] | map(select(.!=null)))) | map(ascii_upcase) | .[])]
      | unique' <<<"$probed_json" 2>/dev/null || printf '[]'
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
        candidate="$(jq -c --arg ip "$ip" '.[]|select(.ip==$ip)' "$coarse_file" 2>/dev/null | head -n1)"
        [[ -n "$candidate" ]] || continue
        remaining="$(cfip_vp_remaining_seconds)"
        # Do not start a review that cannot fit its extra probes in the shared
        # measurement deadline; it stays a low-confidence unreviewed result.
        if (( remaining <= 0 || remaining <= timeout_s )); then continue; fi
        idx=$((idx+1))
        {
            local samples='[]' s agg extra_done=0
            samples="$(jq -c '[.probes[0]]' <<<"$candidate")"
            for ((s=1; s<=extra; s++)); do
                remaining="$(cfip_vp_remaining_seconds)"
                (( remaining > 0 )) || break
                agg="$(cfip_vp_probe_targets "$ip" "$(jq -r '.family' <<<"$candidate")" "$timeout_s")"
                samples="$(jq -cn --argjson a "$samples" --argjson n "$agg" '$a+[$n]')"
                extra_done=$((extra_done+1))
            done
            if (( extra_done < extra )); then
                jq -cn --argjson c "$candidate" --argjson samples "$samples" --argjson ratio "$flaky_ratio" --argjson extra "$extra" --argjson done "$extra_done" '
                  ($samples) as $s
                  | ([$s[] | select(.success==true)] | length) as $okn
                  | ($c + {
                      eligible:($c.eligible==true),
                      reviewed:false,
                      lowConfidence:true,
                      selectionState:(if $c.eligible==true then "low_confidence" else "coarse_failed" end),
                      review:{sampleCount:($s|length), requestedExtra:$extra, extraProbes:$done,
                              successCount:$okn, flaky:null, threshold:$ratio,
                              errorClass:"review_budget_skipped",
                              partialSamples:($s[1:])},
                      probes:$s,
                      probeSummary:(($c.probeSummary // {}) + {
                        failureRate:(if ($s|length)>0 then (($s|length)-$okn)/($s|length) else 1 end),
                        worstTotalMs:([$s[] | .totalMs // 0] | max),
                        stable:false, flaky:null, lowConfidence:true, validator:"multi-target"})
                    })' | cfip_atomic_write "$tmpdir/$idx.json"
            else
                jq -cn --argjson c "$candidate" --argjson samples "$samples" --argjson ratio "$flaky_ratio" --argjson extra "$extra" '
                  ($samples) as $s
                  | ([$s[] | select(.success==true)]) as $ok
                  | ($ok | length) as $okn
                  | def median(field): ($ok | map(.[field] // 0) | sort) as $v
                      | if ($v|length)==0 then null
                        elif ($v|length)%2==1 then $v[((($v|length)/2)|floor)]
                        else (($v[((($v|length)/2)|floor)-1] + $v[((($v|length)/2)|floor)])/2) end;
                  (median("connectMs")) as $mc | (median("tlsMs")) as $mt | (median("ttfbMs")) as $mtt | (median("totalMs")) as $mtotal
                  | ([$s[] | .totalMs // 0] | if length>0 then (max-min) else 0 end) as $spreadAbs
                  | (if ($mtotal!=null and $mtotal>0) then ($spreadAbs/$mtotal) else 0 end) as $spread
                  | (($okn == ($s|length)) and ($okn > 0)) as $allOk
                  | ($spread > $ratio) as $unstable
                  | (($allOk and $unstable) or ($allOk != true)) as $flaky
                  | ($c + {
                      eligible:$allOk,
                      reviewed:true,
                      lowConfidence:false,
                      selectionState:(if $allOk then "reviewed" else "review_failed" end),
                      review:{sampleCount:($s|length), extraProbes:$extra, successCount:$okn,
                              median:{connectMs:$mc,tlsMs:$mt,ttfbMs:$mtt,totalMs:$mtotal},
                              worst:{totalMs:([$s[] | .totalMs // 0]|max),ttfbMs:([$s[] | .ttfbMs // 0]|max)},
                              failureRate:(if ($s|length)>0 then (($s|length)-$okn)/($s|length) else 1 end),
                              spreadRatio:$spread, flaky:$flaky, unstable:$unstable, threshold:$ratio,
                              errorClass:(if $allOk then null else ((first($s[]|select(.success!=true)|.errorClass) // "review_failed")) end)},
                      probes:$s,
                      probeSummary:{
                        successCount:(if $allOk then ($c.probeSummary.successCount // $okn) else 0 end),
                        probeCount:($c.probeSummary.probeCount // 0),
                        connectMs:$mc, tlsMs:$mt, ttfbMs:$mtt, totalMs:$mtotal,
                        worstTotalMs:([$s[] | .totalMs // 0]|max), worstTtfbMs:([$s[] | .ttfbMs // 0]|max),
                        failureRate:(if ($s|length)>0 then (($s|length)-$okn)/($s|length) else 1 end),
                        flaky:$flaky, stable:($allOk and ($flaky!=true)), lowConfidence:false,
                        validator:"multi-target"
                      }
                    })' | cfip_atomic_write "$tmpdir/$idx.json"
            fi
        } & pid=$!
        pids+=("$pid")
        if (( ${#pids[@]} >= concurrency )); then
            for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
            pids=()
        fi
    done < <(jq -r '.[]' <<<"$shortlist_json" 2>/dev/null)
    for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
    local reviewed='[]'
    for ((f=1; f<=idx; f++)); do
        [[ -s "$tmpdir/$f.json" ]] && reviewed="$(jq -c --argjson a "$reviewed" '. as $r | $a + [$r]' "$tmpdir/$f.json")"
    done
    # Only candidates reviewed in this round can be final results. Every other
    # coarse-pass survivor is preserved as an unreviewed low-confidence
    # fallback instead of being dropped or misrepresented as reviewed.
    printf '%s\n' "$reviewed" > "$tmpdir/reviewed.json"
    {
      if [[ -f "$coarse_file" ]]; then cat "$coarse_file"; else printf '[]'; fi
    } | jq -c --slurpfile reviewed "$tmpdir/reviewed.json" '
      ($reviewed[0]) as $rv |
      ([ $rv[] | .ip ]) as $r |
      ([ .[] | if (.ip as $ip | $r | index($ip)) then empty
        elif .eligible==true then . + {reviewed:false, lowConfidence:true, selectionState:"unreviewed",
             probeSummary:((.probeSummary // {})+{stable:false, lowConfidence:true})}
        else . + {reviewed:false, lowConfidence:true, selectionState:"coarse_failed"} end ]) + $rv
      | sort_by((if .selectionState=="reviewed" then 0 elif .selectionState=="low_confidence" or .selectionState=="unreviewed" then 1 else 2 end),
                (.probeSummary.totalMs // 1e18), .ip)' | cfip_atomic_write "$output"
    rm -rf "$tmpdir"
}

# Mark flaky reviewed candidates so ranking puts stable ones first without
# dropping usable capacity when no stable candidate exists.
cfip_vt_apply_flaky_penalty() {
    local input="$1" output="$2"
    jq '[.[] | . + {rankingEligible:(.eligible==true),
        reviewed:(.reviewed==true),
        lowConfidence:((.lowConfidence==true) or (.reviewed!=true)),
        probeSummary:((.probeSummary // {}) + {
          stable:((.reviewed==true) and (.review.flaky != true)),
          flaky:(.review.flaky == true),
          lowConfidence:((.lowConfidence==true) or (.reviewed!=true))
        })}]
        | sort_by((if .eligible != true then 3 elif .selectionState=="reviewed" then (if .review.flaky==true then 1 else 0 end) elif (.selectionState=="low_confidence" or .selectionState=="unreviewed") then 2 else 3 end),
                  (.probeSummary.totalMs // 1e18),(.probeSummary.ttfbMs // 1e18),.ip)' "$input" | cfip_atomic_write "$output"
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
    if [[ -z "$text" ]]; then jq -cn '{ok:false,errorCode:"invalid_input",error:"input is required"}'; return 0; fi
    if [[ "$text" == *[[:space:][:cntrl:]]* ]]; then
        jq -cn '{ok:false,errorCode:"invalid_input",error:"input contains whitespace or control characters"}'; return 0
    fi
    case "$text" in *@*|*\?*|*\#*) jq -cn '{ok:false,errorCode:"invalid_input",error:"credentials, query strings and fragments are not accepted"}'; return 0 ;; esac
    if [[ "$text" == *"://"* ]]; then
        scheme="${text%%://*}"; scheme="$(cfip_vt_lower "$scheme")"
        case "$scheme" in http|https|ws|wss|grpc|grpcs) ;; *) jq -cn '{ok:false,errorCode:"invalid_scheme",error:"unsupported scheme"}'; return 0 ;; esac
        rest="${text#*://}"
    else
        rest="$text"
    fi
    authority="${rest%%/*}"
    if [[ "$rest" == */* ]]; then path="/${rest#*/}"; else path="/"; fi
    if [[ -z "$authority" ]] || (( ${#path} > 1024 )); then jq -cn '{ok:false,errorCode:"invalid_input",error:"host is required and path must be at most 1024 characters"}'; return 0; fi
    if [[ "$authority" == \[* ]]; then
        if [[ "$authority" != *"]"* ]]; then jq -cn '{ok:false,errorCode:"invalid_host",error:"invalid IPv6 literal"}'; return 0; fi
        host="${authority#\[}"; host="${host%%\]*}"
        local after="${authority#*\]}"
        if [[ -n "$after" ]]; then
            [[ "$after" == :* ]] || { jq -cn '{ok:false,errorCode:"invalid_port",error:"port must follow the host"}'; return 0; }
            port_text="${after#:}"
        fi
        if ! cfip_vt_is_ipv6_literal "$host"; then jq -cn '{ok:false,errorCode:"invalid_host",error:"invalid IPv6 literal"}'; return 0; fi
        host="$(cfip_vt_lower "$host")"
    else
        if [[ "$authority" == *:* ]]; then
            [[ "${authority#*:}" != *:* ]] || { jq -cn '{ok:false,errorCode:"invalid_host",error:"IPv6 addresses must use brackets"}'; return 0; }
            host="${authority%%:*}"; port_text="${authority#*:}"
        else
            host="$authority"
        fi
        host="$(cfip_vt_lower "$host")"; host="${host%.}"
        if [[ -z "$host" ]] || (( ${#host} > 253 )); then jq -cn '{ok:false,errorCode:"invalid_host",error:"host must be a valid hostname or IP literal"}'; return 0; fi
        if ! cfip_vt_is_ipv4_literal "$host"; then
            if [[ ! "$host" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]]; then
                jq -cn '{ok:false,errorCode:"invalid_host",error:"host must be a valid hostname or IP literal"}'; return 0
            fi
        fi
    fi
    if cfip_vt_host_is_cfi_alias "$host"; then
        jq -cn '{ok:false,errorCode:"cfi_hosts_alias",error:"CFI Hosts aliases cannot be validation targets"}'; return 0
    fi
    case "$host" in
        localhost|*.localhost|*.local|*.invalid|*.onion|*.arpa)
            jq -cn '{ok:false,errorCode:"reserved_host",error:"reserved local domain cannot be a validation target"}'; return 0 ;;
    esac
    case "$scheme" in http|ws|grpc) default_port=80 ;; *) default_port=443 ;; esac
    if [[ -n "$port_text" ]]; then
        [[ "$port_text" =~ ^[0-9]{1,5}$ ]] || { jq -cn '{ok:false,errorCode:"invalid_port",error:"port must be 1-65535"}'; return 0; }
        port="$((10#$port_text))"
    else
        port="$default_port"
    fi
    (( port >= 1 && port <= 65535 )) || { jq -cn '{ok:false,errorCode:"invalid_port",error:"port must be 1-65535"}'; return 0; }
    case "$scheme" in ws|wss|grpc|grpcs) adapter="$scheme" ;; esac
    jq -cn --arg host "$host" --argjson port "$port" --arg path "$path" --arg adapter "$adapter" \
      --arg scheme "$scheme" --arg label "${host}:${port}${path}" \
      '{ok:true,host:$host,port:$port,path:$path,adapter:$adapter,scheme:(if $scheme=="http" or $scheme=="https" then $scheme else null end),forced:$adapter,label:$label}'
}

cfip_vt_autodetect() {
    local args="$1" parsed="" raw_input host port path forced_adapter="" scheme="" family sni resolver_arg timeout_s
    local total_budget deadline start_ts
    local samples='[]' samples_file='' notes='[]' dns_summary='{}' addresses='[]' resolved_mode=""
    local host_is_literal=false
    raw_input="$(jq -r '.input // ""' <<<"$args")"
    if [[ -n "$raw_input" ]]; then
        parsed="$(cfip_vt_autodetect_parse "$raw_input")"
    else
        local h p pa ad sch prefix
        h="$(jq -r '.host // ""' <<<"$args")"; p="$(jq -r '.port // 443' <<<"$args")"
        pa="$(jq -r '.path // "/"' <<<"$args")"; ad="$(jq -r '.adapter // ""' <<<"$args")"
        sch="$(jq -r '.scheme // ""' <<<"$args")"
        local hfmt="$h"
        if [[ "$hfmt" == *:* && "$hfmt" != \[* ]]; then hfmt="[$hfmt]"; fi
        if [[ -n "$ad" ]]; then prefix="$ad://"
        elif [[ -n "$sch" ]]; then prefix="$sch://"
        else prefix=""
        fi
        parsed="$(cfip_vt_autodetect_parse "${prefix}${hfmt}:${p}${pa}" 2>/dev/null || printf '{}')"
        if [[ "$(jq -r '.ok // false' <<<"$parsed" 2>/dev/null)" != true && -z "$ad" && -z "$sch" ]]; then
            parsed="$(cfip_vt_autodetect_parse "${hfmt}:${p}${pa}" 2>/dev/null || printf '{}')"
        fi
    fi
    if [[ "$(jq -r '.ok // false' <<<"$parsed" 2>/dev/null)" != true ]]; then
        jq -c '{success:false,errorCode:(.errorCode // "invalid_input"),error:(.error // "invalid input")}' <<<"$parsed" 2>/dev/null || printf '{"success":false,"errorCode":"invalid_input","error":"invalid input"}\n'
        return 0
    fi
    host="$(jq -r '.host' <<<"$parsed")"; port="$(jq -r '.port' <<<"$parsed")"
    path="$(jq -r '.path' <<<"$parsed")"; forced_adapter="$(jq -r '.adapter // ""' <<<"$parsed")"
    scheme="$(jq -r '.scheme // empty' <<<"$parsed")"
    family="$(jq -r '.ipFamily // .family // "auto"' <<<"$args")"; case "$family" in ipv4|ipv6|auto) ;; *) family=auto ;; esac
    sni="$(jq -r '.sni // ""' <<<"$args")"; sni="$(cfip_vt_lower "$sni")"; sni="${sni%.}"
    if [[ -n "$sni" ]]; then
        if [[ "$sni" == *:* ]] || [[ ! "$sni" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]]; then
            printf '{"success":false,"errorCode":"invalid_sni","error":"sni must be a DNS hostname"}\n'; return 0
        fi
    fi
    timeout_s="$(jq -r '.timeoutSec // 4' <<<"$args")"
    [[ "$timeout_s" =~ ^[0-9]+$ ]] && (( timeout_s >= 1 && timeout_s <= 30 )) || timeout_s=4
    local max_total="${CFIP_VT_AUTODETECT_TOTAL_SEC:-15}"
    [[ "$max_total" =~ ^[0-9]+$ ]] && (( max_total >= 1 && max_total <= 15 )) || max_total=15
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
        jq -cn --argjson r "$rec" --arg p "$phase" '$r+{phase:$p}' >>"$samples_file" 2>/dev/null || true
    }
    _cfip_auto_load_samples() {
        samples="$(jq -s '.' "$samples_file" 2>/dev/null || printf '[]')"
    }
    _cfip_auto_safe() {
        local json="$1"
        jq -c '
          def safe_headers: with_entries(select(.key as $k | (["set-cookie","cookie","authorization","proxy-authorization","www-authenticate","proxy-authenticate","x-auth-token","x-api-key","api-key"] | index($k)) == null));
          if type=="object" and has("responseHeaders") then .responseHeaders |= safe_headers else . end' <<<"$json"
    }
    _cfip_auto_fail() {
        local code="$1" msg="$2" tls_avail="${3:-false}" uncertain="${4:-false}" suggestion="null"
        if [[ -n "$host" ]]; then
            suggestion="$(jq -cn --arg host "$host" --argjson port "$port" --arg path "$path" --arg scheme "$scheme" --arg fam "$family" \
              '{host:$host,port:$port,path:$path,scheme:(if $scheme=="" then null else $scheme end),ipFamily:$fam}')"
        fi
        local safe_samples
        [[ -n "$samples_file" ]] && _cfip_auto_load_samples
        safe_samples="$(jq -cn --argjson s "$samples" '$s | map(if has("responseHeaders") then .responseHeaders |= with_entries(select(.key as $k | (["set-cookie","cookie","authorization","proxy-authorization","www-authenticate","proxy-authenticate","x-auth-token","x-api-key","api-key"] | index($k)) == null)) else . end | del(.detail))')"
        local out
        out="$(jq -cn --arg code "$code" --arg msg "$msg" --argjson tls "$tls_avail" --argjson uncertain "$uncertain" \
          --arg host "$host" --argjson port "$port" --arg path "$path" --argjson dns "$dns_summary" \
          --argjson suggestion "$suggestion" --argjson probes "$safe_samples" --argjson notes "$notes" \
          '{success:false,errorCode:$code,error:$msg,uncertain:$uncertain,tlsAvailable:$tls,
            host:$host,port:$port,path:$path,suggestion:$suggestion,dns:$dns,notes:$notes,probes:$probes}')"
        [[ -n "$samples_file" ]] && rm -f "$samples_file"
        printf '%s\n' "$out"
    }
    host_is_literal=false
    if cfip_vt_is_ip_literal "$host"; then host_is_literal=true; fi

    # --- Resolver selection and explicit, path-proven direct DNS queries. ---
    local resolver_valid=true resolver_used="" resolver_source="" resolver_explicit=false
    resolver_arg="$(jq -r '.resolver // ""' <<<"$args")"
    [[ -z "$resolver_arg" ]] && resolver_arg="${CFIP_DNS_RESOLVER:-}"
    [[ -z "$resolver_arg" ]] && resolver_arg="$(jq -r 'if .dnsResolver then (.dnsResolver|tostring) else "" end' <<<"$args")"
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
        addresses="$(jq -cn --arg ip "$host" --arg fam "$lfam" '[{ip:$ip,family:$fam,origin:"literal"}]')"
        dns_summary="$(jq -cn --arg host "$host" --argjson a "$addresses" '{literal:true,host:$host,addresses:$a,resolver:null,source:"literal",state:"resolved"}')"
    else
        local candidates='[]' dns_proofs='[]' dns_domains='[]' chosen_proof='null'
        if [[ "$resolver_explicit" == true ]]; then
            local rfam=ipv4; [[ "$resolver_used" == *:* ]] && rfam=ipv6
            candidates="$(jq -cn --arg ip "$resolver_used" --arg fam "$rfam" '[{ip:$ip,family:$fam,source:"configured"}]')"
        else
            candidates="$(cfip_vt_resolvers_json 2>/dev/null | jq -c '.resolvers // []' 2>/dev/null || printf '[]')"
        fi
        if [[ "$(jq 'length' <<<"$candidates")" -eq 0 ]]; then
            dns_summary='{"literal":false,"state":"unavailable","error":"no_dns_resolver","resolvers":[],"queries":[]}'
            _cfip_auto_fail resolution_failed "no upstream DNS resolver is configured or provided by the WAN"
            return 0
        fi
        local want4=true want6=true
        case "$family" in ipv4) want6=false ;; ipv6) want4=false ;; esac
        local resolver_entry rip rfam proof proven mode uid gid addrs_state query_failed=false any_negative=false
        while IFS= read -r resolver_entry; do
            [[ -n "$resolver_entry" ]] || continue
            rip="$(jq -r '.ip' <<<"$resolver_entry")"; rfam="$(jq -r '.family // "ipv4"' <<<"$resolver_entry")"
            if [[ "$rfam" == ipv6 && "$want6" != true ]] || [[ "$rfam" == ipv4 && "$want4" != true ]]; then continue; fi
            if (( $(_cfip_auto_rem) <= 0 )); then query_failed=true; continue; fi
            proof="$(cfip_vt_dns_path_prove "$rip" "$rfam" "$expected_mode" 2>/dev/null || printf '{}')"
            proven="$(jq -r '.proven // false' <<<"$proof")"
            mode="$(jq -r '.mode // "unsupported"' <<<"$proof")"
            dns_proofs="$(jq -cn --argjson a "$dns_proofs" --argjson p "$proof" '$a+[$p]')"
            if [[ "$proven" != true ]]; then
                if [[ "$resolver_explicit" == true ]]; then
                    dns_summary="$(jq -cn --argjson proof "$proof" '{literal:false,state:"dns_path_unsupported",error:($proof.reason // "dns_path_unsupported"),resolver:null,queries:[],proofs:[$proof]}')"
                    _cfip_auto_fail dns_path_unsupported "unable to resolve through direct DNS: UDP/TCP 53 path is not proven"
                    return 0
                fi
                continue
            fi
            uid=0; gid=0
            if [[ "$mode" == identity ]]; then
                uid="$(jq -r '.transports.udp.identity.uid // .identity.uid // 0' <<<"$proof")"
                gid="$(jq -r '.transports.udp.identity.gid // .identity.gid // 0' <<<"$proof")"
            fi
            local fam_list='[]' qfam qres qstate raw_addresses filtered state=negative
            [[ "$want4" == true ]] && fam_list="$(jq -cn --argjson a "$fam_list" '$a+[{family:"ipv4",qtype:"A"}]')"
            [[ "$want6" == true ]] && fam_list="$(jq -cn --argjson a "$fam_list" '$a+[{family:"ipv6",qtype:"AAAA"}]')"
            local queries='[]' addr_json='[]' any_query_success=false any_negative=false any_filtered=false all_failed=true
            while IFS=$'\t' read -r qfam _qtype; do
                [[ -n "$qfam" ]] || continue
                local rem; rem="$(_cfip_auto_rem)"
                if (( rem <= 0 )); then
                    qres='{"domain":'"$(jq -cn --arg d "$host" '$d')"',"state":"timeout","error":"measurement_budget","addresses":[]}'
                else
                    local qt="$timeout_s"; (( qt > rem )) && qt="$rem"; (( qt < 1 )) && qt=1
                    qres="$(cfip_dns_query_json "$host" "$rip" "$qfam" "$qt" "$mode" "$uid" "$gid" 2>/dev/null || printf '{}')"
                fi
                qstate="$(jq -r '.state // "unavailable"' <<<"$qres")"
                queries="$(jq -cn --argjson a "$queries" --argjson q "$qres" '$a+[$q]')"
                if [[ "$qstate" == resolved ]]; then
                    all_failed=false; any_query_success=true
                    raw_addresses="$(jq -r '.addresses[]?' <<<"$qres")"
                    while IFS= read -r a; do
                        [[ -n "$a" ]] || continue
                        if declare -F cfip_is_public_candidate >/dev/null 2>&1 && ! cfip_is_public_candidate "$a"; then
                            any_filtered=true; continue
                        fi
                        addr_json="$(jq -cn --argjson a "$addr_json" --arg ip "$a" --arg fam "$qfam" '$a+[{ip:$ip,family:$fam,origin:"resolved",protected:true}]')"
                    done <<<"$raw_addresses"
                elif [[ "$qstate" == negative ]]; then
                    all_failed=false; any_negative=true
                elif [[ "$qstate" == timeout || "$qstate" == unavailable ]]; then
                    :
                fi
            done < <(jq -r '.[] | [.family,.qtype] | @tsv' <<<"$fam_list")
            addr_json="$(jq 'unique_by(.ip)' <<<"$addr_json")"
            if [[ "$any_query_success" == true && "$(jq 'length' <<<"$addr_json")" -eq 0 && "$any_filtered" == true ]]; then state=filtered
            elif [[ "$(jq 'length' <<<"$addr_json")" -gt 0 ]]; then state=resolved
            elif [[ "$any_negative" == true ]]; then state=negative
            elif [[ "$all_failed" == true ]]; then state=unavailable
            else state=unavailable; fi
            local domain_summary
            domain_summary="$(jq -cn --arg domain "$host" --arg resolver "$rip" --arg state "$state" --argjson q "$queries" '{domain:$domain,resolver:$resolver,state:$state,queries:$q}')"
            dns_domains="$(jq -cn --argjson a "$dns_domains" --argjson d "$domain_summary" '$a+[$d]')"
            if [[ "$state" == resolved ]]; then
                addresses="$addr_json"; resolver_used="$rip"; resolver_source="$(jq -r '.source // "wan"' <<<"$resolver_entry")"
                resolved_mode="$mode"; chosen_proof="$proof"
                all_failed=false
                break
            fi
            if [[ "$state" == negative ]]; then
                dns_summary="$(jq -cn --arg host "$host" --arg resolver "$rip" --arg mode "$mode" --argjson q "$queries" --argjson proofs "$dns_proofs" \
                  '{literal:false,state:"negative",host:$host,resolver:$resolver,resolverMode:$mode,queries:$q,proofs:$proofs}')"
                _cfip_auto_fail resolution_failed "upstream DNS returned a negative answer for the target host"
                return 0
            fi
            if [[ "$state" == filtered ]]; then
                dns_summary="$(jq -cn --arg host "$host" --arg resolver "$rip" --arg mode "$mode" --argjson q "$queries" --argjson proofs "$dns_proofs" \
                  '{literal:false,state:"filtered",host:$host,resolver:$resolver,resolverMode:$mode,queries:$q,proofs:$proofs}')"
                if [[ "$resolver_explicit" == true ]]; then
                    _cfip_auto_fail resolution_failed "all resolved addresses were rejected as non-public"
                    return 0
                fi
            fi
        done < <(jq -c '.[]' <<<"$candidates")
        if [[ "$(jq 'length' <<<"$addresses")" -eq 0 ]]; then
            if [[ "$(jq -r '.state // ""' <<<"$dns_summary")" == "" ]]; then
                dns_summary="$(jq -cn --arg host "$host" --arg resolver "$resolver_used" --argjson q "$dns_domains" --argjson proofs "$dns_proofs" \
                  '{literal:false,state:"unavailable",host:$host,resolver:(if $resolver=="" then null else $resolver end),domains:$q,queries:[],proofs:$proofs}')"
            fi
            _cfip_auto_fail resolution_failed "target host could not be resolved through the verified resolver"
            return 0
        fi
        dns_summary="$(jq -cn --arg host "$host" --arg resolver "$resolver_used" --arg source "$resolver_source" --arg mode "$resolved_mode" \
          --argjson a "$addresses" --argjson q "$dns_domains" --argjson proofs "$dns_proofs" \
          '{literal:false,state:"resolved",host:$host,addresses:$a,resolver:$resolver,resolverSource:$source,resolverMode:$mode,domains:$q,proofs:$proofs}')"
    fi

    local base_sni="$sni"
    if [[ -z "$base_sni" ]] && [[ "$host_is_literal" == false ]]; then base_sni="$host"; fi
    local mk_base mk_dns_anchor=true
    [[ "$host_is_literal" == true ]] && mk_dns_anchor=false
    mk_base="$(jq -cn --arg host "$host" --arg sni "$base_sni" --argjson port "$port" --arg family "$family" --argjson da "$mk_dns_anchor" \
        '{host:$host,sni:(if $sni=="" then null else $sni end),port:$port,ipFamily:$family,headers:{},alpn:[],timeoutSec:null,auth:{mode:"none"},dnsAnchor:$da,id:"autodetect",name:$host,validationLevel:"http-status"}')"

    local forced="$forced_adapter"
    local base_tls=true
    case "$forced" in ws|grpc) base_tls=false ;; wss|grpcs) base_tls=true ;; *)
        if [[ "$scheme" == http ]]; then base_tls=false; elif [[ "$scheme" == https ]]; then base_tls=true; fi ;;
    esac

    local -a reachable_ips=() reachable_fams=()
    local max_ips="${CFIP_VT_AUTODETECT_IPS:-4}" tried=0
    while IFS=$'\t' read -r _aip _afam; do
        [[ -n "$_aip" ]] || continue
        (( tried >= max_ips )) && break
        if (( $(_cfip_auto_rem) <= 0 )); then
            _cfip_auto_fail measurement_budget "auto-detection exceeded its total time budget"
            return 0
        fi
        local tcp_t rec tcp_to="$timeout_s" rrem; rrem="$(_cfip_auto_rem)"; (( tcp_to > rrem )) && tcp_to="$rrem"; (( tcp_to < 1 )) && tcp_to=1
        tcp_t="$(jq -cn --argjson b "$mk_base" '$b+{adapter:"tcp",path:"/",method:null,httpVersion:null,expectedStatus:[],validationLevel:"tcp"}')"
        rec="$(CFIP_VP_CAPTURE_HEADERS=0 cfip_vp_probe_target "$_aip" "$_afam" "$tcp_t" "$tcp_to")"
        _cfip_auto_add_sample tcp "$rec"
        tried=$((tried+1))
        if [[ "$(jq -r '.success' <<<"$rec")" == true ]]; then
            reachable_ips+=("$_aip"); reachable_fams+=("$_afam")
            (( ${#reachable_ips[@]} >= 2 )) && break
        fi
    done < <(jq -r '.[] | [.ip,.family] | @tsv' <<<"$addresses")
    if (( ${#reachable_ips[@]} == 0 )); then
        _cfip_auto_fail tcp_unreachable "no resolved address accepted a TCP connection"
        return 0
    fi
    local chosen_ip="${reachable_ips[0]}" chosen_family="${reachable_fams[0]}"

    _cfip_auto_probe() {
        local ip="$1" fam="$2" target="$3" timeout="$4" phase="$5" rem rec_to
        rem="$(_cfip_auto_rem)"
        if (( rem <= 0 )); then
            local to="$mk_base"
            rec="$(cfip_vp_record_json "$ip" "$fam" "$host" autodetect "$host" "$(jq -r '.adapter' <<<"$target")" "$host" "$port" false measurement_budget 124 0 0 0 0 0 "" "$ip" unavailable false false "" "" "$(jq -r '.validationLevel // ""' <<<"$target")")"
        else
            rec_to="$timeout"; (( rec_to > rem )) && rec_to="$rem"; (( rec_to < 1 )) && rec_to=1
            rec="$(CFIP_VP_CAPTURE_HEADERS=1 cfip_vp_probe_target "$ip" "$fam" "$target" "$rec_to")"
        fi
        _cfip_auto_add_sample "$phase" "$rec"
        printf '%s' "$rec"
    }
    _cfip_auto_sig() {
        jq -r '
          ([.responseHeaders // {} | to_entries[] | select(.key=="content-type") | .value] | .[0] // "" | ascii_downcase | split(";")[0])
          as $ct | "\(.httpCode // 0)|\($ct)"' <<<"$1"
    }
    _cfip_auto_marks_tls() {
        # A response that arrived after the TLS layer proves the handshake
        # completed, even when the higher-level protocol did not match.
        if [[ "$(jq -r '.success // false' <<<"$1")" == true ]]; then return 0; fi
        case "$(jq -r '.errorClass // ""' <<<"$1")" in
            http_status_mismatch|ws_upgrade_missing|ws_accept_mismatch|http2_unsupported|grpc_no_response|http2_required|header_mismatch|content_type_mismatch|redirect_mismatch) return 0 ;;
        esac
        return 1
    }

    local tls_available=false http_adapter= grpc_adapter= ws_adapter=
    if [[ "$base_tls" == true ]]; then http_adapter=https; grpc_adapter=grpcs; ws_adapter=wss
    else http_adapter=http; grpc_adapter=grpc; ws_adapter=ws; fi

    # Run the HTTP/1.1 baseline on the target, root and a random missing path.
    local miss_path="/cfi-probe-$(date +%s)-$RANDOM"
    local b_target='{}' b_root='{}' b_miss='{}' effective_http="$http_adapter" effective_tls="$base_tls"
    if [[ "$forced" != ws && "$forced" != wss && "$forced" != grpc && "$forced" != grpcs ]]; then
        local tb
        tb="$(jq -cn --argjson b "$mk_base" --arg adapter "$http_adapter" --arg p "$path" \
          '$b+{adapter:$adapter,path:$p,method:"GET",httpVersion:"1.1",expectedStatus:["100-599"],expectContentTypePrefix:null,expectHeader:null,validationLevel:"http-status"}')"
        b_target="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$tb" "$timeout_s" baseline-target)"
        if [[ "$path" == "/" ]]; then b_root="$b_target"; else
            local trb
            trb="$(jq -cn --argjson b "$mk_base" --arg adapter "$http_adapter" --argjson port "$port" \
              '$b+{adapter:$adapter,port:$port,path:"/",method:"GET",httpVersion:"1.1",expectedStatus:["100-599"],expectContentTypePrefix:null,expectHeader:null,validationLevel:"http-status"}')"
            b_root="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$trb" "$timeout_s" baseline-root)"
        fi
        local mb
        mb="$(jq -cn --argjson b "$mk_base" --arg adapter "$http_adapter" --argjson port "$port" --arg p "$miss_path" \
          '$b+{adapter:$adapter,port:$port,path:$p,method:"GET",httpVersion:"1.1",expectedStatus:["100-599"],expectContentTypePrefix:null,expectHeader:null,validationLevel:"http-status"}')"
        b_miss="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$mb" "$timeout_s" baseline-missing)"
        # If no scheme was forced and HTTPS transport was unavailable on an
        # explicit port, try plaintext HTTP on that same port once.
        if [[ -z "$scheme" && "$scheme" != http && "$base_tls" == true ]] && [[ "$(jq -r '.success' <<<"$b_target")" != true ]]; then
            local berr; berr="$(jq -r '.errorClass // ""' <<<"$b_target")"
            if [[ "$berr" == tls_handshake_failed || "$berr" == certificate_invalid || "$berr" == http_or_transport || "$berr" == timeout ]]; then
                local hb hrb hmb
                hb="$(jq -cn --argjson b "$mk_base" --argjson port "$port" --arg p "$path" '$b+{adapter:"http",port:$port,path:$p,method:"GET",httpVersion:"1.1",expectedStatus:["100-599"],expectContentTypePrefix:null,expectHeader:null,validationLevel:"http-status"}')"
                local httprec; httprec="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$hb" 2 plain-http-fallback)"
                if [[ "$(jq -r '.success' <<<"$httprec")" == true ]]; then
                    effective_http=http; effective_tls=false; http_adapter=http; grpc_adapter=grpc; ws_adapter=ws
                    b_target="$httprec"
                    local hroot; hroot="$(jq -cn --argjson b "$mk_base" --argjson port "$port" '$b+{adapter:"http",port:$port,path:"/",method:"GET",httpVersion:"1.1",expectedStatus:["100-599"],expectContentTypePrefix:null,expectHeader:null,validationLevel:"http-status"}')"
                    if [[ "$path" == "/" ]]; then b_root="$b_target"; else b_root="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$hroot" 2 baseline-root-http)"; fi
                    local hmiss; hmiss="$(jq -cn --argjson b "$mk_base" --argjson port "$port" --arg p "$miss_path" '$b+{adapter:"http",port:$port,path:$p,method:"GET",httpVersion:"1.1",expectedStatus:["100-599"],expectContentTypePrefix:null,expectHeader:null,validationLevel:"http-status"}')"
                    b_miss="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$hmiss" 2 baseline-missing-http)"
                fi
            fi
        fi
    fi
    local baseline_ok=false baseline_distinct=false
    if [[ "$(jq -r '.success' <<<"$b_target")" == true && "$(jq -r '.httpCode // 0' <<<"$b_target")" -ge 100 ]]; then baseline_ok=true; fi
    if [[ "$effective_http" == https && "$(jq -r '.success' <<<"$b_target")" == true ]]; then tls_available=true; fi
    local sig_t sig_r sig_m
    sig_t="$(_cfip_auto_sig "$b_target")"; sig_r="$(_cfip_auto_sig "$b_root")"; sig_m="$(_cfip_auto_sig "$b_miss")"
    if [[ "$baseline_ok" == true ]]; then
        if [[ "$path" == "/" ]]; then
            [[ "$sig_t" != "$sig_m" ]] && baseline_distinct=true
        else
            [[ "$sig_t" != "$sig_r" && "$sig_t" != "$sig_m" ]] && baseline_distinct=true
        fi
    fi

    local detected_adapter="" detected_path="$path" detected_status='[]' detected_ctp="" detected_method="GET" detected_httpv="1.1"
    local detected_level="http-status" last_record="$b_target"; local grpc_failed_code="" grpc_no_response=false grpc_catch_all=false ws_catch_all=false
    local grpc_rec='{}' ws_rec='{}' ws_catch='{}' grpc_catch='{}'
    _cfip_auto_tls_probe() {
        (( $(_cfip_auto_rem) > 0 )) || return 0
        local tr to="$timeout_s" t; tr="$(_cfip_auto_rem)"; (( to > tr )) && to="$tr"; (( to < 1 )) && to=1
        local tls_t tls_rec
        tls_t="$(jq -cn --argjson b "$mk_base" --argjson port "$port" '$b+{adapter:"tls",port:$port,path:"/",method:null,httpVersion:null,expectedStatus:[],expectContentTypePrefix:null,expectHeader:null,validationLevel:"tls"}')"
        tls_rec="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$tls_t" "$to" tls)"
        [[ "$(jq -r '.success' <<<"$tls_rec")" == true ]] && tls_available=true
        return 0
    }

    # --- WebSocket upgrade probe (forced or opportunistic). ---
    local ws_needed=false
    case "$forced" in ws|wss) ws_needed=true ;; '') ws_needed=true ;; esac
    if [[ "$ws_needed" == true ]]; then
        local wt
        wt="$(jq -cn --argjson b "$mk_base" --arg adapter "$ws_adapter" --argjson port "$port" --arg p "$path" \
          '$b+{adapter:$adapter,port:$port,path:$p,method:"GET",httpVersion:"1.1",expectedStatus:[101],expectContentTypePrefix:null,expectHeader:null,validationLevel:"ws-upgrade"}')"
        ws_rec="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$wt" "$timeout_s" ws)"
        if [[ "$ws_adapter" == wss ]] && _cfip_auto_marks_tls "$ws_rec"; then tls_available=true; fi
        if [[ "$(jq -r '.success' <<<"$ws_rec")" == true ]]; then
            local wct
            wct="$(jq -cn --argjson b "$mk_base" --arg adapter "$ws_adapter" --argjson port "$port" --arg p "$miss_path" \
              '$b+{adapter:$adapter,port:$port,path:$p,method:"GET",httpVersion:"1.1",expectedStatus:[101],expectContentTypePrefix:null,expectHeader:null,validationLevel:"ws-upgrade"}')"
            ws_catch="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$wct" "$timeout_s" ws-missing)"
            if [[ "$(jq -r '.success' <<<"$ws_catch")" == true || "$(jq -r '.httpCode // 0' <<<"$ws_catch")" == 101 ]]; then
                ws_catch_all=true
                notes="$(jq -cn --argjson n "$notes" '$n+["ws_catch_all_101"]')"
            else
                detected_adapter="$ws_adapter"; detected_level="ws-upgrade"; detected_status='[101]'; detected_method="GET"; detected_httpv="1.1"; detected_ctp=""; last_record="$ws_rec"
            fi
        elif [[ "$forced" == ws || "$forced" == wss ]]; then
            local wserr; wserr="$(jq -r '.errorClass // "ws_upgrade_missing"' <<<"$ws_rec")"
            [[ "$ws_adapter" == wss ]] && _cfip_auto_tls_probe
            _cfip_auto_fail "$wserr" "the forced WebSocket adapter did not complete a 101 Upgrade handshake" "$tls_available"
            return 0
        fi
    fi
    if [[ "$ws_catch_all" == true && ( "$forced" == ws || "$forced" == wss ) ]]; then
        _cfip_auto_fail path_indistinguishable "random paths also return 101; the target path cannot be distinguished" "$tls_available" true
        return 0
    fi

    # --- gRPC over HTTP/2 probe. ---
    local grpc_needed=false
    case "$forced" in grpc|grpcs) grpc_needed=true ;; '') [[ -z "$detected_adapter" ]] && grpc_needed=true ;; esac
    if [[ "$grpc_needed" == true ]]; then
        local gt
        gt="$(jq -cn --argjson b "$mk_base" --arg adapter "$grpc_adapter" --argjson port "$port" --arg p "$path" \
          '$b+{adapter:$adapter,port:$port,path:$p,method:"POST",httpVersion:null,expectedStatus:[200],expectContentTypePrefix:"application/grpc",expectHeader:null,validationLevel:"grpc-h2"}')"
        grpc_rec="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$gt" "$timeout_s" grpc)"
        if [[ "$grpc_adapter" == grpcs ]] && _cfip_auto_marks_tls "$grpc_rec"; then tls_available=true; fi
        if [[ "$(jq -r '.success' <<<"$grpc_rec")" == true ]]; then
            local gct
            gct="$(jq -cn --argjson b "$mk_base" --arg adapter "$grpc_adapter" --argjson port "$port" --arg p "$miss_path" \
              '$b+{adapter:$adapter,port:$port,path:$p,method:"POST",httpVersion:null,expectedStatus:[200],expectContentTypePrefix:"application/grpc",expectHeader:null,validationLevel:"grpc-h2"}')"
            grpc_catch="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$gct" "$timeout_s" grpc-missing)"
            if [[ "$(jq -r '.success' <<<"$grpc_catch")" == true ]]; then
                grpc_catch_all=true
                notes="$(jq -cn --argjson n "$notes" '$n+["grpc_catch_all_200"]')"
            else
                detected_adapter="$grpc_adapter"; detected_level="grpc-h2"; detected_status='[200]'; detected_method="POST"; detected_httpv="2"; detected_ctp="application/grpc"; last_record="$grpc_rec"
            fi
        else
            grpc_failed_code="$(jq -r '.errorClass // ""' <<<"$grpc_rec")"
            if [[ "$grpc_failed_code" == grpc_no_response ]]; then grpc_no_response=true; notes="$(jq -cn --argjson n "$notes" '$n+["grpc_no_response"]')"; fi
            if [[ "$forced" == grpc || "$forced" == grpcs ]]; then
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
            if [[ "$grpc_catch_all" == true ]]; then
                _cfip_auto_fail path_indistinguishable "random paths also return HTTP/2 200 application/grpc; the target path cannot be distinguished" "$tls_available" true
                return 0
            fi
        fi
    fi
    if [[ "$(jq -r '.errorClass // ""' <<<"$grpc_rec")" == http2_unsupported || "$grpc_failed_code" == http2_unsupported || "$grpc_failed_code" == adapter_unsupported ]]; then
        if [[ "$forced" != ws && "$forced" != wss ]]; then
            _cfip_auto_fail http2_unsupported "the active measurement executor does not provide HTTP/2 support"
            return 0
        fi
    fi
    if [[ "$grpc_catch_all" == true ]]; then
        _cfip_auto_fail path_indistinguishable "random paths also return a gRPC response; the target path cannot be distinguished" "$tls_available" true
        return 0
    fi

    # --- Plain HTTP(S) rule when no protocol feature was confirmed. ---
    if [[ -z "$detected_adapter" && "$forced" == "" ]]; then
        if [[ "$baseline_ok" == true && "$baseline_distinct" == true ]]; then
            local code; code="$(jq -r '.httpCode' <<<"$b_target")"
            detected_adapter="$effective_http"; detected_level="http-status"; detected_status="[$code]"; detected_method="GET"; detected_httpv="1.1"; detected_ctp=""; last_record="$b_target"
        elif [[ "$grpc_no_response" == true ]]; then
            if [[ "$baseline_ok" == true && "$baseline_distinct" == true ]]; then
                # Ordinary HTTP is stable and distinguishable; remember that
                # gRPC was not confirmed in the summary notes.
                local code; code="$(jq -r '.httpCode' <<<"$b_target")"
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
            # Decide whether a certificate-validated TLS handshake is available
            # as a user-selectable fallback (never written automatically).
            local tls_t tls_rec
            tls_t="$(jq -cn --argjson b "$mk_base" --argjson port "$port" '$b+{adapter:"tls",port:$port,path:"/",method:null,httpVersion:null,expectedStatus:[],expectContentTypePrefix:null,expectHeader:null,validationLevel:"tls"}')"
            tls_rec="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$tls_t" "$timeout_s" tls)"
            [[ "$(jq -r '.success' <<<"$tls_rec")" == true ]] && tls_available=true
            _cfip_auto_fail path_indistinguishable "the target path could not be distinguished from the fallback responses" "$tls_available" true
            return 0
        fi
    fi
    if [[ -z "$detected_adapter" ]]; then
        _cfip_auto_fail path_indistinguishable "no validation contract could be confirmed" "$tls_available" true
        return 0
    fi

    # --- Stability: another resolved IP when available, otherwise repeat. ---
    local final_target final_rec second_ip final_phase
    final_target="$(jq -cn --argjson b "$mk_base" --arg adapter "$detected_adapter" --argjson port "$port" --arg p "$detected_path" \
        --arg method "$detected_method" --arg httpv "$detected_httpv" --argjson status "$detected_status" --arg ctp "$detected_ctp" --arg level "$detected_level" \
      '$b+{adapter:$adapter,port:$port,path:$p,method:(if $method=="" then null else $method end),
           httpVersion:$httpv,expectedStatus:$status,
           expectContentTypePrefix:(if $ctp=="" then null else $ctp end),expectHeader:null,validationLevel:$level}')"
    local final_phase='stability'
    if (( ${#reachable_ips[@]} >= 2 )); then
        second_ip="${reachable_ips[1]}"
        local final_rec2; final_rec2="$(_cfip_auto_probe "$second_ip" "${reachable_fams[1]}" "$final_target" "$timeout_s" stability-second-ip)"
        local ok2; ok2="$(jq -r '.success' <<<"$final_rec2")"
        local match2=true
        if [[ "$detected_adapter" == http || "$detected_adapter" == https ]]; then
            [[ "$(jq -r '.httpCode // 0' <<<"$final_rec2")" == "$(jq -r '.httpCode // 0' <<<"$last_record")" ]] || match2=false
        elif [[ "$detected_adapter" == grpc || "$detected_adapter" == grpcs ]]; then
            [[ "$(jq -r '.responseHeaders["content-type"] // ""' <<<"$final_rec2" | tr 'A-Z' 'a-z')" == application/grpc* ]] || match2=false
        fi
        if [[ "$ok2" != true || "$match2" != true ]]; then
            _cfip_auto_fail multi_ip_mismatch "the validation contract did not match on a second resolved IP" "$tls_available" true
            return 0
        fi
    else
        local final_rec_rep; final_rec_rep="$(_cfip_auto_probe "$chosen_ip" "$chosen_family" "$final_target" "$timeout_s" stability-repeat)"
        if [[ "$(jq -r '.success' <<<"$final_rec_rep")" != true ]]; then
            _cfip_auto_fail unstable "the validation contract was not stable on repeat confirmation" "$tls_available" true
            return 0
        fi
    fi

    local config_json cfg_final err_code="" validated median_latency sample_count sample_successes
    config_json="$(jq -cn --argjson b "$mk_base" --arg adapter "$detected_adapter" --arg path "$detected_path" \
      --argjson status "$detected_status" --arg ctp "$detected_ctp" --arg method "$detected_method" --arg httpv "$detected_httpv" --arg level "$detected_level" \
      --argjson port "$port" --arg host "$host" '
      $b + {adapter:$adapter,port:$port,path:$path,method:(if $method=="" then null else $method end),
        httpVersion:(if $adapter=="tcp" or $adapter=="tls" then null else $httpv end),
        expectedStatus:$status,expectContentTypePrefix:(if $ctp=="" then null else $ctp end),
        expectHeader:null,validationLevel:$level}')"
    validated="$(cfip_vt_normalize_targets "$(jq -cn --argjson c "$config_json" '[$c]')" 2>/dev/null)" || err_code="${CFIP_VT_LAST_ERROR:-derived_config_invalid}"
    if [[ -n "$err_code" || -z "$validated" ]]; then
        _cfip_auto_fail derived_config_invalid "${err_code:-derived_config_invalid}" "$tls_available"
        return 0
    fi
    cfg_final="$(jq -c '.[0] | del(.id, .origin)' <<<"$validated")"
    _cfip_auto_load_samples
    sample_successes="$(jq --arg adapter "$detected_adapter" '[.[] | select(.success==true and .adapter==$adapter)] | length' <<<"$samples")"
    sample_count="$(jq 'length' <<<"$samples")"
    median_latency="$(jq -r --arg adapter "$detected_adapter" '[.[] | select(.success==true and .adapter==$adapter) | .totalMs // empty] | sort | if length>0 then .[length/2|floor] else null end' <<<"$samples")"
    local safe_headers
    safe_headers="$(jq -c '
      def safe_headers: with_entries(select(.key as $k | (["set-cookie","cookie","authorization","proxy-authorization","www-authenticate","proxy-authenticate","x-auth-token","x-api-key","api-key"] | index($k)) == null));
      (.responseHeaders // {}) | safe_headers' <<<"$last_record" 2>/dev/null || printf '{}')"
    local safe_samples
    safe_samples="$(jq -c '
      def safe_headers: with_entries(select(.key as $k | (["set-cookie","cookie","authorization","proxy-authorization","www-authenticate","proxy-authenticate","x-auth-token","x-api-key","api-key"] | index($k)) == null));
      map(if has("responseHeaders") then .responseHeaders |= safe_headers else . end | del(.detail))' <<<"$samples")"
    local elapsed=$(( $(_cfip_auto_rem) ))
    elapsed=$(( max_total - elapsed ))
    local summary_resolver="$resolver_used" summary_resolver_source="$resolver_source"
    if [[ "$host_is_literal" == true ]]; then summary_resolver=""; summary_resolver_source="literal"; fi
    [[ -n "$samples_file" ]] && rm -f "$samples_file"
    jq -cn --argjson config "$cfg_final" --arg adapter "$detected_adapter" --arg validationLevel "$detected_level" \
      --argjson samples "$safe_samples" --argjson missing "$b_miss" --argjson notes "$notes" --argjson dns "$dns_summary" \
      --argjson latency "${median_latency:-null}" --arg resolver "$summary_resolver" --arg resolverSource "$summary_resolver_source" \
      --argjson sampleCount "$sample_count" --argjson sampleSuccesses "$sample_successes" \
      --arg chosenIp "$chosen_ip" --argjson port "$(jq -r '.port' <<<"$cfg_final")" \
      --argjson lastHeaders "$safe_headers" --argjson elapsed "$elapsed" --argjson tls "$tls_available" \
      '{success:true,mode:"read-only",config:$config,
        summary:{adapter:$adapter,validationLevel:$validationLevel,latencyMs:$latency,port:$port,
          samples:$sampleCount,successfulSamples:$sampleSuccesses,chosenIp:$chosenIp,dns:$dns,
          dnsResolver:(if $resolver=="" then null else $resolver end),dnsResolverSource:(if $resolverSource=="" then null else $resolverSource end),
          responseHeaders:$lastHeaders,missingPath:{httpCode:($missing.httpCode // 0),success:($missing.success // false)},
          notes:$notes,observedAt:(now|floor),autodetectMs:($elapsed*1000),tlsAvailable:$tls},
        probes:$samples,
        message:"detected only; configuration was not saved"}'
}
cfip_vt_status_summary_json() {
    local targets="${1:-${CFIP_TARGETS_JSON:-[]}}" mode="${2:-${CFIP_VALIDATION_MODE:-legacy}}" resolver="${3:-${CFIP_DNS_RESOLVER:-}}"
    local dns_file="${CFIP_RUNTIME_DIR:-/tmp/cf_ip}/dns-anchor-status.json" val_file="${CFIP_RUNTIME_DIR:-/tmp/cf_ip}/validation-targets-status.json"
    local dns='null' val='null'
    [[ -s "$dns_file" ]] && dns="$(jq -c . "$dns_file" 2>/dev/null || printf null)"
    [[ -s "$val_file" ]] && val="$(jq -c . "$val_file" 2>/dev/null || printf null)"
    local fp="${CFIP_VALIDATION_TARGETS_FINGERPRINT:-${CFIP_TARGETS_FINGERPRINT:-}}"
    jq -cn --argjson targets "$(cfip_vt_redact_targets "$targets")" --arg mode "$mode" \
      --arg resolver "$resolver" --argjson fingerprint "$(jq -cn --arg f "$fp" 'if $f=="" then null else $f end')" \
      --argjson dnsAnchor "$dns" --argjson lastValidation "$val" \
      '{schemaVersion:1,mode:$mode,dnsResolver:(if $resolver=="" then null else $resolver end),
        fingerprint:$fingerprint,targets:$targets,dnsAnchor:$dnsAnchor,
        lastValidation:(if $lastValidation==null then null
          elif $fingerprint==null then null
          elif ($lastValidation.fingerprint // null)==null then null
          elif $lastValidation.fingerprint==$fingerprint then $lastValidation
          else null end)}'
}