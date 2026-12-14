#!/usr/bin/env bash
# shellcheck shell=bash
# CFI Measurement Direct Path.
#
# One resolver decides how measurement traffic reaches the pinned Cloudflare
# address without being taken over by a transparent proxy, and one executor
# (probe-exec) applies that decision to every measurement child. The resolver
# reads the live nftables ruleset once, walks the OUTPUT hook the way the
# kernel would for "tcp dport 443 to a candidate address", and reports only
# what it can prove:
#
#   native       no local OUTPUT rule can intercept the measurement traffic
#   identity     an existing socket-group/socket-user exemption is reachable by
#                changing only the probe child's ids
#   unsupported  no trustworthy direct path (reported, never faked)
#   disabled     the operator turned proxy bypass off
#
# Mark/combined mechanisms are detected and reported, but never claimed as
# usable: a shell wrapper cannot set SO_MARK on another program's sockets and
# CFST is a static Go binary. See docs/wiki/Proxy-Integration.md.

CFIP_DP_MODE=""
CFIP_DP_REASON=""
CFIP_DP_PROVEN=false
CFIP_DP_UID=""
CFIP_DP_GID=""
CFIP_DP_FAMILIES_JSON="{}"
CFIP_DP_MARK_DETECTED=false
CFIP_DP_FINGERPRINT=""
CFIP_DP_STATE_FILE="${CFIP_DP_STATE_FILE:-}"

cfip_dp_state_file() {
    printf '%s' "${CFIP_DP_STATE_FILE:-${CFIP_RUNTIME_DIR:-/tmp/cf_ip}/measurement-path.json}"
}

# Address families this run actually measures.
cfip_dp_ip_type() {
    case "${CFIP_IP_TYPE:-ipv4}" in
        ipv4|ipv6|both) printf '%s' "${CFIP_IP_TYPE:-ipv4}" ;;
        *) printf 'ipv4' ;;
    esac
}

cfip_dp_families() {
    case "$(cfip_dp_ip_type)" in
        ipv6) printf '6' ;;
        both) printf '4 6' ;;
        *) printf '4' ;;
    esac
}

# One nftables snapshot per resolve. `nft -j` is the structured source; a build
# that cannot emit JSON falls back to the verified text inventory.
cfip_dp_snapshot() {
    CFIP_DP_SNAPSHOT_JSON=""
    if [[ -n "${CFIP_DP_NFT_JSON_FIXTURE:-}" ]]; then
        [[ -r "$CFIP_DP_NFT_JSON_FIXTURE" ]] || return 3
        CFIP_DP_SNAPSHOT_JSON="$(cat "$CFIP_DP_NFT_JSON_FIXTURE")"
        return 0
    fi
    command -v nft >/dev/null 2>&1 || return 3
    CFIP_DP_SNAPSHOT_JSON="$(nft -j list ruleset 2>/dev/null)" || { CFIP_DP_SNAPSHOT_JSON=""; return 3; }
    [[ -n "$CFIP_DP_SNAPSHOT_JSON" ]] || return 3
    return 0
}

