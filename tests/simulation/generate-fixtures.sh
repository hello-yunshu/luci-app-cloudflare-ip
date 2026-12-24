#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Regenerate the structured fixtures with real nftables.
#
# Every fixture is loaded inside a throwaway user+network namespace and dumped
# with `nft -j list ruleset`, so the resolver is exercised against the exact
# JSON the kernel hands back. The dump is normalised for reproducibility only:
# rule handles are removed and counter values are zeroed. Table/chain/hook/
# priority/expression structure is untouched.
#
#   ./generate-fixtures.sh           write fixtures/*.json
#   ./generate-fixtures.sh --check   compare, exit 1 on drift
#
# Handles/counters are runtime values, so they are not part of the fixture
# contract; tests/simulation/layer-a-fixtures.sh asserts everything else.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
src="$here/fixtures/sources"
out="$here/fixtures"
mode="${1:-write}"
export PATH="/usr/sbin:/sbin:$PATH"

command -v nft >/dev/null 2>&1 || { echo 'SKIP fixture generation: nft not installed' >&2; exit 0; }
command -v jsonq >/dev/null 2>&1 || { echo 'SKIP fixture generation: jsonq not installed' >&2; exit 0; }
unshare -Urn true 2>/dev/null || { echo 'SKIP fixture generation: unprivileged namespaces unavailable' >&2; exit 0; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/out"

cat >"$tmp/gen.sh" <<'GEN'
set -euo pipefail
export PATH="/usr/sbin:/sbin:$PATH"
src="$1"; dest="$2"
# Handles and counters are kernel-assigned runtime values. Drop them so the
# committed fixture is a rule-structure contract, not a snapshot of one boot.
normalize='.nftables |= map(select(has("metainfo")|not))
    | walk(if type=="object" then del(.handle)
        | (if (.counter?|type)=="object" then .counter={"packets":0,"bytes":0} else . end)
        else . end)'
for file in "$src"/*.nft; do
    name="$(basename "$file" .nft)"
    # A fresh ruleset per fixture: no fixture may inherit another one's chains.
    nft flush ruleset
    nft -f "$file"
    nft -j list ruleset | jsonq -S "$normalize" >"$dest/$name.json"
    # A fixture that produced no rules would silently weaken every assertion.
    jsonq -e '[.nftables[] | select(has("rule"))] | length > 0' "$dest/$name.json" >/dev/null
done
GEN
unshare -Urn bash "$tmp/gen.sh" "$src" "$tmp/out"

status=0
for generated in "$tmp/out"/*.json; do
    name="$(basename "$generated")"
    if [[ "$mode" == "--check" ]]; then
        if ! diff -u "$out/$name" "$generated" >"$tmp/$name.diff" 2>&1; then
            echo "FAIL fixture drift: $name" >&2
            cat "$tmp/$name.diff" >&2
            status=1
        fi
    else
        cp "$generated" "$out/$name"
    fi
done
# A fixture without a source would keep passing while no longer being real.
# Hand-written fixtures carry a `_cfipSimulation` note and are exempt.
for committed in "$out"/*.json; do
    name="$(basename "$committed" .json)"
    [[ "$name" == manifest ]] && continue
    [[ -f "$src/$name.nft" ]] && continue
    jsonq -e 'has("_cfipSimulation")' "$committed" >/dev/null 2>&1 ||
        { echo "FAIL fixture $name has neither an nft source nor a simulation note" >&2; status=1; }
done

if [[ "$mode" == "--check" ]]; then
    ((status == 0)) && echo "PASS fixtures match real nft output ($(ls "$out"/*.json | wc -l) fixtures)"
else
    echo "regenerated $(ls "$out"/*.json | wc -l) fixtures from real nft output"
fi
exit "$status"
