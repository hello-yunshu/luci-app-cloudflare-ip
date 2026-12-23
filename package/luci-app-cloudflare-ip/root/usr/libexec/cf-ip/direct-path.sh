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
#   mark         an existing packet-mark exemption is reachable by the optional
#                CFI measurement executables with the verified SO_MARK value
#   unsupported  no trustworthy direct path (reported, never faked)
#   disabled     the operator turned proxy bypass off
#
# Mark detection alone is not execution proof. The resolver enumerates only
# literal equality/mask values it can evaluate, walks the complete firewall
# path for that mark, queries routes with the same mark, and preflights the
# actual executor. Missing or unprivileged executables stay unsupported.
# See docs/wiki/Proxy-Integration.md.

CFIP_DP_MODE=""
CFIP_DP_REASON=""
CFIP_DP_PROVEN=false
CFIP_DP_UID=""
CFIP_DP_GID=""
CFIP_DP_MARK=""
CFIP_DP_MASK=""
CFIP_DP_FAMILIES_JSON="{}"
CFIP_DP_MARK_DETECTED=false
CFIP_DP_FINGERPRINT=""
CFIP_DP_STATE_FILE="${CFIP_DP_STATE_FILE:-}"
CFIP_DP_IDENTITY_KIND=""
CFIP_DP_IDENTITY_DETAIL=""
CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"unknown","reasonCode":"not_evaluated","candidates":[],"checkedCount":0,"totalCount":0,"scopeComplete":false}'
CFIP_DP_SCOPE_COMPLETE=false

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
# true/false are definite answers; null means the right-hand expression is not
# completely modelled. In particular, never turn a mixed/unknown set into an
# empty set and conclude that a port condition cannot match.
def port_has($target):
    if isnum then (.==$target)
    elif type=="string" then
        if digits then (tonumber==$target)
        elif (.=="https" or .=="http" or .=="domain" or .=="dns" or .=="ssh" or .=="smtp") then
            ((.=="https" and $target==443) or (.=="http" and $target==80)
             or ((.=="domain" or .=="dns") and $target==53)
             or (.=="ssh" and $target==22) or (.=="smtp" and $target==25))
        else null end
    elif (type=="object") and ((.set?|type)=="array") then
        reduce .set[] as $p ({known:true, hit:false};
            ($p|port_has($target)) as $v
            | if $v==null then .known=false elif $v then .hit=true else . end)
        | if .known then .hit else null end
    elif (type=="object") and ((.range?|type)=="array") and (.range|length)==2
          and (.range[0]|isnum) and (.range[1]|isnum) then
        (.range[0]<=$target and $target<=.range[1])
    else null end;
def numset:
    if isnum then [.]
    elif type=="string" then (if digits then [tonumber] else [] end)
    elif (type=="object") and ((.set?|type)=="array") and (.set|length)>0
         and all(.set[]; isnum or (type=="string" and digits)) then
        [.set[] | if isnum then . else tonumber end]
    else [] end;
def equality_op: (.=="==" or .=="!=");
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
# A named set or an unparsed member may contain a candidate. Never
# use a partial list to prove that a rule misses the entire scope.
def v4spec:
    if type=="string" then .
    elif type=="object" and (.prefix?|type)=="object" then
        ((.prefix.addr|tostring) + "/" + (.prefix.len|tostring))
    else "" end
    | split("/") as $parts
    | if ($parts|length)>=1 and ($parts|length)<=2 and ($parts[0]|split(".")|length)==4
         and all($parts[0]|split(".")[]; digits and tonumber<=255)
         and (($parts|length)==1 or ($parts[1]|digits and tonumber<=32))
      then . else null end;
def specs:
    (if type=="object" and (.set?|type)=="array" then .set else [.] end)
    | map(v4spec) | if any(.[]; .==null) then [] else . end;
def ishexgrp: explode | (length>=1 and length<=4) and all(.[]; (.>=48 and .<=57) or (.>=97 and .<=102));
# Expand an IPv6 literal to 32 lowercase hex digits. Null means unparsable.
def v6hex:
    if type!="string" then null else
    ascii_downcase as $s
    | if (($s|explode | all(.[]; (.>=48 and .<=57) or (.>=97 and .<=102) or .==58))|not) then null
      else ($s|split("::")) as $dc
        | if ($dc|length)==1 then
            ($s|split(":")) as $g
            | if ($g|length)==8 and all($g[]; ishexgrp)
              then ($g|map(("0000"+.) as $p | $p[(($p|length)-4):])|join(""))
              else null end
          elif ($dc|length)==2 then
            (if $dc[0]=="" then [] else ($dc[0]|split(":")) end) as $l
            | (if $dc[1]=="" then [] else ($dc[1]|split(":")) end) as $r
            | if (($l|length)+($r|length))>=8 then null
              else ($l + [range(0; 8-(($l|length)+($r|length))) | "0"] + $r) as $g
                | if all($g[]; ishexgrp)
                  then ($g|map(("0000"+.) as $p | $p[(($p|length)-4):])|join(""))
                  else null end
              end
          else null end
      end end;