# Compile `nft -j list ruleset` into the flat form the walker consumes:
#   C <family> <table> <chain> <base> <prio>
#   R <fam> <family> <table> <chain> <appl> <conds> <verdict>
# `conds` keeps only decision-relevant atoms: socket ids, marks, and a trailing
# '?' for atoms this walker does not model. `appl` is yes|no|deferred, where
# deferred means a destination-scoped rule while the candidate scope is unknown.
cfip_dp_compile_program() {
    cat <<'JQ'
def isnum: type=="number";
# OpenWrt builds jq without oniguruma, so regex helpers abort the whole program.
# Every numeric check below is expressed with explode/all instead.
def digits: (explode) as $c | ($c|length)>0 and all($c[]; .>=48 and .<=57);
def metal: (.meta? | type)=="object";
def port_has_443:
    if isnum then .==443
    elif type=="string" then (.=="443" or .=="https")
    elif (type=="object") and ((.set?|type)=="array") then any(.set[]; port_has_443)
    elif (type=="object") and ((.range?|type)=="array") then (.range[0]<=443 and 443<=.range[1])
    else true end;
def numset:
    if isnum then [.]
    elif type=="string" then (if digits then [tonumber] else [] end)
    elif (type=="object") and ((.set?|type)=="array") then [.set[]|select(isnum)]
    else [] end;
def v4num:
    (split(".")) as $p
    | if ($p|length)==4 and all($p[]; digits)
      then (($p[0]|tonumber)*16777216 + ($p[1]|tonumber)*65536 + ($p[2]|tonumber)*256 + ($p[3]|tonumber))
      else null end;
def v4_in($ip; $cidr):
    ($cidr|split("/")) as $c
    | (if ($c|length)>1 then ($c[1]|tonumber) else 32 end) as $bits
    | ($c[0]|v4num) as $net
    | if $net==null or $ip==null or $bits<0 or $bits>32 then false
      else (if $bits==0 then 4294967296 else pow(2; 32-$bits) end) as $block
        | ((($net|floor) / $block)|floor) == ((($ip|floor) / $block)|floor)
      end;
def specs:
    if type=="string" then [.]
    elif (type=="object") and ((.prefix?|type)=="object") then [((.prefix.addr|tostring) + "/" + ((.prefix.len//32)|tostring))]
    elif (type=="object") and ((.set?|type)=="array") then [.set[] | select(type=="string" or ((.prefix?|type)=="object"))
        | if type=="string" then . else ((.prefix.addr|tostring) + "/" + ((.prefix.len//32)|tostring)) end]
    else [] end;
def cond_token($c):
    if ($c.k=="g" or $c.k=="u") then
        (($c.v|numset)) as $s
        | if ($s|length)==0 then "?"
          else ($c.k + ":" + (if $c.op=="!=" then "!=" else "=" end) + ":" + ($s|map(tostring)|join("|")))
          end
    elif ($c.k=="m") then
        if (($c.mask|isnum) and ($c.v|isnum)) then
            ("mm:" + (if $c.op=="!=" then "!=" else "=" end) + ":" + (($c.mask)|tostring) + "/" + (($c.v)|tostring))
        else
            (($c.v|numset)) as $s
            | if ($s|length)==0 then "?"
              else ("m:" + (if $c.op=="!=" then "!=" else "=" end) + ":" + ($s|map(tostring)|join("|")))
              end
        end
    else "?" end;

def cand_in_group($c; $g):
    ($c|v4num) as $ip
    | if $ip==null then false
      else ( [ $g.specs[] | . as $cidr | v4_in($ip; $cidr) ] | any ) as $hit
        | if $g.neg then ($hit|not) else $hit end
      end;

def rule_scan($cands; $known):
    reduce (.expr // [])[] as $e (
        {fam:"", appl:"yes", conds:[], unknown:false, verdict:"none", daddr_groups:[]};
        if ($e|has("match")) then
            ($e.match) as $m | ($m.left // {}) as $l | ($m.right) as $rt
            | if ($l|metal) then
                  ($l.meta.key) as $k
                  | if ($k=="skgid" or $k=="skuid") then
                        .conds += [{k:(if $k=="skgid" then "g" else "u" end), op:$m.op, v:$rt}]
                    elif ($k=="mark") then
                        .conds += [{k:"m", op:$m.op, v:$rt, mask:null}]
                    elif ($k=="l4proto") then
                        (if ($rt=="tcp" and $m.op=="==") or ($rt!="tcp" and $m.op=="!=") then . else .appl="no" end)
                    elif ($k=="nfproto") then
                        if (($rt|tostring)=="ipv4" or ($rt|tostring)=="2") then
                            (if $m.op=="==" then .fam="4" elif $m.op=="!=" then .fam="6" else . end)
                        elif (($rt|tostring)=="ipv6" or ($rt|tostring)=="10") then
                            (if $m.op=="==" then .fam="6" elif $m.op=="!=" then .fam="4" else . end)
                        else .unknown=true end
                    else .unknown=true end
              elif ((($l["&"]?|type)=="array") and ($l["&"][0].meta.key?=="mark") and (($l["&"][1]|isnum))) then
                  .conds += [{k:"m", op:$m.op, v:$rt, mask:$l["&"][1]}]
              elif (($l.payload?|type)=="object") then
                  ($l.payload) as $p
                  | if ($p.protocol=="udp" or $p.protocol=="sctp" or $p.protocol=="dccp") then .appl="no"
                    elif ($p.protocol=="ip" and $p.field=="daddr") then
                        .fam="4"
                        | (($rt|specs)) as $s
                        | if ($s|length)>0 then
                            .daddr_groups += [{specs:$s, neg:($m.op=="!=")}]
                         else .unknown=true end
                    elif ($p.protocol=="ip6") then .fam="6" | .unknown=true
                    elif ($p.field=="dport" and $p.protocol=="tcp") then
                        (if ($rt|port_has_443) then . else .appl="no" end)
                    elif ($p.field=="dport") then (if ($rt|port_has_443) then . else .appl="no" end)
                    elif ($p.field=="sport") then .
                    else .unknown=true end
              else .unknown=true end
        elif ($e|has("return")) then (if .verdict=="none" then .verdict="ret" else . end)
        elif ($e|has("accept")) then (if .verdict=="none" then .verdict="acc" else . end)
        elif (($e|has("drop")) or ($e|has("reject"))) then .verdict="drop"
        elif ($e|has("jump")) then .verdict=("jump:"+$e.jump.target)
        elif ($e|has("goto")) then .verdict=("goto:"+$e.goto.target)
        elif (($e|has("redirect")) or ($e|has("dnat")) or ($e|has("tproxy")) or ($e|has("masquerade"))
              or ($e|has("dup")) or ($e|has("fwd")) or ($e|has("queue"))) then .verdict="int"
        elif ($e|has("vmap")) then
            # A verdict map that only accepts or returns cannot take the packet
            # anywhere else, so it is not an interception even when its key is a
            # condition this walker does not model. Stock fw4 ships exactly such
            # a rule (`ct state vmap { established: accept, related: accept }`).
            ($e.vmap.data.set? // [] | map(.[1])) as $vm
            | if ($vm|length)==0 then .verdict="bad"
              elif any($vm[]; has("redirect") or has("dnat") or has("tproxy") or has("masquerade")
                    or has("dup") or has("fwd") or has("queue")) then .verdict="int"
              elif any($vm[]; has("drop") or has("reject")) then .verdict="drop"
              elif all($vm[]; has("accept")) then .
              else .verdict="bad" end
        elif ($e|has("meta")) then
            (if (($e.meta.key?=="mark") and (($e.meta.value?|isnum))) then .verdict=("mark:"+(($e.meta.value)|tostring)) else . end)
        else . end)
    | (.daddr_groups) as $grps
    | (if (.appl=="yes") and (($grps|length)>0) then
          (if ($known|not) then "deferred"
           else
             [ $cands[] | . as $c
               | (reduce $grps[] as $g (true; . and cand_in_group($c; $g))) ]
             | if length==0 then "yes"
               else (map(select(.))|length) as $hits
                 | if $hits==0 then "no"
                   elif $hits==length then "yes"
                   else "partial" end
               end
           end)
       else .appl end) as $appl
    | ( (.conds | map(cond_token(.))) + (if .unknown then ["?"] else [] end) ) as $tokens
    | ($tokens|map(select(.!=""))|join(",")) as $j
    | [.fam, $appl, (if $j=="" then "-" else $j end), .verdict];

    [ .nftables[]? | objects ] as $all
    | [ $all[] | select(has("chain")) | .chain ] as $chains
    | ( [ $chains[]
          | ["C", (.family//""), (.table//""), (.name//""),
             (if ((.hook//"")=="output") then "1" else "0" end), (((.prio//0))|tostring)] ]
        + [ $all[] | select(has("rule")) | .rule
            | (.family//"") as $f
            | (rule_scan($cands; $known)) as $s
            | ["R", (if $f=="ip" then "4" elif $f=="ip6" then "6" else $s[0] end),
                    $f, (.table//""), (.chain//""), $s[1], $s[2], $s[3]] ] )
    | .[] | @tsv
JQ
}

# $1 ruleset JSON, $2 IPv4 candidate list JSON array, $3 "true" when that list
# is the real scope for this run.
cfip_dp_compile() {
    local json="$1" cands="${2:-[]}" known="${3:-false}" program
    program="$(cfip_dp_compile_program)" || return 1
    printf '%s' "$json" | jq -r --argjson cands "$cands" --argjson known "$known" "$program" 2>/dev/null
}

cfip_dp_walk_program() {
    cat <<'AWK'
function band(a, b,   r,p) {
    r=0; p=1; a=(a<0?0:a); b=(b<0?0:b)
    while (a>0 && b>0) {
        if (a%2==1 && b%2==1) r+=p
        a=int(a/2); b=int(b/2); p*=2
    }
    return r
}
function eval_cond(tok,   a,n,k,i,xi,xs,vals,found,mask,want,got) {
    n=split(tok,a,":")
    if (n<3) return -1
    k=a[1]
    if (k=="g" || k=="u") {
        split(a[3],xs,"|"); found=0
        for (i=1;i<=length(xs);i++) if (xs[i] ~ /^[0-9]+$/) {
            if (k=="g") { if (xs[i]+0==SGID) found=1 } else { if (xs[i]+0==SUID) found=1 }
        }
        return (a[2]=="=" ? found : (found?0:1))
    }
    if (k=="m") {
        split(a[3],xs,"|"); found=0
        for (i=1;i<=length(xs);i++) if (xs[i] ~ /^[0-9]+$/ && xs[i]+0==M) found=1
        return (a[2]=="=" ? found : (found?0:1))
    }
    if (k=="mm") {
        split(a[3],vals,"/")
        mask=vals[1]+0; want=vals[2]+0; got=band(M,mask)
        return (a[2]=="=" ? (got==want) : (got!=want))
    }
    return -1
}
function applies(conds,   n,i,r,unk,c) {
    if (conds=="-" || conds=="") return 1
    n=split(conds,c,","); unk=0
    for (i=1;i<=n;i++) {
        r=eval_cond(c[i])
        if (r==0) return 0
        if (r<0) unk=1
    }
    return (unk ? 2 : 1)
}
function walk(key, depth,   i,rid,ap,v,tgt,res,tkey,parts) {
    if (depth>32) return "uncertain"
    for (i=1;i<=cnt[key];i++) {
        rid=rids[key,i]
        if (rfam[rid]!="" && rfam[rid]!=FAM) continue
        ap=rappl[rid]
        if (ap=="no") continue
        if (ap=="deferred") { deferred=1; continue }
        v=rverdict[rid]
        res=applies(rconds[rid])
        if (res==0) continue
        if (res==2) {
            # Unknown conditions: only a branch proven direct may pass. A
            # possible redirect, drop or mark rewrite, and a jump/goto into a
            # chain this walker cannot read, must never be skipped as if the
            # rule could not match.
            if (v=="drop") return "blocked"
            if (v=="int") return "intercept"
            if (v=="bad") return "uncertain"
            if (v ~ /^mark:/) return "uncertain"
            if (v ~ /^(jump|goto):/) {
                tgt=v; sub(/^[^:]*:/,"",tgt)
                split(key,parts,SUBSEP)
                tkey=parts[1] SUBSEP parts[2] SUBSEP tgt
                if (!(tkey in cnt)) return "uncertain"
                res=walk(tkey, depth+1)
                if (res=="intercept" || res=="blocked" || res=="uncertain") return res
                if (v ~ /^goto:/) return "uncertain"
                continue
            }
            # ret/accept/none: not granting an unproven exemption is safe.
            continue
        }
        if (ap=="partial") {
            # Only part of the candidate scope reaches this rule. Any possible
            # interception still invalidates the whole-family proof, while a
            # possible exemption cannot justify one.
            if (v=="drop") return "blocked"
            if (v=="int") return "intercept"
            if (v=="bad") return "uncertain"
            if (v ~ /^mark:/) return "uncertain"
            if (v ~ /^(jump|goto):/) {
                tgt=v; sub(/^[^:]*:/,"",tgt)
                split(key,parts,SUBSEP)
                tkey=parts[1] SUBSEP parts[2] SUBSEP tgt
                if (!(tkey in cnt)) return "uncertain"
                res=walk(tkey, depth+1)
                if (res=="intercept" || res=="blocked" || res=="uncertain") return res
                continue
            }
            continue
        }
        if (v=="ret" || v=="acc") return "continue"
        if (v=="drop") return "blocked"
        if (v=="int") return "intercept"
        if (v=="bad") return "uncertain"
        if (v ~ /^mark:/) { M=substr(v,6)+0; continue }
        if (v ~ /^(jump|goto):/) {
            tgt=v; sub(/^[^:]*:/,"",tgt)
            split(key,parts,SUBSEP)
            tkey=parts[1] SUBSEP parts[2] SUBSEP tgt
            if (!(tkey in cnt)) return "uncertain"
            res=walk(tkey, depth+1)
            if (v ~ /^goto:/) return res
            if (res!="continue") return res
            continue
        }
    }
    return "continue"
}
BEGIN { FS="\t" }
{ if (NF<5) next
  if ($1=="C") {
      key=$2 SUBSEP $3 SUBSEP $4
      if (!(key in cnt)) cnt[key]=0
      if ($5+0==1) { nb++; bases[nb]=key; bprio[nb]=$6+0 }
  } else if ($1=="R") {
      key=$3 SUBSEP $4 SUBSEP $5
      n++; rfam[n]=$2; rappl[n]=$6; rconds[n]=$7; rverdict[n]=$8
      cnt[key]++; rids[key,cnt[key]]=n
  }
}
END {
    # Lowest priority value runs first: that is the kernel's hook order.
    for (i=2;i<=nb;i++) { vk=bases[i]; vp=bprio[i]; j=i-1
        while (j>=1 && bprio[j]>vp) { bases[j+1]=bases[j]; bprio[j+1]=bprio[j]; j-- }
        bases[j+1]=vk; bprio[j+1]=vp
    }
    if (nb==0) { print "direct"; exit 0 }
    for (i=1;i<=nb;i++) {
        res=walk(bases[i], 0)
        if (res=="intercept") { print "intercept"; exit 0 }
        if (res=="blocked") { print "blocked"; exit 0 }
        if (res=="uncertain") { print "uncertain"; exit 0 }
    }
    print (deferred ? "deferred" : "direct")
}
AWK
}

# $1 compiled ruleset, $2 uid, $3 gid, $4 family (4|6)
cfip_dp_walk() {
    local compiled="$1" uid="$2" gid="$3" family="$4"
    printf '%s\n' "$compiled" | awk -v SUID="$uid" -v SGID="$gid" -v FAM="$family" -v M=0 \
        "$(cfip_dp_walk_program)"
}

# True when an exemption that decides this family depends on a packet/socket
# mark: the mechanism CFI cannot set on a third-party client.
cfip_dp_mark_bypass_detected() {
    local compiled="$1" family="$2"
    printf '%s\n' "$compiled" | awk -F'\t' -v FAM="$family" '
        $1=="R" && ($2=="" || $2==FAM) && $6!="no" && ($8=="ret" || $8=="acc") {
            n=split($7,c,","); hit=0
            for (i=1;i<=n;i++) {
                split(c[i],a,":")
                if (a[1]=="m" && a[2]!="!=" && a[3] ~ /[1-9]/) hit=1
                if (a[1]=="m" && a[2]=="!=" && a[3] ~ /[1-9]/) hit=1
                if (a[1]=="mm") { split(a[3],v,"/"); if (v[2]+0 != 0) hit=1 }
            }
            if (hit) found=1
        }
        END { exit(found ? 0 : 1) }'
}

# 0 = plain route, 1 = tunnel-like egress, 2 = no usable route.
#
# A PPPoE WAN link is a normal egress: OpenWrt names it `pppoe-wan` (or
# `ppp<id>` on older setups), so a bare name must not make it look like a VPN.
# Actual VPN/tunnel devices keep their distinctive names (tun/wg/tailscale/...).
cfip_dp_route_state() {
    local family="$1" address="$2" route dev src sources
    route="$(ip "-$family" route get "$address" 2>/dev/null)" || {
        # netifd installs source-specific IPv6 defaults; a lookup without a
        # source can fail although a local socket would pick a WAN address.
        [[ "$family" == 6 ]] || return 2
        sources="$(ip -6 -o addr show scope global 2>/dev/null |
            awk '$4 ~ /^[23]/ && !/ tentative | deprecated / {split($4,a,"/"); print a[1]}')" || return 2
        [[ -n "$sources" ]] || return 2
        route=""
        while read -r src; do
            [[ -n "$src" ]] || continue
            route="$(ip -6 route get "$address" from "$src" 2>/dev/null)" || return 2
            [[ -n "$route" ]] && break
        done <<<"$sources"
        [[ -n "$route" ]] || return 2
    }
    dev="$(awk '{for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}' <<<"$route")"
    [[ -n "$dev" ]] || return 2
    case "$dev" in
        pppoe-*|ppp[0-9]*) return 0 ;;
        tun*|utun*|tap*|wg*|tailscale*|zt*|mihomo*|Meta*|singtun*|clash*|vpn*|nordlynx*|proton*)
            return 1 ;;
    esac
    return 0
}

# Legacy xtables inventory: releases before fw4 can still hand the packet to a
# REDIRECT/TPROXY rule that nftables does not show.
cfip_dp_legacy_state() {
    local inventory="$1" rc=0
    if [[ -z "$inventory" ]]; then
        command -v iptables-save >/dev/null 2>&1 || return 1
        inventory="$(iptables-save -t nat 2>/dev/null)" || return 2
        [[ -n "$inventory" ]] || return 1
    fi
    if declare -F cfip_measurement_parse_iptables_nat >/dev/null 2>&1; then
        printf '%s\n' "$inventory" | cfip_measurement_parse_iptables_nat || rc=$?
        case "$rc" in
            0) return 0 ;;
            1) return 1 ;;
            *) return 2 ;;
        esac
    fi
    grep -Eq '^-A [^ ]+ .*(-j|--jump) (REDIRECT|DNAT|TPROXY)( |$)' <<<"$inventory" && return 0
    return 1
}

# Destination scope for destination-scoped rules: the IPv4 candidates this run
# will actually measure. Returns 1 when the scope is not known yet.
cfip_dp_scope_json() {
    local raw="" file
    if [[ -n "${CFIP_MEASUREMENT_CANDIDATE_IPS:-}" ]]; then
        raw="${CFIP_MEASUREMENT_CANDIDATE_IPS}"
    elif [[ -n "${CFIP_MEASUREMENT_CANDIDATES:-}" ]]; then
        raw="${CFIP_MEASUREMENT_CANDIDATES}"
    elif [[ -n "${CFIP_MEASUREMENT_CANDIDATES_FILE:-}" ]]; then
        file="${CFIP_MEASUREMENT_CANDIDATES_FILE}"
        [[ -r "$file" ]] || { printf '[]'; return 1; }
        raw="$(jq -r 'if type=="array" then .[] else .candidates[] end | .ip // empty' "$file" 2>/dev/null)" || {
            printf '[]'; return 1
        }
    fi
    [[ -n "$raw" ]] || { printf '[]'; return 1; }
    if [[ "$raw" == \[* ]]; then
        printf '%s' "$raw" | jq -c '[if type=="array" then .[] else .candidates[] end | .ip // empty]' 2>/dev/null &&
            return 0
        printf '[]'; return 1
    fi
    printf '%s\n' "${raw//,/ }" | tr ' ' '\n' |
        awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print}' | jq -Rsc 'split("\n")|map(select(length>0))'
    return 0
}

# Socket identities that may be borrowed. Only dedicated high ids are trusted:
# borrowing a real service account would make CFI traffic impersonate that
# service, and uid/gid 0 would not isolate the probe at all. A rule that only
# exempts part of the candidate scope cannot justify a whole-run identity.
cfip_dp_identity_candidates() {
    local compiled="$1" family="$2"
    printf '%s\n' "$compiled" | awk -F'\t' -v FAM="$family" '
        $1=="R" && ($2=="" || $2==FAM) && $6=="yes" && ($8=="ret" || $8=="acc") {
            n=split($7,c,","); 
            for (i=1;i<=n;i++) {
                split(c[i],a,":")
                if (a[1]!="g" && a[1]!="u") continue
                if (a[2]!="=") continue
                split(a[3],v,"|")
                for (j=1;j<=length(v);j++)
                    if (v[j] ~ /^[0-9]+$/ && v[j]+0>=60000 && v[j]+0<=65535) print a[1], v[j]+0
            }
        }' | sort -u
}

# Verify that probe-exec really reaches the requested identity before claiming
# an identity-based direct path.
cfip_dp_enforcement_ready() {
    local uid="$1" gid="$2" out
    [[ -n "${CFIP_PROBE_EXEC:-}" && -x "${CFIP_PROBE_EXEC}" ]] || return 1
    out="$(CFIP_DP_MODE=identity CFIP_DP_UID="$uid" CFIP_DP_GID="$gid" \
        "$CFIP_PROBE_EXEC" sh -c 'printf "%s:%s" "$(id -u)" "$(id -g)"' 2>/dev/null)" || return 1
    [[ "$out" == "$uid:$gid" ]]
}

# Fingerprint of everything that decides the measurement path. Counters and
# handles are dropped: they change without changing the path.
cfip_dp_fingerprint_for() {
    local json="$1" extra="$2" normalized
    normalized="$(printf '%s' "$json" | jq -c 'walk(if type=="object" then del(.handle)
        | (if (.counter?|type)=="object" then .counter={} else . end) else . end)' 2>/dev/null)" || normalized="$json"
    printf '%s\n%s' "$normalized" "$extra" | sha256sum | awk '{print $1}'
}

# Text inventories carry live counters and handles that do not change the path;
# strip them so a fallback run does not report a spurious ruleset change.
cfip_dp_fingerprint_text() {
    local raw="$1" extra="$2" normalized
    normalized="$(printf '%s' "$raw" | sed -E 's/counter packets [0-9]+ bytes [0-9]+ //g; s/# handle [0-9]+//g')"
    printf '%s\n%s' "$normalized" "$extra" | sha256sum | awk '{print $1}'
}

# Serialize the resolver result held in the CFIP_DP_* globals.
cfip_dp_json_from_globals() {
    jq -cn --arg mode "$CFIP_DP_MODE" --arg reason "$CFIP_DP_REASON" --argjson proven "$CFIP_DP_PROVEN" \
        --argjson families "${CFIP_DP_FAMILIES_JSON:-{\}}" --arg uid "${CFIP_DP_UID:-}" --arg gid "${CFIP_DP_GID:-}" \
        --argjson mark "$CFIP_DP_MARK_DETECTED" --arg fingerprint "$CFIP_DP_FINGERPRINT" \
        --argjson now "$(date +%s)" --arg ipType "$(cfip_dp_ip_type)" --arg bypass "${CFIP_BYPASS_PROXY:-1}" '
        {schemaVersion:1,mode:$mode,reason:(if $reason=="" then null else $reason end),
         proven:$proven,detectedMechanism:(if $mark then "mark" elif $mode=="identity" then "identity" else null end),
         identity:(if $gid=="" then null else {uid:($uid|tonumber),gid:($gid|tonumber)} end),
         families:$families,fingerprint:(if $fingerprint=="" then null else $fingerprint end),
         ipType:$ipType,bypassEnabled:($bypass!="0"),checkedAt:$now}'
}

# Publish the resolver result: JSON on stdout, cached state on disk unless the
# caller is a read-only status query (CFIP_DP_NO_WRITE=1).
cfip_dp_publish() {
    local file
    cfip_dp_json_from_globals
    [[ "${CFIP_DP_NO_WRITE:-0}" == 1 ]] && return 0
    file="$(cfip_dp_state_file)"
    [[ -n "$file" ]] || return 0
    mkdir -p "${file%/*}" 2>/dev/null || return 0
    if declare -F cfip_atomic_write >/dev/null 2>&1; then
        cfip_dp_json_from_globals | cfip_atomic_write "$file" object 2>/dev/null || true
    fi
}

# Main resolver.
cfip_dp_resolve() {
    local json compiled scope_json scope_known=false legacy_rc=1 inventory_unknown=false
    local -a fams
    local fam state route_rc f_intercept=0 f_deferred=0 f_blocked=0 f_direct=0 f_uncertain=0
    local f6_blocked=false json_families="" mode="" reason="" proven=false
    local uid="" gid="" env_hint="" mark_bypass=false solved=false
    local key val chosen_uid chosen_gid all_direct fam_state fam_json

    CFIP_DP_MODE=""; CFIP_DP_REASON=""; CFIP_DP_PROVEN=false; CFIP_DP_UID=""; CFIP_DP_GID=""
    CFIP_DP_FAMILIES_JSON="{}"; CFIP_DP_MARK_DETECTED=false; CFIP_DP_FINGERPRINT=""

    if [[ "${CFIP_BYPASS_PROXY:-1}" == 0 ]]; then
        CFIP_DP_MODE=disabled; CFIP_DP_REASON=bypass_disabled
        cfip_dp_publish; return 0
    fi

    read -r -a fams <<<"$(cfip_dp_families)"

    # Destination scope is decided by the candidates this run will measure.
    # Without it, destination-scoped rules are "pending", not "blocking": the
    # startup pass must not reject a rule that excludes every real candidate.
    scope_json="$(cfip_dp_scope_json)" && scope_known=true || scope_known=false

    # Legacy xtables evidence is independent of how the nft inventory is read:
    # a REDIRECT that matches this candidate scope still takes the packet. Only
    # evaluate it once the scope is known, for the same reason.
    if [[ "$scope_known" == true ]]; then
        cfip_dp_legacy_state "${CFIP_MEASUREMENT_RULE_FIXTURE:-}"; legacy_rc=$?
        if ((legacy_rc==0)); then
            CFIP_DP_MODE=unsupported; CFIP_DP_REASON=legacy_iptables_interception
            cfip_dp_publish; return 0
        elif ((legacy_rc==2)); then
            inventory_unknown=true
        fi
    fi

    if ! cfip_dp_snapshot; then
        cfip_dp_resolve_text "$inventory_unknown"; return 0
    fi
    json="$CFIP_DP_SNAPSHOT_JSON"
    compiled="$(cfip_dp_compile "$json" "$scope_json" "$scope_known")"
    if [[ -z "$compiled" ]]; then
        cfip_dp_resolve_unknown "$inventory_unknown" "$json"
        return 0
    fi

    for fam in "${fams[@]}"; do
        state="$(cfip_dp_walk "$compiled" 0 0 "$fam")"
        route_rc=0
        if [[ "$fam" == 4 ]]; then
            cfip_dp_route_state 4 1.1.1.1 || route_rc=$?
        else
            cfip_dp_route_state 6 '2606:4700:4700::1111' || route_rc=$?
        fi
        if ((route_rc==1)); then
            state=blocked
        elif ((route_rc==2)); then
            state=blocked
        fi
        case "$state" in
            direct) f_direct=$((f_direct+1)) ;;
            deferred) f_deferred=$((f_deferred+1)) ;;
            blocked) f_blocked=$((f_blocked+1)); [[ "$fam" == 6 ]] && f6_blocked=true ;;
            uncertain) f_uncertain=$((f_uncertain+1)); f_intercept=$((f_intercept+1)) ;;
            *) f_intercept=$((f_intercept+1)) ;;
        esac
        case "$route_rc" in
            0) fam_json='"direct"' ;;
            1) fam_json='"tunnel"' ;;
            *) fam_json='"none"' ;;
        esac
        json_families+="\"ip$fam\":{\"state\":\"$state\",\"route\":$fam_json},"
    done
    json_families="{${json_families%,}}"

    # A proxy package name is a display hint only; the decision is rule-based.
    grep -Eqi 'openclash' <<<"$compiled" && env_hint=openclash

    if ((f_blocked>0)) && [[ "$(cfip_dp_ip_type)" != both ]]; then
        mode=unsupported; reason=family_unusable
    elif ((f_intercept>0)); then
        while read -r key val; do
            [[ -n "$key" ]] || continue
            if [[ "$key" == g ]]; then chosen_uid=0; chosen_gid="$val"; else chosen_uid="$val"; chosen_gid=0; fi
            cfip_dp_enforcement_ready "$chosen_uid" "$chosen_gid" || continue
            all_direct=true
            for fam in "${fams[@]}"; do
                [[ "$fam" == 6 && "$f6_blocked" == true ]] && continue
                fam_state="$(cfip_dp_walk "$compiled" "$chosen_uid" "$chosen_gid" "$fam")"
                case "$fam_state" in direct|deferred) ;; *) all_direct=false ;; esac
            done
            if [[ "$all_direct" == true ]]; then
                solved=true; uid="$chosen_uid"; gid="$chosen_gid"; break
            fi
        done < <(for fam in "${fams[@]}"; do cfip_dp_identity_candidates "$compiled" "$fam"; done | sort -u)
        if [[ "$solved" == true ]]; then
            mode=identity; proven=true
            if [[ "$env_hint" == openclash ]]; then reason=openclash_exempt_identity; else reason=identity_exempt; fi
        else
            for fam in "${fams[@]}"; do
                cfip_dp_mark_bypass_detected "$compiled" "$fam" && mark_bypass=true
            done
            if [[ "$mark_bypass" == true ]]; then
                mode=unsupported; reason=socket_mark_not_enforceable
            elif ((f_uncertain>0)); then
                mode=unsupported; reason=rule_semantics_uncertain
            else
                mode=unsupported; reason=local_output_interception_unresolved
            fi
        fi
    elif ((f_blocked>0)); then
        mode=unsupported; reason=family_unusable
    elif ((f_deferred>0)); then
        mode=native; proven=false; reason=candidate_scope_pending
    else
        mode=native; proven=true; reason=direct_egress
    fi

    if [[ "$mode" == identity ]]; then
        for fam in "${fams[@]}"; do
            [[ "$fam" == 6 && "$f6_blocked" == true ]] && continue
            [[ "$(cfip_dp_walk "$compiled" "$uid" "$gid" "$fam")" == deferred ]] && proven=false
        done
    fi

    CFIP_DP_MODE="$mode"; CFIP_DP_REASON="$reason"; CFIP_DP_PROVEN="$proven"
    CFIP_DP_UID="$uid"; CFIP_DP_GID="$gid"; CFIP_DP_MARK_DETECTED="$mark_bypass"
    CFIP_DP_FAMILIES_JSON="$json_families"
    CFIP_DP_FINGERPRINT="$(cfip_dp_fingerprint_for "$json" \
        "$mode|$uid|$gid|$proven|$(cfip_dp_ip_type)|$scope_known")"
    cfip_dp_publish
    return 0
}

# Per-family route evidence for a run whose firewall inventory cannot be read.
# An unreadable inventory is "unknown", never "direct": proven stays false and
# the probe-level evidence checks remain authoritative.
cfip_dp_route_families_json() {
    local fam route_rc js="" rc=0
    for fam in $(cfip_dp_families); do
        route_rc=0
        if [[ "$fam" == 4 ]]; then
            cfip_dp_route_state 4 1.1.1.1 || route_rc=$?
        else
            cfip_dp_route_state 6 '2606:4700:4700::1111' || route_rc=$?
        fi
        ((route_rc==0)) || rc=1
        case "$route_rc" in
            0) js+="\"ip$fam\":{\"state\":\"unverified\",\"route\":\"direct\"}," ;;
            1) js+="\"ip$fam\":{\"state\":\"blocked\",\"route\":\"tunnel\"}," ;;
            *) js+="\"ip$fam\":{\"state\":\"blocked\",\"route\":\"none\"}," ;;
        esac
    done
    CFIP_DP_FAMILIES_JSON="{${js%,}}"
    return "$rc"
}

# $1: true when xtables was also unreadable. $2: inventory text for the
# fingerprint (optional).
cfip_dp_resolve_unknown() {
    local inventory_unknown="${1:-false}" source_text="${2:-}"
    CFIP_DP_MODE=native; CFIP_DP_REASON=firewall_inventory_unavailable; CFIP_DP_PROVEN=false
    if ! cfip_dp_route_families_json; then
        CFIP_DP_MODE=unsupported; CFIP_DP_REASON=family_unusable
    elif [[ "$inventory_unknown" != true ]]; then
        CFIP_DP_REASON=rule_inventory_unreadable
    fi
    CFIP_DP_FINGERPRINT="$(cfip_dp_fingerprint_text "$source_text" \
        "unknown|$CFIP_DP_MODE|$CFIP_DP_REASON|$(cfip_dp_ip_type)")"
    cfip_dp_publish
}

# Text fallback: reuse the verified nft text walker. It proves a socket-group
# return but not the identity value, so identity stays pinned to the
# conventional unprivileged id and is verified by probe-exec before use.
cfip_dp_resolve_text() {
    local inventory_unknown="${1:-false}" smoke mode route_rc=0 unusable=false
    if [[ -n "${CFIP_MEASUREMENT_NFT_FIXTURE:-}" ]]; then
        smoke="$CFIP_MEASUREMENT_NFT_FIXTURE"
    elif command -v nft >/dev/null 2>&1 && smoke="$(nft -t list ruleset 2>/dev/null)"; then
        :
    else
        cfip_dp_resolve_unknown "$inventory_unknown" ""
        return 0
    fi
    if declare -F cfip_output_guard >/dev/null 2>&1; then
        mode="$(cfip_output_guard <<<"$smoke")" || mode=blocked
    else
        mode=blocked
    fi
    case "$mode" in
        standard)
            CFIP_DP_MODE=native; CFIP_DP_REASON=direct_egress; CFIP_DP_PROVEN=true ;;
        openclash|exempt)
            if cfip_dp_enforcement_ready 0 65534; then
                CFIP_DP_MODE=identity; CFIP_DP_UID=0; CFIP_DP_GID=65534; CFIP_DP_PROVEN=true
                CFIP_DP_REASON="${mode}_exempt_identity"
            else
                CFIP_DP_MODE=unsupported; CFIP_DP_REASON=identity_enforcement_failed
            fi ;;
        *)
            CFIP_DP_MODE=unsupported; CFIP_DP_REASON=local_output_interception_unresolved ;;
    esac
    if [[ "$CFIP_DP_MODE" != unsupported ]]; then
        cfip_dp_route_families_json || unusable=true
        if [[ "$unusable" == true ]]; then
            CFIP_DP_MODE=unsupported; CFIP_DP_REASON=family_unusable; CFIP_DP_PROVEN=false
        fi
    fi
    [[ "$CFIP_DP_MODE" == unsupported ]] && CFIP_DP_PROVEN=false
    CFIP_DP_FINGERPRINT="$(cfip_dp_fingerprint_text "$smoke" \
        "text|$CFIP_DP_MODE|${CFIP_DP_UID}|${CFIP_DP_GID}|$(cfip_dp_ip_type)")"
    cfip_dp_publish
}

