#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fixture_lib="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
export CFIP_LIB_DIR="$fixture_lib" CFIP_RUNTIME_DIR="$tmp" CFIP_STATUS_DIR="$tmp"
source "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
trap 'rm -rf "$tmp"' EXIT
ip(){
 case "$2 $3" in
 "-o addr") echo "6: wan inet6 240e::1/64 scope global" ;;
 "route get")
    if [[ "$1" == -6 && "${source_only:-}" == 1 && "${6:-}" != 240e::1 ]]; then return 1; fi
    if [[ "$1" == -6 ]]; then echo "dev ${device6:-eth1}"; else echo "dev eth0"; fi ;;
 "route show") echo "${fixture_routes:-}" ;;
 "rule show") echo "${fixture_policy:-0: from all lookup local}" ;;
 esac
}
iptables-save(){ echo "${legacy_rules:-}"; }
ip6tables-save(){ echo "${legacy_rules6:-}"; }
uci(){ echo "${configured:-0}"; }
nft(){
 [[ "${unreadable:-0}" == 0 ]] || return 1
 cat <<NFT
table inet fw4 {
 chain mangle_output {
  type route hook output priority mangle; policy accept;
  ${fixture_hook:-}
 }
 chain openclash_mangle_output {
  ${rule:-}
 }
 chain openclash_mangle_output_v6 {
  ${v6:-}
 }
}
${extra:-}
NFT
}
cat >"$tmp/launch" <<'SH'
#!/bin/sh
case "$CFIP_PROBE_GUARD" in openclash|exempt) echo 65534;; esac
SH
chmod +x "$tmp/launch"
CFIP_PROBE_EXEC="$tmp/launch"
expect(){ local got; got=$(cfip_probe_guard_mode); [[ "$got" == "$1" ]] || { echo "expected $1, got $got"; exit 1; }; }
expect standard
unreadable=1 expect blocked
source_only=1 CFIP_IP_TYPE=both expect standard
device6=tun0 expect standard
CFIP_IP_TYPE=both device6=tun0 expect blocked
CFIP_IP_TYPE=ipv6 legacy_rules6='-A OUTPUT -j REDIRECT' expect blocked
fixture_policy='100: from all lookup 2022' expect blocked
extra='table ip6 external {
 chain output {
  type route hook output priority mangle; policy accept;
  jump unknown_proxy
 }
 chain unknown_proxy {
  meta mark set 123
 }
}'
CFIP_IP_TYPE=ipv6 expect blocked
CFIP_BYPASS_PROXY=0 expect off
extra="${extra/meta mark set 123/meta skgid 65534 return
  meta mark set 123}"
CFIP_IP_TYPE=both expect exempt
extra=''
configured=1
expect blocked
fixture_hook=$'meta nfproto ipv4 jump openclash_mangle_output\nmeta nfproto ipv6 jump openclash_mangle_output_v6'
rule='meta skgid 65534 counter packets 1 bytes 60 return'
v6="$rule"
CFIP_IP_TYPE=both
fixture_policy='1888: from all fwmark 0x162 lookup 354'
expect openclash
v6='meta skgid != 65534 return'
expect blocked
v6="$rule"
rule=$'meta mark set 0x162\nmeta skgid 65534 return'
expect blocked
rule="$v6"
fixture_routes='default dev tun0 scope link'
expect blocked
fixture_routes=''
CFIP_PROBE_EXEC=/bin/false
expect blocked
CFIP_PROBE_GUARD=openclash
CFIP_TXN_RESULT_FILE="$tmp/txn.json"
fail_run(){ return 1; }
if cfip_check_probe_guard; then exit 1; fi
jq -e '.snapshotSaved==false and .hostsApplyState=="not_attempted"' "$CFIP_TXN_RESULT_FILE" >/dev/null
CFIP_PROBE_GUARD=standard http_proxy=bad HTTPS_PROXY=bad ALL_PROXY=bad "$fixture_lib/probe-exec" sh -c 'test -z "${http_proxy-}${HTTPS_PROXY-}${ALL_PROXY-}"'
echo 'PASS measurement guard, socket-group rule order, both address families, failure and environment isolation'
