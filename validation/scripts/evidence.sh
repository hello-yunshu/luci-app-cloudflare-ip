#!/bin/bash
# Collect raw evidence from the OpenWrt guest.
E=/tmp/evidence
mkdir -p "$E"
chmod +x /tmp/probe.sh /tmp/dp-resolve.sh 2>/dev/null
export CFIP_LIB_DIR=/usr/libexec/cf-ip CFIP_RUNTIME_DIR=/tmp/cf_ip_ev CFIP_STATUS_DIR=/tmp/cf_ip_ev
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR"
source /usr/bin/cf-ip-auto
set +e

cnt() {
  nft -j list table inet cfi_proxy 2>/dev/null | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: raise SystemExit(0)
out=[]
for item in d.get("nftables",[]):
    rule=item.get("rule") or {}
    exprs=rule.get("expr") or []
    if not any("counter" in (e or {}) for e in exprs):
        continue
    packets=sum(((e or {}).get("counter") or {}).get("packets",0) for e in exprs if "counter" in (e or {}))
    out.append("%s=%s" % (rule.get("comment") or "rule", packets))
print(" ".join(out))'
}
install_rules() {
  nft delete table inet cfi_proxy 2>/dev/null
  nft -f - <<EOF
table inet cfi_proxy {
  chain output {
    type nat hook output priority -150; policy accept;
    meta mark 0x1 counter return comment "mark-0x1"
    meta skgid 65534 counter return comment "skgid-65534"
    ip daddr 1.1.1.100 tcp dport 443 counter redirect to :7892 comment "redirect-7892"
  }
}
EOF
}
rules() { nft -a list table inet cfi_proxy 2>/dev/null; }

{
  echo "## guest"
  uname -a
  cat /etc/openwrt_release | grep -E 'DISTRIB_(DESCRIPTION|RELEASE)'
  echo "nft: $(nft --version)"
  echo "python3: $(python3 --version)"
  echo "bash: $BASH_VERSION"
  echo "## addresses"
  ip -4 addr show br-lan
  ip route
  ip rule
  echo "## route to candidate"
  ip route get 1.1.1.100
  echo "## package"
  opkg list-installed | grep -E 'cloudflare|luci-base|tcpdump|bash|curl'
  echo "## mihomo"
  /tmp/mihomo/mihomo -v 2>/dev/null | head -2
  echo "pid=$(pidof mihomo) uid=$(awk '/^Uid:/{print $2}' /proc/$(pidof mihomo)/status)"
  echo "## cfst"
  /usr/bin/cfst/cfst -v 2>/dev/null | head -2
} >"$E/01-env.txt" 2>&1

# Identity ruleset with per-mechanism counters.
install_rules
rules >"$E/02-ruleset-identity.txt" 2>&1
cnt >"$E/03-counters-baseline.txt" 2>&1

# Resolver scenarios against the live kernel ruleset.
export CFIP_MEASUREMENT_CANDIDATE_IPS=1.1.1.100
cfip_dp_capture >"$E/04-resolve-identity.txt" 2>&1
echo "mode=$CFIP_DP_MODE reason=$CFIP_DP_REASON proven=$CFIP_DP_PROVEN uid=$CFIP_DP_UID gid=$CFIP_DP_GID mark=$CFIP_DP_MARK_DETECTED" >>"$E/04-resolve-identity.txt"
cfip_dp_capture authoritative >/dev/null 2>&1
nft add rule inet cfi_proxy output udp dport 9999 counter accept
cfip_dp_check; echo "check_after_reload=$?" >>"$E/04-resolve-identity.txt"
nft delete rule inet cfi_proxy output handle "$(nft -a list chain inet cfi_proxy output | awk '/udp dport 9999/{print $NF}')"
cfip_dp_check; echo "check_after_restore=$?" >>"$E/04-resolve-identity.txt"

nft delete rule inet cfi_proxy output handle "$(nft -a list chain inet cfi_proxy output | awk '/skgid 65534/{print $NF}')"
cfip_dp_capture >>"$E/05-resolve-mark-only.txt" 2>&1
echo "mode=$CFIP_DP_MODE reason=$CFIP_DP_REASON proven=$CFIP_DP_PROVEN" >>"$E/05-resolve-mark-only.txt"
nft delete rule inet cfi_proxy output handle "$(nft -a list chain inet cfi_proxy output | awk '/mark 0x00000001/{print $NF}')"
cfip_dp_capture >>"$E/06-resolve-no-exemption.txt" 2>&1
echo "mode=$CFIP_DP_MODE reason=$CFIP_DP_REASON proven=$CFIP_DP_PROVEN" >>"$E/06-resolve-no-exemption.txt"

nft delete table inet cfi_proxy 2>/dev/null
cfip_dp_capture >>"$E/07-resolve-native.txt" 2>&1
echo "mode=$CFIP_DP_MODE reason=$CFIP_DP_REASON proven=$CFIP_DP_PROVEN" >>"$E/07-resolve-native.txt"

# Restore the identity ruleset for traffic tests.
install_rules