# Legacy value consumed by reuse policy, status and older readers. The mode
# itself is authoritative; this only keeps persisted state comparable.
cfip_dp_legacy_mode() {
    local mode="${1:-$CFIP_DP_MODE}" reason="${2:-$CFIP_DP_REASON}"
    case "$mode" in
        disabled) printf off ;;
        unsupported) printf blocked ;;
        identity) if [[ "$reason" == openclash_* ]]; then printf openclash; else printf exempt; fi ;;
        *) printf standard ;;
    esac
}

# Export the executor contract to measurement children.
cfip_dp_export_env() {
    CFIP_PROBE_GUARD="$(cfip_dp_legacy_mode)"
    export CFIP_PROBE_GUARD
    export CFIP_DP_MODE="${CFIP_DP_MODE}"
    if [[ "$CFIP_DP_MODE" == identity ]]; then
        export CFIP_DP_UID="${CFIP_DP_UID:-0}" CFIP_DP_GID="${CFIP_DP_GID:-}"
    else
        export CFIP_DP_UID="" CFIP_DP_GID=""
    fi
}

# Resolve and export the executor contract. `authoritative` records the
# fingerprint that later checks must still match; the startup pass does not,
# because the candidate scope is not known yet and refining it is expected.
cfip_dp_capture() {
    cfip_dp_resolve >/dev/null || return 1
    CFIP_MEASUREMENT_PATH_MODE="$CFIP_DP_MODE"
    if [[ "${1:-}" == authoritative ]]; then
        CFIP_MEASUREMENT_PATH_FINGERPRINT="${CFIP_DP_FINGERPRINT:-}"
    fi
    cfip_dp_export_env
    return 0
}

