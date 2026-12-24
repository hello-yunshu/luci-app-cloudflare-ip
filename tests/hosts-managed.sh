#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_HOSTS_TESTING=1 CFIP_HOSTS_FILE="$TMP/hosts" CFIP_RUNTIME_DIR="$TMP/runtime"
export CFIP_HOSTS_RESULT_FILE="$TMP/result.json" CFIP_HOSTS_STATUS_FILE="$TMP/status.json"
export CFIP_HOSTS_OWNERSHIP_FILE="$TMP/hosts-block.sha256"
export CFIP_HOSTS_PREIMAGE_FILE="$TMP/hosts-preimage" CFIP_HOSTS_PREIMAGE_META_FILE="$TMP/hosts-preimage.meta"
export CFIP_HOSTS_DNSMASQ_CONF="$TMP/missing-dnsmasq.conf" CFIP_HOSTS_DNSMASQ_CONF_DIR="$TMP/missing-dnsmasq.d"
pidof() { :; }
mkdir -p "$CFIP_RUNTIME_DIR"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/source.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/hosts.sh"

cat >"$CFIP_HOSTS_FILE" <<'EOF'
127.0.0.1 localhost
# preserve  two spaces and order
192.0.2.44 manual.cfi-gate.org alias.cfi-gate.org
EOF
printf '%s\n' '[{"domain":" CDN.CFI-GATE.ORG. ","count":"2"},{"domain":"api.cfi-gate.org","count":"all"},{"domain":"cdn.cfi-gate.org","count":2},{"domain":"","count":"1"}]' >"$TMP/bindings.json"
cfip_hosts_normalize_bindings "$TMP/bindings.json" "$TMP/bindings.normalized.json"
# A repeat that agrees on the count collapses; `all` survives as a string and a
# numeric count is carried through as the same value.
jsonq -e '.==[{"domain":"cdn.cfi-gate.org","count":"2"},{"domain":"api.cfi-gate.org","count":"all"}]' "$TMP/bindings.normalized.json" >/dev/null
printf '%s\n' '[{"ip":"104.16.12.8","family":"ipv4"},{"ip":"2606:4700::6810:c08","family":"ipv6"}]' >"$TMP/selected.json"
cfip_hosts_validate_selection "$TMP/selected.json" "$TMP/selected.valid"
printf '%s\n' '[{"ip":"104.16.12.8","family":"ipv4"},{"ip":"104.16.12.8","family":"ipv4"},{"ip":"2606:4700::6810:c08","family":"ipv6"}]' >"$TMP/selected-duplicate.json"
cfip_hosts_validate_selection "$TMP/selected-duplicate.json" "$TMP/selected-deduplicated.tsv"
[[ "$(wc -l <"$TMP/selected-deduplicated.tsv" | tr -d ' ')" == 2 ]]
printf '%s\n' '[{"ip":"104.16.12.8","domain":"api.cfi-gate.org"},{"ip":"2606:4700::6810:c08","domain":"api.cfi-gate.org"}]' >"$TMP/top-two.pairs.json"
cfip_hosts_render_block "$TMP/top-two.pairs.json" "$TMP/top-two.block"
grep -Fqx '2606:4700::6810:c08 api.cfi-gate.org' "$TMP/top-two.block"
printf '%s\n' '[{"domain":"xn--bcher-kva.de","count":"1"}]' >"$TMP/punycode.json"
cfip_hosts_normalize_bindings "$TMP/punycode.json" "$TMP/punycode.normalized.json"

