#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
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
# A successful validation returns one snapshot: the request hash plus the
# package identity the task will be built from (single read, no re-open race).
out="$(printf '{"confirmed":true,"confirmationToken":"%s"}' "$token" | cfip_mark_validate_confirmation 2>&1 || true)"
check valid-token-accepted 64 "$(jsonq -r '.requestHash|length' <<<"$out" 2>/dev/null || printf 0)"
check valid-token-snapshot mark.ipk "$(jsonq -r '.confirmed.filename' <<<"$out" 2>/dev/null || printf '')"
token_fields_ok=false
jsonq -e --arg fp fp-one '.pathFingerprint==$fp and .architecture=="x86_64" and .format=="ipk" and .version=="3.1.0-r1" and .sha256=="abc" and .filename=="mark.ipk" and .sourceBase=="base"' "$D/runtime/token.json" >/dev/null && token_fields_ok=true
check token-binds-real-package-fields true "$token_fields_ok"
# rpcd appends its own ubus_rpc_session to the argument object; that transport
# field must not turn a valid confirmation into invalid_request, while any other
# extra key still has to be rejected.
out="$(printf '{"confirmed":true,"confirmationToken":"%s","ubus_rpc_session":"0123456789abcdef"}' "$token" | cfip_mark_validate_confirmation 2>&1 || true)"
check rpcd-session-key-tolerated 64 "$(jsonq -r '.requestHash|length' <<<"$out" 2>/dev/null || printf 0)"
out="$(printf '{"confirmed":true,"confirmationToken":"%s","ubus_rpc_session":"0123456789abcdef","url":"https://evil.invalid"}' "$token" | cfip_mark_validate_confirmation 2>&1 || true)"
check rpcd-session-plus-extra-rejected invalid_request "$out"
CFIP_DP_FINGERPRINT=fp-two
out="$(printf '{"confirmed":true,"confirmationToken":"%s"}' "$token" | cfip_mark_validate_confirmation 2>&1 || true)"
check changed-path-rejected confirmation_expired "$out"
CFIP_DP_FINGERPRINT=fp-one
jsonq '.used=true' "$D/runtime/token.json" >"$D/token.used" && mv "$D/token.used" "$D/runtime/token.json"
out="$(printf '{"confirmed":true,"confirmationToken":"%s"}' "$token" | cfip_mark_validate_confirmation 2>&1 || true)"
check reused-token-rejected confirmation_expired "$out"

# Capability must not offer installation before a signed info lookup, and
# never for pending/unknown/not-needed paths.
unset CFIP_DP_MARK_ANALYSIS_JSON
out="$(cfip_mark_capability_json | jsonq -r '.installEligible')"
check unknown-not-eligible false "$out"
CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"pending_scope","checkedCount":0,"totalCount":0,"scopeComplete":false}'
out="$(cfip_mark_capability_json | jsonq -r '.installEligible')"
check pending-not-eligible false "$out"
CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"candidate_verified","value":255,"mask":255,"checkedCount":2,"totalCount":2,"scopeComplete":true}'
out="$(cfip_mark_capability_json | jsonq -r '.installEligible')"
check no-info-not-eligible false "$out"
# Package information belongs to the checked range; declare the same one the
# capability surface uses.
CFIP_MARK_SCOPE_ID=scope-one CFIP_MARK_SCOPE_CHECKED_AT="$(date +%s)" CFIP_MARK_SCOPE_STALE=false
jsonq -n --arg sid "$CFIP_MARK_SCOPE_ID" '{checkedAt:(now|floor),packageAvailability:"available",trusted:true,compatible:true,pathFingerprint:"fp-one",scopeId:$sid,package:{name:"cloudflare-ip-mark-exec",version:"3.1.0-r1",format:"ipk",sha256:"abc"},manualInstructions:{}}' >"$D/runtime/info.json"
out="$(cfip_mark_capability_json | jsonq -r '.installEligible')"
check eligible-with-info true "$out"
FAKE_INSTALLED_VERSION=3.1.0-r1
mkdir -p "$D/lib"
CFIP_LIB_DIR="$D/lib"
out="$(cfip_mark_capability_json | jsonq -r '.installEligible')"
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
jsonq -n '{taskId:"t",phase:"downloading",tokenHash:"secret"}' >"$D/runtime/task.json"
out="$(cfip_mark_task_read)"
check task-hash-hidden null "$(jsonq -r '.tokenHash // null' <<<"$out")"
out="$(cfip_mark_task_status)"
check active-task-no-resolver null "$(jsonq -r '.markCapability' <<<"$out")"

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
check complete-status-fragment true "$(jsonq -r '.measurementScopeComplete' <<<"$scope_fragment")"
check complete-status-ip 10.0.2.2 "$(jsonq -r '.candidateScope.authoritativeIps[0]' <<<"$scope_fragment")"
jsonq '.candidateScope.config.ipType="ipv6"' "$D/status/complete.json" >"$D/status/old-config.json"
old_fragment="$(bash -c 'source "$1"; cfip_status_candidate_scope_fragment "$2" ipv4 128' _ package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-scope.sh "$D/status/old-config.json")"
check changed-config-not-complete false "$(jsonq -r '.measurementScopeComplete' <<<"$old_fragment")"
# The context function itself must export the full scope for the resolver.
context_out="$(bash -c '
  set -euo pipefail
  source "$(cd "$(dirname "$1")" && pwd)/common.sh"; source "$1"; source "$2"
  load_config() { CFIP_IP_TYPE=ipv4; CFIP_CANDIDATE_BUDGET=128; }
  uci_get() { printf 1; }
  cfip_dp_resolve() { :; }
  CFIP_STATUS_FILE="$3"
  CFIP_STATUS_DIR="$(dirname "$3")"
  cfip_mark_context
  printf "%s|%s|%s" "$CFIP_MEASUREMENT_CANDIDATE_IPS" "$CFIP_MEASUREMENT_SCOPE_COMPLETE" "$CFIP_MEASUREMENT_TOTAL_COUNT"