def hexbits:
    {"0":"0000","1":"0001","2":"0010","3":"0011","4":"0100","5":"0101","6":"0110","7":"0111",
     "8":"1000","9":"1001","a":"1010","b":"1011","c":"1100","d":"1101","e":"1110","f":"1111"} as $m
    | explode | map($m[[.]|implode] // "") | join("");
def v6spec:
    (if type=="string" then .
     elif type=="object" and (.prefix?|type)=="object" then
        ((.prefix.addr|tostring) + "/" + (.prefix.len|tostring))
     else "" end) as $raw
    | ($raw|split("/")) as $parts
    | if (($parts|length)>=1 and ($parts|length)<=2) then
        ($parts[0]|v6hex) as $h
        | ($parts[1] // "128") as $ps
        | if ($h!=null and ($ps|digits) and ($ps|tonumber)<=128)
          then {bits:$h, len:($ps|tonumber)} else null end
      else null end;
def v6specs:
    (if type=="object" and (.set?|type)=="array" then .set else [.] end)
    | map(v6spec) | if any(.[]; .==null) then [] else . end;
def v6_in($h; $spec):
    (($h|hexbits)[0:$spec.len]) == (($spec.bits|hexbits)[0:$spec.len]);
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
    if $g.fam=="6" then
        ($c|v6hex) as $h
        | if $h==null then false
          else ([ $g.specs[] | . as $cidr | v6_in($h; $cidr) ] | any) as $hit
            | if $g.neg then ($hit|not) else $hit end
          end
    else
        ($c|v4num) as $ip
        | if $ip==null then false
          else ( [ $g.specs[] | . as $cidr | v4_in($ip; $cidr) ] | any ) as $hit
            | if $g.neg then ($hit|not) else $hit end
          end
    end;

def rule_scan($cands; $known):
    reduce (.expr // [])[] as $e (
        {fam:"", appl:"yes", conds:[], marks:[], unknown:false, verdict:"none", daddr_groups:[]};
        if ($e|has("match")) then
            ($e.match) as $m | ($m.left // {}) as $l | ($m.right) as $rt
            | if ($l|metal) then
                  ($l.meta.key) as $k
                  | if (($k=="skgid" or $k=="skuid" or $k=="mark") and ($m.op|equality_op)) then
                        .conds += [{k:(if $k=="skgid" then "g" elif $k=="skuid" then "u" else "m" end), op:$m.op, v:$rt, mask:null}]
                        | if $k=="mark" and $m.op=="==" and ($rt|isnum) then .marks += [{value:$rt,mask:4294967295}] else . end
                    elif ($k=="skgid" or $k=="skuid" or $k=="mark") then .unknown=true
                    elif ($k=="l4proto") then
                        if (($m.op|equality_op)|not) or (($rt|type)!="string") then .unknown=true
                        elif (($rt|ascii_downcase)==$proto and $m.op=="==") or (($rt|ascii_downcase)!=$proto and $m.op=="!=") then .
                        elif (($rt|ascii_downcase)==$proto and $m.op=="!=") or (($rt|ascii_downcase)!=$proto and $m.op=="==") then .appl="no"
                        else .unknown=true end
                    elif ($k=="nfproto") then
                        if (($m.op|equality_op)|not) then .unknown=true
                        elif (($rt|tostring)=="ipv4" or ($rt|tostring)=="2") then
                            (if $m.op=="==" then .fam="4" else .fam="6" end)
                        elif (($rt|tostring)=="ipv6" or ($rt|tostring)=="10") then
                            (if $m.op=="==" then .fam="6" else .fam="4" end)
                        else .unknown=true end
                    else .unknown=true end
              elif (($l.ct?|type)=="object" and $l.ct.key?=="state") then
                    # fw4's "Prevent NAT leakage" rule drops only INVALID
                    # packets. CFI opens fresh measurement connections, so an
                    # exact invalid-only match cannot select them. Negation,
                    # sets and mixed states stay unknown.
                    if (($m.op=="==" or $m.op=="in") and $rt=="invalid") then .appl="no"
                    else .unknown=true end
              elif ((($l["&"]?|type)=="array") and ($l["&"][0].meta.key?=="mark") and (($l["&"][1]|isnum))) then
                  if ($m.op|equality_op) then
                      .conds += [{k:"m", op:$m.op, v:$rt, mask:$l["&"][1]}]
                      | if $m.op=="==" and ($rt|isnum) then .marks += [{value:$rt,mask:$l["&"][1]}] else . end
                  else .unknown=true end
              elif (($l.payload?|type)=="object") then
                  ($l.payload) as $p
                  | if (($m.op|equality_op)|not) then .unknown=true
                    elif (($p.protocol=="tcp" or $p.protocol=="udp" or $p.protocol=="sctp" or $p.protocol=="dccp") and ($p.protocol|ascii_downcase)!=$proto) then
                        # A rule for another transport cannot select this probe.
                        if $m.op=="==" then .appl="no" else .unknown=true end
                    elif ($p.protocol=="ip" and $p.field=="daddr") then
                        .fam="4"
                        | (($rt|specs)) as $s
                        | if ($s|length)>0 then
                            .daddr_groups += [{fam:"4",specs:$s, neg:($m.op=="!=")}]
                         else .unknown=true end
                    elif ($p.protocol=="ip6" and $p.field=="daddr") then
                        .fam="6"
                        | (($rt|v6specs)) as $s
                        | if ($s|length)>0 then
                            .daddr_groups += [{fam:"6",specs:$s, neg:($m.op=="!=")}]
                         else .unknown=true end
                    elif ($p.field=="sport") then
                        # The probe's ephemeral source port is not pinned or
                        # evidenced, so neither equality nor inequality can
                        # safely exclude a source-port condition.
                        .unknown=true
                    elif ($p.field=="dport") then
                        (($rt|port_has($port))) as $hit
                        | if $hit==null then .unknown=true
                          elif $m.op=="==" and $hit then .
                          elif $m.op=="==" then .appl="no"
                          elif $hit then .appl="no"
                          else . end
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
            # New probes cannot match fw4's INVALID-only drop. Keep all
            # other keys and verdicts subject to the conservative checks.
            ($e.vmap.data.set? // []) as $entries
            | ($entries | map(select(
                ($e.vmap.key == {"ct":{"key":"state"}} and . == ["invalid",{"drop":null}]) | not
              ) | .[1])) as $vm
            | if ($entries|length)==0 then .verdict="bad"
              elif ($vm|length)==0 then .
              elif any($vm[]; has("redirect") or has("dnat") or has("tproxy") or has("masquerade")
                    or has("dup") or has("fwd") or has("queue")) then .verdict="int"
              elif any($vm[]; has("drop") or has("reject")) then .verdict="drop"
              elif all($vm[]; has("accept")) then .
              else .verdict="bad" end
        elif ($e|has("meta")) then
            if (($e.meta.key?=="mark") and (($e.meta.value?|isnum))) then .verdict=("mark:"+(($e.meta.value)|tostring))
            elif ($e.meta.key?=="mark") then .verdict="bad"
            else .unknown=true end
        elif ($e|has("mangle")) then
            # Any mangle we cannot prove irrelevant may change socket/packet
            # mark, conntrack state, routing or NAT. Never ignore it.
            if (($e.mangle.key?.meta.key?=="mark") and (($e.mangle.value?|isnum))) then
                .verdict=("mark:"+(($e.mangle.value)|tostring))
            else .verdict="bad" end
        elif (($e|has("counter")) or ($e|has("log"))) then .
        else .verdict="bad" end)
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
    | ([.marks[] | (.mask|tostring) + "/" + (.value|tostring)] | unique | join(",")) as $marks
    | [.fam, $appl, (if $j=="" then "-" else $j end), .verdict, $marks];

    [ .nftables[]? | objects ] as $all
    | [ $all[] | select(has("chain")) | .chain ] as $chains
    | ( [ $chains[]
          | ["C", (.family//""), (.table//""), (.name//""),
             (if ((.hook//"")=="output") then "1" else "0" end), (((.prio//0))|tostring), (.policy//"accept")] ]
        + [ $all[] | select(has("rule")) | .rule
            | (.family//"") as $f
            | (rule_scan($cands; $known)) as $s
            | ["R", (if $f=="ip" then "4" elif $f=="ip6" then "6" else $s[0] end),
                    $f, (.table//""), (.chain//""), $s[1], $s[2], $s[3], $s[4]] ] )
    | .[] | @tsv
JQ
}

# $1 ruleset JSON, $2 IPv4 candidate list JSON array, $3 "true" when that list
# is the real scope for this run.
cfip_dp_compile() {
    local json="$1" cands="${2:-[]}" known="${3:-false}" program
    local probe_proto="${CFIP_DP_PROBE_PROTO:-tcp}" probe_port="${CFIP_DP_PROBE_PORT:-443}"
    [[ "$probe_proto" =~ ^(tcp|udp)$ ]] || probe_proto=tcp
    [[ "$probe_port" =~ ^[0-9]+$ ]] && ((probe_port>=1 && probe_port<=65535)) || probe_port=443
    program="$(cfip_dp_compile_program)" || return 1
    printf '%s' "$json" | jq -r --argjson cands "$cands" --argjson known "$known" \
        --arg proto "$probe_proto" --argjson port "$probe_port" "$program" 2>/dev/null
}

# Prove one transport tuple (L4 protocol + port + exact destination + address
# family) against the same structured nftables inventory and route evidence as
# the 443 resolver. DNS anchors and non-443 target transports use this instead
# of borrowing the tcp/443 proof. Outputs:
#   CFIP_DP_TARGET_MODE = native|identity|mark|unsupported
#   CFIP_DP_TARGET_REASON, CFIP_DP_TARGET_PROVEN (true|false)
#   CFIP_DP_TARGET_UID/GID/MARK/MASK
cfip_dp_prove_protocol_path() {
    local proto="$1" port="$2" daddr="$3" family="$4"
    local json compiled scope state st key val uid=0 gid=0 solved=false mark_mask mark_value role=""
    CFIP_DP_TARGET_MODE=unsupported; CFIP_DP_TARGET_REASON=""; CFIP_DP_TARGET_PROVEN=false
    CFIP_DP_TARGET_UID=""; CFIP_DP_TARGET_GID=""; CFIP_DP_TARGET_MARK=""; CFIP_DP_TARGET_MASK=""
    CFIP_DP_TARGET_ROUTE=""; CFIP_DP_TARGET_ROUTE_EVIDENCE=""

    if [[ "${CFIP_BYPASS_PROXY:-1}" == 0 ]]; then
        CFIP_DP_TARGET_REASON=bypass_disabled; return 1
    fi
    case "$proto" in tcp|udp) ;; *) CFIP_DP_TARGET_REASON=unsupported_protocol; return 1 ;; esac
    [[ "$port" =~ ^[0-9]+$ ]] && ((port>=1 && port<=65535)) || { CFIP_DP_TARGET_REASON=invalid_port; return 1; }
    if [[ "$family" == 4 ]]; then
        if declare -F cfip_is_ipv4 >/dev/null 2>&1; then cfip_is_ipv4 "$daddr" || { CFIP_DP_TARGET_REASON=invalid_destination; return 1; }
        else [[ "$daddr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { CFIP_DP_TARGET_REASON=invalid_destination; return 1; }; fi
    elif [[ "$family" == 6 ]]; then
        if declare -F cfip_is_ipv6 >/dev/null 2>&1; then cfip_is_ipv6 "$daddr" || { CFIP_DP_TARGET_REASON=invalid_destination; return 1; }
        else [[ "$daddr" == *:* ]] || { CFIP_DP_TARGET_REASON=invalid_destination; return 1; }; fi
    else
        CFIP_DP_TARGET_REASON=invalid_family; return 1
    fi

    cfip_dp_snapshot || { CFIP_DP_TARGET_REASON=inventory_unavailable; return 1; }
    json="$CFIP_DP_SNAPSHOT_JSON"
    # Legacy iptables has no structured walker for arbitrary transports.
    local legacy_rc=1
    if declare -F cfip_dp_legacy_state >/dev/null 2>&1; then
        cfip_dp_legacy_state "${CFIP_MEASUREMENT_RULE_FIXTURE:-}" false || legacy_rc=$?
        if ((legacy_rc==0)); then CFIP_DP_TARGET_REASON=legacy_iptables_interception; return 1; fi
        if ((legacy_rc==2)); then CFIP_DP_TARGET_REASON=legacy_inventory_unreadable; return 1; fi
    fi

    scope="$(jq -cn --arg a "$daddr" '[$a]')"
    compiled="$(CFIP_DP_PROBE_PROTO="$proto" CFIP_DP_PROBE_PORT="$port" cfip_dp_compile "$json" "$scope" true)" || {
        CFIP_DP_TARGET_REASON=rule_compile_failed; return 1; }
    [[ -n "$compiled" ]] || { CFIP_DP_TARGET_REASON=rule_compile_failed; return 1; }
    state="$(cfip_dp_walk "$compiled" 0 0 "$family")"

    route_check() {
        local r_uid="$1" r_mark="${2:-}" r_rc=0
        unset CFIP_DP_ROUTE_MARK CFIP_DP_ROUTE_MARK_EXACT
        if [[ -n "$r_mark" ]]; then export CFIP_DP_ROUTE_MARK="$r_mark" CFIP_DP_ROUTE_MARK_EXACT=1; fi
        cfip_dp_route_family "$family" "$r_uid" "$scope" || r_rc=$?
        unset CFIP_DP_ROUTE_MARK CFIP_DP_ROUTE_MARK_EXACT
        CFIP_DP_TARGET_ROUTE="${CFIP_DP_ROUTE_KIND:-none}"
        CFIP_DP_TARGET_ROUTE_EVIDENCE="${CFIP_DP_ROUTE_EVIDENCE:-}"
        return "$r_rc"
    }

    case "$state" in
        direct)
            if route_check 0 && [[ "$CFIP_DP_ROUTE_KIND" == direct ]]; then
                CFIP_DP_TARGET_MODE=native; CFIP_DP_TARGET_REASON=direct_egress; CFIP_DP_TARGET_PROVEN=true
            else
                CFIP_DP_TARGET_REASON=route_not_direct
            fi
            ;;
        intercept|uncertain)
            # An unknown rule is conservatively non-direct for uid/gid 0, but
            # an explicit socket identity or mark exemption before that rule
            # can still prove a direct path. Re-walk with each candidate just
            # like cfip_dp_resolve does; never accept the uncertain result.
            while read -r key val; do
                [[ -n "$key" ]] || continue
                cfip_dp_identity_eligible "$key" "$val" || continue
                if [[ "$key" == g ]]; then uid=0; gid="$val"; else uid="$val"; gid=65534; fi
                cfip_dp_enforcement_ready "$uid" "$gid" || continue
                st="$(cfip_dp_walk "$compiled" "$uid" "$gid" "$family")"
                [[ "$st" == direct ]] || continue
                if route_check "$uid" && [[ "$CFIP_DP_ROUTE_KIND" == direct ]]; then
                    CFIP_DP_TARGET_MODE=identity; CFIP_DP_TARGET_REASON=identity_exempt
                    CFIP_DP_TARGET_PROVEN=true; CFIP_DP_TARGET_UID="$uid"; CFIP_DP_TARGET_GID="$gid"
                    solved=true; break
                fi
            done < <(cfip_dp_identity_candidates "$compiled" "$family" | sort -u)
            if [[ "$solved" != true ]]; then
                local mark_seen=false mark_bypass=false
                cfip_dp_mark_bypass_detected "$compiled" "$family" && mark_bypass=true
                while IFS=/ read -r mark_mask mark_value; do
                    [[ -n "$mark_value" ]] || continue
                    mark_seen=true
                    [[ "$mark_mask" =~ ^[0-9]+$ && "$mark_value" =~ ^[0-9]+$ ]] || continue
                    ((mark_value>0 && mark_value<=2147483647 && mark_mask!=0)) || continue
                    st="$(cfip_dp_walk "$compiled" 0 0 "$family" "$mark_value")"
                    [[ "$st" == direct ]] || continue
                    cfip_dp_mark_enforcement_ready "$mark_value" "$mark_mask" || continue
                    if route_check 0 "$mark_value" && [[ "$CFIP_DP_ROUTE_KIND" == direct ]]; then
                        CFIP_DP_TARGET_MODE=mark; CFIP_DP_TARGET_REASON=socket_mark_exempt
                        CFIP_DP_TARGET_PROVEN=true; CFIP_DP_TARGET_MARK="$mark_value"; CFIP_DP_TARGET_MASK="$mark_mask"
                        solved=true; break
                    fi
                done < <(cfip_dp_mark_candidates "$compiled" "$family")
                if [[ "$solved" != true ]]; then
                    if [[ "$state" == uncertain ]]; then
                        CFIP_DP_TARGET_REASON=rule_semantics_uncertain
                    elif [[ "$mark_seen" == true ]] && declare -F cfip_mark_curl_bin >/dev/null 2>&1 && cfip_mark_curl_bin >/dev/null 2>&1; then
                        CFIP_DP_TARGET_REASON=mark_execution_not_proven
                    elif [[ "$mark_bypass" == true ]]; then
                        CFIP_DP_TARGET_REASON=socket_mark_not_enforceable
                    else
                        CFIP_DP_TARGET_REASON=local_output_interception_unresolved
                    fi
                fi
            fi
            ;;
        deferred) CFIP_DP_TARGET_REASON=candidate_scope_pending ;;
        blocked) CFIP_DP_TARGET_REASON=family_unusable ;;
        uncertain) CFIP_DP_TARGET_REASON=rule_semantics_uncertain ;;
        accepted|continue|"") CFIP_DP_TARGET_REASON=rule_semantics_uncertain ;;
        *) CFIP_DP_TARGET_REASON=rule_semantics_uncertain ;;
    esac
    [[ "$CFIP_DP_TARGET_PROVEN" == true ]] || return 1
    return 0
}

cfip_dp_protocol_proof_json() {
    jq -cn --arg proto "$1" --argjson port "$2" --arg daddr "$3" --argjson family "$4" \
      --arg mode "${CFIP_DP_TARGET_MODE:-unsupported}" --arg reason "${CFIP_DP_TARGET_REASON:-unknown}" \
      --argjson proven "${CFIP_DP_TARGET_PROVEN:-false}" --arg uid "${CFIP_DP_TARGET_UID:-}" \
      --arg gid "${CFIP_DP_TARGET_GID:-}" --arg mark "${CFIP_DP_TARGET_MARK:-}" --arg mask "${CFIP_DP_TARGET_MASK:-}" \
      '{schemaVersion:1,protocol:$proto,port:$port,destination:$daddr,family:$family,mode:$mode,reason:$reason,proven:$proven,
        identity:(if $uid=="" then null else {uid:($uid|tonumber),gid:($gid|tonumber)} end),
        mark:(if $mark=="" then null else {value:($mark|tonumber),mask:($mask|tonumber)} end)}'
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
function eval_cond(tok,   a,n,k,op,val,i,xs,vals,found,mask,want,got) {
    n=split(tok,a,":")
    if (n<3) return -1
    k=a[1]
    # Current tokens are k:op:value with op "=" or "!=". Accept the
    # historical k::value spelling for hand-written fixtures too.
    op=(a[2]=="!=" ? "!=" : "=")
    val=a[n]
    if (k=="g" || k=="u") {
        split(val,xs,"|"); found=0
        for (i=1;i<=length(xs);i++) if (xs[i] ~ /^[0-9]+$/) {
            if (k=="g") { if (xs[i]+0==SGID) found=1 } else { if (xs[i]+0==SUID) found=1 }
        }
        return (op=="=" ? found : (found?0:1))
    }
    if (k=="m") {
        split(val,xs,"|"); found=0
        for (i=1;i<=length(xs);i++) if (xs[i] ~ /^[0-9]+$/ && xs[i]+0==M) found=1
        return (op=="=" ? found : (found?0:1))
    }
    if (k=="mm") {
        split(val,vals,"/")
        if (length(vals)<2) return -1
        mask=vals[1]+0; want=vals[2]+0; got=band(M,mask)
        return (op=="=" ? (got==want) : (got!=want))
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
        if (v=="acc") return "accepted"
        if (v=="ret") return "continue"
        if (v=="drop") return "blocked"
        if (v=="int") return "intercept"
        if (v=="bad") return "uncertain"
        # Mark writes are deliberately not modelled as a numeric state change:
        # their effect depends on later matches, conntrack and policy routing.
        if (v ~ /^mark:/) return "uncertain"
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
      if ($5+0==1 && !($2=="ip6" && FAM==4) && !($2=="ip" && FAM==6)) {
          nb++; bases[nb]=key; bprio[nb]=$6+0; policy[key]=$7
      }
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
        # ACCEPT ends this base chain only. RETURN and fallthrough use policy.
        if (res=="continue" && policy[bases[i]]=="drop") { print "blocked"; exit 0 }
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
    local compiled="$1" uid="$2" gid="$3" family="$4" mark="${5:-0}"
    printf '%s\n' "$compiled" | awk -v SUID="$uid" -v SGID="$gid" -v FAM="$family" -v M="$mark" \
        "$(cfip_dp_walk_program)"
}

# True when an exemption that decides this family depends on a packet/socket
# mark. This is detection only; cfip_dp_mark_candidates plus a full re-walk and
# executor preflight are required before Mark mode can be claimed.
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

# Normalise only output formatting and kernel-supplied identity/cache noise.
# dev/via/table/src/mark remain part of the route evidence.
cfip_dp_route_normalize() {
    sed -E 's/[[:space:]]+/ /g; s/ uid [0-9]+//g; s/ cache.*$//; s/^ //; s/ $//'
}

# 0 = plain route, 1 = tunnel-like egress, 2 = no usable route.
# This fixed-address query is used only for the preliminary, unscoped startup
# pass. Once candidates are known, cfip_dp_route_family checks every address.
cfip_dp_route_state() {
    local family="$1" address="$2" route dev sources
    route="$(ip "-$family" route get "$address" 2>/dev/null)" || {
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
        tun*|utun*|tap*|wg*|tailscale*|zt*|mihomo*|Meta*|singtun*|clash*|vpn*|nordlynx*|proton*|ppp*)
            return 1 ;;
    esac
    return 0
}

cfip_dp_route_finish() {
    local rc="$1" kind="$2" rules="$3" evidence="$4"
    CFIP_DP_ROUTE_RC="$rc"
    CFIP_DP_ROUTE_KIND="$kind"
    CFIP_DP_ROUTE_EVIDENCE="$evidence"
    CFIP_DP_ROUTE_FP="$(printf '%s\n%s' "$rules" "$evidence" | sha256sum | awk '{print $1}')"
    return "$rc"
}

# $1 family, $2 final uid, $3 candidate JSON array. CFIP_DP_ROUTE_MARK carries
# the exact SO_MARK for Mark mode; an unsupported or ambiguous query is never
# retried as unmarked when policy rules could depend on it.
cfip_dp_route_family() {
    local family="$1" uid="$2" scope="$3" rules="" rules_raw="" ips="" ip route norm
    local dev via table sig first_sig="" kind=direct evidence="" sources src
    local -a query
    CFIP_DP_ROUTE_RC=2; CFIP_DP_ROUTE_KIND=none; CFIP_DP_ROUTE_FP=""
    CFIP_DP_ROUTE_EVIDENCE=""; CFIP_DP_ROUTE_CHECKED=0
    command -v ip >/dev/null 2>&1 || return 2
    rules_raw="$(ip "-$family" rule show 2>/dev/null)" ||
        { cfip_dp_route_finish 2 none "" ""; return 2; }
    rules="$(printf '%s\n' "$rules_raw" | cfip_dp_route_normalize)" ||
        { cfip_dp_route_finish 2 none "" ""; return 2; }
    ips="$(jq -r --arg f "$family" '.[] | select((contains(":") and $f=="6") or ((contains(":")|not) and $f=="4"))' <<<"$scope" 2>/dev/null)" ||
        { cfip_dp_route_finish 2 none "$rules" ""; return 2; }
    [[ -n "$ips" ]] || { cfip_dp_route_finish 2 none "$rules" "no-candidates-for-family"; return 2; }
    while IFS= read -r ip; do
        [[ -n "$ip" ]] || continue
        query=(ip "-$family" route get "$ip")
        # uid 0 is the default and omitting it keeps busybox-compatible queries.
        [[ -n "$uid" && "$uid" != 0 ]] && query+=(uid "$uid")
        if [[ -n "${CFIP_DP_ROUTE_MARK:-}" ]]; then
            # Normal Mark execution may omit the mark only when no fwmark rule
            # can consume it. Static applicability uses the exact query even
            # in that case; BusyBox rejection then stays unknown, not verified.
            if [[ "${CFIP_DP_ROUTE_MARK_EXACT:-0}" == 1 ]] ||
               grep -Eq '(^|[[:space:]])fwmark[[:space:]]' <<<"$rules"; then
                query+=(mark "$CFIP_DP_ROUTE_MARK")
            fi
        fi
        route="$("${query[@]}" 2>/dev/null)" || {
            if [[ "$family" != 6 || -n "${CFIP_DP_ROUTE_MARK:-}" || -n "$uid" && "$uid" != 0 ]]; then
                cfip_dp_route_finish 2 none "$rules" "$evidence query-failed $ip"; return 2
            fi
            # A source-dependent IPv6 default needs an explicit source. With
            # multiple global sources the final selection is not proven by
            # trying only the first one, so stay uncertain.
            sources="$(ip -6 -o addr show scope global 2>/dev/null |
                awk '$4 ~ /^[23]/ && !/ tentative | deprecated / {split($4,a,"/"); print a[1]}')" || sources=""
            [[ "$(wc -l <<<"$sources" | tr -d ' ')" == 1 ]] ||
                { cfip_dp_route_finish 2 none "$rules" "$evidence source-unknown $ip"; return 2; }
            src="$(head -n1 <<<"$sources")"
            CFIP_DP_ROUTE_SOURCE6="$src"
            route="$(ip -6 route get "$ip" from "$src" 2>/dev/null)" ||
                { cfip_dp_route_finish 2 none "$rules" "$evidence source-failed $ip"; return 2; }
        }
        norm="$(printf '%s\n' "$route" | cfip_dp_route_normalize)"
        # BusyBox ip route get accepts extra positional text as another
        # destination and can answer "42.0.0.0" for "get 1.1.1.1 mark 42".
        # Accept only a reply for the exact queried address; never parse that
        # unrelated route as candidate evidence.
        # Use a non-whitespace separator: tab is IFS whitespace, so Bash read
        # would collapse the empty table field and shift src into table.
        IFS='|' read -r reply_target route_dev route_via route_table route_src < <(awk '
            # `ip route get` prefixes the route type when it is not a unicast
            # route, e.g. `local 1.2.3.4 dev lo table 100`. A tproxy policy
            # table answers exactly like that, so the destination is the
            # second token there; keeping the keyword as the reply target made
            # every marked probe look like a mismatched answer.
            { if (NR==1) {
                  reply=$1
                  if ($1=="local"||$1=="broadcast"||$1=="multicast"||$1=="anycast"||
                      $1=="unreachable"||$1=="prohibit"||$1=="blackhole"||$1=="throw"||$1=="nat") reply=$2
              }
              for (i=1; i<NF; i++) {
                  if ($i=="dev" && dev=="") dev=$(i+1)
                  else if ($i=="via" && via=="") via=$(i+1)
                  else if ($i=="table" && table=="") table=$(i+1)
                  else if ($i=="src" && src=="") src=$(i+1)
              }
            }
            END { if (NR != 1) reply=""; printf "%s|%s|%s|%s|%s\n", reply, dev, via, table, src }
        ' <<<"$norm")
        if [[ -z "$reply_target" || "$reply_target" != "$ip" ]]; then
            cfip_dp_route_finish 2 none "$rules" "$evidence query-target-mismatch $ip $norm"; return 2
        fi
        dev="$route_dev"; via="$route_via"; table="$route_table"; src="$route_src"
        if [[ -z "$src" && "$family" == 6 && -n "${CFIP_DP_ROUTE_SOURCE6:-}" ]]; then src="$CFIP_DP_ROUTE_SOURCE6"; fi
        [[ -n "$dev" && -n "$src" ]] ||
            { cfip_dp_route_finish 2 none "$rules" "$evidence incomplete-route $ip $norm"; return 2; }
        case "$dev" in
            pppoe-*|ppp[0-9]*) ;;
            tun*|utun*|tap*|wg*|tailscale*|zt*|mihomo*|Meta*|singtun*|clash*|vpn*|nordlynx*|proton*|ppp*)
                kind=tunnel
                cfip_dp_route_finish 1 tunnel "$rules" "$evidence $ip $norm"; return 1 ;;
        esac
        sig="$dev|${via:-direct}|${table:-main}|$src"
        if [[ -z "$first_sig" ]]; then first_sig="$sig"; elif [[ "$sig" != "$first_sig" ]]; then
            cfip_dp_route_finish 2 mixed "$rules" "$evidence mixed-route $ip $norm"; return 2
        fi
        evidence+="$ip $norm;"$'\n'
        CFIP_DP_ROUTE_CHECKED=$((CFIP_DP_ROUTE_CHECKED+1))
    done <<<"$ips"
    [[ -n "$evidence" ]] || { cfip_dp_route_finish 2 none "$rules" ""; return 2; }
    cfip_dp_route_finish 0 "$kind" "$rules" "$evidence"
}

# Legacy xtables inventory. 0=interception/unsafe action, 1=no relevant sign
# or no save command, 2=unreadable/unparseable. Empty successful output means
# an empty table, not a read failure.
cfip_dp_legacy_state() {
    local fixture="${1:-}" structured_ok="${2:-false}" family table cmd output version
    local rc=0 combined="" found=0 is_function=false legacy_cmd_rc=0
    CFIP_DP_LEGACY_FP=""
    if [[ -n "$fixture" ]]; then
        combined="$fixture"
        if declare -F cfip_measurement_parse_iptables_nat >/dev/null 2>&1; then
            printf '%s\n' "$combined" | cfip_measurement_parse_iptables_nat || rc=$?
            ((rc<=1)) || return 2
            ((rc==0)) && return 0
        elif grep -Eq '^-A OUTPUT .*(-j|--jump) (REDIRECT|DNAT|TPROXY)( |$)' <<<"$combined"; then
            return 0
        fi
        if grep -Eq '^-A OUTPUT .*(-j|--jump) (MARK|CONNMARK|TPROXY|DNAT|REDIRECT)( |$)' <<<"$combined"; then
            return 2
        fi
        CFIP_DP_LEGACY_FP="$(printf '%s' "$combined" | sha256sum | awk '{print $1}')"
        return 1
    fi
    for family in 4 6; do
        for table in nat mangle; do
            cmd="iptables-save"; [[ "$family" == 6 ]] && cmd="ip6tables-save"
            if [[ "${CFIP_DP_DISABLE_LEGACY_BACKEND_PROBE:-0}" != 1 ]]; then
                if [[ "$family" == 4 ]]; then
                    command -v iptables-legacy-save >/dev/null 2>&1 && cmd="iptables-legacy-save"
                else
                    command -v ip6tables-legacy-save >/dev/null 2>&1 && cmd="ip6tables-legacy-save"
                fi
            fi
            is_function=false
            if declare -F "$cmd" >/dev/null 2>&1; then is_function=true
            else command -v "$cmd" >/dev/null 2>&1 || continue; fi
            if [[ "$structured_ok" == true && "$cmd" != *-legacy-save && "$is_function" != true ]]; then
                version="$("$cmd" --version 2>/dev/null || true)"
                [[ "$version" == *nf_tables* ]] && continue
            fi
            legacy_cmd_rc=0
            output="$("$cmd" -t "$table" 2>/dev/null)" || legacy_cmd_rc=$?
            if ((legacy_cmd_rc==127)); then continue; elif ((legacy_cmd_rc!=0)); then return 2; fi
            CFIP_DP_LEGACY_FP+="$(printf '%s' "$output" | sha256sum | awk '{print $1}')"
            [[ -n "$output" ]] || continue
            if [[ "$table" == nat ]]; then
                if declare -F cfip_measurement_parse_iptables_nat >/dev/null 2>&1; then
                    printf '%s\n' "$output" | cfip_measurement_parse_iptables_nat || rc=$?
                    ((rc<=1)) || return 2
                    ((rc==0)) && found=1
                elif grep -Eq '^-A OUTPUT .*(-j|--jump) (REDIRECT|DNAT|TPROXY)( |$)' <<<"$output"; then
                    found=1
                fi
            else
                # Do not pretend to interpret legacy mangle conditions. A
                # direct path-changing target or an unresolved custom jump
                # from OUTPUT is enough to withhold trust.
                if grep -Eq '^-A OUTPUT .*(-j|--jump) (MARK|CONNMARK|TPROXY|DNAT|REDIRECT)( |$)' <<<"$output"; then
                    return 2
                fi
                if grep -Eq '^-A OUTPUT .*(-j|--jump) [A-Za-z0-9_.-]+( |$)' <<<"$output" &&
                   grep -Eq '^-A [^ ]+ .*(-j|--jump) (MARK|CONNMARK|TPROXY)( |$)' <<<"$output"; then
                    return 2
                fi
            fi
        done
    done
    ((found==1)) && return 0
    return 1
}

cfip_dp_valid_ip() {
    if declare -F cfip_is_ipv4 >/dev/null 2>&1; then
        cfip_is_ipv4 "$1" || cfip_is_ipv6 "$1"
        return $?
    fi
    # Standalone resolver tests may not source common.sh. Production always
    # has the strict validators; this fallback only rejects obvious junk.
    [[ "$1" =~ ^[0-9.]+$ || "$1" == *:* ]]
}

# Exact destinations for this run. Unknown/missing records and malformed
# addresses invalidate the whole scope instead of being silently dropped.
cfip_dp_scope_json() {
    local raw="" file ips="" ip
    if [[ -n "${CFIP_MEASUREMENT_CANDIDATE_IPS:-}" ]]; then
        raw="${CFIP_MEASUREMENT_CANDIDATE_IPS}"
    elif [[ -n "${CFIP_MEASUREMENT_CANDIDATES:-}" ]]; then
        raw="${CFIP_MEASUREMENT_CANDIDATES}"
    elif [[ -n "${CFIP_MEASUREMENT_CANDIDATES_FILE:-}" ]]; then
        file="${CFIP_MEASUREMENT_CANDIDATES_FILE}"
        [[ -r "$file" ]] || { printf '[]'; return 1; }
        raw="$(jq -r 'if type=="array" then . elif (.candidates|type)=="array" then .candidates else error("bad candidates") end | .[] | .ip // error("missing ip")' "$file" 2>/dev/null)" ||
            { printf '[]'; return 1; }
    fi
    [[ -n "$raw" ]] || { printf '[]'; return 1; }
    if [[ "$raw" == \[* ]]; then
        ips="$(printf '%s' "$raw" | jq -er 'if type=="array" then . elif (.candidates|type)=="array" then .candidates else error("bad candidates") end | map(if type=="string" then . elif (.ip|type)=="string" then .ip else error("missing ip") end) | if length>0 then . else error("empty") end | .[]' 2>/dev/null)" ||
            { printf '[]'; return 1; }
    elif [[ "$raw" == *$'\n'* ]]; then
        ips="$raw"
    else
        ips="$(printf '%s\n' "${raw//,/ }" | tr ' ' '\n')"
    fi
    while IFS= read -r ip; do
        ip="${ip%$'\r'}"; ip="${ip//[[:space:]]/}"
        [[ -n "$ip" ]] || continue
        cfip_dp_valid_ip "$ip" || { printf '[]'; return 1; }
    done <<<"$ips"
    # OpenWrt jq is built without Oniguruma: remove ASCII whitespace with
    # explode/select rather than gsub("[[:space:]]").
    jq -Rsc 'split("\n") | map(explode | map(select(.!=32 and .!=9 and .!=10 and .!=13)) | implode) | map(select(length>0)) | unique' <<<"$ips"
}


cfip_dp_read_small_file() {
    local file="$1"
    [[ -f "$file" && -r "$file" ]] || return 1
    awk 'NR<=2500 {print}' "$file" 2>/dev/null
}

cfip_dp_identity_root() {
    printf '%s' "${CFIP_DP_IDENTITY_ROOT:-}"
}

# Return the upstream role that actually declares this exact ID, if any.
# Matching assignments in installed code prevents a random service account or
# an arbitrary nft rule from becoming trusted merely because its number equals
# a historically observed value.
cfip_dp_identity_upstream_role() {
    local kind="$1" value="$2" root text role
    root="$(cfip_dp_identity_root)"
    if [[ "$kind:$value" == "u:65534" ]]; then
        text="$(cfip_dp_read_small_file "$root/etc/passwd" 2>/dev/null || true)"
        grep -Eq '^[^:]+:[^:]*:65534:65534:' <<<"$text" || return 1
        printf 'unprivileged-nobody'
        return 0
    fi
    [[ "$kind" == g ]] || return 1
    if [[ "$value" == 65534 && -r "$root/etc/group" ]] &&
       awk -F: '$3=="65534" && ($1=="nogroup" || $1=="nobody") && $4=="" {found=1} END {exit(found?0:1)}' "$root/etc/group"; then
        printf 'unprivileged-nogroup'
        return 0
    fi
    for role in passwall2 passwall openclash; do
        case "$role" in
            passwall|passwall2)
                text="$(cfip_dp_read_small_file "$root/usr/share/$role/utils.sh" 2>/dev/null || true)"
                [[ -n "$text" ]] || continue
                grep -Eq "^[[:space:]]*DIRECT_GID=${value}([[:space:]]|$)" <<<"$text" || continue
                # The same installation must generate the dedicated OUTPUT
                # return; an unused constant alone is not identity evidence.
                text="$(cfip_dp_read_small_file "$root/usr/share/$role/nftables.sh" 2>/dev/null || true)"
                grep -Eq 'skgid[[:space:]]*\$DIRECT_GID' <<<"$text" || continue
                ;;
            openclash)
                [[ "$value" == 65534 ]] || continue
                # OpenClash generates its OUTPUT redirect/TPROXY exemptions in
                # /etc/init.d/openclash. Require both the exact gid return and
                # the dedicated nogroup process declaration.
                text="$(cfip_dp_read_small_file "$root/etc/init.d/openclash" 2>/dev/null || true)"
                [[ -n "$text" ]] || continue
                grep -Eq 'skgid[[:space:]]*==?[[:space:]]*65534[^;]*return|gid-owner[[:space:]]+65534' <<<"$text" || continue
                grep -Eq 'procd_set_param[[:space:]]+group[[:space:]]+"?nogroup"?' <<<"$text" || continue
                ;;
        esac
        printf '%s' "$role"
        return 0
    done
    return 1
}

# Resolve /etc/passwd and /etc/group without assuming a distribution-specific
# numeric nobody account. PassWall/PassWall2 deliberately use a numeric socket
# GID without requiring a group entry, so absence from /etc/group is acceptable
# only when the installed generator owns that exact DIRECT_GID.
cfip_dp_identity_account_safe() {
    local kind="$1" value="$2" role="$3" root name _ uid gid gecos home shell members found=false
    case "$value" in ''|*[!0-9]*|0) return 1 ;; esac
    ((value<=4294967294)) || return 1
    root="$(cfip_dp_identity_root)"
    if [[ "$kind" == u ]]; then
        [[ "$role" == unprivileged-nobody && "$value" == 65534 && -r "$root/etc/passwd" ]] || return 1
        while IFS=: read -r name _ uid gid gecos home shell; do
            [[ "$uid" == "$value" ]] || continue
            [[ "$gid" == 65534 ]] || return 1
            case "$name" in nobody|nogroup) ;; *) return 1 ;; esac
            case "$shell" in */nologin|*/false) ;; *) return 1 ;; esac
            return 0
        done <"$root/etc/passwd"
        return 1
    fi
    [[ "$kind" == g ]] || return 1
    if [[ -r "$root/etc/group" ]]; then
        while IFS=: read -r name _ gid members; do
            [[ "$gid" == "$value" ]] || continue
            found=true
            # A named privileged service group must not be borrowed just
            # because an unrelated rule mentions its numeric id.
            case "$name" in
                nogroup|nobody) ;;
                *) [[ "$role" == passwall* && "$name" == "$role"* ]] || return 1 ;;
            esac
            [[ -z "$members" ]] || return 1
            case "$name" in root|wheel|sudo|adm|shadow|www-data|docker|ubus|dnsmasq) return 1 ;; esac
        done <"$root/etc/group"
    fi
    # Dedicated PassWall constants need no /etc/group entry. This does not
    # grant a group or create one; it is only the socket matching value.
    [[ "$role" == passwall* ]] && return 0
    # The conventional unprivileged group must actually resolve locally.
    [[ ( "$role" == openclash || "$role" == unprivileged-nogroup ) && "$value" == 65534 && "$found" == true ]] || return 1
    return 0
}

