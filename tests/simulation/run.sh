#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# CFI simulation harness entry point.
#
#   bash tests/simulation/run.sh
#
# Runs four layers and writes evidence/summary.txt plus the raw output of every
# layer under evidence/layer-{a,b,c,d}/. Exit status: 0 when no layer failed
# (a skipped layer is reported as DEGRADED, not as a pass), 1 on any failure.
#
# What is simulated and what is real is documented in README.md; the short
# version is: rulesets, the resolver, the executor contract and publication
# gates are real code; the proxy, upstream, CFST and Hosts/LAN writers are
# local stand-ins. Layer D runs on a real kernel inside a throwaway netns.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
evidence="$here/evidence"
export PATH="/usr/sbin:/sbin:$PATH"

rm -rf "$evidence"
mkdir -p "$evidence"
started="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

version() { command -v "$1" >/dev/null 2>&1 && "$1" --version 2>&1 | head -n1 || echo unavailable; }
{
    printf 'CFI simulation harness\n'
    printf 'started: %s\n' "$started"
    printf 'repo: %s\n' "$root"
    printf 'git HEAD: %s (%s)\n' "$(git -C "$root" rev-parse --short HEAD 2>/dev/null || echo unknown)" \
        "$(git -C "$root" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
    printf 'kernel: %s\n' "$(uname -r)"
    printf 'nft: %s\n' "$(version nft)"
    printf 'tcpdump: %s\n' "$(version tcpdump)"
    printf 'jsonq: %s\n' "$(version jsonq)"
    printf 'python3: %s\n' "$(version python3)"
    printf 'user: %s; passwordless sudo: %s\n' "$(id -un)" "$(sudo -n true 2>/dev/null && echo yes || echo no)"
    printf '\n'
} >"$evidence/environment.txt"

declare -a names=()
declare -a statuses=()
declare -a details=()
failures=0
skips=0

run_layer() { # letter name script
    local letter="$1" name="$2" script="$3" rc=0
    printf '== layer %s: %s\n' "$letter" "$name"
    SIM_OUT="$evidence/layer-$letter" bash "$script" 2>&1 | tee "$evidence/layer-$letter.log"
    rc=${PIPESTATUS[0]}
    names+=("$letter")
    if ((rc == 0)); then
        statuses+=("PASS")
        details+=("$(cat "$evidence/layer-$letter/summary.txt" 2>/dev/null | head -n1)")
    elif ((rc == 3)); then
        statuses+=("SKIP")
        details+=("$(cat "$evidence/layer-$letter/skip-reason.txt" 2>/dev/null || cat "$evidence/layer-$letter/summary.txt" 2>/dev/null | head -n1)")
        skips=$((skips + 1))
    else
        statuses+=("FAIL")
        details+=("exit $rc; see layer-$letter.log")
        failures=$((failures + 1))
    fi
}

run_layer a fixtures "$here/layer-a-fixtures.sh"
run_layer b executor "$here/layer-b-executor.sh"

if [[ "${SIM_SKIP_KERNEL:-0}" == 1 ]]; then
    mkdir -p "$evidence/layer-d"
    printf 'SKIP layer D: disabled by SIM_SKIP_KERNEL=1\n' >"$evidence/layer-d/summary.txt"
    printf 'disabled by SIM_SKIP_KERNEL=1\n' >"$evidence/layer-d/skip-reason.txt"
    printf '== layer D: kernel (skipped)\n'
    names+=(d); statuses+=(SKIP); details+=("disabled by SIM_SKIP_KERNEL=1"); skips=$((skips + 1))
else
    run_layer c lifecycle "$here/layer-c-lifecycle.sh"
    run_layer d kernel "$here/layer-d-kernel.sh"
fi

{
    printf 'layers:\n'
    local_i=0
    while ((local_i < ${#names[@]})); do
        printf '  %s %-10s %-4s %s\n' "${names[local_i]}" \
            "$(case "${names[local_i]}" in a) echo fixtures;; b) echo executor;; c) echo lifecycle;; d) echo kernel;; esac)" \
            "${statuses[local_i]}" "${details[local_i]}"
        local_i=$((local_i + 1))
    done
    printf '\n'
    printf 'overall: '
    if ((failures > 0)); then
        printf 'FAIL (%d layer(s) failed)\n' "$failures"
    elif ((skips > 0)); then
        printf 'DEGRADED (%d layer(s) skipped, no failures)\n' "$skips"
    else
        printf 'PASS\n'
    fi
    printf 'finished: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf '\nsimulated: OpenClash/PassWall/PassWall2/HomeProxy packages are not installed;\n'
    printf 'their rulesets are real nft dumps, the proxy/upstream/CFST/Hosts writers are local stand-ins.\n'
    printf 'real: nftables behaviour and socket-group identity drops in layer D, the resolver and publication gates.\n'
    printf 'still hardware-only: integration with the installed proxy packages, WAN/PPPoE policy routing, LuCI visuals.\n'
} | tee "$evidence/summary.txt"

((failures == 0))
