#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_HOSTS_TESTING=1 CFIP_HOSTS_FILE="$TMP/hosts" CFIP_RUNTIME_DIR="$TMP/runtime"
export CFIP_HOSTS_RESULT_FILE="$TMP/result.json" CFIP_HOSTS_STATUS_FILE="$TMP/status.json"
export CFIP_HOSTS_OWNERSHIP_FILE="$TMP/hosts-block.sha256"
export CFIP_HOSTS_PREIMAGE_FILE="$TMP/hosts-preimage" CFIP_HOSTS_PREIMAGE_META_FILE="$TMP/hosts-preimage.meta"
mkdir -p "$CFIP_RUNTIME_DIR"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/source.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/hosts.sh"

cat >"$CFIP_HOSTS_FILE" <<'EOF'
127.0.0.1 localhost
# preserve  two spaces and order
192.0.2.44 manual.cfi-gate.org alias.cfi-gate.org
EOF
printf '%s\n' '[" CDN.CFI-GATE.ORG. ","api.cfi-gate.org","cdn.cfi-gate.org",""]' >"$TMP/domains.json"
cfip_hosts_normalize_domains "$TMP/domains.json" "$TMP/domains.normalized.json"
jq -e '.==["api.cfi-gate.org","cdn.cfi-gate.org"]' "$TMP/domains.normalized.json" >/dev/null
printf '%s\n' '[{"ip":"104.16.12.8","family":"ipv4"},{"ip":"2606:4700::6810:c08","family":"ipv6"}]' >"$TMP/selected.json"
cfip_hosts_validate_selection "$TMP/selected.json" "$TMP/selected.valid"
printf '%s\n' '[{"ip":"104.16.12.8","family":"ipv4"},{"ip":"104.16.12.8","family":"ipv4"},{"ip":"2606:4700::6810:c08","family":"ipv6"}]' >"$TMP/selected-duplicate.json"
cfip_hosts_validate_selection "$TMP/selected-duplicate.json" "$TMP/selected-deduplicated.tsv"
[[ "$(wc -l <"$TMP/selected-deduplicated.tsv" | tr -d ' ')" == 2 ]]
cfip_hosts_render_block "$TMP/domains.normalized.json" "$TMP/selected.json" 2 "$TMP/top-two.block"
grep -Fqx '2606:4700::6810:c08 api.cfi-gate.org' "$TMP/top-two.block"
printf '%s\n' '["xn--bcher-kva.de"]' >"$TMP/punycode.json"
cfip_hosts_normalize_domains "$TMP/punycode.json" "$TMP/punycode.normalized.json"

cfip_hosts_update_file "$TMP/domains.normalized.json" "$TMP/selected.json" 1
grep -Fqx '104.16.12.8 api.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '104.16.12.8 cdn.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '192.0.2.44 manual.cfi-gate.org alias.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '# preserve  two spaces and order' "$CFIP_HOSTS_FILE"
first="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')"
printf '%s\n' '{"success":true,"state":"synced","ips":["104.16.12.8"],"mappings":[{"ip":"104.16.12.8","domain":"api.cfi-gate.org"}],"mappedDomains":["api.cfi-gate.org"]}' >"$CFIP_HOSTS_STATUS_FILE"
cfip_hosts_result_is_current() { return 1; }
printf '[]\n' >"$TMP/no-result.json"
cfip_hosts_apply_config "$TMP/domains.normalized.json" 1 true "$TMP/no-result.json" "$TMP/stale-domains.json" "$TMP/stale-selected.json"
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$first" ]]
jq -e '.state=="waiting" and .mappingStale==true and .mappings[0].domain=="api.cfi-gate.org"' "$CFIP_HOSTS_STATUS_FILE" >/dev/null
cfip_hosts_update_file "$TMP/domains.normalized.json" "$TMP/selected.json" 1
[[ "$CFIP_HOSTS_FILE_CHANGED" == false ]]
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$first" ]]

printf '127.0.0.1 localhost\n192.0.2.44 manual.cfi-gate.org alias.cfi-gate.org\n' >"$TMP/disable-hosts"
CFIP_HOSTS_FILE="$TMP/disable-hosts"
CFIP_HOSTS_OWNERSHIP_FILE="$TMP/disable-hosts.owner"
cfip_hosts_update_file "$TMP/domains.normalized.json" "$TMP/selected.json" 1
printf '[]\n' >"$TMP/disable-empty.json"
cfip_hosts_apply_config "$TMP/disable-empty.json" 1 false "$TMP/disable-empty.json" "$TMP/disable-domains.json" "$TMP/disable-selected.json"
[[ "$(jq -r '.state' "$CFIP_HOSTS_STATUS_FILE")" == disabled ]]
! grep -Fq 'CFI MANAGED HOSTS' "$CFIP_HOSTS_FILE"
grep -Fqx '192.0.2.44 manual.cfi-gate.org alias.cfi-gate.org' "$CFIP_HOSTS_FILE"
CFIP_HOSTS_FILE="$TMP/hosts"
CFIP_HOSTS_OWNERSHIP_FILE="$TMP/hosts-block.sha256"

printf '%s\n' '192.0.2.45 API.CFI-GATE.ORG.' >>"$CFIP_HOSTS_FILE"

