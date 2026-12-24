#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Every menu entry must point at a packaged view, keep its relative order, and
# the retired proxy routes must stay gone.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MENU="$ROOT/package/luci-app-cloudflare-ip/root/usr/share/luci/menu.d/luci-app-cloudflare-ip.json"
VIEWS="$ROOT/package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip"
jsonq empty "$MENU"
for plugin in passwall passwall2 homeproxy openclash; do
  if jsonq -e --arg key "admin/services/cf_ip/$plugin" 'has($key)' "$MENU" >/dev/null; then
    echo "retired proxy route admin/services/cf_ip/$plugin is still published" >&2
    exit 1
  fi
done
missing=0
while IFS=$'\t' read -r key path; do
  [[ -n "$path" ]] || continue
  if [[ ! -f "$VIEWS/${path##*/}.js" ]]; then
    echo "menu entry $key points at missing view $path" >&2
    missing=1
  fi
done < <(jsonq -r 'to_entries[] | select(.value.action.type=="view") | [.key, (.value.action.path // "")] | @tsv' "$MENU")
[[ "$missing" == 0 ]]
order="$(jsonq -r 'to_entries | map(select(.key != "admin/services/cf_ip") | [.value.order, (.key|split("/")|last)] | @tsv) | .[]' "$MENU" | sort -n | awk '{print $2}' | paste -sd, -)"
[[ "$order" == "overview,settings,hosts,sources,intelligence,advanced,logs" ]]
echo 'LuCI routing contract keeps the surviving pages, their order and their packaged views'
