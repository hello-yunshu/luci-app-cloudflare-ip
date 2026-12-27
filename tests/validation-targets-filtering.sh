#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Generic target smart filtering, protected-capacity, review confidence,
# round-local CF-RAY colo and native-ranking contracts (no network).
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
export CFIP_STATUS_DIR="$tmp" CFIP_VALIDATION_MODE=generic CFIP_IP_COUNT=2
source package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh
source package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/validation-probes.sh
source package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/validation-targets.sh
source package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/adaptive-measurement.sh
source package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh
source package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh
export CFIP_VALIDATION_MODE=generic

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
json_assert() { local json="$1" filter="$2" msg="$3"; jsonq -e "$filter" >/dev/null 2>&1 <<<"$json" || { printf '%s\n' "$json" >&2; fail "$msg"; }; }

# --- Protected capacity: never truncated by candidate_budget. -------------
cat >"$tmp/pool.json" <<'JSON'
[{"ip":"203.0.113.1","family":"ipv4"},{"ip":"203.0.113.2","family":"ipv4"}]
JSON
cat >"$tmp/prot.json" <<'JSON'
[{"ip":"198.51.100.1","family":"ipv4","origin":"dns-anchor","dnsAnchor":true,"anchorDomain":"a.example"},
 {"ip":"198.51.100.2","family":"ipv4","origin":"dns-anchor","dnsAnchor":true,"anchorDomain":"b.example"},
 {"ip":"198.51.100.3","family":"ipv4","origin":"current-selected"}]
JSON
cfip_vt_inject_protected "$tmp/pool.json" "$tmp/injected.json" "$(cat "$tmp/prot.json")" 2
json_assert "$(cat "$tmp/injected.json")" 'length==3 and ([.[]|select(.protected==true)]|length)==3' "budget smaller than protection keeps every protected candidate"
cfip_vt_inject_protected "$tmp/pool.json" "$tmp/injected2.json" "$(cat "$tmp/prot.json")" 5
json_assert "$(cat "$tmp/injected2.json")" 'length==5 and ([.[]|select(.protected==true)]|length)==3 and ([.[]|select(.protected!=true)]|length)==2' "normal candidates fill remaining budget only"

# --- Shortlist size and anchor-colo window preference. --------------------
test "$(cfip_vt_shortlist_size 1)" = 4 || fail "shortlist size floor"
test "$(cfip_vt_shortlist_size 2)" = 4 || fail "shortlist size 2x"
test "$(cfip_vt_shortlist_size 3)" = 6 || fail "shortlist size cap"
test "$(cfip_vt_shortlist_size 9)" = 6 || fail "shortlist size hard cap"
cat >"$tmp/coarse.json" <<'JSON'
[
 {"ip":"203.0.113.10","eligible":true,"protected":true,"origin":"dns-anchor","dnsAnchor":true,"anchorDomain":"a.example","colo":"FRA","colos":["FRA"],"probeSummary":{"worstTotalMs":200,"ttfbMs":20,"totalMs":200}},
 {"ip":"203.0.113.11","eligible":true,"protected":false,"colo":"LHR","colos":["LHR"],"probeSummary":{"worstTotalMs":100,"ttfbMs":20,"totalMs":100}},
 {"ip":"203.0.113.12","eligible":true,"protected":false,"colo":"FRA","colos":["FRA"],"probeSummary":{"worstTotalMs":105,"ttfbMs":20,"totalMs":105}},
 {"ip":"203.0.113.13","eligible":true,"protected":false,"colo":"FRA","colos":["FRA"],"probeSummary":{"worstTotalMs":500,"ttfbMs":20,"totalMs":500}}
]
JSON
sl="$(cfip_vt_select_shortlist "$(cat "$tmp/coarse.json")" 2 '["LHR"]')"
json_assert "$sl" 'length==2 and .[0]=="203.0.113.10" and (.[1]=="203.0.113.11")' "shortlist prioritizes protected then in-window anchor colo"
cols="$(cfip_vt_anchor_colos "$(cat "$tmp/coarse.json")")"
json_assert "$cols" '.==["FRA"]' "anchorColos only from eligible DNS Anchor candidates"

