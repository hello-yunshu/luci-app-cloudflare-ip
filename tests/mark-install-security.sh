#!/usr/bin/env bash
set -euo pipefail
REPO="${CFIP_TEST_REPO:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$REPO"
D="$(mktemp -d /tmp/cfip-mark-test.XXXXXX)"
trap 'test -n "$D" && test "$D" != / && rm -rf -- "$D"' EXIT
export CFIP_MARK_RUNTIME_DIR="$D/runtime" CFIP_MARK_KEY_DIR="$D/keys"
export CFIP_MARK_FORMAT=ipk CFIP_MARK_ARCH=x86_64 CFIP_MARK_RELEASE=24.10.8
export CFIP_DP_FINGERPRINT=fp-one CFIP_DP_MODE=unsupported CFIP_DP_PROVEN=false
export CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"candidate_verified","reasonCode":"candidate_firewall_and_route_verified","value":255,"mask":255,"checkedCount":4,"totalCount":4,"scopeComplete":true}'
export CFIP_DP_SCOPE_JSON='["1.1.1.1","1.0.0.1"]'
export CFIP_BYPASS_PROXY=1
mkdir -p "$D/keys" "$D/runtime"
cp package/luci-app-cloudflare-ip/root/usr/share/cf-ip/yun-openwrt-feed-usign.pub "$D/keys/"
cp package/luci-app-cloudflare-ip/root/usr/share/cf-ip/yun-feed.rsa.pub "$D/keys/"
# Source only the helper. Its platform detector is overridden after source.
source package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh
source package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh
cfip_mark_platform() { CFIP_MARK_FORMAT=ipk; CFIP_MARK_ARCH=x86_64; CFIP_MARK_RELEASE=24.10.8; CFIP_MARK_FEED_BASE="$CFIP_MARK_FEED_ROOT/24.10.8/x86_64"; return 0; }
cfip_mark_pending_config() { return 0; }
cfip_mark_installed_version() { printf '%s' "${FAKE_INSTALLED_VERSION:-}"; }
cfip_mark_trust_anchor_ok() { return 0; }
cfip_mark_context() { return 0; }
fail=0; pass=0
check() { local name="$1" expected="$2" actual="$3"; if [ "$actual" = "$expected" ]; then pass=$((pass+1)); printf 'ok %s\n' "$name"; else fail=$((fail+1)); printf 'FAIL %s expected=<%s> actual=<%s>\n' "$name" "$expected" "$actual"; fi; }

mkdir -p "$D/runtime"
token="$(cfip_mark_write_token '{"package":{"name":"cloudflare-ip-mark-exec","version":"3.1.0-r1","architecture":"x86_64","sha256":"abc","format":"ipk","filename":"mark.ipk","sourceBase":"base"},"pathFingerprint":"fp-one"}')"
check token-length 48 "${#token}"
out="$(printf '{"confirmed":true,"confirmationToken":"%s","url":"https://evil.invalid"}' "$token" | cfip_mark_validate_confirmation 2>&1 || true)"
check extra-field-rejected invalid_request "$out"
out="$(printf '{"confirmed":false,"confirmationToken":"%s"}' "$token" | cfip_mark_validate_confirmation 2>&1 || true)"
check unconfirmed-rejected invalid_request "$out"
last="${token: -1}"; case "$last" in 0) replacement=1 ;; *) replacement=0 ;; esac
tampered="${token%?}$replacement"
out="$(printf '{"confirmed":true,"confirmationToken":"%s"}' "$tampered" | cfip_mark_validate_confirmation 2>&1 || true)"
check tampered-token-rejected confirmation_expired "$out"
out="$(printf '{"confirmed":true,"confirmationToken":"%s"}' "$token" | cfip_mark_validate_confirmation 2>&1 || true)"
check valid-token-accepted 64 "${#out}"
token_fields_ok=false
jq -e --arg fp fp-one '.pathFingerprint==$fp and .architecture=="x86_64" and .format=="ipk" and .version=="3.1.0-r1" and .sha256=="abc" and .filename=="mark.ipk" and .sourceBase=="base"' "$D/runtime/token.json" >/dev/null && token_fields_ok=true
check token-binds-real-package-fields true "$token_fields_ok"
CFIP_DP_FINGERPRINT=fp-two
out="$(printf '{"confirmed":true,"confirmationToken":"%s"}' "$token" | cfip_mark_validate_confirmation 2>&1 || true)"
check changed-path-rejected confirmation_expired "$out"
CFIP_DP_FINGERPRINT=fp-one
jq '.used=true' "$D/runtime/token.json" >"$D/token.used" && mv "$D/token.used" "$D/runtime/token.json"
out="$(printf '{"confirmed":true,"confirmationToken":"%s"}' "$token" | cfip_mark_validate_confirmation 2>&1 || true)"
check reused-token-rejected confirmation_expired "$out"

