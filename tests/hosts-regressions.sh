#!/usr/bin/env bash
# Targeted regressions for the Hosts fixes: permission conversion, snapshot
# race, interrupted-commit recovery, stale deletion and verified mappings.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_HOSTS_TESTING=1 CFIP_HOSTS_FILE="$TMP/hosts" CFIP_RUNTIME_DIR="$TMP/runtime"
export CFIP_STATUS_DIR="$TMP/status"
export CFIP_HOSTS_RESULT_FILE="$TMP/status/hosts-result.json"
export CFIP_HOSTS_STATUS_FILE="$TMP/status/hosts-status.json"
export CFIP_HOSTS_OWNERSHIP_FILE="$TMP/status/hosts-block.sha256"
export CFIP_HOSTS_PREIMAGE_FILE="$TMP/status/hosts-preimage"
export CFIP_HOSTS_PREIMAGE_META_FILE="$TMP/status/hosts-preimage.meta"
export CFIP_HOSTS_PENDING_FILE="$TMP/status/hosts-transaction"
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/source.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/hosts.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }
file_mode() {
    case "$1" in
        644) printf '%s' '-rw-r--r--' ;;
        600) printf '%s' '-rw-------' ;;
        640) printf '%s' '-rw-r-----' ;;
        *) printf '%s' '?' ;;
    esac
}

printf '%s\n' '["api.cfi-gate.org","cdn.cfi-gate.org"]' >"$TMP/domains.json"
cfip_hosts_normalize_domains "$TMP/domains.json" "$TMP/domains.normalized.json"
printf '%s\n' '[{"ip":"104.16.12.8","family":"ipv4"}]' >"$TMP/selected.json"

# F01: permissions are converted with octal place weights and preserved.
for mode in 644 600 640; do
    file="$TMP/perm-$mode"
    printf '127.0.0.1 localhost\n' >"$file"
    chmod "$mode" "$file"
    owner_before="$(ls -ldn "$file" | awk '{print $3":"$4}')"
    CFIP_HOSTS_FILE="$file" CFIP_HOSTS_OWNERSHIP_FILE="$file.owner" \
        cfip_hosts_update_file "$TMP/domains.normalized.json" "$TMP/selected.json" 1 || fail "update failed for mode $mode"
    [[ "$(ls -ldn "$file" | awk '{print $1}')" == "$(file_mode "$mode")" ]] || fail "mode $mode became $(ls -ldn "$file" | awk '{print $1}')"
    [[ "$(ls -ldn "$file" | awk '{print $3":"$4}')" == "$owner_before" ]] || fail "ownership changed for mode $mode"
    grep -Fqx '104.16.12.8 api.cfi-gate.org' "$file" || fail "block missing for mode $mode"
done

# F03: an external edit after the snapshot is detected, not overwritten.
printf '127.0.0.1 localhost\n' >"$TMP/race-hosts"
eval "$(declare -f cfip_hosts_render_block | sed '1s/cfip_hosts_render_block/cfip_hosts_render_block_real/')"
cfip_hosts_render_block() { printf '192.0.2.99 external.cfi-gate.org\n' >>"$CFIP_HOSTS_FILE"; cfip_hosts_render_block_real "$@"; }
if CFIP_HOSTS_FILE="$TMP/race-hosts" CFIP_HOSTS_OWNERSHIP_FILE="$TMP/race.owner" \
    cfip_hosts_update_file "$TMP/domains.normalized.json" "$TMP/selected.json" 1; then
    fail 'concurrent external edit was overwritten'
fi
[[ "$CFIP_HOSTS_ERROR" == hosts_changed_concurrently ]] || fail "unexpected error $CFIP_HOSTS_ERROR"
grep -Fqx '192.0.2.99 external.cfi-gate.org' "$TMP/race-hosts" || fail 'external edit was lost'
! grep -Fq 'CFI MANAGED HOSTS' "$TMP/race-hosts" || fail 'managed block written after conflict'
unset -f cfip_hosts_render_block
eval "$(declare -f cfip_hosts_render_block_real | sed '1s/cfip_hosts_render_block_real/cfip_hosts_render_block/')"
unset -f cfip_hosts_render_block_real
rm -f "$CFIP_HOSTS_PREIMAGE_FILE" "$CFIP_HOSTS_PREIMAGE_META_FILE"

