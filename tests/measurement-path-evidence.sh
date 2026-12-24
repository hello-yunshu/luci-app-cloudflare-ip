#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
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
jsonq -e '.success==true and .errorClass=="none" and .httpCode==200 and .curlExit==0 and
  .connectMs==10 and .tlsMs==20 and .ttfbMs==30 and .totalMs==40 and
  .remoteIp=="104.16.132.229" and .expectedIp=="104.16.132.229" and
  .pathEvidence=="connected-address" and .pathInterventionSuspected==false' <<<"$match" >/dev/null
grep -Fq '%{remote_ip}' "$CFIP_FAKE_CURL_ARGS"
if cfip_probe_record_path_blocked "$match"; then
    echo 'FAIL matching remote IP was marked as path intervention' >&2; exit 1
else
    [[ $? -eq 1 ]]
fi
jsonq -cn --argjson p "$match" '{schemaVersion:2,validated:true,probes:[$p]}' >"$TMP/match.json"
expect_clear "$TMP/match.json"

# Even HTTP 200 cannot make a different connected address an eligible probe.
export CFIP_FAKE_CURL_OUTPUT='200,0.011,0.021,0.031,0.041,198.51.100.20'
mismatch="$(cfip_probe_one 104.16.132.229 www.cloudflare.com ipv4 5)"
jsonq -e '.success==false and .httpCode==200 and .remoteIp=="198.51.100.20" and
  .expectedIp=="104.16.132.229" and .pathEvidence=="connected-address" and
  .pathInterventionSuspected==true and .errorClass=="measurement_path_intervention" and
  .connectMs==11 and .tlsMs==21 and .ttfbMs==31 and .totalMs==41' <<<"$mismatch" >/dev/null
cfip_probe_record_path_blocked "$mismatch"
jsonq -cn --argjson p "$mismatch" '[{ip:"104.16.132.229",family:"ipv4",eligible:true,probes:[$p]}]' >"$TMP/mismatch-candidates.json"
cfip_probe_records_path_blocked "$TMP/mismatch-candidates.json"
printf '%s\n' '[{"success":true},{"errorClass":"measurement_path_intervention"}]' >"$TMP/any-candidate.json"
cfip_probe_records_path_blocked "$TMP/any-candidate.json"
printf '%s\n' '{"pathInterventionSuspected":true,"probes":[{"success":false,"errorClass":"timeout"}]}' >"$TMP/parent-blocked.json"
cfip_probe_records_path_blocked "$TMP/parent-blocked.json"
printf '%s' "$mismatch" >"$TMP/mismatch-probe.json"
cfip_probe_records_path_blocked "$TMP/mismatch-probe.json"
cfip_probe_candidate_record '{"ip":"104.16.132.229","family":"ipv4","cfstRank":1}' \
    www.cloudflare.com 5 "$TMP/mismatch-record.json"
jsonq -e '.eligible==false and .probes[0].success==false and
  .probes[0].errorClass=="measurement_path_intervention" and
  .probeSummary.probeCount==1 and .probeSummary.successCount==0' "$TMP/mismatch-record.json" >/dev/null

# IPv6 textual variants are compared after the repository's canonical expansion.
export CFIP_FAKE_CURL_OUTPUT='200,0.010,0.020,0.030,0.040,2606:4700:0:0:0:0:6810:84E5'
cfip_probe_one 2606:4700::6810:84e5 www.cloudflare.com ipv6 5 |
    jsonq -e '.success==true and .pathEvidence=="connected-address" and .pathInterventionSuspected==false' >/dev/null

# Old five-field curl fixtures have no remote address: unavailable evidence is
# neither a mismatch nor proof of a direct path, and normal success is retained.
export CFIP_FAKE_CURL_OUTPUT='200,0.010,0.020,0.030,0.040'
legacy="$(cfip_probe_one 104.16.132.229 www.cloudflare.com ipv4 5)"
jsonq -e '.success==true and .errorClass=="none" and .httpCode==200 and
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
printf '%s\n' '[{"ip":"104.16.132.229","family":"ipv4"}]' >"$TMP/legacy-candidate.json"
expect_clear "$TMP/legacy-candidate.json"
printf '%s\n' '{"success":false,"errorClass":"timeout","curlExit":28}' >"$TMP/ordinary-timeout.json"
expect_clear "$TMP/ordinary-timeout.json"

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