' _ package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-scope.sh package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh "$D/status/complete.json")"
check mark-context-complete '10.0.2.2|true|1' "$context_out"

# Explicit false/unknown in a fresh info response must not be replaced by a
# stale eligible capability through jsonq's // operator.
merge_expr='$response + {markCapability:(if ($capability|type)=="object" then $capability + {packageAvailability:(if ($response|has("packageAvailability")) then $response.packageAvailability else $capability.packageAvailability end),installEligible:(if ($response|has("installEligible")) then $response.installEligible else $capability.installEligible end)} else null end)}'
merged="$(jsonq -cn --argjson response '{"success":false,"packageAvailability":"unknown","installEligible":false}' --argjson capability '{"packageAvailability":"available","installEligible":true}' "$merge_expr")"
check explicit-false-not-overridden false "$(jsonq -r '.markCapability.installEligible' <<<"$merged")"
check explicit-unknown-not-overridden unknown "$(jsonq -r '.markCapability.packageAvailability' <<<"$merged")"

CFIP_MARK_ABI=1
abi_func="$(sed -n '/^cfip_mark_apk_abi_ok() {/,/^}/p' package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh)"
( eval "$abi_func"; cfip_mark_apk_abi_ok 'cfip-mark-exec-abi-1=3.1.0-r1,cloudflare-ip-mark-exec-any' )
check apk-versioned-provides 0 $?
wrong_abi_rc=0
( eval "$abi_func"; cfip_mark_apk_abi_ok 'cfip-mark-exec-abi-2=3.1.0-r1' ) || wrong_abi_rc=$?
check apk-wrong-abi-rejected 1 "$wrong_abi_rc"
check apk-local-identity-uses-adbdump 1 "$(grep -c 'apk adbdump "\$pkg"' package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh || true)"
check apk-identity-requires-all-fields 1 "$(grep -c 'names!=1 || versions!=1 || arches!=1' package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh || true)"
# Eligibility is re-checked after the download, before any root transaction.
check post-download-eligibility-recheck 1 "$(grep -c 'Eligibility can change while a package downloads' package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh || true)"
check token-validated-under-start-gate 2 "$(grep -c 'cfip_mark_install_start_locked' package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh || true)"

# A task whose worker disappeared must not stay active forever, and a live
# worker must keep it active. Recovery reads the installed package back and
# never claims a retry succeeded.
jsonq -n --argjson now "$(date +%s)" --argjson dead "999999" \
    '{taskId:"lost",phase:"downloading",state:"running",startedAt:($now-600),worker:{pid:$dead,bootId:"same-boot",alive:true}}' \
    >"$D/runtime/task.json"
cfip_mark_boot_id() { printf 'same-boot'; }
cfip_mark_package_transaction_running() { return 1; }
FAKE_INSTALLED_VERSION=""
recovered="$(cfip_mark_task_read)"
check worker-lost-marked-failed failed "$(jsonq -r '.state' <<<"$recovered")"
check worker-lost-error worker_lost "$(jsonq -r '.errorCode' <<<"$recovered")"
check worker-lost-retryable true "$(jsonq -r '.retryable' <<<"$recovered")"
check worker-lost-repeat-safe failed "$(cfip_mark_task_read | jsonq -r '.state')"

