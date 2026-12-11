#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
export CFIP_FAKE_CURL_ARGS="$TMP/curl-args"
cat >"$TMP/bin/curl" <<'CURL'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CFIP_FAKE_CURL_ARGS"
printf '%s' "$CFIP_FAKE_CURL_OUTPUT"
CURL
chmod +x "$TMP/bin/curl"
PATH="$TMP/bin:$PATH"
export PATH
CFIP_RUN_ID=path-evidence-test
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/source.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"
cfip_deadline_remaining(){ printf 60; }

expect_clear() {
    local file="$1" rc
    if cfip_probe_records_path_blocked "$file"; then
        echo 'FAIL path helper reported an unexpected intervention' >&2
        exit 1
    else
        rc=$?
        [[ "$rc" -eq 1 ]] || { echo "FAIL path helper clear rc=$rc for $file" >&2; exit 1; }
    fi
}

expect_unknown() {
    local file="$1" rc
    if cfip_probe_records_path_blocked "$file"; then
        echo 'FAIL path helper reported an intervention for an unreadable result' >&2
        exit 1
    else
        rc=$?
        [[ "$rc" -eq 2 ]] || { echo "FAIL path helper rc=$rc for unreadable $file" >&2; exit 1; }
    fi
}

# A matching connected address preserves HTTP 200 success and existing metrics.
export CFIP_FAKE_CURL_OUTPUT='200,0.010,0.020,0.030,0.040,104.16.132.229'
match="$(cfip_probe_one 104.16.132.229 www.cloudflare.com ipv4 5)"
jq -e '.success==true and .errorClass=="none" and .httpCode==200 and .curlExit==0 and
  .connectMs==10 and .tlsMs==20 and .ttfbMs==30 and .totalMs==40 and
  .remoteIp=="104.16.132.229" and .expectedIp=="104.16.132.229" and
  .pathEvidence=="connected-address" and .pathInterventionSuspected==false' <<<"$match" >/dev/null
grep -Fq '%{remote_ip}' "$CFIP_FAKE_CURL_ARGS"
if cfip_probe_record_path_blocked "$match"; then
    echo 'FAIL matching remote IP was marked as path intervention' >&2; exit 1
else
    [[ $? -eq 1 ]]
fi
jq -cn --argjson p "$match" '{schemaVersion:2,validated:true,probes:[$p]}' >"$TMP/match.json"
expect_clear "$TMP/match.json"

# Even HTTP 200 cannot make a different connected address an eligible probe.
export CFIP_FAKE_CURL_OUTPUT='200,0.011,0.021,0.031,0.041,198.51.100.20'
mismatch="$(cfip_probe_one 104.16.132.229 www.cloudflare.com ipv4 5)"
jq -e '.success==false and .httpCode==200 and .remoteIp=="198.51.100.20" and
  .expectedIp=="104.16.132.229" and .pathEvidence=="connected-address" and
  .pathInterventionSuspected==true and .errorClass=="measurement_path_intervention" and
  .connectMs==11 and .tlsMs==21 and .ttfbMs==31 and .totalMs==41' <<<"$mismatch" >/dev/null
cfip_probe_record_path_blocked "$mismatch"
jq -cn --argjson p "$mismatch" '[{ip:"104.16.132.229",family:"ipv4",eligible:true,probes:[$p]}]' >"$TMP/mismatch-candidates.json"
cfip_probe_records_path_blocked "$TMP/mismatch-candidates.json"
printf '%s\n' '[{"success":true},{"errorClass":"measurement_path_intervention"}]' >"$TMP/any-candidate.json"
cfip_probe_records_path_blocked "$TMP/any-candidate.json"
printf '%s\n' '{"pathInterventionSuspected":true,"probes":[{"success":false,"errorClass":"timeout"}]}' >"$TMP/parent-blocked.json"
cfip_probe_records_path_blocked "$TMP/parent-blocked.json"
printf '%s' "$mismatch" >"$TMP/mismatch-probe.json"
cfip_probe_records_path_blocked "$TMP/mismatch-probe.json"
cfip_probe_candidate_record '{"ip":"104.16.132.229","family":"ipv4","cfstRank":1}' \
    www.cloudflare.com 5 "$TMP/mismatch-record.json"
jq -e '.eligible==false and .probes[0].success==false and
  .probes[0].errorClass=="measurement_path_intervention" and
  .probeSummary.probeCount==1 and .probeSummary.successCount==0' "$TMP/mismatch-record.json" >/dev/null

# IPv6 textual variants are compared after the repository's canonical expansion.
export CFIP_FAKE_CURL_OUTPUT='200,0.010,0.020,0.030,0.040,2606:4700:0:0:0:0:6810:84E5'
cfip_probe_one 2606:4700::6810:84e5 www.cloudflare.com ipv6 5 |
    jq -e '.success==true and .pathEvidence=="connected-address" and .pathInterventionSuspected==false' >/dev/null

# Old five-field curl fixtures have no remote address: unavailable evidence is
# neither a mismatch nor proof of a direct path, and normal success is retained.
export CFIP_FAKE_CURL_OUTPUT='200,0.010,0.020,0.030,0.040'
legacy="$(cfip_probe_one 104.16.132.229 www.cloudflare.com ipv4 5)"
jq -e '.success==true and .errorClass=="none" and .httpCode==200 and
  .remoteIp=="" and .expectedIp=="104.16.132.229" and
  .pathEvidence=="unavailable" and .pathInterventionSuspected==false' <<<"$legacy" >/dev/null
