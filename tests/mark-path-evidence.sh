#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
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
source "$lib/source.sh"
# shellcheck source=/dev/null
source "$lib/candidate-scope.sh"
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

check write-state ready "$(jsonq -r '.state' "$file")"
check write-proven true "$(jsonq -r '.proven' "$file")"
check write-uid 453 "$(jsonq -r '.identity.uid' "$file")"
check write-gid 65534 "$(jsonq -r '.identity.gid' "$file")"
check write-identity-kind root-group-exemption "$(jsonq -r '.identity.kind' "$file")"
check write-identity-detail sing-box "$(jsonq -r '.identity.detail' "$file")"
check write-families-ip6 intercepted "$(jsonq -r '.families.ip6.state' "$file")"
check write-proxy-detected true "$(jsonq -r '.proxy.detected' "$file")"
check write-proxy-candidates 1 "$(jsonq -r '.proxy.analysis.candidates | length' "$file")"
check write-mark 354 "$(jsonq -r '.mark.value' "$file")"
check write-mask 255 "$(jsonq -r '.mark.mask' "$file")"
check write-scope-id scope-abc123 "$(jsonq -r '.scopeId' "$file")"
check write-scope-count 2 "$(jsonq -r '.checkedCount' "$file")"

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
check read-families-ip4 direct "$(jsonq -r '.ip4.state' <<<"$CFIP_DP_FAMILIES_JSON")"
check read-proxy-detected true "$CFIP_DP_MARK_DETECTED"
check read-proxy-candidates 1 "$(jsonq -r '.candidates | length' <<<"$CFIP_DP_MARK_ANALYSIS_JSON")"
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
jsonq -n --arg ipType "$(cfip_dp_ip_type)" --argjson budget "${CFIP_CANDIDATE_BUDGET:-0}" \
    --argjson now "$(date +%s)" \
    '{schemaVersion:1,state:"ready",reasonCode:"path_proven_for_checked_scope",proven:true,
        checkedAt:$now,scopeComplete:true,totalCount:2,checkedCount:2,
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

# P1: the stored cache used to be reported as a current success. jsonq's `//`
# turned an explicit "bypassEnabled": false into "true", a "ready" state was
# trusted without its scope, and the record's age and basis were never checked.
# Start from the reported sample and change exactly one field per step so a
# later defect cannot be masked by an earlier one.
CFIP_IP_TYPE=ipv4; CFIP_CANDIDATE_BUDGET=128; CFIP_BYPASS_PROXY=1
sample() {
    local bypass="$1" complete="$2" checked="$3" fingerprint="$4" mode="${5:-mark}"
    jsonq -n --arg ipType ipv4 --argjson budget 128 --argjson bypass "$bypass" \
        --argjson complete "$complete" --argjson checked "$checked" --arg fp "$fingerprint" \
        --arg mode "$mode" '
        {schemaVersion:1,state:"ready",reasonCode:"path_proven_for_checked_scope",proven:true,
         checkedAt:$checked,scopeComplete:$complete,totalCount:2,checkedCount:2,
         addresses:["104.16.1.1","104.16.1.2"],
         config:{ipType:$ipType,budget:$budget,bypassEnabled:$bypass},
         path:{mode:$mode,reason:"socket_mark_exempt",
               fingerprint:(if $fp=="" then null else $fp end)},
         markApplicability:"candidate_verified",mark:{value:100,mask:4294967295},
         component:{state:"installed",installedVersion:"3.1.0-r1"},
         proxy:{detected:true,analysis:{}}}' >"$file"
}
sample_now="$(date +%s)"
CFIP_MARK_CFST_BIN="$tmp/present-cfst"
export CFIP_MARK_CFST_BIN

# 1. The reported sample exactly as captured.
sample false false 1 ""
cfip_dp_load_evidence >/dev/null
check sample-proven false "$CFIP_DP_PROVEN"
check sample-reason config_changed "$CFIP_DP_REASON"
check sample-evidence stored_config_changed "$CFIP_DP_EVIDENCE"

# 2. Only the bypass flag changes: the record now belongs to this basis, but it
#    is a day-old check of an incomplete scope with no fingerprint.
sample true false 1 ""
cfip_dp_load_evidence >/dev/null
check stale-proven false "$CFIP_DP_PROVEN"
check stale-reason evidence_stale "$CFIP_DP_REASON"
check stale-evidence stored_stale "$CFIP_DP_EVIDENCE"

# 3. Only the check time changes.
sample true false "$sample_now" ""
cfip_dp_load_evidence >/dev/null
check scoped-proven false "$CFIP_DP_PROVEN"
check scoped-reason scope_incomplete "$CFIP_DP_REASON"
check scoped-evidence stored_scope_incomplete "$CFIP_DP_EVIDENCE"
check scoped-keeps-records 2 "$(jsonq -r 'length' <<<"$CFIP_DP_SCOPE_JSON")"

# 4. Only the completeness flag changes: without the path fingerprint there is
#    nothing to tie the claim to the ruleset it describes.
sample true true "$sample_now" ""
cfip_dp_load_evidence >/dev/null
check no-fingerprint-proven false "$CFIP_DP_PROVEN"
check no-fingerprint-reason evidence_incomplete "$CFIP_DP_REASON"

# 5. A complete, fresh, fingerprinted record for this basis is a success.
sample true true "$sample_now" fp-live
cfip_dp_load_evidence >/dev/null
check valid-proven true "$CFIP_DP_PROVEN"
check valid-evidence stored "$CFIP_DP_EVIDENCE"
check valid-mode mark "$CFIP_DP_MODE"

