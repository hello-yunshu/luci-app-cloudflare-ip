#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export CFIP_STATUS_DIR="$TMP/status" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_SOURCE_RUNTIME_DIR="$TMP/runtime/sources" CFIP_SOURCE_CACHE_DIR="$TMP/cache"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "${CFIP_TEST_SOURCE:-$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/source.sh}"
CFIP_SOURCE_CURL_MAX_FILESIZE_SUPPORTED=false
printf '104.18.1.1\n104.18.1.2\n' >"$TMP/remote"
curl(){ cat "$TMP/remote"; }
cfip_source_fetch_remote trust https://one.example/list ip-text ipv4 community "$TMP/result"
cp -R "$CFIP_SOURCE_CACHE_DIR/trust" "$TMP/pristine"
# Pool preparation may reuse fresh bytes, while a forced refresh must fetch.
(
  curl(){ echo request >>"$TMP/requests"; return 22; }
  read_pool(){ cfip_source_fetch_remote trust https://one.example/list ip-text ipv4 community "$TMP/result"; }
  meta="$CFIP_SOURCE_RUNTIME_DIR/trust/metadata.json"
  bundle="$CFIP_SOURCE_CACHE_DIR/trust/last-good.json"
  CFIP_SOURCE_PREFER_CACHE=1 read_pool
  test ! -e "$TMP/requests"
  jsonq -e '.fromCache and (.stale|not) and (.lastSuccessAt>0)' "$meta" >/dev/null
  CFIP_SOURCE_PREFER_CACHE=0 read_pool
  test "$(wc -l <"$TMP/requests")" -eq 1
  jsonq -e '.fromCache and .stale and .lastError=="fetch_failed"' "$meta" >/dev/null
  jsonq '.lastSuccessAt=now-21601' "$bundle" >"$TMP/aged"
  cp "$TMP/aged" "$bundle"
  CFIP_SOURCE_PREFER_CACHE=1 read_pool
  test "$(wc -l <"$TMP/requests")" -eq 2
  jsonq -e '.fromCache and .stale and .lastSuccessAt < now-21600' "$meta" >/dev/null
  CFIP_SOURCE_REFRESH_DEADLINE=1 read_pool
  jsonq -e '.fromCache and .lastError=="source_refresh_deadline"' "$meta" >/dev/null
  echo 'PASS fresh reuse, forced refresh, six-hour expiry and timeout fallback'
)
curl(){ return 22; }
for scenario in valid pair bare legacy hash url parser family class id expired future oversized malformed bundle-shadow; do
 rm -rf "$CFIP_SOURCE_CACHE_DIR/trust"
 cp -R "$TMP/pristine" "$CFIP_SOURCE_CACHE_DIR/trust"
 dir="$CFIP_SOURCE_CACHE_DIR/trust"; meta="$dir/last-good.json"
 case "$scenario" in
  pair) jsonq -rj '.content' "$meta" >"$dir/last-good.txt"; jsonq 'del(.content)' "$meta" >"$dir/metadata.json"; rm "$meta" ;;
  bare) jsonq -rj '.content' "$meta" >"$dir/last-good.txt"; rm "$meta" ;;
  legacy) jsonq ' .schemaVersion=1' "$meta" >"$meta.next"; mv "$meta.next" "$meta" ;;
  hash) jsonq '.content="104.18.9.1\n104.18.9.2\n"' "$meta" >"$meta.next"; mv "$meta.next" "$meta" ;;
  url) jsonq '.url="https://other.example/list"' "$meta" >"$meta.next"; mv "$meta.next" "$meta" ;;
  parser) jsonq '.parser="cidr"' "$meta" >"$meta.next"; mv "$meta.next" "$meta" ;;
  family) jsonq '.family="ipv6"' "$meta" >"$meta.next"; mv "$meta.next" "$meta" ;;
  class) jsonq '.sourceClass="official"' "$meta" >"$meta.next"; mv "$meta.next" "$meta" ;;
  id) jsonq '.id="other"' "$meta" >"$meta.next"; mv "$meta.next" "$meta" ;;
  expired) jsonq '.lastSuccessAt=(now-604801)' "$meta" >"$meta.next"; mv "$meta.next" "$meta" ;;
  future) jsonq '.lastSuccessAt=(now+3600)' "$meta" >"$meta.next"; mv "$meta.next" "$meta" ;;
  oversized) head -c 524289 /dev/zero >"$TMP/oversized"; jsonq --rawfile content "$TMP/oversized" '.content=$content' "$meta" >"$meta.next"; mv "$meta.next" "$meta" ;;
  bundle-shadow) jsonq -rj '.content' "$meta" >"$dir/last-good.txt"; jsonq 'del(.content)' "$meta" >"$dir/metadata.json"; printf 'broken' >"$meta" ;;
  malformed) printf 'broken' >"$meta" ;;
 esac
 rc=0; cfip_source_fetch_remote trust https://one.example/list ip-text ipv4 community "$TMP/result" || rc=$?
 if [[ "$scenario" == valid || "$scenario" == pair ]]; then
  test "$rc" = 0; test "$(jsonq length "$TMP/result")" = 2
 else
  test "$rc" != 0 || { echo "FAIL untrusted cache accepted: $scenario"; exit 1; }
  test "$(jsonq length "$TMP/result")" = 0
  jsonq -e '.success==false and .fromCache==false and .cacheError=="cache_unqualified"' "$CFIP_SOURCE_RUNTIME_DIR/trust/metadata.json" >/dev/null
 fi
 echo "PASS source cache $scenario"
