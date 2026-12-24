#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# A2: status.json, mark-info, the confirmation token and the pre-transaction
# recheck must all describe the same candidate range.
#
# The shared selector has to satisfy two opposite requirements at once:
#   * an explicit diagnostic record (mark-path.json) taken after the last
#     rejected range check wins over older completed-run history, so a fresh
#     check is never answered with evidence nobody verified; and
#   * a rejected or unreadable explicit record must not silently fall back to
#     that history either, because the check that produced it may have been run
#     exactly to replace it.
# A range is only usable when it is complete, within the budget, address-valid,
# configuration-consistent and recent; everything else stays limited history.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
lib="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"

# shellcheck source=/dev/null
source "$lib/common.sh"
# shellcheck source=/dev/null
source "$lib/source.sh"
# shellcheck source=/dev/null
source "$lib/candidate-scope.sh"

fail=0
check() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then printf 'ok %s\n' "$name"
    else printf 'FAIL %s expected=<%s> actual=<%s>\n' "$name" "$expected" "$actual"; fail=$((fail+1)); fi
}

now="$(date +%s)"

# A completed run's status.json: real run-pool evidence, internally consistent.
status_complete() {
    local file="$1" ips="$2" checked="${3:-$now}"
    jsonq -cn --argjson ips "$ips" --argjson checked "$checked" '
        ($ips|length) as $n |
        {ip_type:"ipv4",candidate_budget:128,
         measurementScope:$ips,measurementScopeTotal:$n,measurementScopeCheckedCount:$n,
         measurementScopeComplete:true,measurementScopeCheckedAt:$checked,last_run:$checked,
         candidateScope:{schemaVersion:1,source:"run_pool",rawCount:$n,validCount:$n,
             invalidCount:0,duplicateCount:0,totalCount:$n,reportedTotalCount:$n,overflow:false,
             poolComplete:true,scopeComplete:true,historyOnly:false,checkedCount:$n,
             authoritativeIps:$ips,config:{ipType:"ipv4",budget:128},reasonCode:null}}' >"$file"
}

# A legacy status.json: addresses without any completeness proof.
status_legacy() {
    local file="$1" ips="$2"
    jsonq -cn --argjson ips "$ips" \
        '{ip_type:"ipv4",candidate_budget:128,best_ips:$ips,measurementScope:$ips,
          measurement_input_count:($ips|length),last_run:0}' >"$file"
}

# The diagnostic record written by --path-check / the needs_component stop.
mark_record() {
    local file="$1" state="$2" ips="$3" checked="${4:-$now}" budget="${5:-128}" ip_type="${6:-ipv4}"
    jsonq -cn --arg state "$state" --argjson ips "$ips" --argjson checked "$checked" \
        --argjson budget "$budget" --arg ipType "$ip_type" '
        {schemaVersion:1,state:$state,reasonCode:"mark_static_applicable_component_absent",
         checkedAt:$checked,scopeComplete:($state!="scope_unavailable"),
         totalCount:($ips|length),checkedCount:($ips|length),addresses:$ips,
         config:{ipType:$ipType,budget:$budget,bypassEnabled:true},
         path:{mode:"mark",reason:"socket_mark_not_enforceable",fingerprint:"deadbeef"},
         markApplicability:"candidate_verified",mark:null,component:null,
         measured:false,learningCommitted:false,published:false}' >"$file"
}

sel() { cfip_scope_select "$@"; }

# 1. Nothing stored: the range is pending, never invented.
out="$(sel "" "" ipv4 128 1)"
check none-complete false "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check none-reason candidate_scope_pending "$(jsonq -r '.measurementScopeReason' <<<"$out")"
check none-addresses 0 "$(jsonq -r '.measurementScope|length' <<<"$out")"
check none-id null "$(jsonq -r '.measurementScopeId' <<<"$out")"

# 2. A completed run is usable evidence on its own.
status_complete "$tmp/status-a.json" '["104.16.1.1","104.16.2.2"]'
out="$(sel "$tmp/status-a.json" "" ipv4 128 1)"
check run-complete true "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check run-source run_pool "$(jsonq -r '.measurementScopeSource' <<<"$out")"
check run-total 2 "$(jsonq -r '.measurementScopeTotal' <<<"$out")"
check run-addresses "104.16.1.1,104.16.2.2" "$(jsonq -r '.measurementScope|join(",")' <<<"$out")"

# 3. Legacy history can never become a complete scope.
status_legacy "$tmp/status-legacy.json" '["104.16.3.3"]'
out="$(sel "$tmp/status-legacy.json" "" ipv4 128 1)"
check legacy-complete false "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check legacy-reason legacy_incomplete_scope "$(jsonq -r '.measurementScopeReason' <<<"$out")"
check legacy-authoritative 0 "$(jsonq -r '.candidateScope.authoritativeIps|length' <<<"$out")"