# Only an explicit OpenClash observation on valid identity evidence is displayed.
sample true true "$sample_now" fp-live identity
jsonq '.state="not_needed" | .identity={uid:0,gid:65534,role:"unprivileged-nogroup"} |
    .path.reason="identity_exempt" | .mark=null' "$file" >"$tmp/identity.json"
cp "$tmp/identity.json" "$file"
cfip_dp_load_evidence >/dev/null
check generic-group path_proven_for_checked_scope "$CFIP_DP_REASON"
jsonq '.path.reason="openclash_exempt_identity"' "$tmp/identity.json" >"$file"
cfip_dp_load_evidence >/dev/null
check openclash-reason openclash_exempt_identity "$CFIP_DP_REASON"
CFIP_BYPASS_PROXY=0
cfip_dp_load_evidence >/dev/null
check changed-identity bypass_disabled "$CFIP_DP_REASON"
CFIP_BYPASS_PROXY=1

# 6. A check time in the future cannot describe the current condition.
sample true true "$((sample_now + 3600))" fp-live
cfip_dp_load_evidence >/dev/null
check future-proven false "$CFIP_DP_PROVEN"
check future-reason scope_time_invalid "$CFIP_DP_REASON"
check future-evidence stored_time_invalid "$CFIP_DP_EVIDENCE"

# 7. A record whose fields have the wrong type is corrupt, not a success.
sample true true "$sample_now" fp-live
jsonq -c '.addresses="104.16.1.1"' "$file" >"$file.bad" && mv "$file.bad" "$file"
cfip_dp_load_evidence >/dev/null
check corrupt-proven false "$CFIP_DP_PROVEN"
check corrupt-reason record_invalid "$CFIP_DP_REASON"
check corrupt-evidence stored_record_invalid "$CFIP_DP_EVIDENCE"

# 8. Per-mode prerequisites: Native never needs Mark-only fields, Identity must
#    carry the socket ids it claims, and Mark must carry the verified value.
sample true true "$sample_now" fp-live native
cfip_dp_load_evidence >/dev/null
check native-proven true "$CFIP_DP_PROVEN"
check native-mode native "$CFIP_DP_MODE"
sample true true "$sample_now" fp-live identity
jsonq -c '.identity=null | .mark=null' "$file" >"$file.id" && mv "$file.id" "$file"
cfip_dp_load_evidence >/dev/null
check identity-no-ids-proven false "$CFIP_DP_PROVEN"
check identity-no-ids-reason evidence_incomplete "$CFIP_DP_REASON"
jsonq -c '.identity={uid:453,gid:65534,kind:"root-group-exemption",detail:"sing-box"}' "$file" >"$file.id2" && mv "$file.id2" "$file"
cfip_dp_load_evidence >/dev/null
check identity-proven true "$CFIP_DP_PROVEN"
check identity-roundtrip 453 "$CFIP_DP_UID"
sample true true "$sample_now" fp-live
jsonq -c '.mark=null' "$file" >"$file.nm" && mv "$file.nm" "$file"
cfip_dp_load_evidence >/dev/null
check mark-no-value-proven false "$CFIP_DP_PROVEN"

# 9. Dual stack keeps its own basis.
jsonq -cn --argjson now "$sample_now" '
    {schemaVersion:1,state:"not_needed",reasonCode:"path_proven_for_checked_scope",proven:true,
     checkedAt:$now,scopeComplete:true,totalCount:2,checkedCount:2,
     addresses:["104.16.1.1","240e::1"],
     config:{ipType:"both",budget:128,bypassEnabled:true},
     path:{mode:"native",reason:"direct_egress",fingerprint:"fp-dual"},
     identity:null,mark:null,families:{ip4:{state:"direct"},ip6:{state:"direct"}},
     proxy:{detected:false,analysis:{}}}' >"$file"
CFIP_IP_TYPE=both
cfip_dp_load_evidence >/dev/null
check dual-proven true "$CFIP_DP_PROVEN"
check dual-ip-type both "$(cfip_dp_ip_type)"
CFIP_IP_TYPE=ipv4
cfip_dp_load_evidence >/dev/null
check dual-other-basis-proven false "$CFIP_DP_PROVEN"
check dual-other-basis-reason config_changed "$CFIP_DP_REASON"

# A stored "ready" record must not outlive the executor it describes: once the
# Mark component is gone, the published diagnostic reports the component need
# instead of a proven path. Replay the reconciler from the CLI entry point.
eval "$(awk '/^cfip_reconcile_mark_path\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' \
    "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2")"
ready_record='{"state":"ready","reasonCode":"path_proven_for_checked_scope","proven":true,"component":{"state":"installed","installedVersion":"3.1.0-r1"}}'
absent_capability='{"component":"absent","componentDetail":{"state":"absent"}}'
installed_capability='{"component":"installed","componentDetail":{"state":"installed"}}'
reconciled="$(cfip_reconcile_mark_path "$ready_record" "$absent_capability")"
check reconcile-component-gone needs_component "$(jsonq -r '.state' <<<"$reconciled")"
check reconcile-not-proven false "$(jsonq -r '.proven' <<<"$reconciled")"
check reconcile-reason mark_static_applicable_component_absent "$(jsonq -r '.reasonCode' <<<"$reconciled")"
check reconcile-keeps-history 3.1.0-r1 "$(jsonq -r '.component.installedVersion' <<<"$reconciled")"
check reconcile-installed-unchanged ready "$(jsonq -r '.state' <<<"$(cfip_reconcile_mark_path "$ready_record" "$installed_capability")")"
check reconcile-null null "$(cfip_reconcile_mark_path null "$absent_capability")"

printf 'PASS=%d FAIL=%d\n' "$((38-fail))" "$fail"
[[ "$fail" -eq 0 ]]