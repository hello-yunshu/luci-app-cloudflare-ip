#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Self-contained regression/parity checks for the runtime ucode migration of the
# source engine. No jsonq dependency: assertions are parsed with python3.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/source.sh"

py() { python3 -c "$1" "$2"; }

# 1) Deterministic source policy ordering (matches source-policy contract).
balanced="$(CFIP_SOURCE_POLICY_EFFECTIVE=balanced cfip_source_policy_order 'cloudflare-official-v4 lancelotrar-best-cf-ipv4 dustinwin-bestcf-cmcc svips-best-ips')"
test "$balanced" = "cloudflare-official-v4 lancelotrar-best-cf-ipv4 dustinwin-bestcf-cmcc svips-best-ips"
heavy="$(CFIP_SOURCE_POLICY_EFFECTIVE=community-heavy cfip_source_policy_order 'cloudflare-official-v4 lancelotrar-best-cf-ipv4 dustinwin-bestcf-cmcc svips-best-ips')"
test "$heavy" = "lancelotrar-best-cf-ipv4 cloudflare-official-v4 dustinwin-bestcf-cmcc svips-best-ips"

# 2) Parsed record bundle shape and counts.
printf '104.16.1.1\n104.16.1.2:8443#HK\nshopify.com:443#domain\nbad\n' >"$TMP/in.txt"
CFIP_IP_TYPE=ipv4 cfip_parse_source_file "$TMP/in.txt" ip-text fixture community auto false "$TMP/parsed.json"
python3 - "$TMP/parsed.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["parsedCount"] == 2, d
assert d["rejectedCount"] == 2, d
vals = [r["value"] for r in d["records"]]
assert "104.16.1.1" in vals and "104.16.1.2" in vals
assert "shopify.com" not in vals
for r in d["records"]:
    assert set(r) == {"kind","value","family","sourceId","sourceClass","stale"}
PY

# 3) History pool: wins count, lastSeen, family by colon, desc sort.
now=$(date +%s)
printf '{"result":"success","time":%s,"bestIps":["104.16.1.1","2606:4700::1"]}\n' "$now" >"$TMP/h.ndjson"
printf '{"result":"success","time":%s,"bestIps":["104.16.1.1"]}\n' "$((now-300))" >>"$TMP/h.ndjson"
CFIP_RUN_HISTORY="$TMP/h.ndjson" cfip_history_pool_json "$TMP/pool.json"
python3 - "$TMP/pool.json" <<'PY'
import json, sys
p = json.load(open(sys.argv[1]))
by = {x["ip"]: x for x in p}
assert by["104.16.1.1"]["wins"] == 2, by
assert by["2606:4700::1"]["family"] == "ipv6"
assert by["104.16.1.1"]["family"] == "ipv4"
PY

# 4) TSV emission keeps one record per line (trailing newline).
printf '[{"ip":"104.16.1.1","family":"ipv4"},{"ip":"2606:4700::1","family":"ipv6"}]' >"$TMP/p.json"
"$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cfip-auto-v2" >/dev/null 2>&1 || true
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
ucode "$LIB/cfip-runtime-cli.uc" tsv "$TMP/p.json" >"$TMP/p.tsv"
test "$(wc -l <"$TMP/p.tsv")" -eq 2

echo 'runtime source regression tests passed'