# --- Review samples: median/flaky/failure/low-confidence fallback. --------
# Deterministic probe double driven by MOCK_SEQ / MOCK_FAIL_AT / MOCK_DIR.
export MOCK_DIR="$tmp"
cfip_vp_probe_targets() {
    local ip="$1" family="$2" timeout_s="${3:-5}"
    local n=0 line total="100" ok="true"
    [[ -f "$MOCK_DIR/seq" ]] && n="$(wc -l <"$MOCK_DIR/seq" | tr -d ' ')"
    printf '%s\n' "$n" >>"$MOCK_DIR/seq"
    total="$(sed -n "$((n+1))p" "$MOCK_DIR/totals" 2>/dev/null || printf 100)"
    [[ -z "$total" ]] && total=100
    if [[ "${MOCK_FAIL_AT:-0}" == "$((n+1))" ]]; then ok=false; fi
    jsonq -cn --arg ip "$ip" --argjson ok "$ok" --argjson total "$total" --argjson timeout "$timeout_s" '
      if $ok then {ip:$ip,success:true,errorClass:"none",totalMs:$total,connectMs:($total/4),tlsMs:0,ttfbMs:($total/5),executorFailure:false,colo:"LHR",colos:["LHR"],targetResults:[]}
      else {ip:$ip,success:false,errorClass:"timeout",totalMs:$total,connectMs:0,tlsMs:0,ttfbMs:0,executorFailure:false,colo:null,colos:[],targetResults:[]} end'
}
cfip_vp_remaining_seconds() {
    if [[ -n "${MOCK_REMAIN_SEQ:-}" && -s "$MOCK_REMAIN_SEQ" ]]; then
        local v; v="$(head -n1 "$MOCK_REMAIN_SEQ")"; sed -i '1d' "$MOCK_REMAIN_SEQ"; [[ -n "$v" ]] && { printf '%s' "$v"; return; }
    fi
    printf '%s' "${MOCK_REMAIN:-100}"
}
one_candidate='[{"ip":"203.0.113.10","family":"ipv4","eligible":true,"protected":false,"probeSummary":{"totalMs":100,"worstTotalMs":100,"ttfbMs":20,"successCount":1,"probeCount":1},"probes":[{"success":true,"totalMs":100,"ttfbMs":20}]}]'

# --- Coarse probe reads the candidate file from stdin. --------------------
cat >"$tmp/coarse-in.json" <<'JSON'
[{"ip":"203.0.113.40","family":"ipv4"},{"ip":"203.0.113.41","family":"ipv4"}]
JSON
cfip_vt_coarse_probe "$tmp/coarse-in.json" "$tmp/coarse-out.json" 2 2
json_assert "$(cat "$tmp/coarse-out.json")" 'length==2 and (map(.ip)|sort)==["203.0.113.40","203.0.113.41"]' "coarse probe reads candidate JSON from the input file"
printf '%s\n' "$one_candidate" >"$tmp/one.json"

# Stable: 3 passing samples, median total 110, worst 120.
: >"$tmp/seq"; printf '110\n120\n' >"$tmp/totals"
CFIP_VT_REVIEW_EXTRA=2 cfip_vt_review_shortlist "$tmp/one.json" '["203.0.113.10"]' 5 "$tmp/rv-stable.json"
json_assert "$(cat "$tmp/rv-stable.json")" '.[0].reviewed==true and .[0].eligible==true and .[0].lowConfidence==false and .[0].review.flaky==false and .[0].review.sampleCount==3 and .[0].review.median.totalMs==110 and .[0].review.worst.totalMs==120 and .[0].selectionState=="reviewed"' "3-sample review records median and worst"

# Flaky: all pass but spread exceeds threshold; stays eligible, sorted later.
: >"$tmp/seq"; printf '100\n300\n' >"$tmp/totals"
CFIP_VT_REVIEW_EXTRA=2 cfip_vt_review_shortlist "$tmp/one.json" '["203.0.113.10"]' 5 "$tmp/rv-flaky.json"
json_assert "$(cat "$tmp/rv-flaky.json")" '.[0].reviewed==true and .[0].eligible==true and .[0].review.flaky==true and .[0].probeSummary.stable==false' "spread marks reviewed candidate flaky, not dropped"

