#!/usr/bin/env bash
# B1: the authoritative diagnostic stored in mark-path.json must keep the whole
# structure (path mode/reason/proven, identity role, independent IPv4/IPv6
# outcome, proxy-detection evidence, mark/mask, scope id, configuration basis and
# check time) so a cheap status read can show it without resolving the network.
# A record taken against another configuration must keep its diagnosis but lose
# every success claim; a missing or unreadable record is not "checked".
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'test -n "$tmp" && test "$tmp" != / && rm -rf -- "$tmp"' EXIT
lib="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"

export CFIP_STATUS_DIR="$tmp" CFIP_MARK_RUNTIME_DIR="$tmp/runtime"
mkdir -p "$CFIP_MARK_RUNTIME_DIR"
# shellcheck source=/dev/null
source "$lib/common.sh"
# shellcheck source=/dev/null
source "$lib/direct-path.sh"
# shellcheck source=/dev/null
source "$lib/mark-install.sh"
cfip_mark_installed_version() { printf ''; }

# The writer lives in the CLI entry point; replay only that function.
eval "$(awk '/^cfip_write_mark_path_state\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' \
    "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2")"

fail=0
check() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then printf 'ok %s\n' "$name"
    else printf 'FAIL %s expected=<%s> actual=<%s>\n' "$name" "$expected" "$actual"; fail=$((fail+1)); fi
}

file="$CFIP_STATUS_DIR/mark-path.json"
CFIP_IP_TYPE=ipv4; CFIP_CANDIDATE_BUDGET=128; CFIP_BYPASS_PROXY=1
CFIP_DP_MODE=mark; CFIP_DP_REASON=candidate_firewall_and_route_verified
CFIP_DP_FINGERPRINT=fp-live; CFIP_DP_UID=453; CFIP_DP_GID=65534
CFIP_DP_IDENTITY_KIND=root-group-exemption; CFIP_DP_IDENTITY_DETAIL=sing-box
CFIP_DP_MARK=354; CFIP_DP_MASK=255; CFIP_DP_MARK_DETECTED=true
CFIP_DP_SCOPE_ID=scope-abc123
CFIP_DP_FAMILIES_JSON='{"ip4":{"state":"direct","routes":"redirect"},"ip6":{"state":"intercepted","routes":"dnat"}}'
CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"candidate_verified","reasonCode":"candidate_firewall_and_route_verified","value":354,"mask":255,"detected":true,"candidates":[{"id":"c1","why":"output redirect"}],"checkedCount":4,"totalCount":4,"scopeComplete":true}'
CFIP_DP_SCOPE_COMPLETE=true
CFIP_DP_SCOPE_JSON='["104.16.1.1","104.16.1.2"]'
cfip_write_mark_path_state ready path_proven_for_checked_scope >/dev/null

check write-state ready "$(jq -r '.state' "$file")"
check write-proven true "$(jq -r '.proven' "$file")"
check write-uid 453 "$(jq -r '.identity.uid' "$file")"
check write-gid 65534 "$(jq -r '.identity.gid' "$file")"
check write-identity-kind root-group-exemption "$(jq -r '.identity.kind' "$file")"
check write-identity-detail sing-box "$(jq -r '.identity.detail' "$file")"
check write-families-ip6 intercepted "$(jq -r '.families.ip6.state' "$file")"
check write-proxy-detected true "$(jq -r '.proxy.detected' "$file")"
check write-proxy-candidates 1 "$(jq -r '.proxy.analysis.candidates | length' "$file")"
check write-mark 354 "$(jq -r '.mark.value' "$file")"
check write-mask 255 "$(jq -r '.mark.mask' "$file")"
check write-scope-id scope-abc123 "$(jq -r '.scopeId' "$file")"
check write-scope-count 2 "$(jq -r '.checkedCount' "$file")"

# A cheap read must restore the same structure without touching the network.
CFIP_DP_MODE=""; CFIP_DP_PROVEN=false; CFIP_DP_UID=""; CFIP_DP_GID=""
CFIP_DP_IDENTITY_KIND=""; CFIP_DP_IDENTITY_DETAIL=""; CFIP_DP_FAMILIES_JSON="{}"
CFIP_DP_MARK_DETECTED=false; CFIP_DP_SCOPE_ID=""; CFIP_DP_MARK_ANALYSIS_JSON='{}'
cfip_dp_load_evidence >/dev/null
check read-mode mark "$CFIP_DP_MODE"
check read-proven true "$CFIP_DP_PROVEN"
check read-uid 453 "$CFIP_DP_UID"
check read-gid 65534 "$CFIP_DP_GID"
check read-identity-kind root-group-exemption "$CFIP_DP_IDENTITY_KIND"
check read-identity-detail sing-box "$CFIP_DP_IDENTITY_DETAIL"
check read-families-ip4 direct "$(jq -r '.ip4.state' <<<"$CFIP_DP_FAMILIES_JSON")"
check read-proxy-detected true "$CFIP_DP_MARK_DETECTED"
check read-proxy-candidates 1 "$(jq -r '.candidates | length' <<<"$CFIP_DP_MARK_ANALYSIS_JSON")"
check read-mark 354 "$CFIP_DP_MARK"
check read-scope-id scope-abc123 "$CFIP_DP_SCOPE_ID"
check read-scope-complete true "$CFIP_DP_SCOPE_COMPLETE"
check read-evidence stored "$CFIP_DP_EVIDENCE"

