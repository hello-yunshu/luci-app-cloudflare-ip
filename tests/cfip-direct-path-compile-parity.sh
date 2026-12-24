#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Self-contained regression/parity guard for the ucode direct-path nftables
# ruleset compiler (cfip-runtime-dp-compile.uc), reachable through the
# dp-compile runtime CLI. The emitted flat TSV is parsed with python3; this
# test must not invoke jsonq and must not reference an absolute user path.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
BIN="$(cfip_ucode_resolve)"
CLI="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/cfip-runtime-cli.uc"
FIX="$ROOT/tests/fixtures/measurement-direct-path"

for jf in "$FIX"/*.json; do
    [ -e "$jf" ] || continue
    for scope in '["1.1.1.1"]' '["2606:4700::1111"]'; do
        out="$("$BIN" "$CLI" dp-compile "$scope" true tcp 443 <"$jf" 2>/dev/null || true)"
        python3 - "$jf" "$out" <<'PY'
import json, sys, pathlib
jf, tsv = sys.argv[1], sys.argv[2]
lines = [l for l in tsv.splitlines() if l.strip()]
prog = json.loads(pathlib.Path(jf).read_text())
objs = [o for o in prog.get("nftables", []) if isinstance(o, dict)]
chains = sum(1 for o in objs if "chain" in o)
rules = sum(1 for o in objs if "rule" in o)
cs = [l for l in lines if l.startswith("C\t")]
rs = [l for l in lines if l.startswith("R\t")]
assert len(cs) == chains, (jf, "chains", len(cs), chains)
assert len(rs) == rules, (jf, "rules", len(rs), rules)
for c in cs:
    parts = c.split("\t")
    assert len(parts) == 7, (jf, parts)
for r in rs:
    parts = r.split("\t")
    assert len(parts) == 9, (jf, parts)
    assert parts[7] != "", (jf, "verdict", parts)
PY
    done
done

echo "cfip-direct-path compile parity guard passed"