# Failure in extra sample: not eligible as final.
: >"$tmp/seq"; printf '110\n120\n' >"$tmp/totals"
export MOCK_FAIL_AT=2
CFIP_VT_REVIEW_EXTRA=2 cfip_vt_review_shortlist "$tmp/one.json" '["203.0.113.10"]' 5 "$tmp/rv-fail.json"
unset MOCK_FAIL_AT
json_assert "$(cat "$tmp/rv-fail.json")" '.[0].reviewed==true and .[0].eligible==false and .[0].review.flaky==true and .[0].selectionState=="review_failed" and .[0].review.errorClass=="timeout"' "failed review sample cannot become final"

# Partial budget: one extra completes then budget ends -> low confidence,
# still an eligible fallback, and explicitly not reviewed.
: >"$tmp/seq"; printf '100\n110\n' >"$tmp/totals"; printf '100\n100\n0\n' >"$tmp/remains"
MOCK_REMAIN_SEQ="$tmp/remains" CFIP_VT_REVIEW_EXTRA=2 cfip_vt_review_shortlist "$tmp/one.json" '["203.0.113.10"]' 5 "$tmp/rv-partial.json"
json_assert "$(cat "$tmp/rv-partial.json")" '.[0].reviewed==false and .[0].eligible==true and .[0].lowConfidence==true and .[0].selectionState=="low_confidence" and .[0].review.errorClass=="review_budget_skipped" and .[0].review.sampleCount==2' "partial review budget preserves low-confidence fallback"

# Two shortlisted candidates, budget never allows review: both survive as
# unreviewed fallback; the non-shortlisted coarse pass candidate survives too.
cat >"$tmp/two.json" <<'JSON'
[
 {"ip":"203.0.113.10","family":"ipv4","eligible":true,"protected":true,"probeSummary":{"totalMs":100,"ttfbMs":20},"probes":[{"success":true,"totalMs":100}]},
 {"ip":"203.0.113.11","family":"ipv4","eligible":true,"protected":false,"probeSummary":{"totalMs":120,"ttfbMs":20},"probes":[{"success":true,"totalMs":120}]},
 {"ip":"203.0.113.12","family":"ipv4","eligible":true,"protected":false,"probeSummary":{"totalMs":130,"ttfbMs":20},"probes":[{"success":true,"totalMs":130}]}
]
JSON
: >"$tmp/seq"; MOCK_REMAIN=0 cfip_vt_review_shortlist "$tmp/two.json" '["203.0.113.10"]' 5 "$tmp/rv-none.json"
json_assert "$(cat "$tmp/rv-none.json")" 'length==3 and ([.[]|select(.reviewed==false and .lowConfidence==true and .eligible==true)]|length)==3' "unreviewed coarse candidates are retained, never dropped wholesale"
cfip_vt_apply_flaky_penalty "$tmp/rv-none.json" "$tmp/pen-none.json"
json_assert "$(cat "$tmp/pen-none.json")" 'all(.[]; .rankingEligible==true and .lowConfidence==true and .probeSummary.stable==false)' "unreviewed candidates stay usable but low confidence"

# --- Native generic ranking: reviewed class, colo window, hard constraint. -
cat >"$tmp/rank.json" <<'JSON'
[
 {"ip":"203.0.113.21","eligible":true,"reviewed":true,"colo":"FRA","colos":["FRA"],"review":{"flaky":false},"probeSummary":{"worstTotalMs":90,"ttfbMs":20,"failureRate":0}},
 {"ip":"203.0.113.22","eligible":true,"reviewed":true,"colo":"LHR","colos":["LHR"],"review":{"flaky":false},"probeSummary":{"worstTotalMs":100,"ttfbMs":20,"failureRate":0}},
 {"ip":"203.0.113.23","eligible":true,"reviewed":true,"colo":"LHR","colos":["LHR"],"review":{"flaky":true},"probeSummary":{"worstTotalMs":50,"ttfbMs":10,"failureRate":0}},
 {"ip":"203.0.113.24","eligible":true,"reviewed":false,"lowConfidence":true,"colo":"LHR","colos":["LHR"],"probeSummary":{"worstTotalMs":60,"ttfbMs":10,"failureRate":0}},
 {"ip":"203.0.113.25","eligible":false,"reviewed":true,"colo":"LHR","probeSummary":{"worstTotalMs":10,"ttfbMs":1}}
]
JSON
CFIP_ANCHOR_COLOS_JSON='["LHR"]' CFIP_SPEEDTEST_CFCOLO='' cfip_native_rank "$tmp/rank.json" "$tmp/ranked.json"
json_assert "$(cat "$tmp/ranked.json")" 'map(.ip)==["203.0.113.22","203.0.113.21","203.0.113.23","203.0.113.24"]' "ranking prefers stable, then anchor colo inside latency window, flaky/unreviewed later"
CFIP_ANCHOR_COLOS_JSON='["LHR"]' CFIP_SPEEDTEST_CFCOLO='FRA' cfip_native_rank "$tmp/rank.json" "$tmp/ranked-hard.json"
json_assert "$(cat "$tmp/ranked-hard.json")" 'map(.ip)==["203.0.113.21"]' "explicit speedtest_cfcolo remains a hard filter and disables auto colo preference"