cfip_dp_identity_eligible() {
    local kind="$1" value="$2" role
    role="$(cfip_dp_identity_upstream_role "$kind" "$value")" || return 1
    cfip_dp_identity_account_safe "$kind" "$value" "$role" || return 1
    CFIP_DP_CANDIDATE_ROLE="$role"
    return 0
}

# Enumerate literal equality candidates from actual OUTPUT rules. Eligibility
# is checked separately so unknown/privileged identities are visibly rejected
# in diagnostics without scanning or trying every local account.
cfip_dp_identity_candidates() {
    local compiled="$1" family="$2"
    printf '%s\n' "$compiled" | awk -F'\t' -v FAM="$family" '
        $1=="R" && ($2=="" || $2==FAM) && $6=="yes" && ($8=="ret" || $8=="acc") {
            n=split($7,c,",")
            for (i=1;i<=n;i++) {
                split(c[i],a,":")
                if (a[1]!="g" && a[1]!="u") continue
                if (a[2]!="=") continue
                split(a[3],v,"|")
                for (j=1;j<=length(v);j++)
                    if (v[j] ~ /^[0-9]+$/) print a[1], v[j]+0
            }
        }' | sort -u
}

# Enumerate literal Mark equality/mask values from potentially exempt rules.
# This deliberately does not model mark writes or conntrack restoration. Each
# candidate is independently re-walked with M set; a guessed value is never used.
cfip_dp_mark_candidates() {
    local compiled="$1" family="$2"
    printf '%s\n' "$compiled" | awk -F'\t' -v FAM="$family" '
        $1=="R" && ($2=="" || $2==FAM) && $6=="yes" && ($8=="ret" || $8=="acc") && NF>=9 && $9!="" {
            n=split($9, values, ",")
            for (i=1;i<=n;i++) if (values[i] ~ /^[0-9]+\/[0-9]+$/) print values[i]
        }' | sort -u
}