# R3: only definite exclusions may clear a rule. Address exclusion needs the
# current candidate context; without it, and for source/unknown matches, the
# rule remains possible intervention. These call the real parsers directly.
RULE_CASE_FAILURES=0
rule_case() {
    local expected="$1" name="$2" kind="$3" fixture="$4" candidates="${5:-}" actual
    if [[ "$kind" == iptables ]]; then
        if CFIP_MEASUREMENT_CANDIDATE_IPS="$candidates" CFIP_MEASUREMENT_CANDIDATE_IP='' CFIP_MEASUREMENT_CANDIDATES='' \
            CFIP_MEASUREMENT_CANDIDATES_FILE='' CFIP_PROBE_INPUT_FILE='' CFIP_INPUT_POOL_FILE='' CFIP_SELECTED_FILE='' CFIP_PROBED_FILE='' \
            cfip_measurement_parse_iptables_nat <<<"$fixture"; then actual=0; else actual=$?; fi
    else
        if CFIP_MEASUREMENT_CANDIDATE_IPS="$candidates" CFIP_MEASUREMENT_CANDIDATE_IP='' CFIP_MEASUREMENT_CANDIDATES='' \
            CFIP_MEASUREMENT_CANDIDATES_FILE='' CFIP_PROBE_INPUT_FILE='' CFIP_INPUT_POOL_FILE='' CFIP_SELECTED_FILE='' CFIP_PROBED_FILE='' \
            cfip_measurement_parse_nft_ruleset <<<"$fixture"; then actual=0; else actual=$?; fi
    fi
    if [[ "$actual" -ne "$expected" ]]; then
        echo "FAIL rule case $name: expected rc=$expected got rc=$actual" >&2
        RULE_CASE_FAILURES=$((RULE_CASE_FAILURES+1))
    else
        printf 'ok rule case %s rc=%s\n' "$name" "$actual"
    fi
}

rule_case 1 'iptables-negated-dport443' iptables \
    '-A OUTPUT -p tcp ! --dport 443 -j REDIRECT --to-ports 7890'
rule_case 0 'iptables-negated-dport80-still-https' iptables \
    '-A OUTPUT -p tcp ! --dport 80 -j REDIRECT --to-ports 7890'
rule_case 1 'iptables-icmp-redirect' iptables \
    '-A OUTPUT -p icmp -j REDIRECT --to-ports 7890'
rule_case 1 'iptables-negated-tcp' iptables \
    '-A OUTPUT ! -p tcp --dport 443 -j REDIRECT --to-ports 7890'
rule_case 0 'iptables-range-includes443' iptables \
    '-A OUTPUT -p tcp --dport 400:450 -j REDIRECT --to-ports 7890'
rule_case 1 'iptables-range-excludes443' iptables \
    '-A OUTPUT -p tcp --dport 400:440 -j REDIRECT --to-ports 7890'
rule_case 1 'iptables-cross-table-same-chain' iptables \
    '*mangle
:OUTPUT ACCEPT
:CFI-SHARED -
-A OUTPUT -p tcp --dport 443 -j CFI-SHARED
COMMIT
*nat
:OUTPUT ACCEPT
:CFI-SHARED -
-A CFI-SHARED -p tcp --dport 443 -j REDIRECT --to-ports 7890
COMMIT'
rule_case 1 'iptables-destination-other-address' iptables \
    '-A OUTPUT -p tcp --dport 443 -d 198.51.100.20 -j REDIRECT --to-ports 7890' \
    '104.16.132.229'
rule_case 1 'iptables-negated-destination-candidate' iptables \
    '-A OUTPUT -p tcp --dport 443 ! -d 104.16.132.229 -j REDIRECT --to-ports 7890' \
    '104.16.132.229'
rule_case 1 'iptables-destination-other-cidr' iptables \
    '-A OUTPUT -p tcp --dport 443 -d 198.51.100.0/24 -j REDIRECT --to-ports 7890' \
    '104.16.132.229'
rule_case 0 'iptables-destination-without-candidate-context' iptables \
    '-A OUTPUT -p tcp --dport 443 -d 198.51.100.20 -j REDIRECT --to-ports 7890'
rule_case 0 'iptables-destination-includes-one-candidate' iptables \
    '-A OUTPUT -p tcp --dport 443 -d 104.16.132.0/24 -j REDIRECT --to-ports 7890' \
    '104.16.132.229,198.51.100.20'
rule_case 1 'iptables-unrelated-v4-destination-with-v6-candidate' iptables \
    '-A OUTPUT -p tcp --dport 443 -d 198.51.100.20 -j REDIRECT --to-ports 7890' \
    '104.16.132.229,2400:cb00::1'