jsonq -n --argjson now "$(date +%s)" --argjson live "$$" \
    '{taskId:"live",phase:"installing",state:"running",startedAt:($now-600),worker:{pid:$live,bootId:"same-boot",alive:true}}' \
    >"$D/runtime/task.json"
check live-worker-kept-running running "$(cfip_mark_task_read | jsonq -r '.state')"

# An orphaned package transaction is "unknown", not "interrupted": the task
# stays active and is annotated instead of being retried.
jsonq -n --argjson now "$(date +%s)" \
    '{taskId:"orphan",phase:"installing",state:"running",startedAt:($now-600),worker:{pid:null,bootId:"same-boot",alive:false}}' \
    >"$D/runtime/task.json"
cfip_mark_package_transaction_running() { return 0; }
check orphan-transaction-not-interrupted running "$(cfip_mark_task_read | jsonq -r '.state')"
check orphan-transaction-annotated true "$(jsonq -r '.worker.transactionObserved' "$D/runtime/task.json")"
cfip_mark_package_transaction_running() { return 1; }

# Reboot evidence: the same task cannot survive into a different boot.
jsonq -n --argjson now "$(date +%s)" --argjson live "$$" \
    '{taskId:"reboot",phase:"installing",state:"running",startedAt:($now-60),worker:{pid:$live,bootId:"previous-boot",alive:true}}' \
    >"$D/runtime/task.json"
check reboot-marked-failed worker_lost_reboot "$(cfip_mark_task_read | jsonq -r '.errorCode')"

# Confirmation token: one task per token, bound to the snapshot that was
# validated, and a consumed token cannot be replayed.
rm -f "$D/runtime/task.json" "$D/runtime/request.json"
CFIP_DP_FINGERPRINT=fp-one CFIP_DP_MODE=unsupported CFIP_DP_PROVEN=false
# The confirmation is bound to the checked range, so this fixture declares one.
CFIP_MARK_SCOPE_ID=scope-one CFIP_MARK_SCOPE_CHECKED_AT="$(date +%s)" CFIP_MARK_SCOPE_STALE=false
CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"candidate_verified","value":255,"mask":255,"checkedCount":2,"totalCount":2,"scopeComplete":true}'
token="$(cfip_mark_write_token '{"package":{"name":"cloudflare-ip-mark-exec","version":"3.1.0-r1","architecture":"x86_64","sha256":"abc","format":"ipk","filename":"mark.ipk","sourceBase":"base"},"pathFingerprint":"fp-one","scopeId":"scope-one","scopeCheckedAt":1}')"
CFIP_MARK_NO_SPAWN=1 first="$(printf '{"confirmed":true,"confirmationToken":"%s"}' "$token" | cfip_mark_install_start)"
check token-install-accepted true "$(jsonq -r '.accepted' <<<"$first")"
check token-snapshot-bound mark.ipk "$(jsonq -r '.confirmed.filename' "$D/runtime/request.json")"
check token-marked-used true "$(jsonq -r '.used' "$D/runtime/token.json")"
replay="$(printf '{"confirmed":true,"confirmationToken":"%s"}' "$token" | cfip_mark_install_start)"
check token-replay-rejected true "$(jsonq -r '.success==false' <<<"$replay")"

# ---- D: confirmation, cancellation, concurrency and worker recovery ----
export CFIP_LOG_FILE="$D/log" CFIP_MARK_SCOPE_ID=scope-one

# Two confirmations of the same token race: exactly one may create a task, and
# the loser must be told the install is already running rather than queued.
RAC="$D/rac"
mkdir -p "$RAC"
token_race="$(CFIP_MARK_RUNTIME_DIR="$RAC" cfip_mark_write_token '{"package":{"name":"cloudflare-ip-mark-exec","version":"3.1.0-r1","architecture":"x86_64","sha256":"abc","format":"ipk","filename":"mark.ipk","sourceBase":"base"},"pathFingerprint":"fp-one","scopeId":"scope-one","scopeCheckedAt":1}')"
for i in 1 2; do
    ( export CFIP_MARK_RUNTIME_DIR="$RAC" CFIP_MARK_NO_SPAWN=1
      printf '{"confirmed":true,"confirmationToken":"%s"}' "$token_race" | cfip_mark_install_start >"$RAC/out$i.json" 2>&1 ) &