done
# A successful byte-identical refresh must renew age and recover modified disk bytes.
curl(){ cat "$TMP/remote"; }
cfip_source_fetch_remote trust https://one.example/list ip-text ipv4 community "$TMP/result"
meta="$CFIP_SOURCE_CACHE_DIR/trust/last-good.json"
jsonq '.lastSuccessAt=1' "$meta" >"$meta.next"; mv "$meta.next" "$meta"
jsonq '.content="104.18.9.1\n104.18.9.2\n"' "$meta" >"$meta.next"; mv "$meta.next" "$meta"
cfip_source_fetch_remote trust https://one.example/list ip-text ipv4 community "$TMP/result"
jsonq -rj '.content' "$meta" >"$TMP/observed"
cmp "$TMP/remote" "$TMP/observed"
jsonq -e '.lastSuccessAt > now-60' "$meta" >/dev/null
echo 'PASS source cache same-bytes refresh renews age and repairs changed bytes'

# A seven-hour-old list is fresh for a twice-daily feed only.
(
  id=dustinwin-bestcf-ctcc
  curl(){ cat "$TMP/remote"; }
  read_carrier(){ cfip_source_fetch_remote "$id" https://one.example/list ip-text ipv4 carrier "$TMP/carrier"; }
  read_carrier
  bundle="$CFIP_SOURCE_CACHE_DIR/$id/last-good.json"
  meta="$CFIP_SOURCE_RUNTIME_DIR/$id/metadata.json"
  jsonq '.lastSuccessAt=now-25200' "$bundle" >"$TMP/aged"
  cp "$TMP/aged" "$bundle"
  curl(){ echo download >>"$TMP/carrier-requests"; return 22; }
  CFIP_SOURCE_PREFER_CACHE=1 read_carrier
  jsonq -e '.fromCache and (.stale|not) and .refreshDueAt==(.lastSuccessAt+43200)' "$meta" >/dev/null
  test ! -e "$TMP/carrier-requests"
  test "$(cfip_source_interval custom-123)" = 21600
  test "$(cfip_source_interval ipdb-bestcf-v4)" = 21600
  echo 'PASS per-source refresh intervals'
)

# A maintenance pass must contact only the source whose own timer expired.
(
  CFIP_REFRESH_DUE_ONLY=1 CFIP_SOURCE_PREFER_CACHE=1
  CFIP_SOURCE_RUNTIME_DIR="$TMP/timers"
  CFIP_SOURCE_CACHE_DIR="$TMP/timer-cache"
  CFIP_BUILTIN_SOURCES="ipdb-bestcf-v4 dustinwin-bestcf-ctcc"
  CFIP_IP_TYPE=ipv4
  uci(){ return 1; }
  curl(){ echo "$*" >>"$TMP/requests-by-source"; cat "$TMP/remote"; }
  cfip_collect_enabled_sources "$TMP/aggregate" "$TMP/status-list"
  jsonq -e 'length==2 and all(.[];.success)' "$TMP/status-list" >/dev/null
  test "$(wc -l <"$TMP/requests-by-source")" -eq 2
  for id in $CFIP_BUILTIN_SOURCES; do
    bundle="$CFIP_SOURCE_CACHE_DIR/$id/last-good.json"
    meta="$CFIP_SOURCE_RUNTIME_DIR/$id/metadata.json"
    jsonq '.lastSuccessAt=now-25200' "$bundle" >"$TMP/aged"; cp "$TMP/aged" "$bundle"
    jsonq '.refreshDueAt-=25200' "$meta" >"$TMP/aged"; cp "$TMP/aged" "$meta"
  done
  cfip_collect_enabled_sources "$TMP/aggregate" "$TMP/status-list"
  test "$(wc -l <"$TMP/requests-by-source")" -eq 3
  tail -1 "$TMP/requests-by-source" | grep -q bestcfv4
  jsonq -e 'length==2 and all(.[];.refreshDueAt>now)' "$TMP/status-list" >/dev/null
  echo 'PASS maintenance refreshes only the due source'
)