# Verify the actual measurement executor can set this Mark. The helper accepts
# only the two pinned clients and performs its own socket preflight. A test may
# provide a small equivalent executable; it cannot turn a missing production
# executor into proof on a real router.
cfip_dp_mark_enforcement_ready() {
    local value="$1" mask="$2" curl_bin cfst_bin
    [[ -n "${CFIP_PROBE_EXEC:-}" && -x "${CFIP_PROBE_EXEC}" ]] || return 1
    # Resolve both packaged clients through the shared resolvers: the system
    # download curl is not a Mark client and must never satisfy this check.
    curl_bin="$(cfip_mark_curl_bin 2>/dev/null)" || return 1
    cfst_bin="$(cfip_mark_cfst_bin 2>/dev/null)" || return 1
    [[ "$mask" =~ ^[0-9]+$ ]] || return 1
    CFIP_DP_MODE=mark CFIP_DP_MARK="$value" CFIP_DP_MASK="$mask" \
        "$CFIP_PROBE_EXEC" "$curl_bin" --cfip-preflight >/dev/null 2>&1 || return 1
    CFIP_DP_MODE=mark CFIP_DP_MARK="$value" CFIP_DP_MASK="$mask" \
        "$CFIP_PROBE_EXEC" "$cfst_bin" --cfip-preflight >/dev/null 2>&1 || return 1
    return 0
}

# Verify the complete child privilege context, not just id -u/id -g. Root UID
# plus a dedicated GID retains root capabilities: it is a firewall matching
# mode, never a sandbox. A non-root UID must have no effective capabilities and
 # no supplementary groups beyond the requested primary GID.
