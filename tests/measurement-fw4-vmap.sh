#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail
source "$(dirname "$0")/../package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/direct-path.sh"
check_map() {
    local rules compiled actual
    rules=$(jsonq -cn --arg state "$1" --arg key "$2" '{
      nftables:[
        {chain:{family:"inet",table:"fw4",name:"output",hook:"output",prio:0,policy:"accept",type:"filter"}},
        {rule:{family:"inet",table:"fw4",chain:"output",expr:[
          {vmap:{key:{ct:{key:$key}},data:{set:[
            [$state,{drop:null}],["established",{accept:null}],["related",{accept:null}]
          ]}}}
        ]}}
      ]}')
    compiled=$(cfip_dp_compile "$rules")
    actual=$(cfip_dp_walk "$compiled" 0 65534 4)
    [[ "$actual" == "$3" ]] || { echo "$1 $2 expected $3 got $actual"; exit 1; }
}
check_map invalid state direct
check_map new state blocked
check_map invalid status blocked

check_output() {
    local expected="$1" rules compiled actual
    rules=$(jsonq -cn --argjson expressions "$2" --arg policy "$3" --arg family "${4:-inet}" '
      {nftables:([{chain:{family:$family,table:"fw4",name:"output",hook:"output",prio:0,policy:$policy}},
                  {chain:{family:$family,table:"fw4",name:"child"}}] +
        [$expressions[] | {rule:{family:$family,table:"fw4",chain:"output",expr:.}}] +
        [{rule:{family:$family,table:"fw4",chain:"child",expr:[{accept:null}]}}])}')
    compiled=$(cfip_dp_compile "$rules" '["104.18.35.206"]' true)
    actual=$(cfip_dp_walk "$compiled" 0 65534 4)
    [[ "$actual" == "$expected" ]] || { echo "$2 ($3) expected $expected got $actual"; return 1; }
}
check_output direct '[[{"vmap":{"key":{"ct":{"key":"state"}},"data":{"set":[["invalid",{"drop":null}]]}}}]]' accept
check_output blocked '[[{"match":{"left":{"payload":{"protocol":"ip","field":"daddr"}},"op":"==","right":"@deny"}},{"drop":null}]]' accept
check_output blocked '[[{"match":{"left":{"payload":{"protocol":"ip","field":"daddr"}},"op":"==","right":{"set":["192.0.2.1",{"range":["104.18.35.1","104.18.35.255"]}]}}},{"drop":null}]]' accept
check_output blocked '[]' drop
check_output direct '[]' drop ip6
check_output direct '[[{"jump":{"target":"child"}}],[{"drop":null}]]' accept
check_output direct '[[{"accept":null}]]' drop