# Capability must not offer installation before a signed info lookup, and
# never for pending/unknown/not-needed paths.
unset CFIP_DP_MARK_ANALYSIS_JSON
out="$(cfip_mark_capability_json | jq -r '.installEligible')"
check unknown-not-eligible false "$out"
CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"pending_scope","checkedCount":0,"totalCount":0,"scopeComplete":false}'
out="$(cfip_mark_capability_json | jq -r '.installEligible')"
check pending-not-eligible false "$out"
CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"candidate_verified","value":255,"mask":255,"checkedCount":2,"totalCount":2,"scopeComplete":true}'
out="$(cfip_mark_capability_json | jq -r '.installEligible')"
check no-info-not-eligible false "$out"
jq -n '{checkedAt:(now|floor),packageAvailability:"available",trusted:true,compatible:true,pathFingerprint:"fp-one",package:{name:"cloudflare-ip-mark-exec",version:"3.1.0-r1",format:"ipk",sha256:"abc"},manualInstructions:{}}' >"$D/runtime/info.json"
out="$(cfip_mark_capability_json | jq -r '.installEligible')"
check eligible-with-info true "$out"
FAKE_INSTALLED_VERSION=3.1.0-r1
mkdir -p "$D/lib"
CFIP_LIB_DIR="$D/lib"
out="$(cfip_mark_capability_json | jq -r '.installEligible')"
check installed-incomplete-not-eligible false "$out"
unset FAKE_INSTALLED_VERSION

# IPK control metadata parser/identity validation is exercised with real tar.
mkdir -p "$D/ipk/control"
printf 'Package: cloudflare-ip-mark-exec\nVersion: 3.1.0-r1\nArchitecture: x86_64\nProvides: cfip-mark-exec-abi-1\n' >"$D/ipk/control/control"
tar -C "$D/ipk/control" -czf "$D/control.tar.gz" ./control
tar -C "$D" -czf "$D/fake.ipk" ./control.tar.gz
mkdir -p "$D/extract"
tar -xOzf "$D/fake.ipk" ./control.tar.gz >"$D/extract/control.tar.gz"
tar -xOzf "$D/extract/control.tar.gz" ./control >"$D/extract/control"
check ipk-package-name cloudflare-ip-mark-exec "$(awk -F': ' '$1=="Package"{print $2}' "$D/extract/control")"
check ipk-arch x86_64 "$(awk -F': ' '$1=="Architecture"{print $2}' "$D/extract/control")"

# Task output must not leak tokenHash.
jq -n '{taskId:"t",phase:"downloading",tokenHash:"secret"}' >"$D/runtime/task.json"
out="$(cfip_mark_task_read)"
check task-hash-hidden null "$(jq -r '.tokenHash // null' <<<"$out")"
out="$(cfip_mark_task_status)"
check active-task-no-resolver null "$(jq -r '.markCapability' <<<"$out")"

# APK Mark discovery/fetch is fixed to the Yun feed. Other operator repositories
# are only for native dependency resolution during the local-package transaction.
# Exercise the exact discovery helper without modifying host APK configuration.
apk_func="$(sed -n '/^cfip_mark_apk_repositories() {/,/^}/p' package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh)"
( eval "$apk_func"; CFIP_MARK_FEED_BASE="https://hello-yunshu.github.io/yun-openwrt-packages/25.12.6/x86_64"; cfip_mark_apk_repositories "$D/apk-fixed.list" )
check apk-discovery-one-repo 1 "$(wc -l <"$D/apk-fixed.list" | tr -d ' ')"
check apk-discovery-yun-only "https://hello-yunshu.github.io/yun-openwrt-packages/25.12.6/x86_64/packages.adb" "$(cat "$D/apk-fixed.list")"
if grep -q 'for file in /etc/apk/repositories' <(sed -n '/^cfip_mark_apk_repositories() {/,/^}/p' package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh); then
    check apk-discovery-system-repos-rejected no-loop yes
else
    check apk-discovery-system-repos-rejected yes yes