cfip_dp_enforcement_ready() {
    local uid="$1" gid="$2" out euid egid groups caps line
    [[ "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ ]] || return 1
    [[ -n "${CFIP_PROBE_EXEC:-}" && -x "${CFIP_PROBE_EXEC}" ]] || return 1
    out="$(CFIP_DP_MODE=identity CFIP_DP_UID="$uid" CFIP_DP_GID="$gid" \
        "$CFIP_PROBE_EXEC" /bin/sh -c '
            awk -F: "/^Uid:|^Gid:|^Groups:|^CapEff:/ {gsub(/^[ \t]+/, \"\", \$2); print \$1 \"=\" \$2}" /proc/self/status
        ' 2>/dev/null)" || return 1
    euid="$(sed -n 's/^Uid=[[:space:]]*\([0-9][0-9]*\).*/\1/p' <<<"$out" | head -n1)"
    egid="$(sed -n 's/^Gid=[[:space:]]*\([0-9][0-9]*\).*/\1/p' <<<"$out" | head -n1)"
    groups="$(sed -n 's/^Groups=[[:space:]]*//p' <<<"$out" | head -n1)"
    caps="$(sed -n 's/^CapEff=[[:space:]]*//p' <<<"$out" | head -n1)"
    [[ "$euid" == "$uid" && "$egid" == "$gid" ]] || return 1
    [[ -n "$caps" ]] || return 1
    # start-stop-daemon may print only the primary GID. Any additional group
    # is rejected rather than assuming it is harmless.
    for group in $groups; do [[ "$group" == "$gid" ]] || return 1; done
    if [[ "$uid" == 0 ]]; then
        CFIP_DP_ENFORCEMENT_KIND=root-group-exemption
    else
        [[ "$caps" =~ ^0+$ ]] || return 1
        CFIP_DP_ENFORCEMENT_KIND=unprivileged-identity
    fi
    return 0
}

# Read-only static Mark applicability. This never checks for or executes the
# optional component, and never sets the authoritative proven flag. A verified
# candidate means only that the literal firewall value and exact marked route
# are supported for the complete declared scope.
cfip_dp_mark_analyze() {
    local compiled="$1" scope="$2" scope_known="$3" fams="$4"
    local total=0 pair mark mask fam state rc checked expected candidate_json=""
    local best_value="" best_mask="" best_checked=0 any_unknown=false any_unsupported=false
    local family_counts_json="{}" family_total=0
    local verified=false applicability="unknown" reason_code="no_literal_mark_candidate"
    local -a family_list
    unset CFIP_DP_ROUTE_MARK
    CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"unknown","reasonCode":"not_evaluated","value":null,"mask":null,"candidates":[],"checkedCount":0,"totalCount":0,"scopeComplete":false}'
    total="$(jq 'length' <<<"$scope" 2>/dev/null)" || total=0
    [[ "$total" =~ ^[0-9]+$ ]] || total=0
    if [[ "$scope_known" != true || "${CFIP_DP_SCOPE_COMPLETE:-false}" != true ]]; then
        reason_code="scope_incomplete"; applicability="unknown"
        if [[ "$scope_known" != true ]]; then
            reason_code="candidate_scope_pending"; applicability="pending_scope"
        fi
        CFIP_DP_MARK_ANALYSIS_JSON="$(jq -cn --arg app "$applicability" --arg reason "$reason_code" --argjson total "$total" \
            '{applicability:$app,reasonCode:$reason,value:null,mask:null,candidates:[],checkedCount:0,totalCount:$total,familyCounts:{},scopeComplete:false}')"
        return 0
    fi
    read -r -a family_list <<<"$fams"
    for fam in "${family_list[@]}"; do
        family_total="$(jq --arg f "$fam" '[.[] | select((contains(":") and $f=="6") or ((contains(":")|not) and $f=="4"))] | length' <<<"$scope")"
        family_counts_json="$(jq -c --argjson obj "$family_counts_json" --arg f "ip$fam" --argjson n "$family_total" '$obj + {($f):$n}' <<<"null")"
    done
    while IFS=/ read -r mask mark; do
        [[ -n "$mark" ]] || continue
        [[ "$mark" =~ ^[0-9]+$ && "$mask" =~ ^[0-9]+$ ]] || continue
        ((mark > 0 && mark <= 2147483647 && mask != 0)) || continue
        local fw_ok=true route_ok=true cand_checked=0 cand_status=verified cand_reason=""
        for fam in "${family_list[@]}"; do
            state="$(cfip_dp_walk "$compiled" 0 0 "$fam" "$mark")"
            if [[ "$state" != direct && "$state" != deferred ]]; then
                fw_ok=false; cand_status=unsupported; cand_reason="firewall_$state"; break
            fi
        done
        if [[ "$fw_ok" == true ]]; then
            export CFIP_DP_ROUTE_MARK="$mark" CFIP_DP_ROUTE_MARK_EXACT=1
            for fam in "${family_list[@]}"; do
                rc=0
                cfip_dp_route_family "$fam" 0 "$scope" || rc=$?
                rc=${rc:-0}
                expected="$(jq --arg f "$fam" '[.[] | select((contains(":") and $f=="6") or ((contains(":")|not) and $f=="4"))] | length' <<<"$scope")"
                checked="${CFIP_DP_ROUTE_CHECKED:-0}"
                if ((rc != 0 || checked != expected)); then
                    route_ok=false
                    if ((rc == 1)); then cand_status=unsupported; cand_reason="route_tunnel"; any_unsupported=true
                    else cand_status=unknown; cand_reason="route_evidence_uncertain"; any_unknown=true; fi
                    break
                fi
                cand_checked=$((cand_checked+checked))
            done
            unset CFIP_DP_ROUTE_MARK
        else
            any_unsupported=true
        fi
        ((cand_checked > best_checked)) && best_checked=$cand_checked
        candidate_json="$(jq -cn --argjson value "$mark" --argjson mask "$mask" \
            --arg status "$cand_status" --arg reason "$cand_reason" --argjson checked "$cand_checked" \
            --argjson total "$total" '{value:$value,mask:$mask,applicability:$status,reasonCode:(if $reason=="" then null else $reason end),checkedCount:$checked,totalCount:$total}')"
        if [[ -z "$CFIP_DP_MARK_ANALYSIS_JSON" ]]; then CFIP_DP_MARK_ANALYSIS_JSON="[]"; fi
        # Accumulate in a newline-delimited temporary global; assembly happens
        # after all pairs so each value remains JSON-escaped and numeric.
        CFIP_DP_MARK_CANDIDATE_LINES+="$candidate_json"$'\n'
        if [[ "$cand_status" == verified ]]; then
            verified=true
            if [[ -z "$best_value" ]]; then best_value="$mark"; best_mask="$mask"; best_checked="$cand_checked"; fi
        fi
    done < <(for fam in "${family_list[@]}"; do cfip_dp_mark_candidates "$compiled" "$fam"; done | sort -u)
    if [[ "$verified" == true ]]; then
        applicability=candidate_verified; reason_code=candidate_firewall_and_route_verified
    elif [[ "$any_unknown" == true ]]; then
        applicability=unknown; reason_code=route_evidence_uncertain
    elif [[ "$any_unsupported" == true ]]; then
        applicability=unsupported; reason_code=mark_firewall_or_route_unsupported
    fi
    local candidates_json="[]"
    if [[ -n "${CFIP_DP_MARK_CANDIDATE_LINES:-}" ]]; then
        candidates_json="$(printf '%s' "$CFIP_DP_MARK_CANDIDATE_LINES" | jq -sc '.')"
    fi
    CFIP_DP_MARK_ANALYSIS_JSON="$(jq -cn --arg app "$applicability" --arg reason "$reason_code" \
        --arg value "$best_value" --arg mask "$best_mask" --argjson checked "$best_checked" \
        --argjson total "$total" --argjson candidates "$candidates_json" --argjson families "$family_counts_json" \
        '{applicability:$app,reasonCode:$reason,value:(if $value=="" then null else ($value|tonumber) end),
          mask:(if $mask=="" then null else ($mask|tonumber) end),candidates:$candidates,
          checkedCount:$checked,totalCount:$total,familyCounts:$families,scopeComplete:true,
          countUnit:"address-family-queries"}')"
    unset CFIP_DP_MARK_CANDIDATE_LINES CFIP_DP_ROUTE_MARK
    return 0
}

cfip_dp_mark_analysis_json() {
    cfip_dp_mark_analyze "$@" >/dev/null || return 1
    printf '%s' "$CFIP_DP_MARK_ANALYSIS_JSON"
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
        --arg identityKind "${CFIP_DP_IDENTITY_KIND:-}" --arg identityDetail "${CFIP_DP_IDENTITY_DETAIL:-}" \
        --argjson markAnalysis "${CFIP_DP_MARK_ANALYSIS_JSON:-{\}}" \
        --arg markValue "${CFIP_DP_MARK:-}" --arg maskValue "${CFIP_DP_MASK:-}" \
        --argjson mark "$CFIP_DP_MARK_DETECTED" --arg fingerprint "$CFIP_DP_FINGERPRINT" \
        --arg evidenceAt "${CFIP_DP_CHECKED_AT:-}" --arg evidence "${CFIP_DP_EVIDENCE:-live}" \
        --arg scopeId "${CFIP_DP_SCOPE_ID:-}" \
        --argjson now "$(date +%s)" --arg ipType "$(cfip_dp_ip_type)" --arg bypass "${CFIP_BYPASS_PROXY:-1}" '
        {schemaVersion:1,mode:$mode,reason:(if $reason=="" then null else $reason end),
         proven:$proven,detectedMechanism:(if $mark then "mark" elif $mode=="identity" then "identity" else null end),
         identity:(if $gid=="" then null else {uid:($uid|tonumber),gid:($gid|tonumber),
             kind:(if $identityKind=="" then null else $identityKind end),
             role:(if $identityDetail=="" then null else $identityDetail end)} end),
         socketMark:(if $markValue=="" then null else {value:($markValue|tonumber),mask:(if $maskValue=="" then null else ($maskValue|tonumber) end)} end),
         markAnalysis:$markAnalysis,
         families:$families,fingerprint:(if $fingerprint=="" then null else $fingerprint end),
         evidence:$evidence,
         evidenceAt:(if $evidenceAt=="" then null else ($evidenceAt|tonumber) end),
         scopeId:(if $scopeId=="" then null else $scopeId end),
         ipType:$ipType,bypassEnabled:($bypass!="0"),
         checkedAt:(if $evidenceAt=="" then $now else ($evidenceAt|tonumber) end)}'
}

