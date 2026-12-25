#!/usr/bin/env bash
# A firewall inventory command must never stall --path-check / direct-path
# resolution. On hosts where nft or iptables blocks in kernel netlink probes,
# the bounded helper returns quickly and resolution falls back to "unknown".
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
for tool in nft iptables-save ip6tables-save iptables-legacy-save ip6tables-legacy-save; do
    cat >"$tmp/bin/$tool" <<'STUB'
#!/bin/sh
sleep 30
exit 0
STUB
    chmod +x "$tmp/bin/$tool"
done
export PATH="$tmp/bin:$PATH"
export CFIP_DP_INVENTORY_TIMEOUT_S=1 CFIP_INVENTORY_TIMEOUT_S=1 CFIP_TIMEOUT_GRACE_SECONDS=0 CFIP_DP_DISABLE_LEGACY_BACKEND_PROBE=1
start=$(date +%s)
rc=0
bash -c '
  set -euo pipefail
  source "$1/common.sh"
  source "$1/direct-path.sh"
  source "$1/observe.sh"
  rc=0
  cfip_dp_snapshot || rc=$?
  [ "$rc" -eq 3 ]
  rc=0
  cfip_dp_legacy_state "" false || rc=$?
  [ "$rc" -eq 2 ]
  rc=0
  CFIP_DP_MODE= CFIP_DP_REASON= CFIP_DP_PROVEN=false
  cfip_dp_resolve_text false >/dev/null
  [ "$CFIP_DP_PROVEN" = false ]
  rc=0
  cfip_measurement_path_rule_suspected || rc=$?
  [ "$rc" -eq 2 ]
' fixture "$LIB"
end=$(date +%s)
elapsed=$((end-start))
((elapsed < 12)) || { echo "inventory timeout took ${elapsed}s" >&2; exit 1; }
echo "PASS firewall inventory probes are time-bounded (${elapsed}s)"
