#!/usr/bin/env bash
# Deadline-unset contract: cfip_vt_coarse_probe must not dereference an unset
# CFIP_MEASUREMENT_DEADLINE when the deadline helper exists and `set -u` is on.
# Found by CI host-contract: validation-targets.sh:569 raised "unbound variable"
# when common.sh had cleared CFIP_MEASUREMENT_DEADLINE.
set -euo pipefail
cd "$(dirname "$0")/.."
unset CFIP_MEASUREMENT_DEADLINE || true
source package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/validation-targets.sh

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cfip_deadline_remaining() { echo 100; }
cfip_vp_remaining_seconds() { echo 50; }
cfip_vt_vcli() {
    case "$1" in
        v-lines) cat ;;
        coarse-merge) echo '[]' ;;
        *) echo '' ;;
    esac
}
cfip_vt_probe_candidate_record() { printf '{}' >"$3"; }
cfip_atomic_write() { cat >"$1"; }

printf '1.2.3.4\n' >"$tmp/in.json"
cfip_vt_coarse_probe "$tmp/in.json" "$tmp/out.json" 1 1 || {
    printf 'FAIL coarse probe failed with CFIP_MEASUREMENT_DEADLINE unset\n' >&2
    exit 1
}
grep -q '\[\]' "$tmp/out.json" || {
    printf 'FAIL coarse probe output unexpected: %s\n' "$(cat "$tmp/out.json")" >&2
    exit 1
}
printf 'PASS validation-targets coarse probe tolerates unset CFIP_MEASUREMENT_DEADLINE\n'