printf '%s' "$legacy" >"$TMP/legacy-probe.json"
expect_clear "$TMP/legacy-probe.json"

printf '%s\n' 'not json' >"$TMP/malformed.json"
expect_unknown "$TMP/missing.json"
expect_unknown "$TMP/malformed.json"
: >"$TMP/empty.json"
expect_unknown "$TMP/empty.json"
printf '%s\n' '[]' >"$TMP/no-records.json"
expect_clear "$TMP/no-records.json"
printf '%s\n' '{}' >"$TMP/empty-object.json"
expect_unknown "$TMP/empty-object.json"
if cfip_probe_record_path_blocked '{}'; then exit 1; else [[ $? -eq 2 ]]; fi
printf '%s\n' '{"probes":[]}' >"$TMP/empty-probes.json"
expect_clear "$TMP/empty-probes.json"
printf '%s\n' '[null]' >"$TMP/invalid-record.json"
expect_unknown "$TMP/invalid-record.json"
printf '%s\n' '{"probes":{}}' >"$TMP/invalid-probes.json"
expect_unknown "$TMP/invalid-probes.json"

# Narrow OUTPUT-rule diagnosis: relevant HTTPS REDIRECT blocks; PREROUTING,
# other ports and unrelated chains are not treated as proof.
if CFIP_MEASUREMENT_RULE_FIXTURE='-A PREROUTING -p tcp --dport 443 -j REDIRECT --to-ports 1234' \
    bash -c 'source "$1"; cfip_measurement_path_rule_suspected' _ "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"; then
    echo 'FAIL PREROUTING rule treated as local OUTPUT intervention' >&2; exit 1
fi
if CFIP_MEASUREMENT_RULE_FIXTURE='-A OUTPUT -p tcp --dport 80 -j REDIRECT --to-ports 1234' \
    bash -c 'source "$1"; cfip_measurement_path_rule_suspected' _ "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"; then
    echo 'FAIL port 80 rule treated as HTTPS intervention' >&2; exit 1
fi
CFIP_MEASUREMENT_RULE_FIXTURE='-A OUTPUT -p tcp --dport 443 -j REDIRECT --to-ports 7890' \
    bash -c 'source "$1"; cfip_measurement_path_rule_suspected' _ "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"

# R2: port match and REDIRECT on different rules in one chain are not joined;
# a wildcard OUTPUT redirect and a correlated custom-chain jump are relevant.
CFIP_MEASUREMENT_RULE_FIXTURE='-A OUTPUT -p tcp --dport 443 -j ACCEPT
-A OUTPUT -p tcp -j REDIRECT --to-ports 7890' \
    bash -c 'source "$1"; cfip_measurement_path_rule_suspected' _ "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh" \
    || { echo 'FAIL wildcard OUTPUT REDIRECT was excluded' >&2; exit 1; }
if CFIP_MEASUREMENT_RULE_FIXTURE='-A OUTPUT -p tcp --dport 443 -j ACCEPT
-A OUTPUT -p tcp --dport 80 -j REDIRECT --to-ports 7890' bash -c 'source "$1"; cfip_measurement_path_rule_suspected' _ "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"; then
    echo 'FAIL unrelated port 80 REDIRECT was combined with the 443 rule' >&2; exit 1
fi
CFIP_MEASUREMENT_RULE_FIXTURE=':OUTPUT ACCEPT
:CFI-MEASUREMENT -
-A OUTPUT -p tcp --dport 443 -j CFI-MEASUREMENT
-A CFI-MEASUREMENT -p tcp -j DNAT --to-destination 127.0.0.1:7890' \
    bash -c 'source "$1"; cfip_measurement_path_rule_suspected' _ "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"
if CFIP_MEASUREMENT_RULE_FIXTURE=':OUTPUT ACCEPT
:CFI-OTHER -
-A OUTPUT -p tcp --dport 443 -j ACCEPT
-A CFI-OTHER -p tcp -j REDIRECT --to-ports 7890' bash -c 'source "$1"; cfip_measurement_path_rule_suspected' _ "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"; then
    echo 'FAIL unreferenced custom chain was treated as OUTPUT path' >&2; exit 1
fi
CFIP_MEASUREMENT_NFT_FIXTURE='table ip nat {
 chain output {
  type nat hook output priority -100; policy accept;
  tcp dport 443 jump cfi-measure
 }
 chain cfi-measure {
  tcp dport 443 redirect to :7890
 }
}' bash -c 'source "$1"; cfip_measurement_path_rule_suspected' _ "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"
if CFIP_MEASUREMENT_NFT_FIXTURE='table ip nat {
 chain output { type nat hook output priority -100; tcp dport 443 accept; }
 chain unrelated { redirect to :7890; }
}' bash -c 'source "$1"; cfip_measurement_path_rule_suspected' _ "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"; then
    echo 'FAIL nft unrelated chain/rule was correlated' >&2; exit 1
fi

echo 'PASS measurement path evidence: match, mismatch, IPv6, legacy unavailable, aggregation, rule-local OUTPUT/custom-chain diagnosis and fail-closed file status'
