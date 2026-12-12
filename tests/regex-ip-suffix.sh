#!/usr/bin/env bash
set -Eeuo pipefail

repo_dir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# The unshipped legacy fixture retains the original suffix parser contract.
# shellcheck source=tests/fixtures/legacy-cf-ip-auto
. "$repo_dir/tests/fixtures/legacy-cf-ip-auto"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# ===== Test passwall_base_name =====
[[ "$(passwall_base_name "Node [CF-1]")" == "Node" ]] || fail "passwall_base_name: default suffix"
[[ "$(passwall_base_name "Node [CF-1]-1.2.3.4")" == "Node" ]] || fail "passwall_base_name: {ip} suffix"
[[ "$(passwall_base_name "Node")" == "Node" ]] || fail "passwall_base_name: no suffix"
[[ "$(passwall_base_name "Node [CF-1] [CF-1]")" == "Node" ]] || fail "passwall_base_name: accumulated suffix"

# ===== Test openclash_base_name with {ip} =====
[[ "$(openclash_base_name "VLESS-ws [CF-1]")" == "VLESS-ws" ]] || fail "openclash_base_name: default suffix"
[[ "$(openclash_base_name "VLESS-ws [CF-1]-1.2.3.4")" == "VLESS-ws" ]] || fail "openclash_base_name: {ip} suffix"
[[ "$(openclash_base_name "VLESS-ws")" == "VLESS-ws" ]] || fail "openclash_base_name: no suffix"

# ===== Test openclash_generated_index with {ip} =====
[[ "$(openclash_generated_index "VLESS-ws [CF-1]")" == "1" ]] || fail "openclash_generated_index: default suffix"
[[ "$(openclash_generated_index "VLESS-ws [CF-1]-1.2.3.4")" == "1" ]] || fail "openclash_generated_index: {ip} suffix"
openclash_generated_index "VLESS-ws" && fail "openclash_generated_index: should fail for no suffix"
[[ "$(openclash_generated_index "VLESS-ws [CF-2]-5.6.7.8")" == "2" ]] || fail "openclash_generated_index: CF-2 with {ip}"

# ===== Test OpenClash with {ip} suffix =====
# Rendering moved to the packaged v2 provider; the shipped legacy renderer
# keeps the historical {ip} rendering contract covered without host mutation.
. "$repo_dir/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-legacy"
restart_service() { :; }

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

OPENCLASH_CONFIG="$tmp_dir/clash-proxies.yaml"
OPENCLASH_TARGET_DOMAIN="proxy.example.com"
OPENCLASH_TRANSPORT_FILTER=""
OPENCLASH_NAME_SUFFIX=" [CF-{n}]-{ip}"
FAST_IPS=("172.64.53.65" "172.64.229.52")
IP_COUNT=2
VERBOSE=true

# This transformation fixture models an explicitly disabled service. Keep the
# real pre-write guard: no host UCI, process, controller or init call may escape.
printf '0\n' >"$tmp_dir/enable"
printf '\n' >"$tmp_dir/core-pid"
_OPENCLASH_EXPECTED_ENABLED=0
uci() {
    [[ "${1:-}" == -q ]] && shift
    [[ "${1:-}" == get && "${2:-}" == openclash.config.enable ]] || return 1
    cat "$tmp_dir/enable"
}
pidof() {
    [[ "${1:-}" == clash ]] || return 1
    [[ -s "$tmp_dir/core-pid" ]] && [[ "$(cat "$tmp_dir/core-pid")" != "" ]] || return 1
    cat "$tmp_dir/core-pid"
}

cat >"$OPENCLASH_CONFIG" <<'YAML'
proxies:
  - name: VLESS-ws
    type: vless
    server: proxy.example.com
    port: 443
    tls: true
    network: ws
    ws-opts:
      path: /ws
YAML

# Unknown or externally changed service state must still fail before writes.
cp "$OPENCLASH_CONFIG" "$tmp_dir/before.yaml"
for condition in unknown enabled external-core; do
    printf '0\n' >"$tmp_dir/enable"; : >"$tmp_dir/core-pid"
    case "$condition" in
        unknown) rm "$tmp_dir/enable" ;;
        enabled) printf '1\n' >"$tmp_dir/enable" ;;
        external-core) printf '1234\n' >"$tmp_dir/core-pid" ;;
    esac
    if ( update_openclash ); then fail "$condition service state unexpectedly accepted"; fi
    cmp -s "$OPENCLASH_CONFIG" "$tmp_dir/before.yaml" || fail "$condition changed config"
done
printf '0\n' >"$tmp_dir/enable"; : >"$tmp_dir/core-pid"
# The service-state guard cases above already proved the real pre-write checks.
# Rendering-only checks below run in isolation from host state.
PURE_APPLY=true
update_openclash

# Should generate 2 variants with {ip} in name
grep -q 'name: VLESS-ws \[CF-1\]-172.64.53.65' "$OPENCLASH_CONFIG" || fail "CF-1 with {ip} should be generated"
grep -q 'name: VLESS-ws \[CF-2\]-172.64.229.52' "$OPENCLASH_CONFIG" || fail "CF-2 with {ip} should be generated"
grep -q 'server: 172.64.53.65' "$OPENCLASH_CONFIG" || fail "CF-1 server should be updated"
grep -q 'server: 172.64.229.52' "$OPENCLASH_CONFIG" || fail "CF-2 server should be updated"

# ===== Test re-run doesn't accumulate suffix =====
update_openclash

# After re-run, names should still have exactly one [CF-N]-ip suffix
[[ "$(grep -F -c 'name: VLESS-ws [CF-' "$OPENCLASH_CONFIG")" == "2" ]] || fail "re-run should not accumulate suffixes"
grep -q 'name: VLESS-ws \[CF-1\]-172.64.53.65' "$OPENCLASH_CONFIG" || fail "CF-1 with {ip} should be preserved after re-run"
grep -q 'name: VLESS-ws \[CF-2\]-172.64.229.52' "$OPENCLASH_CONFIG" || fail "CF-2 with {ip} should be preserved after re-run"

printf 'ok regex and {ip} suffix tests\n'