# Every binding owns its own slice of the ranked pool: three bindings that ask
# for 1, 3 and 2 addresses out of four produce six exact pairs, never a domain
# cross product.
printf '%s\n' '[{"ip":"104.16.1.1","family":"ipv4"},{"ip":"104.16.2.2","family":"ipv4"},{"ip":"104.16.3.3","family":"ipv4"},{"ip":"2606:4700::1","family":"ipv6"}]' >"$TMP/pool4.json"
printf '%s\n' '[{"domain":"a.cfi-gate.org","count":"1"},{"domain":"b.cfi-gate.org","count":"3"},{"domain":"c.cfi-gate.org","count":"2"}]' >"$TMP/plan-bindings.json"
cfip_hosts_plan_from_pool "$TMP/plan-bindings.json" "$TMP/pool4.json" "$TMP/plan.json"
[[ "$(jsonq 'length' "$TMP/plan.json")" == 6 ]]
jsonq -e '[.[]|select(.domain=="a.cfi-gate.org")|.ip]==["104.16.1.1"]' "$TMP/plan.json" >/dev/null
jsonq -e '[.[]|select(.domain=="b.cfi-gate.org")|.ip]==["104.16.1.1","104.16.2.2","104.16.3.3"]' "$TMP/plan.json" >/dev/null
jsonq -e '[.[]|select(.domain=="c.cfi-gate.org")|.ip]==["104.16.1.1","104.16.2.2"]' "$TMP/plan.json" >/dev/null

printf '%s\n' '[{"domain":"api.cfi-gate.org","count":"1"},{"domain":"cdn.cfi-gate.org","count":"1"}]' >"$TMP/bindings-one.json"
cfip_hosts_update_file "$TMP/bindings-one.json" "$TMP/selected.json"
grep -Fqx '104.16.12.8 api.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '104.16.12.8 cdn.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '192.0.2.44 manual.cfi-gate.org alias.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '# preserve  two spaces and order' "$CFIP_HOSTS_FILE"
first="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')"
printf '%s\n' '{"success":true,"state":"synced","ips":["104.16.12.8"],"mappings":[{"ip":"104.16.12.8","domain":"api.cfi-gate.org"}],"mappedDomains":["api.cfi-gate.org"]}' >"$CFIP_HOSTS_STATUS_FILE"
cfip_hosts_result_is_current() { return 1; }
printf '[]\n' >"$TMP/no-result.json"
cfip_hosts_apply_config "$TMP/bindings-one.json" true "$TMP/no-result.json" "$TMP/stale-bindings.json" "$TMP/stale-selected.json"
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$first" ]]
jsonq -e '.state=="waiting" and .applyState=="waiting" and .mappingStale==true and .mappings[0].domain=="api.cfi-gate.org"' "$CFIP_HOSTS_STATUS_FILE" >/dev/null
cfip_hosts_update_file "$TMP/bindings-one.json" "$TMP/selected.json"
[[ "$CFIP_HOSTS_FILE_CHANGED" == false ]]
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$first" ]]

printf '127.0.0.1 localhost\n192.0.2.44 manual.cfi-gate.org alias.cfi-gate.org\n' >"$TMP/disable-hosts"
CFIP_HOSTS_FILE="$TMP/disable-hosts"
CFIP_HOSTS_OWNERSHIP_FILE="$TMP/disable-hosts.owner"
cfip_hosts_update_file "$TMP/bindings-one.json" "$TMP/selected.json"
printf '[]\n' >"$TMP/disable-empty.json"
cfip_hosts_apply_config "$TMP/disable-empty.json" false "$TMP/disable-empty.json" "$TMP/disable-bindings.json" "$TMP/disable-selected.json"
jsonq -e '.state=="disabled" and .applyState=="disabled" and .recoveryState=="not_required" and .fileChanged==true' "$CFIP_HOSTS_STATUS_FILE" >/dev/null
! grep -Fq 'CFI MANAGED HOSTS' "$CFIP_HOSTS_FILE"
grep -Fqx '192.0.2.44 manual.cfi-gate.org alias.cfi-gate.org' "$CFIP_HOSTS_FILE"
CFIP_HOSTS_FILE="$TMP/hosts"
CFIP_HOSTS_OWNERSHIP_FILE="$TMP/hosts-block.sha256"

printf '%s\n' '192.0.2.45 API.CFI-GATE.ORG.' >>"$CFIP_HOSTS_FILE"