# Rebuild the read-only direct-path view from the stored diagnostic instead of
# re-reading nftables and querying every candidate route. A plain status read
# must be cheap: page loads and polling may not touch the ruleset, the routing
# table or the network at all.
#
# The record describes the moment it was taken. The serialized view therefore
# carries evidence:"stored" plus its own checkedAt, and proven here means
# "proven when this scope was checked", never "proven right now".
cfip_dp_load_evidence() {
    local file="${CFIP_STATUS_DIR:-/etc/cf_ip}/mark-path.json" rec state mode reason proven=false
    local app value mask fingerprint checked scope_complete config_matches
    local address_count record_ok now ttl clock_skew mode_basis_ok
    CFIP_DP_MODE=""; CFIP_DP_REASON=""; CFIP_DP_PROVEN=false; CFIP_DP_UID=""; CFIP_DP_GID=""
    CFIP_DP_MARK=""; CFIP_DP_MASK=""; CFIP_DP_FAMILIES_JSON="{}"; CFIP_DP_MARK_DETECTED=false
    CFIP_DP_FINGERPRINT=""; CFIP_DP_IDENTITY_KIND=""; CFIP_DP_IDENTITY_DETAIL=""
    CFIP_DP_SCOPE_COMPLETE=false; CFIP_DP_SCOPE_KNOWN=false; CFIP_DP_SCOPE_JSON="[]"
    CFIP_DP_CHECKED_AT=""; CFIP_DP_EVIDENCE="stored"; CFIP_DP_SCOPE_ID=""
    CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"unknown","reasonCode":"not_evaluated","candidates":[],"checkedCount":0,"totalCount":0,"scopeComplete":false}'
    if [[ "${CFIP_BYPASS_PROXY:-1}" == 0 ]]; then
        CFIP_DP_MODE=disabled; CFIP_DP_REASON=bypass_disabled
        CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"not_needed","reasonCode":"bypass_disabled","candidates":[],"checkedCount":0,"totalCount":0,"scopeComplete":false}'
        return 0
    fi
    [[ -s "$file" ]] || return 1
    rec="$(jq -c 'if (type=="object") and (.schemaVersion==1) then . else empty end' "$file" 2>/dev/null)" || return 1
    [[ -n "$rec" ]] || return 1
    state="$(jq -r '.state // "unknown"' <<<"$rec")"
    mode="$(jq -r '.path.mode // empty' <<<"$rec")"
    reason="$(jq -r '.reasonCode // empty' <<<"$rec")"
    app="$(jq -r '.markApplicability // "unknown"' <<<"$rec")"
    value="$(jq -r '.mark.value // empty' <<<"$rec")"
    mask="$(jq -r '.mark.mask // empty' <<<"$rec")"
    fingerprint="$(jq -r '.path.fingerprint // empty' <<<"$rec")"
    checked="$(jq -r 'if (.checkedAt|type)=="number" then (.checkedAt|floor) else 0 end' <<<"$rec" 2>/dev/null || printf 0)"
    scope_complete="$(jq -r 'if .scopeComplete==true then "true" else "false" end' <<<"$rec")"
    address_count="$(jq -r 'if (.addresses|type)=="array" then (.addresses|length) else -1 end' <<<"$rec" 2>/dev/null || printf -- -1)"
    # A record taken against another applied configuration is not evidence for
    # the current basis. Keep the diagnosis, drop every success claim. The same
    # strict comparison is used where the record was written, so an explicit
    # false (proxy bypass off) can never be read back as enabled.
    config_matches=true
    cfip_config_basis_matches "$rec" "$(cfip_dp_ip_type)" "${CFIP_CANDIDATE_BUDGET:-0}" "${CFIP_BYPASS_PROXY:-1}" ||
        config_matches=false
    # A success claim needs a well-formed record, a believable check time, the
    # complete checked scope and the fields its own mode depends on. Missing,
    # null and mistyped values are all failures: the success was reported from
    # jq's `//`, which treats false as absent.
    record_ok="$(jq -r '
        ((.state|type)=="string") and ((.path|type)=="object") and
        ((.path.mode|type)=="string") and ((.checkedAt|type)=="number") and
        ((.scopeComplete|type)=="boolean") and ((.addresses|type)=="array") and
        ((.config|type)=="object")
    ' <<<"$rec" 2>/dev/null || printf false)"
    now="$(date +%s)"
    ttl="${CFIP_SCOPE_FRESHNESS_TTL:-86400}"; [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=86400
    clock_skew="${CFIP_SCOPE_CLOCK_SKEW:-300}"; [[ "$clock_skew" =~ ^[0-9]+$ ]] || clock_skew=300
    # Mode-specific prerequisites: Native depends only on the ruleset basis, an
    # Identity exemption needs the socket ids, and Mark needs the verified value
    # and the packaged executor. A Native record must never be required to carry
    # Mark-only fields.
    mode_basis_ok=true
    case "$mode" in
        native) ;;
        identity)
            jq -e '((.identity|type)=="object") and
                   (((.identity.uid|type)=="number") or ((.identity.gid|type)=="number"))' \
                <<<"$rec" >/dev/null 2>&1 || mode_basis_ok=false ;;
        mark)
            jq -e '((.mark|type)=="object") and ((.mark.value|type)=="number") and
                   ((.path.fingerprint|type)=="string") and ((.path.fingerprint|length)>0)' \
                <<<"$rec" >/dev/null 2>&1 || mode_basis_ok=false ;;
        *) mode_basis_ok=false ;;
    esac
    CFIP_DP_CHECKED_AT="$checked"
    CFIP_DP_FINGERPRINT="$fingerprint"
    # Restore the rest of the authoritative diagnostic that was captured with
    # this record: the identity role, the independent IPv4/IPv6 outcome, the
    # proxy-detection evidence and the actual scope identity. They are only
    # displayed with the record's own checkedAt; `proven` still comes from the
    # state and the configuration match below, never from these fields.
    CFIP_DP_UID="$(jq -r '.identity.uid // empty | tostring' <<<"$rec" 2>/dev/null || true)"
    CFIP_DP_GID="$(jq -r '.identity.gid // empty | tostring' <<<"$rec" 2>/dev/null || true)"
    CFIP_DP_IDENTITY_KIND="$(jq -r '.identity.kind // empty' <<<"$rec" 2>/dev/null || true)"
    CFIP_DP_IDENTITY_DETAIL="$(jq -r '.identity.detail // empty' <<<"$rec" 2>/dev/null || true)"
    CFIP_DP_FAMILIES_JSON="$(jq -c 'if (.families|type)=="object" then .families else {} end' <<<"$rec" 2>/dev/null || printf '{}')"
    CFIP_DP_MARK_DETECTED="$(jq -r 'if .proxy.detected==true then "true" else "false" end' <<<"$rec" 2>/dev/null || printf false)"
    CFIP_DP_SCOPE_ID="$(jq -r '.scopeId // empty' <<<"$rec" 2>/dev/null || true)"
    case "$state" in
        not_needed|ready) proven=true ;;
        *) proven=false ;;
    esac
    case "$state" in
        not_needed) [[ -n "$mode" ]] || mode=native ;;
        ready) [[ -n "$mode" ]] || mode=mark ;;
        needs_component) mode=mark; [[ -n "$reason" ]] || reason=socket_mark_not_enforceable ;;
        unsupported) mode=unsupported ;;
        scope_unavailable) mode=""; reason="${reason:-candidate_source_unavailable}" ;;
        *) mode="" ;;
    esac
    if [[ "$config_matches" != true ]]; then
        proven=false
        # The stored reason describes another configuration; it must not read as
        # a present success. The record is kept for display only.
        reason=config_changed
        app=unknown
        CFIP_DP_EVIDENCE="stored_config_changed"
    elif [[ "$record_ok" != true ]]; then
        proven=false; reason=record_invalid; app=unknown
        CFIP_DP_EVIDENCE="stored_record_invalid"
    elif (( checked <= 0 )); then
        proven=false; reason=scope_time_unknown
        CFIP_DP_EVIDENCE="stored_time_invalid"
    elif (( checked > now + clock_skew )); then
        # A check time after the current clock cannot describe this condition.
        proven=false; reason=scope_time_invalid
        CFIP_DP_EVIDENCE="stored_time_invalid"
    elif (( now - checked > ttl )); then
        # The record is real history, but it is no longer evidence that the
        # current rules and routes still allow the direct path.
        proven=false; reason=evidence_stale
        CFIP_DP_EVIDENCE="stored_stale"
    elif [[ "$scope_complete" != true ]] || (( address_count < 1 )); then
        proven=false; reason=scope_incomplete
        CFIP_DP_EVIDENCE="stored_scope_incomplete"
    elif [[ -z "$fingerprint" || "$mode_basis_ok" != true ]]; then
        proven=false; reason=evidence_incomplete
        CFIP_DP_EVIDENCE="stored_incomplete"
    fi
    CFIP_DP_MODE="$mode"; CFIP_DP_REASON="$reason"; CFIP_DP_PROVEN="$proven"
    # Keep the scope verdict for Mark diagnostics, but restore the resolver's
    # specific identity reason for the current, validated settings view.
    if [[ "$proven" == true && "$mode" == identity && "$reason" == path_proven_for_checked_scope ]] &&
        jq -e '.path.reason == "openclash_exempt_identity"' <<<"$rec" >/dev/null; then
        CFIP_DP_REASON=openclash_exempt_identity
    fi
    CFIP_DP_MARK="${value:-}"; CFIP_DP_MASK="${mask:-}"
    # A Mark-mode success depends on the packaged executor that applied the
    # mark. The record says the component was installed when it was taken; if
    # those packaged clients are gone now, the stored success is history, not a
    # proven present path.
    if [[ "$CFIP_DP_PROVEN" == true && "$CFIP_DP_MODE" == mark ]] &&
       [[ "$(jq -r '.component.state // empty' <<<"$rec" 2>/dev/null)" == installed ]] &&
       [[ ! -e "${CFIP_MARK_CURL_BIN:-${CFIP_LIB_DIR:-/usr/libexec/cf-ip}/cfip-mark-curl}" ]] &&
       [[ ! -e "${CFIP_MARK_CFST_BIN:-${CFIP_LIB_DIR:-/usr/libexec/cf-ip}/cfst-mark}" ]]; then
        CFIP_DP_PROVEN=false
        reason=mark_static_applicable_component_absent
        CFIP_DP_REASON="$reason"
        CFIP_DP_EVIDENCE="stored_component_gone"
    fi
    CFIP_DP_SCOPE_COMPLETE="$scope_complete"
    # The record's own scope stays attached so a diagnostic can be shown even
    # when the shared selector rejects it; the caller may override with the
    # selected scope (they agree whenever the record is the selected source).
    CFIP_DP_SCOPE_JSON="$(jq -c 'if (.addresses|type)=="array" then .addresses else [] end' <<<"$rec" 2>/dev/null || printf '[]')"
    CFIP_DP_SCOPE_KNOWN="$scope_complete"
    CFIP_DP_MARK_ANALYSIS_JSON="$(jq -c --arg app "$app" --arg reason "$reason" \
        --arg value "${value:-}" --arg mask "${mask:-}" --argjson complete "$scope_complete" \
        --argjson stored "$(jq -c 'if (.proxy.analysis|type)=="object" then .proxy.analysis else {} end' <<<"$rec" 2>/dev/null || printf '{}')" \
        --argjson detected "${CFIP_DP_MARK_DETECTED:-false}" '
        {applicability:$app,reasonCode:(if $reason=="" then null else $reason end),
         value:(if $value=="" then null else ($value|tonumber? // null) end),
         mask:(if $mask=="" then null else ($mask|tonumber? // null) end),
         detected:$detected,
         candidates:($stored.candidates // []),
         checkedCount:($stored.checkedCount // 0),
         totalCount:($stored.totalCount // 0),scopeComplete:$complete}' <<<"{}" 2>/dev/null)" || \
        CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"unknown","reasonCode":"analysis_failed","candidates":[],"checkedCount":0,"totalCount":0,"scopeComplete":false}'
    return 0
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

# Determine whether the normalized scope is the complete measured pool, not a
# selected subset. Explicit evidence wins. The product's initial authoritative
# capture names CFIP_INPUT_POOL_FILE; Reuse/Rill targets and comma-separated
# diagnostics do not become complete merely because their JSON is valid.
cfip_dp_scope_complete() {
    local scope_json="$1" scope_known="$2" count declared
    [[ "$scope_known" == true ]] || { printf false; return 0; }
    case "${CFIP_MEASUREMENT_SCOPE_COMPLETE:-}" in
        1|true) printf true; return 0 ;;
        0|false) printf false; return 0 ;;
    esac
    if [[ "${CFIP_MEASUREMENT_POOL_COMPLETE:-false}" == true && -n "${CFIP_MEASUREMENT_TOTAL_COUNT:-}" ]]; then
        count="$(jq 'length' <<<"$scope_json" 2>/dev/null || echo 0)"
        [[ "$CFIP_MEASUREMENT_TOTAL_COUNT" =~ ^[0-9]+$ && "$count" == "$CFIP_MEASUREMENT_TOTAL_COUNT" ]] &&
            { printf true; return 0; }
    fi
    if [[ "${CFIP_DP_CAPTURE_AUTHORITATIVE:-0}" == 1 &&
          -n "${CFIP_MEASUREMENT_CANDIDATES_FILE:-}" && -n "${CFIP_INPUT_POOL_FILE:-}" &&
          "$CFIP_MEASUREMENT_CANDIDATES_FILE" == "$CFIP_INPUT_POOL_FILE" &&
          -f "$CFIP_MEASUREMENT_CANDIDATES_FILE" ]]; then
        printf true; return 0
    fi
    if [[ "${CFIP_DP_CAPTURE_AUTHORITATIVE:-0}" != 1 &&
          "${CFIP_MEASUREMENT_PATH_SCOPE_KNOWN:-false}" == true &&
          "${CFIP_MEASUREMENT_PATH_SCOPE_COMPLETE:-false}" == true &&
          -n "${CFIP_MEASUREMENT_PATH_SCOPE_JSON:-}" &&
          "$CFIP_MEASUREMENT_PATH_SCOPE_JSON" == "$scope_json" ]]; then
        printf true; return 0
    fi
    printf false
}

# Main resolver.
cfip_dp_resolve() {
    local json compiled scope_json scope_known=false legacy_rc=1 inventory_unknown=false
    local -a fams
    local fam state route_rc f_intercept=0 f_deferred=0 f_blocked=0 f_direct=0 f_uncertain=0
    local json_families="" mode="" reason="" proven=false route4="none" route6="none"
    local route_fp4="" route_fp6="" candidate_route_rc=0 route_bad=0
    local uid="" gid="" env_hint="" mark_bypass=false solved=false
    local mark_value="" mark_mask="" chosen_mark="" chosen_mask="" mark_ready=false mark_seen=false
    local key val chosen_uid chosen_gid all_direct fam_state fam_json final_uid
    local chosen_role="" route_mark_saved="${CFIP_DP_ROUTE_MARK:-}" route_exact_saved="${CFIP_DP_ROUTE_MARK_EXACT:-0}"
    local candidate_route_ok=true expected_count=0 identity_route_failed=false identity_route_rc=0
    local -A identity_route_reuse=()
    local identity_route_key=""

    CFIP_DP_MODE=""; CFIP_DP_REASON=""; CFIP_DP_PROVEN=false; CFIP_DP_UID=""; CFIP_DP_GID=""
    CFIP_DP_MARK=""; CFIP_DP_MASK=""
    CFIP_DP_FAMILIES_JSON="{}"; CFIP_DP_MARK_DETECTED=false; CFIP_DP_FINGERPRINT=""
    CFIP_DP_IDENTITY_KIND=""; CFIP_DP_IDENTITY_DETAIL=""; CFIP_DP_SCOPE_COMPLETE=false
    unset CFIP_DP_ROUTE_MARK CFIP_DP_ROUTE_MARK_EXACT

    if [[ "${CFIP_BYPASS_PROXY:-1}" == 0 ]]; then
        CFIP_DP_MODE=disabled; CFIP_DP_REASON=bypass_disabled
        cfip_dp_publish; return 0
    fi

    read -r -a fams <<<"$(cfip_dp_families)"

    # Destination scope is decided by the candidates this run will measure.
    # Without it, destination-scoped rules are "pending", not "blocking": the
    # startup pass must not reject a rule that excludes every real candidate.
    scope_json="$(cfip_dp_scope_json)" && scope_known=true || scope_known=false
    CFIP_DP_SCOPE_JSON="$scope_json"; CFIP_DP_SCOPE_KNOWN="$scope_known"
    CFIP_DP_SCOPE_COMPLETE="$(cfip_dp_scope_complete "$scope_json" "$scope_known")"

    if ! cfip_dp_snapshot; then
        if [[ "$scope_known" == true ]]; then
            cfip_dp_legacy_state "${CFIP_MEASUREMENT_RULE_FIXTURE:-}" false; legacy_rc=$?
            if ((legacy_rc==0)); then
                CFIP_DP_MODE=unsupported; CFIP_DP_REASON=legacy_iptables_interception
                cfip_dp_publish; return 0
            elif ((legacy_rc==2)); then inventory_unknown=true; fi
        fi
        cfip_dp_resolve_text "$inventory_unknown"; return 0
    fi
    json="$CFIP_DP_SNAPSHOT_JSON"
    if [[ "$scope_known" == true ]]; then
        cfip_dp_legacy_state "${CFIP_MEASUREMENT_RULE_FIXTURE:-}" true; legacy_rc=$?
        if ((legacy_rc==0)); then
            CFIP_DP_MODE=unsupported; CFIP_DP_REASON=legacy_iptables_interception
            cfip_dp_publish; return 0
        elif ((legacy_rc==2)); then inventory_unknown=true; fi
    fi
    compiled="$(cfip_dp_compile "$json" "$scope_json" "$scope_known")"
    if [[ -z "$compiled" ]]; then
        cfip_dp_resolve_unknown "$inventory_unknown" "$json"
        return 0
    fi

    for fam in "${fams[@]}"; do
        state="$(cfip_dp_walk "$compiled" 0 0 "$fam")"
        route_rc=0
        if [[ "$scope_known" != true ]]; then
            # Preliminary only. Exact candidate routing is checked after the
            # final uid/gid has been selected.
            if [[ "$fam" == 4 ]]; then
                cfip_dp_route_state 4 1.1.1.1 || route_rc=$?
            else
                cfip_dp_route_state 6 '2606:4700:4700::1111' || route_rc=$?
            fi
            ((route_rc==0)) || state=blocked
        fi
        case "$state" in
            direct) f_direct=$((f_direct+1)) ;;
            deferred) f_deferred=$((f_deferred+1)) ;;
            blocked) f_blocked=$((f_blocked+1)) ;;
            uncertain) f_uncertain=$((f_uncertain+1)); f_intercept=$((f_intercept+1)) ;;
            *) f_intercept=$((f_intercept+1)) ;;
        esac
        if [[ "$scope_known" == true ]]; then
            fam_json='"pending"'; [[ "$fam" == 4 ]] && route4=pending || route6=pending
        else
            case "$route_rc" in
                0) fam_json='"direct"'; [[ "$fam" == 4 ]] && route4=direct || route6=direct ;;
                1) fam_json='"tunnel"'; [[ "$fam" == 4 ]] && route4=tunnel || route6=tunnel ;;
                *) fam_json='"none"'; [[ "$fam" == 4 ]] && route4=none || route6=none ;;
            esac
        fi
        json_families+="\"ip$fam\":{\"state\":\"$state\",\"route\":$fam_json},"
    done
    json_families="{${json_families%,}}"

    # A proxy package name is a display hint only; the decision is rule-based.
    grep -Eqi 'openclash' <<<"$compiled" && env_hint=openclash

    if ((f_blocked>0)) && [[ "$(cfip_dp_ip_type)" != both ]] && ((f_intercept==0)); then
        mode=unsupported; reason=family_unusable
    elif ((f_intercept>0)); then
        while read -r key val; do
            [[ -n "$key" ]] || continue
            cfip_dp_identity_eligible "$key" "$val" || continue
            if [[ "$key" == g ]]; then chosen_uid=0; chosen_gid="$val"; else chosen_uid="$val"; chosen_gid=65534; fi
            cfip_dp_enforcement_ready "$chosen_uid" "$chosen_gid" || continue
            all_direct=true
            for fam in "${fams[@]}"; do
                # Every enabled family must be solvable. In particular, an
                # IPv6 block must never be skipped for a dual-stack identity.
                fam_state="$(cfip_dp_walk "$compiled" "$chosen_uid" "$chosen_gid" "$fam")"
                case "$fam_state" in direct|deferred) ;; *) all_direct=false ;; esac
            done
            if [[ "$all_direct" == true && "$scope_known" == true ]]; then
                candidate_route_ok=true
                for fam in "${fams[@]}"; do
                    identity_route_rc=0
                    cfip_dp_route_family "$fam" "$chosen_uid" "$scope_json" || identity_route_rc=$?
                    expected_count="$(jq --arg f "$fam" '[.[] | select((contains(":") and $f=="6") or ((contains(":")|not) and $f=="4"))] | length' <<<"$scope_json")"
                    if ((identity_route_rc != 0 || CFIP_DP_ROUTE_CHECKED != expected_count)); then
                        candidate_route_ok=false
                        identity_route_failed=true
                        break
                    fi
                    # Reuse only this just-completed, successful candidate query
                    # in the immediate final serialization below. A later run or
                    # checkpoint must query again; this is not a cross-run cache.
                    identity_route_reuse["$chosen_uid:$chosen_gid:$fam"]="$(jq -cn \
                        --arg fp "$CFIP_DP_ROUTE_FP" --arg kind "$CFIP_DP_ROUTE_KIND" \
                        --arg evidence "$CFIP_DP_ROUTE_EVIDENCE" \
                        '{rc:0,checked:$checked,fp:$fp,kind:$kind,evidence:$evidence}' \
                        --argjson checked "${CFIP_DP_ROUTE_CHECKED:-0}")"
                done
                [[ "$candidate_route_ok" == true ]] || continue
            fi
            if [[ "$all_direct" == true ]]; then
                solved=true; uid="$chosen_uid"; gid="$chosen_gid"; chosen_role="$CFIP_DP_CANDIDATE_ROLE"; break
            fi
        done < <(for fam in "${fams[@]}"; do cfip_dp_identity_candidates "$compiled" "$fam"; done | sort -u | sort -k1,1r -k2,2n)
        if [[ "$solved" == true ]]; then
            mode=identity; proven=true
            if [[ "$env_hint" == openclash ]]; then reason=openclash_exempt_identity; else reason=identity_exempt; fi
        else
            for fam in "${fams[@]}"; do
                cfip_dp_mark_bypass_detected "$compiled" "$fam" && mark_bypass=true
                while IFS=/ read -r mark_mask mark_value; do
                    [[ -n "$mark_value" ]] || continue
                    mark_seen=true
                    [[ "$mark_value" =~ ^[0-9]+$ && "$mark_mask" =~ ^[0-9]+$ ]] || continue
                    # Linux ip rule/fwmark uses the low 31 bits accepted by the
                    # measurement helper. Larger or non-contiguous masks remain
                    # unproven rather than being truncated or guessed.
                    ((mark_value > 0 && mark_value <= 2147483647 && mark_mask != 0)) || continue
                    cfip_dp_mark_enforcement_ready "$mark_value" "$mark_mask" || continue
                    all_direct=true
                    for check_fam in "${fams[@]}"; do
                        fam_state="$(cfip_dp_walk "$compiled" 0 0 "$check_fam" "$mark_value")"
                        case "$fam_state" in direct|deferred) ;; *) all_direct=false ;; esac
                    done
                    if [[ "$all_direct" == true ]]; then
                        chosen_mark="$mark_value"; chosen_mask="$mark_mask"; mark_ready=true; break 2
                    fi
                done < <(cfip_dp_mark_candidates "$compiled" "$fam")
            done
            if [[ "$mark_ready" == true ]]; then
                mode=mark; proven=true; reason=socket_mark_exempt
                mark_bypass=true
                CFIP_DP_MARK="$chosen_mark"; CFIP_DP_MASK="$chosen_mask"
                # Kernel rule matching applies the mask to this flow mark;
                # `ip route get mark` takes the unmasked numeric value.
                export CFIP_DP_ROUTE_MARK="$chosen_mark"
            elif [[ "$mark_bypass" == true ]]; then
                mode=unsupported
                # Distinguish "component present but its own preflight failed"
                # from "no usable Mark measurement client" using the same
                # resolver the preflight uses; a bare `curl` on PATH is not a
                # Mark client and must not be reported as a proven executor.
                if [[ "$mark_seen" == true ]] && cfip_mark_curl_bin >/dev/null 2>&1; then
                    reason=mark_execution_not_proven
                else
                    reason=socket_mark_not_enforceable
                fi
            elif [[ "$identity_route_failed" == true ]]; then
                mode=unsupported
                if ((identity_route_rc==1)); then reason=family_unusable; else reason=route_evidence_uncertain; fi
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

    # Recompute firewall state and route evidence with the final identity.
    json_families=""
    for fam in "${fams[@]}"; do
        if [[ "$mode" == identity ]]; then
            fam_state="$(cfip_dp_walk "$compiled" "$uid" "$gid" "$fam")"
        elif [[ "$mode" == mark ]]; then
            fam_state="$(cfip_dp_walk "$compiled" 0 0 "$fam" "$CFIP_DP_MARK")"
        else
            fam_state="$(cfip_dp_walk "$compiled" 0 0 "$fam")"
        fi
        if [[ "$scope_known" == true && "$mode" != unsupported ]]; then
            final_uid=0; [[ "$mode" == identity ]] && final_uid="$uid"
            identity_route_key="$uid:$gid:$fam"
            if [[ "$mode" == identity && -n "${identity_route_reuse[$identity_route_key]:-}" ]]; then
                route_rc=0
                CFIP_DP_ROUTE_RC=0
                CFIP_DP_ROUTE_FP="$(jq -r '.fp' <<<"${identity_route_reuse[$identity_route_key]}")"
                CFIP_DP_ROUTE_KIND="$(jq -r '.kind' <<<"${identity_route_reuse[$identity_route_key]}")"
                CFIP_DP_ROUTE_EVIDENCE="$(jq -r '.evidence' <<<"${identity_route_reuse[$identity_route_key]}")"
                CFIP_DP_ROUTE_CHECKED="$(jq -r '.checked' <<<"${identity_route_reuse[$identity_route_key]}")"
            elif cfip_dp_route_family "$fam" "$final_uid" "$scope_json"; then
                route_rc=0
            else
                route_rc=$?
                candidate_route_rc=$route_rc
                route_bad=1
                fam_state=blocked
                proven=false
            fi
            if [[ "$fam" == 4 ]]; then
                route_fp4="$CFIP_DP_ROUTE_FP"; route4="$CFIP_DP_ROUTE_KIND"
            else
                route_fp6="$CFIP_DP_ROUTE_FP"; route6="$CFIP_DP_ROUTE_KIND"
            fi
        else
            if [[ "$fam" == 4 ]]; then route_fp4="${CFIP_DP_ROUTE_FP:-}"; else route_fp6="${CFIP_DP_ROUTE_FP:-}"; fi
            if [[ "$scope_known" != true ]]; then
                # identity/mark states were recomputed above with the selected
                # execution context; walking them again as uid/gid/mark=0 would
                # falsely turn a proven exemption back into interception.
                if [[ "$mode" != identity && "$mode" != mark ]]; then
                    fam_state="$(cfip_dp_walk "$compiled" 0 0 "$fam")"
                fi
            fi
        fi
        if [[ ( "$mode" == identity || "$mode" == mark ) && "$fam_state" != direct ]]; then proven=false; fi
        if [[ "$(cfip_dp_ip_type)" == both && "$fam_state" != direct && "$scope_known" == true ]]; then proven=false; fi
        fam_route="$route4"; [[ "$fam" == 6 ]] && fam_route="$route6"
        json_families+="\"ip$fam\":{\"state\":\"$fam_state\",\"route\":\"$fam_route\"},"
    done
    json_families="{${json_families%,}}"
    if ((route_bad==1)) && [[ "$mode" != unsupported ]]; then
        mode=unsupported; proven=false
        if ((candidate_route_rc==1)); then reason=family_unusable; else reason=route_evidence_uncertain; fi
    fi
    if [[ "$scope_known" != true && "$mode" != unsupported ]]; then
        # No exact destination set: retain mechanism selection for startup,
        # but do not claim all actual candidates were route-proven.
        if [[ "$proven" == true ]]; then proven=false; reason=candidate_scope_pending; fi
    fi
    if [[ "$inventory_unknown" == true ]]; then
        mode=unsupported; proven=false; reason=legacy_inventory_unreadable
    fi

    # Static Mark applicability is deliberately independent of executor
    # availability and of the Identity-vs-Mark winner. Run it after the final
    # authoritative route checks, in a subshell, so its exact-mark queries
    # cannot overwrite the winner's route evidence/fingerprint.
    local mark_analysis
    if [[ "$proven" == true && "$scope_known" == true && ( "$mode" == native || "$mode" == identity ) ]]; then
        # Native/Identity already proved a direct path for the complete checked
        # scope without a socket mark. Running the independent Mark scan here
        # would repeat per-family route queries for the whole pool and probe an
        # optional component this network does not need.
        mark_analysis="$(jq -cn --argjson total "$(jq 'length' <<<"$scope_json" 2>/dev/null || printf 0)" \
            '{applicability:"not_needed",reasonCode:"direct_path_without_socket_mark",value:null,mask:null,candidates:[],checkedCount:0,totalCount:$total,scopeComplete:true}')"
    else
        mark_analysis="$(cfip_dp_mark_analysis_json "$compiled" "$scope_json" "$scope_known" "${fams[*]}" 2>/dev/null)" ||
            mark_analysis='{"applicability":"unknown","reasonCode":"analysis_failed","value":null,"mask":null,"candidates":[],"checkedCount":0,"totalCount":0,"scopeComplete":false}'
    fi
    CFIP_DP_MARK_ANALYSIS_JSON="$mark_analysis"
    # Preserve the final route context after the independent analysis.
    if [[ "$mode" == mark && -n "$CFIP_DP_MARK" ]]; then
        export CFIP_DP_ROUTE_MARK="$CFIP_DP_MARK"
    else
        unset CFIP_DP_ROUTE_MARK
    fi
    CFIP_DP_ROUTE_MARK_EXACT="$route_exact_saved"

    CFIP_DP_MODE="$mode"; CFIP_DP_REASON="$reason"; CFIP_DP_PROVEN="$proven"
    CFIP_DP_UID="$uid"; CFIP_DP_GID="$gid"; CFIP_DP_MARK_DETECTED="$mark_bypass"
    if [[ "$mode" == identity ]]; then
        CFIP_DP_IDENTITY_KIND="$CFIP_DP_ENFORCEMENT_KIND"
        CFIP_DP_IDENTITY_DETAIL="$chosen_role"
    else
        CFIP_DP_IDENTITY_KIND=""; CFIP_DP_IDENTITY_DETAIL=""
    fi
    if [[ "$mode" != mark ]]; then CFIP_DP_MARK=""; CFIP_DP_MASK=""; unset CFIP_DP_ROUTE_MARK; fi
    CFIP_DP_FAMILIES_JSON="$json_families"
    CFIP_DP_FINGERPRINT="$(cfip_dp_fingerprint_for "$json" \
        "v3|mode=$mode|uid=$uid|gid=$gid|mark=${CFIP_DP_MARK:-}|mask=${CFIP_DP_MASK:-}|proven=$proven|ipType=$(cfip_dp_ip_type)|scopeKnown=$scope_known|scope=$scope_json|protocol=${CFIP_MEASUREMENT_PROTOCOL:-tcp443}|ports=${CFIP_MEASUREMENT_PORTS:-443}|route4=$route_fp4|route6=$route_fp6")"
    cfip_dp_publish
    return 0
}