# Re-verify the path before/after measuring. 0 = unchanged, 1 = unusable or a
# different mechanism, 2 = the same mechanism on a different ruleset.
cfip_dp_check() {
    local mode
    cfip_dp_resolve >/dev/null || return 1
    mode="$(cfip_dp_legacy_mode)"
    [[ "$mode" != blocked && "$mode" == "${CFIP_PROBE_GUARD:-}" ]] || return 1
    if [[ -n "${CFIP_MEASUREMENT_PATH_FINGERPRINT:-}" && -n "${CFIP_DP_FINGERPRINT:-}" &&
          "$CFIP_DP_FINGERPRINT" != "$CFIP_MEASUREMENT_PATH_FINGERPRINT" ]]; then
        return 2
    fi
    cfip_dp_export_env
    return 0
}

# Status surface for status.json / LuCI. Never claims a direct path that this
# run did not prove.
cfip_dp_status_json() {
    local file
    if [[ -n "$CFIP_DP_MODE" ]]; then
        cfip_dp_json_from_globals
        return 0
    fi
    file="$(cfip_dp_state_file)"
    if [[ -s "$file" ]] && jq -e 'type=="object" and .schemaVersion==1' "$file" >/dev/null 2>&1; then
        jq -c '{mode,reason,proven,detectedMechanism,identity,families,checkedAt,fingerprint,ipType,bypassEnabled}' "$file"
        return 0
    fi
    printf 'null'
}

# The last path this router actually persisted for a run. This is historical
# evidence only: callers must never let it satisfy a current-condition check.
cfip_dp_last_run_json() {
    local file
    file="$(cfip_dp_state_file)"
    if [[ -s "$file" ]] && jq -e 'type=="object" and .schemaVersion==1' "$file" >/dev/null 2>&1; then
        jq -c '. + {source:"last_run"}' "$file"
        return 0
    fi
    printf 'null'
}