printf '%s\n' '[{"domain":"api.cfi-gate.org","count":"1"},{"domain":"cdn.cfi-gate.org","count":"all"},{"domain":"v6.cfi-gate.org","count":"all"}]' >"$TMP/bindings2.json"
cfip_hosts_normalize_bindings "$TMP/bindings2.json" "$TMP/bindings2.normalized.json"
cfip_hosts_external_conflicts "$CFIP_HOSTS_FILE" "$TMP/bindings2.normalized.json" "$TMP/conflicts.json"
jsonq -e '[.[].domain]==["api.cfi-gate.org"]' "$TMP/conflicts.json" >/dev/null
cfip_hosts_update_file "$TMP/bindings2.normalized.json" "$TMP/selected.json"
! sed -n '/# BEGIN CFI MANAGED HOSTS/,/# END CFI MANAGED HOSTS/p' "$CFIP_HOSTS_FILE" | grep -Fq ' api.cfi-gate.org'
grep -Fqx '2606:4700::6810:c08 cdn.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '2606:4700::6810:c08 v6.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '192.0.2.44 manual.cfi-gate.org alias.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '192.0.2.45 API.CFI-GATE.ORG.' "$CFIP_HOSTS_FILE"

cp "$CFIP_HOSTS_FILE" "$TMP/managed.expected"
sed 's/104.16.12.8 cdn.cfi-gate.org/104.16.99.9 cdn.cfi-gate.org/' "$CFIP_HOSTS_FILE" >"$TMP/edited"
cat "$TMP/edited" >"$CFIP_HOSTS_FILE"
if cfip_hosts_update_file "$TMP/bindings2.normalized.json" "$TMP/selected.json"; then echo 'manually edited block was overwritten' >&2; exit 1; fi
[[ "$CFIP_HOSTS_ERROR" == managed_block_edited ]]
cp "$TMP/managed.expected" "$CFIP_HOSTS_FILE"

printf '[]\n' >"$TMP/empty.json"
printf '[]\n' >"$TMP/no-ips.json"
cfip_hosts_update_file "$TMP/empty.json" "$TMP/no-ips.json"
! grep -Fq 'CFI MANAGED HOSTS' "$CFIP_HOSTS_FILE"
grep -Fqx '192.0.2.44 manual.cfi-gate.org alias.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '192.0.2.45 API.CFI-GATE.ORG.' "$CFIP_HOSTS_FILE"

printf '%s\n' '[{"domain":"bad..example.com","count":"1"}]' >"$TMP/bad-domain.json"
if cfip_hosts_normalize_bindings "$TMP/bad-domain.json" "$TMP/bad.normalized"; then echo 'invalid domain accepted' >&2; exit 1; fi
printf '%s\n' '[{"domain":"127.0.0.1","count":"1"}]' >"$TMP/ip-domain.json"
if cfip_hosts_normalize_bindings "$TMP/ip-domain.json" "$TMP/ip.normalized"; then echo 'IP literal accepted as a domain' >&2; exit 1; fi

printf '%s\n' '[{"domain":"bad\\nname.cfi-gate.org","count":"1"}]' >"$TMP/control-domain.json"
if cfip_hosts_normalize_bindings "$TMP/control-domain.json" "$TMP/control.normalized.json"; then echo 'control character accepted in domain' >&2; exit 1; fi