# --- Adaptive scheduler: protected injection/expansion/unplaced failure. ---
cat >"$tmp/adaptive-input.json" <<'JSON'
[{"ip":"203.0.113.31","family":"ipv4","cfstRank":1,"sources":["cfst"]},
 {"ip":"203.0.113.32","family":"ipv4","cfstRank":2,"sources":["cfst"]},
 {"ip":"203.0.113.33","family":"ipv4","cfstRank":3,"sources":["rill"]},
 {"ip":"203.0.113.34","family":"ipv4","cfstRank":4,"sources":["cfst"]},
 {"ip":"203.0.113.35","family":"ipv4","cfstRank":5,"sources":["cfst"]}]
JSON
cat >"$tmp/adaptive-prot.json" <<'JSON'
[{"ip":"198.51.100.10","family":"ipv4","origin":"dns-anchor","dnsAnchor":true,"anchorDomain":"a.example"},
 {"ip":"198.51.100.11","family":"ipv4","origin":"dns-anchor","dnsAnchor":true,"anchorDomain":"a.example"},
 {"ip":"198.51.100.12","family":"ipv4","origin":"current-selected"},
 {"ip":"198.51.100.13","family":"ipv4","origin":"dns-anchor","dnsAnchor":true,"anchorDomain":"a.example"},
 {"ip":"198.51.100.14","family":"ipv4","origin":"dns-anchor","dnsAnchor":true,"anchorDomain":"a.example"},
 {"ip":"198.51.100.15","family":"ipv4","origin":"dns-anchor","dnsAnchor":true,"anchorDomain":"a.example"}]
JSON
export CFIP_IP_COUNT=2 CFIP_VALIDATION_TARGETS_FINGERPRINT='abc123' CFIP_DNS_RESOLVER='203.0.113.53'
export CFIP_ADAPTIVE_MIN_PROBE_COUNT=2 CFIP_ADAPTIVE_MAX_PROBE_COUNT=4 CFIP_ADAPTIVE_MEASUREMENT_ENABLED=true CFIP_ADAPTIVE_MEASUREMENT_MODE=shadow
# Fits under max=4 with no protected entries.
CFIP_PROTECTED_CANDIDATES_JSON='[]' cfip_adaptive_prepare_probe_input "$tmp/adaptive-input.json" "$tmp/probe-input-0.json" "$tmp/plan-0.json" || fail "adaptive plan without protection"
# 6 protected > max 4: controlled failure, every unplaced protected recorded.
if CFIP_PROTECTED_CANDIDATES_JSON="$(cat "$tmp/adaptive-prot.json")" cfip_adaptive_prepare_probe_input "$tmp/adaptive-input.json" "$tmp/probe-input-fail.json" "$tmp/plan-fail.json"; then fail "accepted protected capacity overflow"; fi
json_assert "$(cat "$tmp/plan-fail.json")" '.success==false and .error=="protected_candidates_unplaced" and .protectedCount==6 and .effectiveMax==4 and (.protectedUnplaced|length)==2' "protected overflow is a controlled failure with unplaced records"
# 3 protected + 5 normal with max 4: expand k to protected count? 3 <= planned k 2 => k=3; protected all present first.
head -c 0 /dev/null
jsonq '.[0:3]' "$tmp/adaptive-prot.json" >"$tmp/prot3.json"
CFIP_PROTECTED_CANDIDATES_JSON="$(cat "$tmp/prot3.json")" cfip_adaptive_prepare_probe_input "$tmp/adaptive-input.json" "$tmp/probe-input-3.json" "$tmp/plan-3.json" || fail "adaptive plan with 3 protected"
json_assert "$(cat "$tmp/plan-3.json")" '.success==true and .plannedK==2 and .selectedK==3 and .protectedExpanded==true and .protectedCount==3 and .protectedUnplaced==[] and (.selectedIps[0:3]|sort)==(["198.51.100.10","198.51.100.11","198.51.100.12"]|sort)' "protected set expands effective k and is never truncated"
json_assert "$(cat "$tmp/probe-input-3.json")" 'map(.ip)[0:3]==["198.51.100.10","198.51.100.11","198.51.100.12"]' "protected candidates enter probe input first"

