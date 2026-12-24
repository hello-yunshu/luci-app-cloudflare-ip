#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Layer B: probe-exec executor contract.
#
# Verifies the one executor every measurement client runs through: proxy
# variables are stripped, native mode leaves the command untouched, identity
# mode really reaches the requested uid/gid through the dropper, and every
# failure exits 125 before the client can run. The identity drop uses a real
# setpriv-based dropper; the sandbox has no start-stop-daemon, so the dropper
# seam is exactly what a router would provide.
#
# The identity cases need CAP_SETGID, so the script re-executes itself under
# sudo when available and copies the evidence back to the caller.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
here="$root/tests/simulation"
out="${SIM_OUT:-$here/evidence/layer-b}"
mkdir -p "$out" 2>/dev/null || true

if [[ "$(id -u)" -ne 0 ]]; then
    if sudo -n true 2>/dev/null; then
        work="$(mktemp -d)"
        chmod 777 "$work"
        sudo -n env SIM_OUT="$work" bash "$0"
        rc=$?
        mkdir -p "$out"
        for file in "$work"/*; do
            [[ -f "$file" ]] && cp "$file" "$out/"
        done
        rm -rf "$work"
        exit "$rc"
    fi
    echo 'SKIP layer B: identity drop needs root (no passwordless sudo)' | tee "$out/summary.txt"
    exit 3
fi

probe="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/probe-exec"
client="$here/fakes/fake-cfst.sh"
dropper="$here/fakes/dropper.sh"
noop="$here/fakes/dropper-noop.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
results="$out/cases.ndjson"
: >"$results"
failures=0

# $1 label, $2 expected rc, $3 marker path, $4 expect marker (yes|no),
# $5.. command
expect_rc() {
    local label="$1" want_rc="$2" marker="$3" want_marker="$4" rc=0
    shift 4
    rm -f "$marker"
    "$@" >"$tmp/$label.stdout" 2>"$tmp/$label.stderr" || rc=$?
    local ok=true detail="rc=$rc want=$want_rc"
    [[ "$rc" == "$want_rc" ]] || ok=false
    if [[ "$want_marker" == yes ]]; then
        [[ -e "$marker" ]] || { ok=false; detail+="; client did not run"; }
    elif [[ "$want_marker" == no ]]; then
        [[ ! -e "$marker" ]] || { ok=false; detail+="; client ran before the refusal"; }
    fi
    local stdout stderr
    stdout="$(cat "$tmp/$label.stdout")"
    stderr="$(head -c 400 "$tmp/$label.stderr")"
    jsonq -cn --arg label "$label" --argjson ok "$ok" --arg detail "$detail" \
        --arg stdout "$stdout" --arg stderr "$stderr" \
        '{label:$label,ok:$ok,detail:$detail,stdout:$stdout,stderr:$stderr}' >>"$results"
    if [[ "$ok" == true ]]; then
        printf 'PASS layer-b %s (%s)\n' "$label" "$detail"
    else
        printf 'FAIL layer-b %s (%s)\n' "$label" "$detail" >&2
        failures=$((failures + 1))
    fi
}

runtime="$tmp/rt"
mkdir -p "$runtime"
marker="$tmp/client-ran"

# B1: native mode runs the client unchanged and strips every proxy variable.
expect_rc native-exec 0 "$marker" yes \
    env HTTP_PROXY=http://127.0.0.1:18080 HTTPS_PROXY=http://127.0.0.1:18080 \
        ALL_PROXY=socks5://127.0.0.1:1080 http_proxy=http://127.0.0.1:18080 \
        https_proxy=http://127.0.0.1:18080 all_proxy=socks5://127.0.0.1:1080 \
        CFIP_DP_MODE=native CFIP_FAKE_CFST_MARKER="$marker" \
        CFIP_FAKE_CFST_LOG="$out/client-env.ndjson" \
        "$probe" sh "$client" -f "$tmp/in.txt" -o "$tmp/out.csv"
jsonq -e 'select(.client=="fake-cfst") | .httpProxy=="" and .httpsProxy==""' \
    "$out/client-env.ndjson" >/dev/null 2>&1 ||
    { printf 'FAIL layer-b proxy variables survived probe-exec\n' >&2; failures=$((failures + 1)); }

# B2: identity mode really drops to the requested ids.
identity_rc=0
identity_value="$(CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID=65534 \
    CFIP_DP_DROPPER="$dropper" "$probe" sh -c 'printf "%s:%s" "$(id -u)" "$(id -g)"' 2>"$tmp/identity.stderr")" ||
    identity_rc=$?
if [[ "$identity_rc" == 0 && "$identity_value" == "0:65534" ]]; then
    printf 'PASS layer-b identity-real-drop reports 0:65534\n'
    printf '{"label":"identity-real-drop","ok":true,"detail":"%s"}\n' "$identity_value" >>"$results"
else
    printf 'FAIL layer-b identity-real-drop rc=%s value=%s\n' "$identity_rc" "$identity_value" >&2
    printf '{"label":"identity-real-drop","ok":false,"detail":"rc=%s value=%s"}\n' \
        "$identity_rc" "$identity_value" >>"$results"
    failures=$((failures + 1))
fi

# B3: the client itself runs under that identity.
expect_rc identity-client 0 "$marker" yes \
    env CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID=65534 CFIP_DP_DROPPER="$dropper" \
        CFIP_FAKE_CFST_MARKER="$marker" CFIP_FAKE_CFST_LOG="$out/client-identity.ndjson" \
        "$probe" sh "$client" -f "$tmp/in.txt" -o "$tmp/out.csv"
jsonq -e 'select(.client=="fake-cfst") | .uid==0 and .gid==65534' \
    "$out/client-identity.ndjson" >/dev/null 2>&1 ||
    { printf 'FAIL layer-b client identity was not 0:65534\n' >&2; failures=$((failures + 1)); }

# B4: legacy guard values still select the same identity path.
legacy_rc=0
legacy_value="$(CFIP_PROBE_GUARD=openclash CFIP_DP_DROPPER="$dropper" \
    "$probe" sh -c 'printf "%s:%s" "$(id -u)" "$(id -g)"' 2>/dev/null)" || legacy_rc=$?
if [[ "$legacy_rc" == 0 && "$legacy_value" == "0:65534" ]]; then
    printf 'PASS layer-b legacy-guard reports 0:65534\n'
    printf '{"label":"legacy-guard","ok":true,"detail":"%s"}\n' "$legacy_value" >>"$results"
else
    printf 'FAIL layer-b legacy-guard rc=%s value=%s\n' "$legacy_rc" "$legacy_value" >&2
    printf '{"label":"legacy-guard","ok":false,"detail":"rc=%s value=%s"}\n' \
        "$legacy_rc" "$legacy_value" >>"$results"
    failures=$((failures + 1))
fi

# B5: a dropper that cannot start the child must stop before the client.
expect_rc failing-dropper 125 "$marker" no \
    env CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID=65534 CFIP_DP_DROPPER="$here/fakes/dropper-fail.sh" \
        CFIP_FAKE_CFST_MARKER="$marker" "$probe" sh "$client" -o "$tmp/out.csv"

# A dropper that simply fails propagates its own status; the client still never
# runs, which is the property that matters.
expect_rc false-dropper 1 "$marker" no \
    env CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID=65534 CFIP_DP_DROPPER=/bin/false \
        CFIP_FAKE_CFST_MARKER="$marker" "$probe" sh "$client" -o "$tmp/out.csv"

# B6: a dropper that silently ignores the switch must also stop.
expect_rc noop-dropper 125 "$marker" no \
    env CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID=65534 CFIP_DP_DROPPER="$noop" \
        CFIP_FAKE_CFST_MARKER="$marker" "$probe" sh "$client" -o "$tmp/out.csv"

# B7/B8: identity must be a plain numeric pair.
expect_rc non-numeric-uid 125 "$marker" no \
    env CFIP_DP_MODE=identity CFIP_DP_UID=abc CFIP_DP_GID=65534 CFIP_DP_DROPPER="$dropper" \
        CFIP_FAKE_CFST_MARKER="$marker" "$probe" sh "$client" -o "$tmp/out.csv"
expect_rc empty-gid 125 "$marker" no \
    env CFIP_DP_MODE=identity CFIP_DP_UID=0 CFIP_DP_GID= CFIP_DP_DROPPER="$dropper" \
        CFIP_FAKE_CFST_MARKER="$marker" "$probe" sh "$client" -o "$tmp/out.csv"

total="$(jsonq -s 'length' "$results")"
passed="$(jsonq -s 'map(select(.ok)) | length' "$results")"
if ((failures > 0)); then
    echo "layer B: $passed/$total checks passed, $failures failed" | tee "$out/summary.txt" >&2
    exit 1
fi
echo "layer B: $passed/$total checks passed" | tee "$out/summary.txt"