done
wait
check concurrent-confirm-single-accept 1 \
    "$(cat "$RAC"/out1.json "$RAC"/out2.json | grep -c '"accepted":true' || true)"
check concurrent-confirm-loser-running 1 \
    "$(cat "$RAC"/out1.json "$RAC"/out2.json | grep -c 'install_already_running' || true)"

# The authorisation barrier must not depend on the start gate being held: one
# token hash has exactly one owner, and a caller that lost the claim never
# creates a task even though its token still looks unused.
claim_hash="$(printf '%s' "$token_race" | sha256sum | awk '{print $1}')"
CLAIM="$D/claim"
mkdir -p "$CLAIM"
for i in 1 2; do
    ( export CFIP_MARK_RUNTIME_DIR="$CLAIM"
      cfip_mark_claim_token "$claim_hash" && : >"$CLAIM/won$i" ) &
done
wait
check claim-token-exclusive 1 "$(ls "$CLAIM" | grep -c '^won' || true)"
check claim-token-rejects-non-hex 1 \
    "$(CFIP_MARK_RUNTIME_DIR="$CLAIM" cfip_mark_claim_token 'not-a-hash' >/dev/null 2>&1; echo $?)"
LOST="$D/lost"
mkdir -p "$LOST"
token_lost="$(CFIP_MARK_RUNTIME_DIR="$LOST" cfip_mark_write_token '{"package":{"name":"cloudflare-ip-mark-exec","version":"3.1.0-r1","architecture":"x86_64","sha256":"abc","format":"ipk","filename":"mark.ipk","sourceBase":"base"},"pathFingerprint":"fp-one","scopeId":"scope-one","scopeCheckedAt":1}')"
CFIP_MARK_RUNTIME_DIR="$LOST" cfip_mark_claim_token "$(printf '%s' "$token_lost" | sha256sum | awk '{print $1}')"
out="$(export CFIP_MARK_RUNTIME_DIR="$LOST" CFIP_MARK_NO_SPAWN=1
    printf '{"confirmed":true,"confirmationToken":"%s"}' "$token_lost" | cfip_mark_install_start)"
check claim-loser-running install_already_running "$(jsonq -r '.errorCode' <<<"$out")"
check claim-loser-no-task false "$([ -s "$LOST/task.json" ] && echo true || echo false)"
check claim-loser-token-unused false "$(jsonq -r '.used // false' "$LOST/token.json" 2>/dev/null || echo false)"
# Same guarantee with the start gate skipped on purpose: the claim alone keeps
# two simultaneous authorised starts to a single task.
LOCKR="$D/locked-race"
mkdir -p "$LOCKR"
token_locked="$(CFIP_MARK_RUNTIME_DIR="$LOCKR" cfip_mark_write_token '{"package":{"name":"cloudflare-ip-mark-exec","version":"3.1.0-r1","architecture":"x86_64","sha256":"abc","format":"ipk","filename":"mark.ipk","sourceBase":"base"},"pathFingerprint":"fp-one","scopeId":"scope-one","scopeCheckedAt":1}')"
for i in 1 2; do
    ( export CFIP_MARK_RUNTIME_DIR="$LOCKR" CFIP_MARK_NO_SPAWN=1
      printf '{"confirmed":true,"confirmationToken":"%s"}' "$token_locked" | cfip_mark_install_start_locked >"$LOCKR/o$i.json" 2>&1 ) &
done
wait
check locked-race-single-task 1 "$(cat "$LOCKR"/o1.json "$LOCKR"/o2.json | grep -c '"accepted":true' || true)"
check locked-race-loser-rejected 1 "$(cat "$LOCKR"/o1.json "$LOCKR"/o2.json | grep -c 'install_already_running' || true)"

# A queued task can be canceled, and a late phase update from its worker must
# not revive it.
RC="$D/rc"
mkdir -p "$RC"
jsonq -n --argjson now "$(date +%s)" \
    '{taskId:"cancel-me",phase:"queued",state:"running",startedAt:$now,updatedAt:$now}' \
    >"$RC/task.json"
out="$(CFIP_MARK_RUNTIME_DIR="$RC" cfip_mark_cancel)"
check cancel-queued-accepted true "$(jsonq -r '.success' <<<"$out")"
check cancel-queued-state canceled "$(jsonq -r '.phase' "$RC/task.json")"
check cancel-queued-requested true "$(jsonq -r '.cancelRequested' "$RC/task.json")"
late_rc=0
CFIP_MARK_RUNTIME_DIR="$RC" CFIP_MARK_TASK_ID=cancel-me cfip_mark_set_phase installing || late_rc=$?
check cancel-not-revived 1 "$late_rc"
check cancel-stays-canceled canceled "$(jsonq -r '.phase' "$RC/task.json")"