printf '%s\n' '["api.cfi-gate.org","cdn.cfi-gate.org","v6.cfi-gate.org"]' >"$TMP/domains2.json"
cfip_hosts_normalize_domains "$TMP/domains2.json" "$TMP/domains2.normalized.json"
cfip_hosts_external_conflicts "$CFIP_HOSTS_FILE" "$TMP/domains2.normalized.json" "$TMP/conflicts.json"
jq -e '.==["api.cfi-gate.org"]' "$TMP/conflicts.json" >/dev/null
cfip_hosts_update_file "$TMP/domains2.normalized.json" "$TMP/selected.json" all
! sed -n '/# BEGIN CFI MANAGED HOSTS/,/# END CFI MANAGED HOSTS/p' "$CFIP_HOSTS_FILE" | grep -Fq ' api.cfi-gate.org'
grep -Fqx '2606:4700::6810:c08 cdn.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '2606:4700::6810:c08 v6.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '192.0.2.44 manual.cfi-gate.org alias.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '192.0.2.45 API.CFI-GATE.ORG.' "$CFIP_HOSTS_FILE"

cp "$CFIP_HOSTS_FILE" "$TMP/managed.expected"
sed 's/104.16.12.8 cdn.cfi-gate.org/104.16.99.9 cdn.cfi-gate.org/' "$CFIP_HOSTS_FILE" >"$TMP/edited"
cat "$TMP/edited" >"$CFIP_HOSTS_FILE"
if cfip_hosts_update_file "$TMP/domains2.normalized.json" "$TMP/selected.json" all; then echo 'manually edited block was overwritten' >&2; exit 1; fi
[[ "$CFIP_HOSTS_ERROR" == managed_block_edited ]]
cp "$TMP/managed.expected" "$CFIP_HOSTS_FILE"

printf '[]\n' >"$TMP/empty.json"
printf '[]\n' >"$TMP/no-ips.json"
cfip_hosts_update_file "$TMP/empty.json" "$TMP/no-ips.json" 1
! grep -Fq 'CFI MANAGED HOSTS' "$CFIP_HOSTS_FILE"
grep -Fqx '192.0.2.44 manual.cfi-gate.org alias.cfi-gate.org' "$CFIP_HOSTS_FILE"
grep -Fqx '192.0.2.45 API.CFI-GATE.ORG.' "$CFIP_HOSTS_FILE"

printf '%s\n' '["bad..example.com"]' >"$TMP/bad-domain.json"
if cfip_hosts_normalize_domains "$TMP/bad-domain.json" "$TMP/bad.normalized"; then echo 'invalid domain accepted' >&2; exit 1; fi
printf '%s\n' '["127.0.0.1"]' >"$TMP/ip-domain.json"
if cfip_hosts_normalize_domains "$TMP/ip-domain.json" "$TMP/ip.normalized"; then echo 'IP literal accepted as a domain' >&2; exit 1; fi

printf '%s\n' '["bad\\nname.cfi-gate.org"]' >"$TMP/control-domain.json"
if cfip_hosts_normalize_domains "$TMP/control-domain.json" "$TMP/control.normalized.json"; then echo 'control character accepted in domain' >&2; exit 1; fi

injection_marker="$TMP/injection-marker"
printf '["$(touch %s).cfi-gate.org"]\n' "$injection_marker" >"$TMP/injection-domain.json"
if cfip_hosts_normalize_domains "$TMP/injection-domain.json" "$TMP/injection.normalized.json"; then echo 'shell injection domain accepted' >&2; exit 1; fi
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
if cfip_hosts_update_file "$TMP/domains.normalized.json" "$TMP/selected.json" 1; then echo 'injected atomic replace failure was ignored' >&2; exit 1; fi
[[ "$CFIP_HOSTS_ERROR" == hosts_replace_failed ]]
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$failure_before" ]]
! grep -Fq 'CFI MANAGED HOSTS' "$CFIP_HOSTS_FILE"
PATH="${PATH#"$TMP/failure-bin:"}"
CFIP_HOSTS_FILE="$TMP/hosts"
CFIP_HOSTS_OWNERSHIP_FILE="$TMP/hosts-block.sha256"

printf '127.0.0.1 localhost' >"$TMP/no-final-newline"
CFIP_HOSTS_FILE="$TMP/no-final-newline" CFIP_HOSTS_OWNERSHIP_FILE="$TMP/no-final-newline.owner" cfip_hosts_update_file "$TMP/domains.normalized.json" "$TMP/selected.json" 1
grep -Fq $'127.0.0.1 localhost\n# BEGIN CFI MANAGED HOSTS' "$TMP/no-final-newline"

cat >>"$CFIP_HOSTS_FILE" <<'EOF'
# BEGIN CFI MANAGED HOSTS
104.16.12.8 user-edited.example.com
# END CFI MANAGED HOSTS
EOF
before="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')"
if cfip_hosts_update_file "$TMP/domains.normalized.json" "$TMP/selected.json" 1; then echo 'unexpected block rewrite' >&2; exit 1; fi
[[ "$CFIP_HOSTS_ERROR" == managed_block_unowned ]]
[[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$before" ]]

ln -s "$CFIP_HOSTS_FILE" "$TMP/hosts-link"
CFIP_HOSTS_FILE="$TMP/hosts-link"
if cfip_hosts_file_safe; then echo 'Hosts symlink accepted' >&2; exit 1; fi

echo 'PASS managed Hosts normalization, Top-N, preservation, conflict, idempotence, disable cleanup, failure atomicity, malformed block, injection rejection, and symlink checks'