# Another applied configuration keeps the diagnosis but drops every success.
CFIP_DP_MODE=""; CFIP_DP_PROVEN=false; CFIP_DP_EVIDENCE=""
CFIP_CANDIDATE_BUDGET=512
cfip_dp_load_evidence >/dev/null
check changed-proven false "$CFIP_DP_PROVEN"
check changed-evidence stored_config_changed "$CFIP_DP_EVIDENCE"
check changed-reason config_changed "$CFIP_DP_REASON"
check changed-keeps-scope-id scope-abc123 "$CFIP_DP_SCOPE_ID"

# A Mark record that says the component was installed must lose its success
# claim once the packaged executor is gone: a stored "ready" is history, not a
# proven present path.
jq -n --arg ipType "$(cfip_dp_ip_type)" --argjson budget "${CFIP_CANDIDATE_BUDGET:-0}" \
    '{schemaVersion:1,state:"ready",reasonCode:"path_proven_for_checked_scope",proven:true,
        checkedAt:1,scopeComplete:true,totalCount:2,checkedCount:2,
        addresses:["104.16.1.1","104.16.1.2"],
        config:{ipType:$ipType,budget:$budget,bypassEnabled:true},
        path:{mode:"mark",reason:"socket_mark_exempt",fingerprint:"fp-live"},
        markApplicability:"candidate_verified",mark:{value:100,mask:4294967295},
        component:{state:"installed",installedVersion:"3.1.0-r1"},
        proxy:{detected:true,analysis:{}}}' >"$file"
CFIP_MARK_CURL_BIN="$tmp/absent-curl" CFIP_MARK_CFST_BIN="$tmp/absent-cfst" \
    cfip_dp_load_evidence >/dev/null
check component-gone-proven false "$CFIP_DP_PROVEN"
check component-gone-reason mark_static_applicable_component_absent "$CFIP_DP_REASON"
check component-gone-evidence stored_component_gone "$CFIP_DP_EVIDENCE"
: >"$tmp/present-cfst"
CFIP_MARK_CURL_BIN="$tmp/absent-curl" CFIP_MARK_CFST_BIN="$tmp/present-cfst" \
    cfip_dp_load_evidence >/dev/null
check component-present-proven true "$CFIP_DP_PROVEN"

# A record that cannot be read is not treated as a successful check.
mv "$file" "$file.bak"; printf '{"schemaVersion":9}' >"$file"
CFIP_CANDIDATE_BUDGET=128
rc=0; cfip_dp_load_evidence >/dev/null || rc=$?
check unreadable-rc 1 "$rc"
mv "$file.bak" "$file"
rm -f "$file"
rc=0; cfip_dp_load_evidence >/dev/null || rc=$?
check missing-rc 1 "$rc"

# A stored "ready" record must not outlive the executor it describes: once the
# Mark component is gone, the published diagnostic reports the component need
# instead of a proven path. Replay the reconciler from the CLI entry point.
eval "$(awk '/^cfip_reconcile_mark_path\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' \
    "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2")"
ready_record='{"state":"ready","reasonCode":"path_proven_for_checked_scope","proven":true,"component":{"state":"installed","installedVersion":"3.1.0-r1"}}'
absent_capability='{"component":"absent","componentDetail":{"state":"absent"}}'
installed_capability='{"component":"installed","componentDetail":{"state":"installed"}}'
reconciled="$(cfip_reconcile_mark_path "$ready_record" "$absent_capability")"
check reconcile-component-gone needs_component "$(jq -r '.state' <<<"$reconciled")"
check reconcile-not-proven false "$(jq -r '.proven' <<<"$reconciled")"
check reconcile-reason mark_static_applicable_component_absent "$(jq -r '.reasonCode' <<<"$reconciled")"
check reconcile-keeps-history 3.1.0-r1 "$(jq -r '.component.installedVersion' <<<"$reconciled")"
check reconcile-installed-unchanged ready "$(jq -r '.state' <<<"$(cfip_reconcile_mark_path "$ready_record" "$installed_capability")")"
check reconcile-null null "$(cfip_reconcile_mark_path null "$absent_capability")"

printf 'PASS=%d FAIL=%d\n' "$((38-fail))" "$fail"
[[ "$fail" -eq 0 ]]