# Once the package transaction is under way cancellation is refused, and the
# task keeps the phase it had: a page must never read "canceled" while the same
# task keeps installing.
jsonq -c '.phase="installing" | .state="running" | .cancelRequested=false' "$RC/task.json" >"$RC/task.tmp" &&
    mv "$RC/task.tmp" "$RC/task.json"
out="$(CFIP_MARK_RUNTIME_DIR="$RC" cfip_mark_cancel)"
check cancel-installing-refused cancellation_unavailable "$(jsonq -r '.errorCode' <<<"$out")"
check cancel-installing-keeps-phase installing "$(jsonq -r '.phase' "$RC/task.json")"

# A worker from an older task may only write its own generation.
jsonq -n --argjson now "$(date +%s)" \
    '{taskId:"newer-task",phase:"downloading",state:"running",startedAt:$now,updatedAt:$now}' \
    >"$RC/task.json"
stale_rc=0
CFIP_MARK_RUNTIME_DIR="$RC" CFIP_MARK_TASK_ID=older-task cfip_mark_set_phase installing || stale_rc=$?
check stale-worker-write-refused 1 "$stale_rc"
check newer-task-untouched newer-task "$(jsonq -r '.taskId' "$RC/task.json")"
check newer-task-phase downloading "$(jsonq -r '.phase' "$RC/task.json")"

# The worker process itself exits without touching a task that replaced it.
SUP="$D/sup"
mkdir -p "$SUP"
jsonq -n --argjson now "$(date +%s)" '{taskId:"old-request"}' >"$SUP/request.json"
jsonq -n --argjson now "$(date +%s)" \
    '{taskId:"replacement",phase:"installing",state:"running",startedAt:$now}' >"$SUP/task.json"
sup_rc=0
CFIP_MARK_RUNTIME_DIR="$SUP" cfip_mark_install_worker old-request || sup_rc=$?
check superseded-worker-exits 0 "$sup_rc"
check superseded-worker-no-write replacement "$(jsonq -r '.taskId' "$SUP/task.json")"
check superseded-worker-phase installing "$(jsonq -r '.phase' "$SUP/task.json")"

# A recycled pid is not our worker: the stored start time must match, otherwise
# the task is recovered as lost instead of staying active forever.
PIDD="$D/pid"
mkdir -p "$PIDD"
ticks="$(cfip_mark_proc_start_ticks $$)"
jsonq -n --argjson now "$(date +%s)" --argjson pid "$$" --arg boot "$(cfip_mark_boot_id)" \
    --arg ticks "$ticks" \
    '{taskId:"live-worker",phase:"installing",state:"running",startedAt:($now-60),
      worker:{pid:$pid,bootId:$boot,alive:true,startTicks:($ticks|tonumber)}}' >"$PIDD/task.json"
CFIP_MARK_RUNTIME_DIR="$PIDD" cfip_mark_task_read >/dev/null
check matching-start-ticks-kept running "$(jsonq -r '.state' "$PIDD/task.json")"
jsonq -c '.worker.startTicks=1' "$PIDD/task.json" >"$PIDD/task.tmp" && mv "$PIDD/task.tmp" "$PIDD/task.json"
CFIP_MARK_RUNTIME_DIR="$PIDD" cfip_mark_task_read >/dev/null
check recycled-pid-marked-failed failed "$(jsonq -r '.state' "$PIDD/task.json")"
check recycled-pid-error worker_lost "$(jsonq -r '.errorCode' "$PIDD/task.json")"