# 4. A matching configuration with a changed budget is not evidence.
out="$(sel "$tmp/status-a.json" "" ipv4 512 1)"
check budget-config-complete false "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check budget-config-reason config_changed "$(jsonq -r '.measurementScopeReason' <<<"$out")"

# 5. The explicit diagnostic record wins over older run history.
mark_record "$tmp/mark-b.json" needs_component '["104.17.1.1","104.17.2.2","104.17.3.3"]'
out="$(sel "$tmp/status-a.json" "$tmp/mark-b.json" ipv4 128 1)"
check explicit-wins-addresses "104.17.1.1,104.17.2.2,104.17.3.3" "$(jsonq -r '.measurementScope|join(",")' <<<"$out")"
check explicit-wins-source path_check "$(jsonq -r '.measurementScopeSource' <<<"$out")"
check explicit-wins-explicit true "$(jsonq -r '.measurementScopeExplicitDiagnostic' <<<"$out")"
check explicit-wins-complete true "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check explicit-wins-not-status-address true "$(jsonq -r '.measurementScope|index("104.16.1.1")==null' <<<"$out")"

# 6. A record taken against another configuration is rejected and does NOT fall
#    back to the older completed run.
mark_record "$tmp/mark-budget.json" needs_component '["104.17.1.1","104.17.2.2"]' "$now" 512
out="$(sel "$tmp/status-a.json" "$tmp/mark-budget.json" ipv4 128 1)"
check changed-config-complete false "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check changed-config-reason config_changed "$(jsonq -r '.measurementScopeReason' <<<"$out")"
check changed-config-no-fallback 0 "$(jsonq -r '.candidateScope.authoritativeIps|length' <<<"$out")"
check changed-config-keeps-diagnosis true "$(jsonq -r '.measurementScope|index("104.17.1.1")!=null' <<<"$out")"

# 7. A damaged or superseded record is explicit-but-invalid: the recorded range
#    stays visible for the diagnosis, and it still never answers with history.
printf '%s' '{"schemaVersion":1,"state":"needs_component",' >"$tmp/mark-broken.json"
out="$(sel "$tmp/status-a.json" "$tmp/mark-broken.json" ipv4 128 1)"
check broken-record-complete false "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check broken-record-reason path_check_record_invalid "$(jsonq -r '.measurementScopeReason' <<<"$out")"
check broken-record-explicit true "$(jsonq -r '.measurementScopeExplicitDiagnostic' <<<"$out")"
check broken-record-no-fallback 0 "$(jsonq -r '.candidateScope.authoritativeIps|length' <<<"$out")"
jsonq -cn '{schemaVersion:2,state:"needs_component",addresses:["104.17.9.9"]}' >"$tmp/mark-old-schema.json"
out="$(sel "$tmp/status-a.json" "$tmp/mark-old-schema.json" ipv4 128 1)"
check old-schema-complete false "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check old-schema-reason path_check_record_invalid "$(jsonq -r '.measurementScopeReason' <<<"$out")"

# 8. Shape limits: 512 accepted, 513 refused; duplicates and family mismatches
#    refused.
big512="$(jsonq -cn '[range(0;512)|"10.\((./(65536)|floor)%256).\((./(256)|floor)%256).\(.%256)"]')"
mark_record "$tmp/mark-512.json" needs_component "$big512" "$now" 512
out="$(sel "$tmp/status-a.json" "$tmp/mark-512.json" ipv4 128 1)"
# The record was taken for another budget: that is a configuration change.
check over-budget-config-reason config_changed "$(jsonq -r '.measurementScopeReason' <<<"$out")"
# A range larger than its own accepted budget is a shape problem.
big300="$(jsonq -cn '[range(0;300)|"10.1.\((./(256)|floor)%256).\(.%256)"]')"
mark_record "$tmp/mark-300.json" needs_component "$big300" "$now" 200
out="$(sel "" "$tmp/mark-300.json" ipv4 200 1)"
check over-budget-reason scope_shape_invalid "$(jsonq -r '.measurementScopeReason' <<<"$out")"
out="$(sel "" "$tmp/mark-512.json" ipv4 512 1)"
check at-512-complete true "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check at-512-total 512 "$(jsonq -r '.measurementScopeTotal' <<<"$out")"
big513="$(jsonq -cn '[range(0;513)|"10.\((./(65536)|floor)%256).\((./(256)|floor)%256).\(.%256)"]')"
mark_record "$tmp/mark-513.json" needs_component "$big513" "$now" 512
out="$(sel "" "$tmp/mark-513.json" ipv4 512 1)"
check at-513-reason scope_shape_invalid "$(jsonq -r '.measurementScopeReason' <<<"$out")"
mark_record "$tmp/mark-dup.json" needs_component '["104.17.1.1","104.17.1.1"]'
out="$(sel "" "$tmp/mark-dup.json" ipv4 128 1)"
check duplicate-reason scope_address_invalid "$(jsonq -r '.measurementScopeReason' <<<"$out")"
# Recorded against an IPv4 ip_type but holding IPv6 text: the family mismatch is
# an address problem, not a configuration change.
mark_record "$tmp/mark-v6-mixed.json" needs_component '["240e::1","240e::2"]'
out="$(sel "" "$tmp/mark-v6-mixed.json" ipv4 128 1)"
check family-mismatch-reason scope_address_invalid "$(jsonq -r '.measurementScopeReason' <<<"$out")"
mark_record "$tmp/mark-v6.json" needs_component '["240e::1","240e::2"]' "$now" 128 ipv6
out="$(sel "" "$tmp/mark-v6.json" ipv6 128 1)"
check ipv6-complete true "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check ipv6-total 2 "$(jsonq -r '.measurementScopeTotal' <<<"$out")"