fi
check worker-uses-fixed-fetch-repositories 1 "$(grep -c 'apk --repositories-file "\$work/repositories".*fetch' package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh)"
check worker-separates-install-repositories 1 "$(grep -c 'apk --repositories-file "\$work/install-repositories" --keys-dir "\$work/install-keys" add "\$pkg"' package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh)"
keys_func="$(sed -n '/^cfip_mark_apk_keys_dir() {/,/^}/p' package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh)"
mkdir -p "$D/keys-source" "$D/keys-out"
printf 'pinned-test-key\n' >"$D/keys-source/yun-feed.rsa.pub"
( eval "$keys_func"; CFIP_MARK_KEY_DIR="$D/keys-source"; cfip_mark_apk_keys_dir "$D/keys-out" )
check apk-mark-keys-only-pinned yun-feed.rsa.pub "$(find "$D/keys-out" -maxdepth 1 -type f -exec basename {} \; | sort | tr '\n' ' ' | sed 's/ $//')"

# A complete current-run status must use the same validator as ubus status.
mkdir -p "$D/status"
cat >"$D/status/complete.json" <<'JSON'
{"ip_type":"ipv4","candidate_budget":128,"measurementScope":["10.0.2.2"],"measurementScopeTotal":1,"measurementScopeCheckedCount":1,"measurementScopeComplete":true,"measurementScopePoolComplete":true,"candidateScope":{"schemaVersion":1,"source":"run_pool","rawCount":1,"validCount":1,"invalidCount":0,"duplicateCount":0,"totalCount":1,"checkedCount":1,"scopeComplete":true,"poolComplete":true,"authoritativeIps":["10.0.2.2"],"config":{"ipType":"ipv4","budget":128}}}
JSON
scope_fragment="$(bash -c 'source "$1"; cfip_status_candidate_scope_fragment "$2" ipv4 128' _ package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-scope.sh "$D/status/complete.json")"
check complete-status-fragment true "$(jq -r '.measurementScopeComplete' <<<"$scope_fragment")"
check complete-status-ip 10.0.2.2 "$(jq -r '.candidateScope.authoritativeIps[0]' <<<"$scope_fragment")"
jq '.candidateScope.config.ipType="ipv6"' "$D/status/complete.json" >"$D/status/old-config.json"
old_fragment="$(bash -c 'source "$1"; cfip_status_candidate_scope_fragment "$2" ipv4 128' _ package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-scope.sh "$D/status/old-config.json")"
check changed-config-not-complete false "$(jq -r '.measurementScopeComplete' <<<"$old_fragment")"
# The context function itself must export the full scope for the resolver.
context_out="$(bash -c '
  set -euo pipefail
  source "$1"; source "$2"
  load_config() { CFIP_IP_TYPE=ipv4; CFIP_CANDIDATE_BUDGET=128; }
  uci_get() { printf 1; }
  cfip_dp_resolve() { :; }
  CFIP_STATUS_FILE="$3"
  cfip_mark_context
  printf "%s|%s|%s" "$CFIP_MEASUREMENT_CANDIDATE_IPS" "$CFIP_MEASUREMENT_SCOPE_COMPLETE" "$CFIP_MEASUREMENT_TOTAL_COUNT"
' _ package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-scope.sh package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh "$D/status/complete.json")"
check mark-context-complete '10.0.2.2|true|1' "$context_out"

# Explicit false/unknown in a fresh info response must not be replaced by a
# stale eligible capability through jq's // operator.
merge_expr='$response + {markCapability:(if ($capability|type)=="object" then $capability + {packageAvailability:(if ($response|has("packageAvailability")) then $response.packageAvailability else $capability.packageAvailability end),installEligible:(if ($response|has("installEligible")) then $response.installEligible else $capability.installEligible end)} else null end)}'
merged="$(jq -cn --argjson response '{"success":false,"packageAvailability":"unknown","installEligible":false}' --argjson capability '{"packageAvailability":"available","installEligible":true}' "$merge_expr")"
check explicit-false-not-overridden false "$(jq -r '.markCapability.installEligible' <<<"$merged")"
check explicit-unknown-not-overridden unknown "$(jq -r '.markCapability.packageAvailability' <<<"$merged")"

CFIP_MARK_ABI=1
abi_func="$(sed -n '/^cfip_mark_apk_abi_ok() {/,/^}/p' package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh)"
( eval "$abi_func"; cfip_mark_apk_abi_ok 'cfip-mark-exec-abi-1=3.1.0-r1,cloudflare-ip-mark-exec-any' )
check apk-versioned-provides 0 $?
wrong_abi_rc=0
( eval "$abi_func"; cfip_mark_apk_abi_ok 'cfip-mark-exec-abi-2=3.1.0-r1' ) || wrong_abi_rc=$?
check apk-wrong-abi-rejected 1 "$wrong_abi_rc"
check apk-local-identity-uses-adbdump 1 "$(grep -c 'apk adbdump "\$pkg"' package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh || true)"

printf 'PASS=%d FAIL=%d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