# Production HTTPS probe, direct identity vs proxied.
: > /tmp/mihomo/mihomo.log
{
  echo "## direct (probe-exec 0:65534)"
  /usr/libexec/cf-ip/probe-exec sh -c 'id -u; id -g'
  /tmp/probe.sh direct
  echo "counters: $(cnt)"
  echo "mihomo TCP lines: $(grep -c '\[TCP\]' /tmp/mihomo/mihomo.log)"
  echo
  echo "## proxied (no identity)"
  /tmp/probe.sh proxied
  echo "counters: $(cnt)"
  echo "mihomo TCP lines: $(grep -c '\[TCP\]' /tmp/mihomo/mihomo.log)"
  echo "mihomo log excerpt:"; grep '\[TCP\]' /tmp/mihomo/mihomo.log | tail -2
} >"$E/08-probe-direct-vs-proxied.txt" 2>&1

# Real CFST through the same paths, with tcpdump.
: > /tmp/mihomo/mihomo.log
{
  echo "## CFST direct (probe-exec 0:65534)"
  tcpdump -i any -n -c 12 'tcp port 7892 or (host 1.1.1.100 and tcp port 443)' >"$E/09-tcpdump-direct.txt" 2>&1 &
  td=$!
  sleep 1
  CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID=65534 /usr/libexec/cf-ip/probe-exec /usr/bin/cfst/cfst -ip 1.1.1.100 -n 1 -t 2 -tp 443 -dd -p 1 -o /tmp/cfst-direct.csv 2>&1 | tail -8
  sleep 2; kill $td 2>/dev/null
  echo "counters: $(cnt)"
  echo "mihomo TCP lines: $(grep -c '\[TCP\]' /tmp/mihomo/mihomo.log)"
  echo
  echo "## CFST proxied (root)"
  : > /tmp/mihomo/mihomo.log
  tcpdump -i any -n -c 12 'tcp port 7892 or (host 1.1.1.100 and tcp port 443)' >"$E/10-tcpdump-proxied.txt" 2>&1 &
  td=$!
  sleep 1
  /usr/bin/cfst/cfst -ip 1.1.1.100 -n 1 -t 2 -tp 443 -dd -p 1 -o /tmp/cfst-proxied.csv 2>&1 | tail -8
  sleep 2; kill $td 2>/dev/null
  echo "counters: $(cnt)"
  echo "mihomo TCP lines: $(grep -c '\[TCP\]' /tmp/mihomo/mihomo.log)"
  echo "mihomo log excerpt:"; grep '\[TCP\]' /tmp/mihomo/mihomo.log | tail -2
} >"$E/08b-cfst.txt" 2>&1

# Abnormal termination: ruleset before/after, no orphans, rerun.
{
  echo "## measurement killed with SIGKILL"
  h0=$(nft -j list ruleset | python3 -c 'import hashlib,json,sys
def clean(v):
    if isinstance(v,dict):
        out={}
        for k,x in v.items():
            if k=="handle":
                continue
            if k=="counter" and isinstance(x,dict):
                out[k]={}
            else:
                out[k]=clean(x)
        return out
    if isinstance(v,list):
        return [clean(x) for x in v]
    return v
data=clean(json.load(sys.stdin))
print(hashlib.sha256(json.dumps(data,sort_keys=True,separators=(",",":")).encode()).hexdigest())' | awk '{print $1}')
  CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID=65534 /usr/libexec/cf-ip/probe-exec sh -c 'echo $$ >/tmp/measure.pid; exec sleep 120' &
  sleep 1
  pid=$(cat /tmp/measure.pid)
  echo "pid=$pid"
  awk '/^(Uid|Gid):/' /proc/$pid/status
  kill -9 "$pid"; sleep 1
  echo "alive=$(kill -0 $pid 2>/dev/null && echo yes || echo no)"
  h1=$(nft -j list ruleset | python3 -c 'import hashlib,json,sys
def clean(v):
    if isinstance(v,dict):
        out={}
        for k,x in v.items():
            if k=="handle":
                continue
            if k=="counter" and isinstance(x,dict):
                out[k]={}
            else:
                out[k]=clean(x)
        return out
    if isinstance(v,list):
        return [clean(x) for x in v]
    return v
data=clean(json.load(sys.stdin))
print(hashlib.sha256(json.dumps(data,sort_keys=True,separators=(",",":")).encode()).hexdigest())' | awk '{print $1}')
  echo "ruleset_before=$h0"
  echo "ruleset_after =$h1"
  echo "unchanged=$([ "$h0" = "$h1" ] && echo yes || echo no)"
  echo "leftover=$(ps | grep -cE '[s]leep 120|[c]fst|[c]url --resolve')"
  echo "## rerun after kill"
  /tmp/probe.sh direct
} >"$E/11-cleanup.txt" 2>&1

# Full pipeline run.
/usr/bin/cf-ip-auto --run >"$E/12-run.txt" 2>&1
echo "run_rc=$?" >>"$E/12-run.txt"
/usr/bin/cf-ip-auto --status >"$E/13-status.json" 2>&1
cp /etc/cf_ip/status.json "$E/14-status-file.json" 2>/dev/null
cp /tmp/cf_ip/measurement-path.json "$E/15-measurement-path.json" 2>/dev/null
cp /tmp/cf_ip/cf-ip-auto.log "$E/16-run-log.txt" 2>/dev/null
echo "== evidence files =="; ls -la "$E"