# Per-family route evidence for a run whose firewall inventory cannot be read.
# An unreadable inventory is "unknown", never "direct": proven stays false and
# the probe-level evidence checks remain authoritative.
cfip_dp_route_families_json() {
    local fam route_rc js="" rc=0 scope_json scope_known final_uid
    scope_json="$(cfip_dp_scope_json)" && scope_known=true || scope_known=false
    CFIP_DP_SCOPE_JSON="$scope_json"; CFIP_DP_SCOPE_KNOWN="$scope_known"
    for fam in $(cfip_dp_families); do
        route_rc=0; CFIP_DP_ROUTE_FP=""
        if [[ "$scope_known" == true ]]; then
            final_uid=0; [[ "${CFIP_DP_MODE:-}" == identity ]] && final_uid="${CFIP_DP_UID:-0}"
            cfip_dp_route_family "$fam" "$final_uid" "$scope_json" || route_rc=$?
        elif [[ "$fam" == 4 ]]; then
            cfip_dp_route_state 4 1.1.1.1 || route_rc=$?
        else
            cfip_dp_route_state 6 '2606:4700:4700::1111' || route_rc=$?
        fi
        ((route_rc==0)) || rc=1
        case "$route_rc" in
            0) js+="\"ip$fam\":{\"state\":\"unverified\",\"route\":\"${CFIP_DP_ROUTE_KIND:-direct}\"}," ;;
            1) js+="\"ip$fam\":{\"state\":\"blocked\",\"route\":\"tunnel\"}," ;;
            *) js+="\"ip$fam\":{\"state\":\"blocked\",\"route\":\"${CFIP_DP_ROUTE_KIND:-none}\"}," ;;
        esac
        if [[ "$fam" == 4 ]]; then CFIP_DP_ROUTE_FP4="$CFIP_DP_ROUTE_FP"; else CFIP_DP_ROUTE_FP6="$CFIP_DP_ROUTE_FP"; fi
    done
    CFIP_DP_FAMILIES_JSON="{${js%,}}"
    CFIP_DP_ROUTE_SCOPE_KNOWN="$scope_known"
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
        "unknown|$CFIP_DP_MODE|$CFIP_DP_REASON|$(cfip_dp_ip_type)|${CFIP_DP_SCOPE_JSON:-[]}|${CFIP_DP_ROUTE_FP4:-}|${CFIP_DP_ROUTE_FP6:-}")"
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
            if cfip_dp_identity_eligible g 65534 && cfip_dp_enforcement_ready 0 65534; then
                CFIP_DP_MODE=identity; CFIP_DP_UID=0; CFIP_DP_GID=65534; CFIP_DP_PROVEN=true
                CFIP_DP_IDENTITY_KIND="$CFIP_DP_ENFORCEMENT_KIND"
                CFIP_DP_IDENTITY_DETAIL="$CFIP_DP_CANDIDATE_ROLE"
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
    if [[ "${CFIP_DP_ROUTE_SCOPE_KNOWN:-false}" == false && "$CFIP_DP_PROVEN" == true ]]; then
        CFIP_DP_PROVEN=false; CFIP_DP_REASON=candidate_scope_pending
    fi
    if [[ "$inventory_unknown" == true ]]; then
        CFIP_DP_MODE=unsupported; CFIP_DP_PROVEN=false; CFIP_DP_REASON=legacy_inventory_unreadable
    fi
    CFIP_DP_FINGERPRINT="$(cfip_dp_fingerprint_text "$smoke" \
        "text|$CFIP_DP_MODE|${CFIP_DP_UID}|${CFIP_DP_GID}|$(cfip_dp_ip_type)|${CFIP_DP_SCOPE_JSON:-[]}|${CFIP_DP_ROUTE_FP4:-}|${CFIP_DP_ROUTE_FP6:-}")"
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
        mark) printf mark ;;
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
    if [[ "$CFIP_DP_MODE" == mark ]]; then
        export CFIP_DP_MARK="${CFIP_DP_MARK:-}" CFIP_DP_MASK="${CFIP_DP_MASK:-}"
        export CFIP_DP_ROUTE_MARK="${CFIP_DP_MARK:-}"
    else
        export CFIP_DP_MARK="" CFIP_DP_MASK=""
        unset CFIP_DP_ROUTE_MARK
    fi
}