rule_case 0 'iptables-source-is-not-candidate-destination' iptables \
    '-A OUTPUT -p tcp --dport 443 -s 198.51.100.20 -j REDIRECT --to-ports 7890' \
    '104.16.132.229'
rule_case 0 'iptables-related-output-redirect' iptables \
    '-A OUTPUT -p tcp --dport 443 -j REDIRECT --to-ports 7890'
rule_case 1 'iptables-ipv6-only-candidate-not-in-ip4-nat' iptables \
    '-A OUTPUT -p tcp --dport 443 -d 2606:4700::/32 -j REDIRECT --to-ports 7890' \
    '2400:cb00::1,2400:cb00::2'
rule_case 0 'iptables-ipv6-destination-unknown-for-mixed-candidates' iptables \
    '-A OUTPUT -p tcp --dport 443 -d 2606:4700::/32 -j REDIRECT --to-ports 7890' \
    '104.16.132.229,2606:4700:1::1'
rule_case 1 'iptables-destination-mac-no-safe-exclusion' iptables \
    '-A OUTPUT -p tcp --dport 443 -d 104.16.132.229 -m mac --mac-source 00:11:22:33:44:55 -j REDIRECT --to-ports 7890' \
    '198.51.100.20'
rule_case 0 'iptables-destination-mac-unknown-stays-possible' iptables \
    '-A OUTPUT -p tcp --dport 443 -d 104.16.132.229 -m mac --mac-source 00:11:22:33:44:55 -j REDIRECT --to-ports 7890' \
    '104.16.132.229'

rule_case 1 'nft-negated-dport443' nft \
    'table ip nat {
 chain output {
  type nat hook output priority -100;
  tcp dport != 443 redirect to :7890;
 }
}'
rule_case 0 'nft-negated-dport80-still-https' nft \
    'table ip nat {
 chain output {
  type nat hook output priority -100;
  tcp dport != 80 redirect to :7890;
 }
}'
rule_case 0 'nft-range-includes443' nft \
    'table ip nat {
 chain output {
  type nat hook output priority -100;
  tcp dport 400-450 redirect to :7890;
 }
}'
rule_case 1 'nft-range-excludes443' nft \
    'table ip nat {
 chain output {
  type nat hook output priority -100;
  tcp dport 400-440 redirect to :7890;
 }
}'
rule_case 1 'nft-cross-family-same-chain' nft \
    'table ip nat {
 chain output {
  type nat hook output priority -100;
  tcp dport 443 jump cfi-shared
 }
 chain cfi-shared {
  tcp dport 443 accept;
 }
}
table ip6 nat {
 chain output {
  type nat hook output priority -100;
  tcp dport 443 accept;
 }
 chain cfi-shared {
  tcp dport 443 redirect to :7890;
 }
}'
rule_case 1 'nft-cross-table-same-chain' nft \
    'table ip nat {
 chain output {
  type nat hook output priority -100;
  tcp dport 443 jump cfi-shared
 }
 chain cfi-shared {
  tcp dport 443 accept;
 }
}
table ip other {
 chain cfi-shared {
  tcp dport 443 redirect to :7890;
 }
}'
rule_case 1 'nft-destination-other-address' nft \
    'table ip nat {
 chain output {
  type nat hook output priority -100;
  tcp dport 443 ip daddr 198.51.100.20 redirect to :7890;
 }
}' \
    '104.16.132.229'
rule_case 1 'nft-negated-destination-candidate' nft \
    'table ip nat {
 chain output {
  type nat hook output priority -100;
  tcp dport 443 ip daddr != 104.16.132.229 redirect to :7890;
 }
}' \
    '104.16.132.229'
rule_case 0 'nft-destination-without-candidate-context' nft \
    'table ip nat {
 chain output {
  type nat hook output priority -100;
  tcp dport 443 ip daddr 198.51.100.20 redirect to :7890;
 }
}'
rule_case 0 'nft-source-is-not-candidate-destination' nft \
    'table ip nat {
 chain output {
  type nat hook output priority -100;
  tcp dport 443 ip saddr 198.51.100.20 redirect to :7890;
 }
}' \
    '104.16.132.229'
rule_case 0 'nft-ipv6-destination-not-decoded-stays-possible' nft \
    'table ip6 nat {
 chain output {
  type nat hook output priority -100;
  tcp dport 443 ip6 daddr 2606:4700::1111 redirect to :7890;
 }
}' \
    '2400:cb00::1'