# 9. Identity is stable for the same range and changes with the range, so a
#    confirmation token cannot be replayed against another check.
id1="$(sel "" "$tmp/mark-b.json" ipv4 128 1 | jsonq -r '.measurementScopeId')"
id2="$(sel "" "$tmp/mark-b.json" ipv4 128 1 | jsonq -r '.measurementScopeId')"
check scope-id-stable "$id1" "$id2"
check scope-id-shape 64 "${#id1}"
jsonq -c '.addresses|=reverse' "$tmp/mark-b.json" >"$tmp/mark-b-reordered.json"
check scope-id-order-insensitive "$id1" "$(sel "" "$tmp/mark-b-reordered.json" ipv4 128 1 | jsonq -r '.measurementScopeId')"
mark_record "$tmp/mark-c.json" needs_component '["104.17.1.1","104.17.2.2","104.18.4.4"]'
id3="$(sel "" "$tmp/mark-c.json" ipv4 128 1 | jsonq -r '.measurementScopeId')"
check scope-id-changes "$([[ "$id1" != "$id3" ]] && echo changed || echo same)" changed
check no-scope-no-id null "$(sel "" "" ipv4 128 1 | jsonq -r '.measurementScopeId')"

# 10. Time: unknown time is not fresh, and an expired range is flagged while
#     its diagnosis stays readable.
mark_record "$tmp/mark-no-time.json" needs_component '["104.17.1.1"]' 0
out="$(sel "" "$tmp/mark-no-time.json" ipv4 128 1)"
check unknown-time-complete false "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check unknown-time-reason scope_time_unknown "$(jsonq -r '.measurementScopeReason' <<<"$out")"
mark_record "$tmp/mark-stale.json" needs_component '["104.17.1.1"]' "$((now-90000))"
out="$(CFIP_SCOPE_FRESHNESS_TTL=86400 sel "" "$tmp/mark-stale.json" ipv4 128 1)"
check stale-flag true "$(jsonq -r '.measurementScopeStale' <<<"$out")"
check stale-age-positive true "$(jsonq -r '.measurementScopeAgeSeconds>86000' <<<"$out")"
out="$(CFIP_SCOPE_FRESHNESS_TTL=604800 sel "" "$tmp/mark-stale.json" ipv4 128 1)"
check fresh-ttl-honoured false "$(jsonq -r '.measurementScopeStale' <<<"$out")"

# 11. Proxy bypass disabled means no Mark, no install eligibility.
out="$(sel "" "$tmp/mark-b.json" ipv4 128 0)"
check bypass-disabled-complete false "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check bypass-disabled-reason bypass_disabled "$(jsonq -r '.measurementScopeReason' <<<"$out")"

# 11b. P1: a diagnostic record written with proxy bypass switched off must not
#      be usable while bypass is enabled again. jsonq's `//` used to read the
#      explicit false as "absent" and accept the record.
jsonq -cn --argjson now "$now" '
    {schemaVersion:1,state:"ready",reasonCode:"path_proven_for_checked_scope",
     checkedAt:$now,scopeComplete:true,totalCount:2,checkedCount:2,
     addresses:["104.17.1.1","104.17.2.2"],
     config:{ipType:"ipv4",budget:128,bypassEnabled:false},
     path:{mode:"mark",reason:"socket_mark_exempt",fingerprint:"fp-live"},
     markApplicability:"candidate_verified",mark:{value:100,mask:4294967295}}' >"$tmp/mark-bypass-off.json"