# F02: an external edit between the rename and the readback must be preserved;
# only the staged hash may authorise a rollback.
printf '127.0.0.1 localhost\n' >"$TMP/readback-hosts"
mv() {
    local -a args=("$@")
    local to="${args[${#args[@]}-1]}" from="${args[${#args[@]}-2]}"
    command mv "$@"
    if [[ "$to" == "$CFIP_HOSTS_FILE" && "$from" == "$CFIP_HOSTS_FILE".cfi.* ]]; then
        printf '192.0.2.77 external.cfi-gate.org\n' >>"$CFIP_HOSTS_FILE"
    fi
}
if CFIP_HOSTS_FILE="$TMP/readback-hosts" CFIP_HOSTS_OWNERSHIP_FILE="$TMP/readback.owner" \
    cfip_hosts_update_file "$TMP/domains.normalized.json" "$TMP/selected.json" 1; then
    fail 'post-rename external edit was overwritten'
fi
[[ "$CFIP_HOSTS_ERROR" == rollback_conflict ]] || fail "unexpected readback error $CFIP_HOSTS_ERROR"
grep -Fqx '192.0.2.77 external.cfi-gate.org' "$TMP/readback-hosts" || fail 'post-rename external edit was lost'
unset -f mv
rm -f "$CFIP_HOSTS_PENDING_FILE" "$CFIP_HOSTS_REFRESH_FILE" "$CFIP_HOSTS_PREIMAGE_FILE" "$CFIP_HOSTS_PREIMAGE_META_FILE"

# F04: an interrupted ownership commit is completed on the next run.
printf '127.0.0.1 localhost\n' >"$TMP/rec-hosts"
CFIP_HOSTS_FILE="$TMP/rec-hosts" CFIP_HOSTS_OWNERSHIP_FILE="$TMP/rec.owner" \
    cfip_hosts_update_file "$TMP/domains.normalized.json" "$TMP/selected.json" 1 || fail 'recovery setup failed'
rec_post="$(sha256sum "$TMP/rec-hosts" | awk '{print $1}')"
zeros="$(printf '0%.0s' $(seq 1 64))"
ones="$(printf '1%.0s' $(seq 1 64))"
rm -f "$TMP/rec.owner"
printf '%s %s none\n' "$zeros" "$rec_post" >"$CFIP_HOSTS_PENDING_FILE"
CFIP_HOSTS_FILE="$TMP/rec-hosts" CFIP_HOSTS_OWNERSHIP_FILE="$TMP/rec.owner" \
    cfip_hosts_update_file "$TMP/domains.normalized.json" "$TMP/selected.json" 1 || fail 'interrupted commit was not recovered'
[[ -f "$TMP/rec.owner" && ! -e "$CFIP_HOSTS_PENDING_FILE" ]] || fail 'recovery did not finish ownership state'
printf '%s %s none\n' "$zeros" "$ones" >"$CFIP_HOSTS_PENDING_FILE"
if CFIP_HOSTS_FILE="$TMP/rec-hosts" CFIP_HOSTS_OWNERSHIP_FILE="$TMP/rec.owner" \
    cfip_hosts_update_file "$TMP/domains.normalized.json" "$TMP/selected.json" 1; then
    fail 'unprovable interrupted state was accepted'
fi
[[ "$CFIP_HOSTS_ERROR" == transaction_conflict ]] || fail "unexpected recovery conflict $CFIP_HOSTS_ERROR"
rm -f "$CFIP_HOSTS_PENDING_FILE"

# F06: deleted domains are removed while stale results are kept for the rest.
printf '127.0.0.1 localhost\n192.0.2.44 manual.cfi-gate.org\n' >"$TMP/stale-hosts"
CFIP_HOSTS_FILE="$TMP/stale-hosts" CFIP_HOSTS_OWNERSHIP_FILE="$TMP/stale.owner" \
    cfip_hosts_update_file "$TMP/domains.normalized.json" "$TMP/selected.json" 1 || fail 'stale setup failed'
printf '%s\n' '["cdn.cfi-gate.org","new.cfi-gate.org"]' >"$TMP/stale-domains.json"
cfip_hosts_normalize_domains "$TMP/stale-domains.json" "$TMP/stale-domains.normalized.json"
cfip_hosts_result_is_current() { return 1; }
CFIP_HOSTS_FILE="$TMP/stale-hosts" CFIP_HOSTS_OWNERSHIP_FILE="$TMP/stale.owner" \
    cfip_hosts_apply_config "$TMP/stale-domains.normalized.json" 1 true "$TMP/no-result.json" \
    "$TMP/stale-out.json" "$TMP/stale-selected.json" || fail 'stale configuration failed'