rule_case 0 'nft-unknown-named-address-set' nft \
    'table ip nat {
 chain output {
  type nat hook output priority -100;
  tcp dport 443 ip daddr @cfi_bypass redirect to :7890;
 }
}' \
    '104.16.132.229'
rule_case 0 'nft-destination-set-with-unknown-range' nft \
    'table ip nat {
 chain output {
  type nat hook output priority -100;
  tcp dport 443 ip daddr { 198.51.100.20, 104.16.132.1-104.16.132.254 } redirect to :7890;
 }
}' \
    '104.16.132.229'
rule_case 1 'iptables-equals-form-unrelated-port' iptables \
    '-A OUTPUT -p tcp --dport=80 -j REDIRECT --to-ports 7890'

# Candidate files permit exclusion only for a complete, definitely unrelated
# set. Partial/corrupt context always remains possible.
printf '%s\n' 'not json' >"$TMP/bad-candidates.json"
printf '%s\n' '[{"ip":"104.16.132.229"}]' >"$TMP/other-candidates.json"
printf '%s\n' '[{"ip":"104.16.132.229"},{"ip":"198.51.100.20"}]' >"$TMP/mixed-candidates.json"
for context_spec in valid-other:1 valid-mixed:0 bad-json:0 missing-file:0 incomplete-record:0; do
    context_kind="${context_spec%:*}"; expected="${context_spec##*:}"
    case "$context_kind" in
        valid-other) candidate_file="$TMP/other-candidates.json" ;;
        valid-mixed) candidate_file="$TMP/mixed-candidates.json" ;;
        bad-json) candidate_file="$TMP/bad-candidates.json" ;;
        missing-file) candidate_file="$TMP/does-not-exist.json" ;;
        incomplete-record) printf '%s\n' '[{"ip":"104.16.132.229"},{"family":"ipv4"}]' >"$TMP/incomplete-candidates.json"; candidate_file="$TMP/incomplete-candidates.json" ;;
    esac
    if CFIP_MEASUREMENT_CANDIDATE_IPS='' CFIP_MEASUREMENT_CANDIDATE_IP='' CFIP_MEASUREMENT_CANDIDATES='' \
        CFIP_MEASUREMENT_CANDIDATES_FILE="$candidate_file" CFIP_PROBE_INPUT_FILE='' CFIP_INPUT_POOL_FILE='' \
        CFIP_SELECTED_FILE='' CFIP_PROBED_FILE='' cfip_measurement_parse_iptables_nat <<< \
        '-A OUTPUT -p tcp --dport 443 -d 198.51.100.20 -j REDIRECT --to-ports 7890'; then actual=0; else actual=$?; fi
    if [[ "$actual" -eq "$expected" ]]; then
        printf 'ok candidate-context-%s rc=%s\n' "$context_kind" "$actual"
    else
        echo "FAIL candidate-context-$context_kind expected rc=$expected got rc=$actual" >&2
        RULE_CASE_FAILURES=$((RULE_CASE_FAILURES+1))
    fi
done

# Missing tools are not evidence; a tool that exists but cannot provide the
# inventory is unknown (2), not a clean bill of health.
if PATH=/nonexistent /bin/bash -c 'source "$1"; cfip_measurement_path_rule_suspected' _ \
    "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"; then
    echo 'FAIL missing rule tools reported intervention' >&2; exit 1
else
    tool_missing_rc=$?
    [[ "$tool_missing_rc" -eq 1 ]] || { echo "FAIL missing rule tools rc=$tool_missing_rc" >&2; exit 1; }
fi
if bash -c 'source "$1"; nft(){ return 1; }; iptables-save(){ return 1; }; cfip_measurement_path_rule_suspected' _ \
    "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/observe.sh"; then
    echo 'FAIL unreadable rule inventory reported intervention instead of unknown' >&2; exit 1
else
    inventory_rc=$?
    [[ "$inventory_rc" -eq 2 ]] || { echo "FAIL unreadable rule inventory rc=$inventory_rc (expected 2)" >&2; exit 1; }
fi

if [[ "$RULE_CASE_FAILURES" -ne 0 ]]; then
    echo "FAIL $RULE_CASE_FAILURES R3 rule parser cases" >&2
    exit 1
fi

echo 'PASS measurement path evidence: match, mismatch, IPv6, legacy unavailable, aggregation, scoped rule parsing and fail-closed file status'