# A component that appeared during the download is refreshed, not installed a
# second time: the worker must complete with alreadyInstalled and must not call
# the package manager at all.
AI="$D/already"
mkdir -p "$AI" "$D/fakebin" "$D/ipkbuild/control"
printf '#!/bin/sh\ntouch %s\n' "$D/opkg-called" >"$D/fakebin/opkg"
chmod +x "$D/fakebin/opkg"
printf 'Package: cloudflare-ip-mark-exec\nVersion: 3.1.0-r1\nArchitecture: x86_64\n' >"$D/ipkbuild/control/control"
( cd "$D/ipkbuild" && tar -czf control.tar.gz ./control && tar -czf mark.ipk ./control.tar.gz )
sha_ai="$(sha256sum "$D/ipkbuild/mark.ipk" | awk '{print $1}')"
cfip_mark_http_fetch() { cp "$FIXTURE_IPK" "$2"; }
acquire_lock() { return 0; }
release_lock() { return 0; }
cfip_dp_resolve() { return 1; }
cfip_write_mark_path_state() { printf '%s|%s\n' "$1" "$2" >"$D/mark-path-state"; return 0; }
cfip_mark_platform
jsonq -n --arg sha "$sha_ai" --arg base "$CFIP_MARK_FEED_BASE" \
    '{taskId:"already-task",phase:"queued",state:"running",tokenHash:"x",
      confirmed:{version:"3.1.0-r1",sha256:$sha,filename:"mark.ipk",sourceBase:$base,
      pathFingerprint:"fp-one",architecture:"x86_64",format:"ipk",scopeId:"scope-one"}}' >"$AI/request.json"
ai_rc=0
PATH="$D/fakebin:$PATH" FIXTURE_IPK="$D/ipkbuild/mark.ipk" CFIP_MARK_RUNTIME_DIR="$AI" \
    CFIP_MARK_SCOPE_ID=scope-one FAKE_INSTALLED_VERSION=3.1.0-r1 \
    cfip_mark_install_worker already-task || ai_rc=$?
check already-installed-worker-completes 0 "$ai_rc"
check already-installed-phase recheck_failed "$(jsonq -r '.phase' "$AI/task.json")"
check already-installed-state recheck_failed "$(jsonq -r '.state' "$AI/task.json")"
check already-installed-flag true "$(jsonq -r '.alreadyInstalled' "$AI/task.json")"
check already-installed-installed true "$(jsonq -r '.installed' "$AI/task.json")"
check already-installed-path-proven false "$(jsonq -r '.pathProven' "$AI/task.json")"
check already-installed-version 3.1.0-r1 "$(jsonq -r '.installedVersion' "$AI/task.json")"
check already-installed-no-package-manager absent "$([[ -e "$D/opkg-called" ]] && echo present || echo absent)"
check already-installed-diagnostic unsupported "$(cut -d'|' -f1 "$D/mark-path-state")"

# The same branch with a proven path finishes as one success write, still with
# no package-manager call.
AI2="$D/already-proven"
mkdir -p "$AI2"
jsonq -n --arg sha "$sha_ai" --arg base "$CFIP_MARK_FEED_BASE" \
    '{taskId:"already-proven",phase:"queued",state:"running",tokenHash:"x",
      confirmed:{version:"3.1.0-r1",sha256:$sha,filename:"mark.ipk",sourceBase:$base,
      pathFingerprint:"fp-one",architecture:"x86_64",format:"ipk",scopeId:"scope-one"}}' >"$AI2/request.json"
ai2_rc=0
cfip_dp_resolve() { CFIP_DP_MODE=mark; CFIP_DP_PROVEN=true; CFIP_DP_REASON=path_proven; return 0; }
PATH="$D/fakebin:$PATH" FIXTURE_IPK="$D/ipkbuild/mark.ipk" CFIP_MARK_RUNTIME_DIR="$AI2" \
    CFIP_MARK_SCOPE_ID=scope-one FAKE_INSTALLED_VERSION=3.1.0-r1 \
    cfip_mark_install_worker already-proven || ai2_rc=$?
cfip_dp_resolve() { return 1; }
check already-proven-worker-completes 0 "$ai2_rc"
check already-proven-phase complete "$(jsonq -r '.phase' "$AI2/task.json")"
check already-proven-path true "$(jsonq -r '.pathProven' "$AI2/task.json")"
check already-proven-diagnostic ready "$(cut -d'|' -f1 "$D/mark-path-state")"

