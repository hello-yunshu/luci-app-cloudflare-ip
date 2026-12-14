#!/usr/bin/env bash
# Layer D: real kernel behaviour in a throwaway user+network namespace.
#
# Everything the previous layers model is executed here for real: nftables nat
# OUTPUT redirects, a socket-group exemption, several base chains at one hook,
# file-descriptor identity switching through probe-exec and TLS endpoints. The
# only simulation is the fixed set of loopback endpoints; no external network
# or real proxy package is involved.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
here="$root/tests/simulation"
out="${SIM_OUT:-$here/evidence/layer-d}"
mkdir -p "$out"

skip() {
    printf 'SKIP layer D: %s\n' "$1" | tee "$out/summary.txt"
    printf '%s\n' "$1" >"$out/skip-reason.txt"
    exit 3
}
export PATH="/usr/sbin:/sbin:$PATH"
command -v nft >/dev/null 2>&1 || skip 'nft not installed'
command -v tcpdump >/dev/null 2>&1 || skip 'tcpdump not installed'
command -v python3 >/dev/null 2>&1 || skip 'python3 not installed'
command -v openssl >/dev/null 2>&1 || skip 'openssl not installed'
command -v setpriv >/dev/null 2>&1 || skip 'setpriv not installed'
sudo -n true 2>/dev/null || skip 'passwordless sudo unavailable'
sudo -n unshare -Urn true 2>/dev/null || skip 'unprivileged network namespaces unavailable'

work="$(mktemp -d)"
trap 'sudo -n rm -rf "$work" 2>/dev/null || rm -rf "$work" 2>/dev/null || true' EXIT
# The namespace root maps to uid 0, and this work directory is owned by the
# calling user, so it must be traversable by "other" inside the namespace.
chmod 755 "$work"
stage="$work/stage"
mkdir -p "$stage" "$work/evidence"
cp -a "$root/package/luci-app-cloudflare-ip/root/usr" "$stage/usr"
cp "$here"/fakes/*.sh "$here"/fakes/*.py "$stage/"
cp "$here/layer-d-inner.sh" "$stage/layer-d-inner.sh"
chmod -R a+rX "$stage"
chmod 777 "$work/evidence"

timeout=180
sudo -n unshare -Urn --map-users=0:0:1 --map-groups=0:0:1 --map-groups=65534:65534:1 \
    bash "$stage/layer-d-inner.sh" "$stage" "$work/evidence" \
    >"$work/run.log" 2>&1 &
runner=$!
for _ in $(seq 1 $((timeout * 10))); do
    kill -0 "$runner" 2>/dev/null || break
    sleep 0.1
done
if kill -0 "$runner" 2>/dev/null; then
    sudo -n pkill -f "$stage/layer-d-inner.sh" 2>/dev/null || true
    rc=1
    echo "FAIL layer D: timed out after ${timeout}s" | tee "$out/summary.txt" >&2
else
    wait "$runner"
    rc=$?
fi

cp "$work/run.log" "$out/run.log" 2>/dev/null || true
for file in "$work/evidence"/*; do
    [[ -f "$file" ]] && cp "$file" "$out/"
done
if [[ -f "$work/evidence/certs/cert.pem" ]]; then
    openssl x509 -in "$work/evidence/certs/cert.pem" -noout -subject -fingerprint -sha256 \
        >"$out/cert-fingerprint.txt" 2>&1 || true
fi
if [[ ! -f "$out/scenarios.ndjson" ]]; then
    printf 'FAIL layer D: no scenario evidence was produced\n' | tee "$out/summary.txt" >&2
    cat "$out/run.log" 2>/dev/null >&2
    exit 1
fi
cat "$out/run.log"
if ((rc != 0)); then
    exit 1
fi
exit 0