out="$(sel "" "$tmp/mark-bypass-off.json" ipv4 128 1)"
check bypass-off-record-complete false "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check bypass-off-record-reason config_changed "$(jsonq -r '.measurementScopeReason' <<<"$out")"
# The same record is valid evidence for the configuration it was taken with.
out="$(sel "" "$tmp/mark-bypass-off.json" ipv4 128 0)"
check bypass-off-record-own-basis bypass_disabled "$(jsonq -r '.measurementScopeReason' <<<"$out")"
# A mistyped flag is a mismatch, not a default.
jsonq -c '.config.bypassEnabled="maybe"' "$tmp/mark-bypass-off.json" >"$tmp/mark-bypass-typed.json"
out="$(sel "" "$tmp/mark-bypass-typed.json" ipv4 128 1)"
check bypass-mistyped-complete false "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check bypass-mistyped-reason config_changed "$(jsonq -r '.measurementScopeReason' <<<"$out")"

# 11c. A check time after the current clock cannot describe this condition, and
#      a rejected record never answers with older run history.
mark_record "$tmp/mark-future.json" ready '["104.19.1.1"]' "$((now+3600))"
out="$(sel "$tmp/status-a.json" "$tmp/mark-future.json" ipv4 128 1)"
check future-time-complete false "$(jsonq -r '.measurementScopeComplete' <<<"$out")"
check future-time-reason scope_time_invalid "$(jsonq -r '.measurementScopeReason' <<<"$out")"
check future-time-no-history 0 "$(jsonq -r '.candidateScope.authoritativeIps|length' <<<"$out")"
check future-time-not-stale false "$(jsonq -r '.measurementScopeStale' <<<"$out")"

# 11d. Rewriting the explicit record keeps exactly the newest range and time:
#      a later check of the same second must not be paired with older evidence.
mark_record "$tmp/mark-rewrite.json" ready '["104.20.1.1"]' "$now"
first_scope="$(sel "" "$tmp/mark-rewrite.json" ipv4 128 1 | jsonq -r '.measurementScopeId')"
mark_record "$tmp/mark-rewrite.json" ready '["104.20.2.2"]' "$now"
second="$(sel "" "$tmp/mark-rewrite.json" ipv4 128 1)"
check rewrite-uses-new-range 104.20.2.2 "$(jsonq -r '.measurementScope[0]' <<<"$second")"
check rewrite-scope-id-changes true "$([[ "$first_scope" != "$(jsonq -r '.measurementScopeId' <<<"$second")" ]] && echo true || echo false)"
check rewrite-single-range 1 "$(jsonq -r '.measurementScope|length' <<<"$second")"

# 12. One selector, three call sites: status, install context and the token all
#     resolve the range through cfip_scope_select.
auto="$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
marklib="$lib/mark-install.sh"
report="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/cfip-report.uc"
mark_uc="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/cfip-mark.uc"
check status-uses-selector yes "$( { grep -q 'cfip_scope_select "\$CFIP_STATUS_FILE"' "$auto" || grep -q 'scope_select(sf, mf' "$report" "$mark_uc"; } && echo yes || echo no)"
check install-uses-selector yes "$(grep -q 'fragment="\$(cfip_scope_select' "$marklib" && echo yes || echo no)"
check no-duplicate-selector 1 "$(grep -c '^cfip_scope_select()' "$lib/candidate-scope.sh" || true)"
# Real CLI behavior fixture: a valid complete stored history plus fresh mark record.
jsonq -cn --argjson now "$now" --argjson ips '["104.20.1.1"]' '($ips|length) as $n | {ip_type:"ipv4",candidate_budget:128,measurementScope:$ips,measurementScopeTotal:$n,measurementScopeCheckedCount:$n,measurementScopeComplete:true,measurementScopeCheckedAt:$now,candidateScope:{schemaVersion:1,source:"run_pool",rawCount:$n,validCount:$n,invalidCount:0,duplicateCount:0,totalCount:$n,reportedTotalCount:$n,overflow:false,poolComplete:true,scopeComplete:true,historyOnly:false,checkedCount:$n,authoritativeIps:$ips,config:{ipType:"ipv4",budget:128},reasonCode:null}}' >"$tmp/status-history.json"
mark_record "$tmp/mark-high-budget.json" ready '["104.20.3.3"]' "$now"
cli_scope="$(cfip_report_cli scope-select "$tmp/status-history.json" "$tmp/mark-rewrite.json" ipv4 128 1)"
check cli-selector-matches-shell "$(jsonq -r '.measurementScopeId' <<<"$second")" "$(jsonq -r '.measurementScopeId' <<<"$cli_scope")"
check cli-selector-scope-matches "$(jsonq -c '.measurementScope' <<<"$second")" "$(jsonq -c '.measurementScope' <<<"$cli_scope")"
check cli-selector-complete true "$(jsonq -r '.measurementScopeComplete' <<<"$cli_scope")"

if ((fail > 0)); then
    printf 'FAIL diagnostic scope selection (%d failures)\n' "$fail"
    exit 1
fi
printf 'PASS status, install context and confirmation share one diagnostic scope\n'