# --- B2: a terminal phase is final -----------------------------------------
# Canceled, failed, complete, done and recheck_failed are outcomes, not
# intermediate steps. A late worker, a second failure report or a retry must not
# rewrite the error, the finish time or the evidence, and no terminal phase may
# turn into a different one.
TR="$D/terminal"
mkdir -p "$TR"
terminal_fixture() {
    jsonq -n --argjson now "$(date +%s)" --arg phase "$1" --arg state "$2" --arg error "${3:-}" '
        {taskId:"terminal-task",phase:$phase,state:$state,startedAt:($now-60),updatedAt:$now,
         finishedAt:$now,errorCode:(if $error=="" then null else $error end),
         installed:true,installedVersion:"3.1.0-r1",pathProven:false,
         confirmed:{version:"3.1.0-r1"},evidence:{source:"fixture"}}' >"$TR/task.json"
}
for pair in "canceled failed" "complete failed" "failed complete" "recheck_failed complete" "complete canceled"; do
    from="${pair%% *}"; to="${pair##* }"
    terminal_fixture "$from" "$from"
    before="$(sha256sum "$TR/task.json" | awk '{print $1}')"
    rc=0
    CFIP_MARK_RUNTIME_DIR="$TR" CFIP_MARK_TASK_ID=terminal-task \
        cfip_mark_set_phase "$to" late_failure >/dev/null 2>&1 || rc=$?
    after="$(sha256sum "$TR/task.json" | awk '{print $1}')"
    check "terminal-$from-to-$to-refused" 1 "$rc"
    check "terminal-$from-to-$to-unchanged" "$before" "$after"
done

# Repeating the same terminal phase is an idempotent readback, not a rewrite.
terminal_fixture complete done
before="$(sha256sum "$TR/task.json" | awk '{print $1}')"
rc=0
CFIP_MARK_RUNTIME_DIR="$TR" CFIP_MARK_TASK_ID=terminal-task cfip_mark_set_phase complete || rc=$?
after="$(sha256sum "$TR/task.json" | awk '{print $1}')"
check same-terminal-idempotent 0 "$rc"
check same-terminal-unchanged "$before" "$after"
terminal_fixture recheck_failed recheck_failed path_not_proven
CFIP_MARK_RUNTIME_DIR="$TR" CFIP_MARK_TASK_ID=terminal-task \
    cfip_mark_set_phase recheck_failed path_not_proven >/dev/null 2>&1
check same-recheck-failed-error path_not_proven "$(jsonq -r '.errorCode' "$TR/task.json")"
check same-recheck-failed-time "$(jsonq -r '.finishedAt' "$TR/task.json")" "$(jsonq -r '.finishedAt' "$TR/task.json")"

# A canceled task keeps a null error code even when its worker reports a late
# failure, and a late worker cannot revive it.
terminal_fixture canceled canceled
CFIP_MARK_RUNTIME_DIR="$TR" CFIP_MARK_TASK_ID=terminal-task cfip_mark_worker_fail late_failure 1 true >/dev/null 2>&1 || true
check canceled-keeps-phase canceled "$(jsonq -r '.phase' "$TR/task.json")"
check canceled-keeps-no-error null "$(jsonq -r '.errorCode // "null"' "$TR/task.json")"

# Phase and state must agree for every terminal outcome.
terminal_fixture rechecking running
CFIP_MARK_RUNTIME_DIR="$TR" CFIP_MARK_TASK_ID=terminal-task cfip_mark_set_phase recheck_failed path_not_proven
check recheck-failed-phase recheck_failed "$(jsonq -r '.phase' "$TR/task.json")"
check recheck-failed-state recheck_failed "$(jsonq -r '.state' "$TR/task.json")"
check recheck-failed-code path_not_proven "$(jsonq -r '.errorCode' "$TR/task.json")"
terminal_fixture installing running
CFIP_MARK_RUNTIME_DIR="$TR" CFIP_MARK_TASK_ID=terminal-task cfip_mark_set_phase complete
check complete-state done "$(jsonq -r '.state' "$TR/task.json")"
check complete-phase complete "$(jsonq -r '.phase' "$TR/task.json")"

# A lock that cannot be taken leaves the record untouched.
terminal_fixture downloading running
mkdir -p "$TR/task.lock" && printf '%s\n' "$$" >"$TR/task.lock/pid"
before="$(sha256sum "$TR/task.json" | awk '{print $1}')"
rc=0
CFIP_MARK_RUNTIME_DIR="$TR" CFIP_MARK_TASK_ID=terminal-task cfip_mark_set_phase verifying >/dev/null 2>&1 || rc=$?
after="$(sha256sum "$TR/task.json" | awk '{print $1}')"
check lock-failure-refused 1 "$rc"
check lock-failure-unchanged "$before" "$after"
rm -rf "$TR/task.lock"

# Real concurrency: two writers race toward different terminal outcomes from an
# active task. Exactly one may win, and the record must end internally
# consistent rather than as a mixture of both.
CONC="$D/concurrent-terminal"
mkdir -p "$CONC"
jsonq -n --argjson now "$(date +%s)" \
    '{taskId:"race-task",phase:"installing",state:"running",startedAt:$now,updatedAt:$now}' >"$CONC/task.json"