jq -e '.state=="waiting" and .mappingStale==true and .mappings!=[]' "$CFIP_HOSTS_STATUS_FILE" >/dev/null || fail 'waiting status lost mappings'
grep -Fqx '104.16.12.8 cdn.cfi-gate.org' "$TMP/stale-hosts" || fail 'kept mapping missing'
! sed -n '/# BEGIN CFI MANAGED HOSTS/,/# END CFI MANAGED HOSTS/p' "$TMP/stale-hosts" | grep -Fq ' api.cfi-gate.org' || fail 'deleted domain kept'
! sed -n '/# BEGIN CFI MANAGED HOSTS/,/# END CFI MANAGED HOSTS/p' "$TMP/stale-hosts" | grep -Fq ' new.cfi-gate.org' || fail 'new domain mapped from stale result'
grep -Fqx '192.0.2.44 manual.cfi-gate.org' "$TMP/stale-hosts" || fail 'outside line lost'
jq -e --argjson d "$(cat "$TMP/stale-domains.normalized.json")" '.domains==$d' "$CFIP_HOSTS_STATUS_FILE" >/dev/null || fail 'configured domains not reported'

printf '[]\n' >"$TMP/empty.json"
CFIP_HOSTS_FILE="$TMP/stale-hosts" CFIP_HOSTS_OWNERSHIP_FILE="$TMP/stale.owner" \
    cfip_hosts_apply_config "$TMP/empty.json" 1 true "$TMP/empty.json" "$TMP/empty-out.json" "$TMP/empty-selected.json" || fail 'empty cleanup failed'
! grep -Fq 'CFI MANAGED HOSTS' "$TMP/stale-hosts" || fail 'empty list kept the block'
jq -e '.state=="waiting" and (.mappings|length)==0 and (.ips|length)==0' "$CFIP_HOSTS_STATUS_FILE" >/dev/null || fail 'empty list left stale mappings'

# F04: a failed stale prune must report failure, never a waiting success.
printf '%s\n' '["api.cfi-gate.org"]' >"$TMP/prune-fail-domains.json"
cfip_hosts_normalize_domains "$TMP/prune-fail-domains.json" "$TMP/prune-fail-domains.normalized.json"
printf '127.0.0.1 localhost\n' >"$TMP/prune-fail-hosts"
cp "$TMP/prune-fail-hosts" "$TMP/prune-fail-hosts.before"
eval "$(declare -f cfip_hosts_prune_stale_domains | sed '1s/cfip_hosts_prune_stale_domains/cfip_hosts_prune_stale_domains_real/')"
cfip_hosts_prune_stale_domains() { CFIP_HOSTS_ERROR=managed_block_malformed; return 1; }
if CFIP_HOSTS_FILE="$TMP/prune-fail-hosts" CFIP_HOSTS_OWNERSHIP_FILE="$TMP/prune-fail.owner" \
    cfip_hosts_apply_config "$TMP/prune-fail-domains.normalized.json" 1 true "$TMP/no-result.json" \
    "$TMP/prune-fail-out.json" "$TMP/prune-fail-selected.json"; then
    fail 'failed stale prune was reported as success'
fi
jq -e '.success==false and .state=="failed" and .error=="managed_block_malformed"' "$CFIP_HOSTS_STATUS_FILE" >/dev/null || fail 'failed prune status was not honest'
cmp -s "$TMP/prune-fail-hosts" "$TMP/prune-fail-hosts.before" || fail 'failed prune modified the hosts file'
unset -f cfip_hosts_prune_stale_domains
eval "$(declare -f cfip_hosts_prune_stale_domains_real | sed '1s/cfip_hosts_prune_stale_domains_real/cfip_hosts_prune_stale_domains/')"
unset -f cfip_hosts_prune_stale_domains_real

# F08: verified status must expose the current mappings.
printf '%s\n' '["api.cfi-gate.org"]' >"$TMP/verified-domains.json"
CFIP_HOSTS_APPLIED_IPS='["104.16.12.8"]'
cfip_hosts_render_status verified '' '[]' "$TMP/verified-domains.json"
jq -e '.state=="verified" and (.mappings|length)==1 and .mappings[0].domain=="api.cfi-gate.org" and (.ips|length)==1' "$CFIP_HOSTS_STATUS_FILE" >/dev/null || fail 'verified status omitted mappings'

echo 'PASS Hosts permission, snapshot race, recovery, stale deletion and verified-mapping regressions'