# A count outside 1..CFIP_HOSTS_MAX_COUNT, and two counts for one name, are
# rejected instead of silently picking one interpretation.
printf '%s\n' '[{"domain":"api.cfi-gate.org","count":"0"}]' >"$TMP/count-zero.json"
if cfip_hosts_normalize_bindings "$TMP/count-zero.json" "$TMP/count-zero.normalized.json"; then echo 'zero count accepted' >&2; exit 1; fi
[[ "$CFIP_HOSTS_ERROR" == invalid_ip_count ]]
printf '%s\n' '[{"domain":"api.cfi-gate.org","count":"999"}]' >"$TMP/count-over.json"
if cfip_hosts_normalize_bindings "$TMP/count-over.json" "$TMP/count-over.normalized.json"; then echo 'over-limit count accepted' >&2; exit 1; fi
[[ "$CFIP_HOSTS_ERROR" == invalid_ip_count ]]
printf '%s\n' '[{"domain":"api.cfi-gate.org","count":"1"},{"domain":"API.CFI-GATE.ORG","count":"2"}]' >"$TMP/count-conflict.json"
if cfip_hosts_normalize_bindings "$TMP/count-conflict.json" "$TMP/count-conflict.normalized.json"; then echo 'conflicting counts accepted' >&2; exit 1; fi
[[ "$CFIP_HOSTS_ERROR" == duplicate_domain ]]

injection_marker="$TMP/injection-marker"
printf '[{"domain":"$(touch %s).cfi-gate.org","count":"1"}]\n' "$injection_marker" >"$TMP/injection-domain.json"
if cfip_hosts_normalize_bindings "$TMP/injection-domain.json" "$TMP/injection.normalized.json"; then echo 'shell injection domain accepted' >&2; exit 1; fi
[[ ! -e "$injection_marker" ]]

printf '127.0.0.1 localhost\n' >"$TMP/replace-failure-hosts"
failure_before="$(sha256sum "$TMP/replace-failure-hosts" | awk '{print $1}')"
mkdir -p "$TMP/failure-bin"
cat >"$TMP/failure-bin/mv" <<'EOF'
#!/bin/sh
case "$*" in *replace-failure-hosts.cfi.*) exit 75 ;; esac
exec /bin/mv "$@"
EOF
chmod +x "$TMP/failure-bin/mv"
CFIP_HOSTS_FILE="$TMP/replace-failure-hosts"
CFIP_HOSTS_OWNERSHIP_FILE="$TMP/replace-failure-owner"
PATH="$TMP/failure-bin:$PATH"
if cfip_hosts_update_file "$TMP/bindings-one.json" "$TMP/selected.json"; then echo 'injected atomic replace failure was ignored' >&2; exit 1; fi
[[ "$CFIP_HOSTS_ERROR" == hosts_replace_failed ]]
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$failure_before" ]]
! grep -Fq 'CFI MANAGED HOSTS' "$CFIP_HOSTS_FILE"
PATH="${PATH#"$TMP/failure-bin:"}"
CFIP_HOSTS_FILE="$TMP/hosts"
CFIP_HOSTS_OWNERSHIP_FILE="$TMP/hosts-block.sha256"

printf '127.0.0.1 localhost' >"$TMP/no-final-newline"
CFIP_HOSTS_FILE="$TMP/no-final-newline" CFIP_HOSTS_OWNERSHIP_FILE="$TMP/no-final-newline.owner" cfip_hosts_update_file "$TMP/bindings-one.json" "$TMP/selected.json"
grep -Fq $'127.0.0.1 localhost\n# BEGIN CFI MANAGED HOSTS' "$TMP/no-final-newline"

cat >>"$CFIP_HOSTS_FILE" <<'EOF'
# BEGIN CFI MANAGED HOSTS
104.16.12.8 user-edited.example.com
# END CFI MANAGED HOSTS
EOF
before="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')"
if cfip_hosts_update_file "$TMP/bindings-one.json" "$TMP/selected.json"; then echo 'unexpected block rewrite' >&2; exit 1; fi
[[ "$CFIP_HOSTS_ERROR" == managed_block_unowned ]]
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$before" ]]

ln -s "$CFIP_HOSTS_FILE" "$TMP/hosts-link"
CFIP_HOSTS_FILE="$TMP/hosts-link"
if cfip_hosts_file_safe; then echo 'Hosts symlink accepted' >&2; exit 1; fi

echo 'PASS managed Hosts binding normalization, per-domain Top-N, preservation, conflict, idempotence, disable cleanup, failure atomicity, malformed block, count validation, injection rejection, and symlink checks'