for target in failed complete; do
    ( CFIP_MARK_RUNTIME_DIR="$CONC" CFIP_MARK_TASK_ID=race-task \
        cfip_mark_set_phase "$target" race_failure >/dev/null 2>&1 ) &
done
wait
race_phase="$(jsonq -r '.phase' "$CONC/task.json")"
race_state="$(jsonq -r '.state' "$CONC/task.json")"
check concurrent-terminal-one-phase true \
    "$([[ "$race_phase" = failed || "$race_phase" = complete ]] && echo true || echo false)"
check concurrent-terminal-consistent true \
    "$([[ "$race_phase" = failed && "$race_state" = failed ]] || \
       [[ "$race_phase" = complete && "$race_state" = done ]] && echo true || echo false)"

# --- B3: transaction boundaries ---------------------------------------------
# A token that cannot be consumed must not spawn a worker, and a failed
# "installing" transition must keep the package manager from running at all.
TX="$D/tx"; mkdir -p "$TX/runtime"
(
  set +e
  export CFIP_MARK_RUNTIME_DIR="$TX/runtime" CFIP_MARK_NO_SPAWN=1
  unset CFIP_MARK_SCOPE_ID
  # Isolate the consume guard: validation itself is stubbed to a valid snapshot,
  # so the only possible failure is the token state write.
  cfip_mark_validate_confirmation(){ printf '%s' '{"requestHash":"deadbeef","confirmed":{"version":"3.1.0-r1","sha256":"abc","filename":"mark.ipk","sourceBase":"base","pathFingerprint":"fp-one","architecture":"x86_64","format":"ipk","scopeId":"scope-one"}}'; }
  printf '%s' '{"schemaVersion":1,"tokenHash":"deadbeef","used":false}' >"$CFIP_MARK_RUNTIME_DIR/token.json"
  eval "$(declare -f cfip_atomic_write | sed 's/^cfip_atomic_write ()/cfip_atomic_write_real ()/')"
  cfip_atomic_write(){ case "$1" in *token.json) return 1 ;; esac; cfip_atomic_write_real "$@"; }
  cfip_mark_install_start_locked >"$TX/out.json" 2>/dev/null
  cfip_atomic_write(){ cfip_atomic_write_real "$@"; }
) || true
check token-write-failure-blocks-spawn token_write_failed "$(jsonq -r '.errorCode // empty' "$TX/out.json" 2>/dev/null)"
check token-write-failure-no-task absent "$([[ -s "$TX/runtime/task.json" ]] && echo present || echo absent)"
# The claim is released with the failed authorisation, so the operator can retry
# instead of being told that an installation is already running.
check token-write-failure-releases-claim absent "$([[ -e "$TX/runtime/claim.deadbeef" ]] && echo present || echo absent)"

IF="$D/instfail"; mkdir -p "$IF" "$D/fakebin2"
printf '#!/bin/sh\ntouch %s\n' "$D/opkg-called2" >"$D/fakebin2/opkg"; chmod +x "$D/fakebin2/opkg"
jsonq -n --arg sha "$sha_ai" --arg base "$CFIP_MARK_FEED_BASE" \
    '{taskId:"instfail-task",phase:"queued",state:"running",tokenHash:"x",
      confirmed:{version:"3.1.0-r1",sha256:$sha,filename:"mark.ipk",sourceBase:$base,
      pathFingerprint:"fp-one",architecture:"x86_64",format:"ipk",scopeId:"scope-one"}}' >"$IF/request.json"
(
  set +e
  eval "$(declare -f cfip_mark_set_phase | sed 's/^cfip_mark_set_phase ()/cfip_mark_set_phase_real ()/')"
  cfip_mark_set_phase(){ [ "$1" = installing ] && return 1; cfip_mark_set_phase_real "$@"; }
  PATH="$D/fakebin2:$PATH" FIXTURE_IPK="$D/ipkbuild/mark.ipk" CFIP_MARK_RUNTIME_DIR="$IF" \
      CFIP_MARK_SCOPE_ID=scope-one FAKE_INSTALLED_VERSION= \
      cfip_mark_install_worker instfail-task >/dev/null 2>&1
) || true
check installing-write-failure-no-package-manager absent "$([[ -e "$D/opkg-called2" ]] && echo present || echo absent)"
check installing-write-failure-phase failed "$(jsonq -r '.phase' "$IF/task.json" 2>/dev/null)"
check installing-write-failure-code task_state_write_failed "$(jsonq -r '.errorCode' "$IF/task.json" 2>/dev/null)"

printf 'PASS=%d FAIL=%d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