# Resolve and export the executor contract. Every capture supplies a non-empty
# preliminary/current fingerprint; the authoritative pass refines it with the
# exact candidate scope and later checks compare against that refined value.
cfip_dp_capture() {
    CFIP_DP_CAPTURE_AUTHORITATIVE=0
    [[ "${1:-}" == authoritative ]] && CFIP_DP_CAPTURE_AUTHORITATIVE=1
    cfip_dp_resolve >/dev/null || return 1
    CFIP_MEASUREMENT_PATH_MODE="$CFIP_DP_MODE"
    CFIP_MEASUREMENT_PATH_SCOPE_JSON="${CFIP_DP_SCOPE_JSON:-[]}"
    CFIP_MEASUREMENT_PATH_SCOPE_KNOWN="${CFIP_DP_SCOPE_KNOWN:-false}"
    CFIP_MEASUREMENT_PATH_SCOPE_COMPLETE="${CFIP_DP_SCOPE_COMPLETE:-false}"
    # The startup pass gets a preliminary fingerprint for its early guard;
    # the authoritative pass replaces it with the exact candidate scope.
    CFIP_MEASUREMENT_PATH_FINGERPRINT="${CFIP_DP_FINGERPRINT:-}"
    cfip_dp_export_env
    return 0
}

# Re-verify the path before/after measuring. 0 = unchanged, 1 = unusable or a
# different mechanism, 2 = the same mechanism on a different ruleset.
cfip_dp_check() {
    local mode saved_ips="${CFIP_MEASUREMENT_CANDIDATE_IPS-}" saved_candidates="${CFIP_MEASUREMENT_CANDIDATES-}" saved_file="${CFIP_MEASUREMENT_CANDIDATES_FILE-}"
    if [[ -z "${CFIP_MEASUREMENT_CANDIDATE_IPS:-}" && -z "${CFIP_MEASUREMENT_CANDIDATES:-}" &&
          -z "${CFIP_MEASUREMENT_CANDIDATES_FILE:-}" && -n "${CFIP_MEASUREMENT_PATH_SCOPE_JSON:-}" ]]; then
        CFIP_MEASUREMENT_CANDIDATES=""
        CFIP_MEASUREMENT_CANDIDATES_FILE=""
        CFIP_MEASUREMENT_CANDIDATE_IPS="$CFIP_MEASUREMENT_PATH_SCOPE_JSON"
    fi
    cfip_dp_resolve >/dev/null || {
        CFIP_MEASUREMENT_CANDIDATE_IPS="$saved_ips"; CFIP_MEASUREMENT_CANDIDATES="$saved_candidates";
        CFIP_MEASUREMENT_CANDIDATES_FILE="$saved_file"; return 1;
    }
    CFIP_MEASUREMENT_CANDIDATE_IPS="$saved_ips"
    CFIP_MEASUREMENT_CANDIDATES="$saved_candidates"
    CFIP_MEASUREMENT_CANDIDATES_FILE="$saved_file"
    mode="$(cfip_dp_legacy_mode)"
    [[ "$mode" != blocked && "$mode" == "${CFIP_PROBE_GUARD:-}" ]] || return 1
    # A missing/empty baseline or current fingerprint is unknown, never a
    # match. Callers must capture an authoritative scope before this check.
    [[ -n "${CFIP_MEASUREMENT_PATH_FINGERPRINT:-}" && -n "${CFIP_DP_FINGERPRINT:-}" ]] || return 1
    if [[ "$CFIP_DP_FINGERPRINT" != "$CFIP_MEASUREMENT_PATH_FINGERPRINT" ]]; then
        if declare -F cfip_log >/dev/null 2>&1; then
            cfip_log "measurement path fingerprint changed: baseline=$CFIP_MEASUREMENT_PATH_FINGERPRINT current=$CFIP_DP_FINGERPRINT baselineScope=$(jq 'length' <<<"${CFIP_MEASUREMENT_PATH_SCOPE_JSON:-[]}" 2>/dev/null || printf 0) currentScope=$(jq 'length' <<<"${CFIP_DP_SCOPE_JSON:-[]}" 2>/dev/null || printf 0)"
        fi
        return 2
    fi
    # The unscoped startup pass may legitimately be native/pending. Once the
    # authoritative candidate scope exists, every later check must be proven
    # and may not silently fall back to a preliminary unknown scope.
    if [[ "${CFIP_MEASUREMENT_PATH_SCOPE_KNOWN:-false}" == true || "${CFIP_DP_SCOPE_KNOWN:-false}" == true ]]; then
        [[ "${CFIP_MEASUREMENT_PATH_SCOPE_KNOWN:-false}" == true && "${CFIP_DP_SCOPE_KNOWN:-false}" == true ]] || return 1
        [[ "${CFIP_DP_PROVEN:-false}" == true ]] || return 1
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
        jq -c '{mode,reason,proven,detectedMechanism,identity,socketMark,markAnalysis,families,checkedAt,fingerprint,ipType,bypassEnabled}' "$file"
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