# Context fingerprint changes when targets/resolver change.
fp1="$(CFIP_VALIDATION_TARGETS_FINGERPRINT='abc123' CFIP_DNS_RESOLVER='203.0.113.53' cfip_adaptive_context_fingerprint)"
fp2="$(CFIP_VALIDATION_TARGETS_FINGERPRINT='def456' CFIP_DNS_RESOLVER='203.0.113.53' cfip_adaptive_context_fingerprint)"
fp3="$(CFIP_VALIDATION_TARGETS_FINGERPRINT='abc123' CFIP_DNS_RESOLVER='203.0.113.54' cfip_adaptive_context_fingerprint)"
[[ "$fp1" != "$fp2" && "$fp1" != "$fp3" ]] || fail "targets/resolver fingerprint must invalidate adaptive/Rill context"

# Cross-round colo independence: round 2 computes only from round 2 successful anchor probes.
cat >"$tmp/round1.json" <<'JSON'
[{"ip":"203.0.113.60","eligible":true,"origin":"dns-anchor","dnsAnchor":true,"colo":"lhr","colos":["LHR"]}]
JSON
cat >"$tmp/round2.json" <<'JSON'
[{"ip":"203.0.113.60","eligible":true,"origin":"dns-anchor","dnsAnchor":true,"colo":"fra","colos":["FRA"]},
 {"ip":"203.0.113.61","eligible":false,"origin":"dns-anchor","dnsAnchor":true,"colo":"lhr","colos":["LHR"]}]
JSON
json_assert "$(cfip_vt_anchor_colos "$(cat "$tmp/round1.json")")" 'sort==["LHR"]' "round 1 anchor colo comes from successful anchor only"
json_assert "$(cfip_vt_anchor_colos "$(cat "$tmp/round2.json")")" 'sort==["FRA"]' "round 2 anchor colo ignores round 1, failed anchors and history"

# Rill environment fingerprint reflects validation targets, resolver and adapter rules in generic mode.
rctx1="$(CFIP_VALIDATION_MODE=generic CFIP_VALIDATION_TARGETS_FINGERPRINT='abc123' CFIP_DNS_RESOLVER='203.0.113.53' cfip_rill_context_json)"
rctx2="$(CFIP_VALIDATION_MODE=generic CFIP_VALIDATION_TARGETS_FINGERPRINT='def456' CFIP_DNS_RESOLVER='203.0.113.53' cfip_rill_context_json)"
rctx3="$(CFIP_VALIDATION_MODE=generic CFIP_VALIDATION_TARGETS_FINGERPRINT='abc123' CFIP_DNS_RESOLVER='203.0.113.54' cfip_rill_context_json)"
jsonq -e '.validationMode=="generic" and .validationTargetsFingerprint=="abc123" and .dnsResolver=="203.0.113.53"' >/dev/null <<<"$rctx1" || fail "rill context lacks generic validation identity"
[[ "$rctx1" != "$rctx2" && "$rctx1" != "$rctx3" ]] || fail "rill context must change with targets/resolver"
legacy_ctx="$(CFIP_VALIDATION_MODE=legacy CFIP_TARGET_DOMAINS='a.example' cfip_rill_context_json)"
jsonq -e '.normalizedTargetDomains==["a.example"] and (has("validationMode")|not)' >/dev/null <<<"$legacy_ctx" || fail "legacy rill context shape changed"

printf 'PASS generic target filtering, protected capacity, review confidence, round colo and native ranking\n'
