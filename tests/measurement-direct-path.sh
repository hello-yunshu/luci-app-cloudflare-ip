#!/usr/bin/env bash
# CFI Measurement Direct Path resolver contract.
#
# The rulesets in tests/fixtures/measurement-direct-path were produced by real
# nftables (`nft -f <file>` then `nft -j list ruleset`) in an isolated network
# namespace, so the walker is exercised against the exact JSON the kernel hands
# back, not against hand-written JSON.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
libdir="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
fixtures="$root/tests/fixtures/measurement-direct-path"
sim_fixtures="$root/tests/simulation/fixtures"
export CFIP_LIB_DIR="$libdir" CFIP_RUNTIME_DIR="$tmp/rt" CFIP_STATUS_DIR="$tmp/st"
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR"
source "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"

ip() {
    if [[ "${CFIP_TEST_NO_LEGACY:-0}" == 1 && "$1" == "--version" ]]; then return 127; fi
    if [[ -n "${CFIP_TEST_ROUTE_RULES:-}" && "$2 $3" == "rule show" ]]; then
        printf '%s\n' "$CFIP_TEST_ROUTE_RULES"; return 0
    fi
    if [[ -n "${CFIP_TEST_ROUTE_GET:-}" && "$2 $3" == "route get" ]]; then
        printf '%s\n' "$CFIP_TEST_ROUTE_GET"; return 0
    fi
    case "$2 $3" in
        "-o addr") echo "6: wan inet6 240e::1/64 scope global" ;;
        "rule show") echo "0: from all lookup local"; echo "32766: from all lookup main" ;;
        "route get")
            local target="${4:-1.1.1.1}"
            if [[ -n "${fixture_route_by_target:-}" ]]; then
                awk -v ip="$target" '$1==ip {print; found=1} END{exit(found?0:1)}' <<<"$fixture_route_by_target"
            else
                echo "$target via 192.168.1.1 dev ${fixture_device:-eth0} src 192.168.1.2"
            fi ;;
        *) : ;;
    esac
}
uci() { echo 0; }
iptables-save() { return 127; }
ip6tables-save() { return 127; }
iptables-legacy-save() { return 127; }
ip6tables-legacy-save() { return 127; }
nft() { return 1; }

cat >"$tmp/probe-exec" <<'SH'
#!/bin/sh
case "${CFIP_DP_MODE:-}" in
    identity) printf '%s:%s\n' "${CFIP_DP_UID:-0}" "${CFIP_DP_GID:-}"; exit 0 ;;
esac
exec "$@"
SH
chmod +x "$tmp/probe-exec"
CFIP_PROBE_EXEC="$tmp/probe-exec"

fail() { echo "FAIL: $*" >&2; exit 1; }

# OpenWrt builds jq without oniguruma; test()/match() abort the whole program and
# silently downgrade every run to the text fallback.
program="$(cfip_dp_compile_program)"
regex_hits="$(grep -oE '(^|[|][[:space:]]*)(test|match|capture|sub|gsub|scan|splits)\(' <<<"$program" | sort -u | tr '\n' ' ' || true)"
if [[ -n "$regex_hits" ]]; then
    fail "compile program uses jq regex functions (unsupported by OpenWrt jq): $regex_hits"
fi
scope_json="$(CFIP_MEASUREMENT_CANDIDATE_IPS='1.1.1.1, 1.1.1.2' cfip_dp_scope_json)" ||
    fail "candidate scope normalization failed"
[[ "$scope_json" == '["1.1.1.1","1.1.1.2"]' ]] || fail "unexpected scope JSON: $scope_json"

# $1 fixture name, $2 ip type, $3 candidate scope, $4 expected mode,
# $5 expected legacy value, $6 expected proven, $7 optional expected reason
expect() {
    local fixture="$1" type="${2:-ipv4}" scope want_mode="${4:-}" want_guard="${5:-}" want_proven="${6:-}" want_reason="${7:-}"
    if (( $# < 3 )) || [[ "$3" == @default ]]; then
        case "$type" in
            ipv6) scope="2606:4700::1111" ;;
            both) scope="1.1.1.1 2606:4700::1111" ;;
            *) scope="1.1.1.1" ;;
        esac
    elif [[ "$3" == @none ]]; then scope=""; else scope="$3"; fi
    CFIP_DP_NFT_JSON_FIXTURE="$fixtures/$fixture.json" CFIP_IP_TYPE="$type" \
        CFIP_MEASUREMENT_CANDIDATE_IPS="$scope" CFIP_BYPASS_PROXY="${fixture_bypass:-1}" \
        cfip_dp_capture
    [[ "$CFIP_DP_MODE" == "$want_mode" ]] ||
        fail "$fixture/$type: mode $CFIP_DP_MODE != $want_mode (reason $CFIP_DP_REASON)"
    [[ "$(cfip_dp_legacy_mode)" == "$want_guard" ]] ||
        fail "$fixture/$type: legacy $(cfip_dp_legacy_mode) != $want_guard"
    [[ "$CFIP_DP_PROVEN" == "$want_proven" ]] ||
        fail "$fixture/$type: proven $CFIP_DP_PROVEN != $want_proven"
    if [[ -n "$want_reason" && "$CFIP_DP_REASON" != "$want_reason" ]]; then
        fail "$fixture/$type: reason $CFIP_DP_REASON != $want_reason"
    fi
}

# Native: unrelated OUTPUT rules only. No exact scope remains preliminary.
expect native ipv4 @none native standard false candidate_scope_pending
expect native ipv4 @default native standard true direct_egress
# An installed-but-not-running proxy leaves no interception.
expect native ipv4 "1.1.1.1 1.1.1.2" native standard true

# OpenClash-style socket-group exemption, both families, before the redirect.
expect openclash both @default identity openclash true openclash_exempt_identity
[[ "$CFIP_DP_UID" == 0 && "$CFIP_DP_GID" == 65534 ]] ||
    fail "openclash identity ${CFIP_DP_UID}:${CFIP_DP_GID} != 0:65534"

# socket-user exemption still resolves, but the uid is borrowed too.
expect passwall_uid ipv4 @default identity exempt true identity_exempt
[[ "$CFIP_DP_UID" == 65534 && "$CFIP_DP_GID" == 0 ]] ||
    fail "passwall uid identity ${CFIP_DP_UID}:${CFIP_DP_GID} != 65534:0"

# Mark-only exemptions are detected, never claimed as usable.
expect mark_only ipv4 @default unsupported blocked false socket_mark_not_enforceable
expect masked_mark ipv4 @default unsupported blocked false socket_mark_not_enforceable
expect mark_only ipv4 @default unsupported blocked false socket_mark_not_enforceable
[[ "$CFIP_DP_MARK_DETECTED" == true ]] || fail "mark bypass not reported"

# Detection is not execution. The optional executables must both exist and the
# wrapper preflight must succeed before mode=mark can be claimed.
mark_bin="$tmp/mark-bin"; mkdir -p "$mark_bin"
printf '#!/bin/sh\nexit 0\n' >"$mark_bin/cfip-mark-curl"
printf '#!/bin/sh\nexit 0\n' >"$mark_bin/cfst-mark"
chmod +x "$mark_bin/cfip-mark-curl" "$mark_bin/cfst-mark"
cat >"$tmp/probe-exec-deny-mark" <<'SH'
#!/bin/sh
[ "${CFIP_DP_MODE:-}" != mark ] || exit 125
exec "$@"
SH
chmod +x "$tmp/probe-exec-deny-mark"
CFIP_PROBE_EXEC="$tmp/probe-exec-deny-mark" \
    CFIP_MARK_CURL_BIN="$mark_bin/cfip-mark-curl" CFIP_MARK_CFST_BIN="$mark_bin/cfst-mark" \
    expect mark_only ipv4 @default unsupported blocked false mark_execution_not_proven
cat >"$tmp/probe-exec-mark" <<'SH'
#!/bin/sh
[ "${CFIP_DP_MODE:-}" = mark ] || exit 125
[ "${CFIP_DP_MARK:-}" = 354 ] || exit 125
[ "${CFIP_DP_MASK:-}" = 4294967295 ] || exit 125
case "${1##*/}" in cfip-mark-curl|cfst-mark) exec "$@" ;; *) exit 125 ;; esac
SH
chmod +x "$tmp/probe-exec-mark"
CFIP_PROBE_EXEC="$tmp/probe-exec-mark" CFIP_MARK_CURL_BIN="$mark_bin/cfip-mark-curl" \
    CFIP_MARK_CFST_BIN="$mark_bin/cfst-mark" \
    expect mark_only ipv4 @default mark mark true socket_mark_exempt
[[ "$CFIP_DP_MARK" == 354 && "$CFIP_DP_MASK" == 4294967295 ]] || fail "full Mark value/mask not exported"
# Without an exact candidate scope the mechanism remains selected, but the
# preliminary result is not proven. Recomputing family state as an unmarked
# socket must not turn the Mark exemption back into intercept.
CFIP_PROBE_EXEC="$tmp/probe-exec-mark" CFIP_MARK_CURL_BIN="$mark_bin/cfip-mark-curl" \
    CFIP_MARK_CFST_BIN="$mark_bin/cfst-mark" \
    expect mark_only ipv4 @none mark mark false candidate_scope_pending
jq -e '.ip4.state == "direct"' <<<"$CFIP_DP_FAMILIES_JSON" >/dev/null ||
    fail "preliminary Mark family lost its exemption: $CFIP_DP_FAMILIES_JSON"
CFIP_PROBE_EXEC="$tmp/probe-exec-mark" CFIP_MARK_CURL_BIN="$mark_bin/cfip-mark-curl" \
    CFIP_MARK_CFST_BIN="$mark_bin/cfst-mark" \
    expect masked_mark ipv4 @default unsupported blocked false mark_execution_not_proven
cat >"$tmp/probe-exec-mask" <<'SH'
#!/bin/sh
[ "${CFIP_DP_MODE:-}" = mark ] || exit 125
[ "${CFIP_DP_MARK:-}" = 22 ] && [ "${CFIP_DP_MASK:-}" = 255 ] || exit 125
case "${1##*/}" in cfip-mark-curl|cfst-mark) exec "$@" ;; *) exit 125 ;; esac
SH
chmod +x "$tmp/probe-exec-mask"
CFIP_PROBE_EXEC="$tmp/probe-exec-mask" CFIP_MARK_CURL_BIN="$mark_bin/cfip-mark-curl" \
    CFIP_MARK_CFST_BIN="$mark_bin/cfst-mark" \
    expect masked_mark ipv4 @default mark mark true socket_mark_exempt
CFIP_TEST_ROUTE_GET='42.0.0.0 via 192.168.1.1 dev eth0 src 192.168.1.2' \
    CFIP_PROBE_EXEC="$tmp/probe-exec-mask" CFIP_MARK_CURL_BIN="$mark_bin/cfip-mark-curl" \
    CFIP_MARK_CFST_BIN="$mark_bin/cfst-mark" \
    expect masked_mark ipv4 @default unsupported blocked false route_evidence_uncertain
unset CFIP_TEST_ROUTE_GET
CFIP_TEST_ROUTE_RULES='32765: from all fwmark 0x16/0xff lookup 100' \
    CFIP_TEST_ROUTE_GET='42.0.0.0 via 192.168.1.1 dev eth0 src 192.168.1.2' \
    CFIP_PROBE_EXEC="$tmp/probe-exec-mask" CFIP_MARK_CURL_BIN="$mark_bin/cfip-mark-curl" \
    CFIP_MARK_CFST_BIN="$mark_bin/cfst-mark" \
    expect masked_mark ipv4 @default unsupported blocked false route_evidence_uncertain
unset CFIP_TEST_ROUTE_RULES CFIP_TEST_ROUTE_GET
mv "$mark_bin/cfst-mark" "$mark_bin/cfst-mark.off"
CFIP_PROBE_EXEC="$tmp/probe-exec-mask" CFIP_MARK_CURL_BIN="$mark_bin/cfip-mark-curl" \
    CFIP_MARK_CFST_BIN="$mark_bin/cfst-mark" \
    expect masked_mark ipv4 @default unsupported blocked false mark_execution_not_proven
mv "$mark_bin/cfst-mark.off" "$mark_bin/cfst-mark"
CFIP_PROBE_EXEC="$tmp/probe-exec"
unset CFIP_MARK_CURL_BIN CFIP_MARK_CFST_BIN

# Real fw4 Prevent-NAT-leakage JSON: an exact invalid-only drop cannot select
# a new measurement flow, but other ct states/sets/negation remain unknown.
ct_rule() {
    local right="$1" op="${2:-in}"
    jq -cn --arg right "$right" --arg op "$op" '{nftables:[
      {chain:{family:"inet",table:"fw4",name:"accept_to_wan",type:"filter",hook:"output",prio:0,policy:"accept"}},
      {rule:{family:"inet",table:"fw4",chain:"accept_to_wan",expr:[
      {match:{op:"==",left:{meta:{key:"nfproto"}},right:"ipv4"}},
      {match:{op:"==",left:{meta:{key:"oifname"}},right:"eth1"}},
      {match:{op:$op,left:{ct:{key:"state"}},right:($right|fromjson)}},
      {drop:null}]}}]}'
}
ct_rule '"invalid"' >"$tmp/ct-invalid.json"
ct_rule '"new"' >"$tmp/ct-new.json"
ct_rule '["invalid","established"]' >"$tmp/ct-mixed.json"
ct_rule '"invalid"' '!=' >"$tmp/ct-negated.json"
CFIP_DP_NFT_JSON_FIXTURE="$tmp/ct-invalid.json" CFIP_IP_TYPE=ipv4 \
    CFIP_MEASUREMENT_CANDIDATE_IPS=1.1.1.1 cfip_dp_capture || true
[[ "$CFIP_DP_MODE" == native && "$CFIP_DP_PROVEN" == true ]] ||
    fail "invalid-only ct drop blocked new connections: $CFIP_DP_MODE/$CFIP_DP_REASON"
for variant in new mixed negated; do
    CFIP_DP_NFT_JSON_FIXTURE="$tmp/ct-$variant.json" CFIP_IP_TYPE=ipv4 \
        CFIP_MEASUREMENT_CANDIDATE_IPS=1.1.1.1 cfip_dp_capture || true
    [[ "$CFIP_DP_MODE" == unsupported && "$CFIP_DP_PROVEN" == false ]] ||
        fail "ct $variant was incorrectly interpreted as irrelevant: $CFIP_DP_MODE/$CFIP_DP_REASON"
done
unset CFIP_DP_NFT_JSON_FIXTURE

# Rules that cannot touch the measurement traffic must not block it.
expect unrelated ipv4 "1.1.1.1 1.1.1.2" native standard true direct_egress
expect daddr_scope ipv4 "1.1.1.1" native standard true direct_egress
# ...but a rule that covers the candidate pool does block it.
expect daddr_scope ipv4 "104.16.5.5 104.16.6.6" unsupported blocked false
# Without a candidate scope the destination-scoped rule stays unproven.
expect daddr_scope ipv4 @none native standard false candidate_scope_pending

# goto semantics: the exempt chain ends the traversal, the redirect after the
# goto is never reached for the exempt identity.
expect goto_order ipv4 @default identity exempt true identity_exempt
# accept in one base chain does not stop another base chain at the same hook.
expect two_hooks ipv4 @default unsupported blocked false local_output_interception_unresolved
# Root is redirected, and no dedicated identity is exempt.
expect root_exempt ipv4 @default unsupported blocked false local_output_interception_unresolved

# Family scoping: an IPv6-only interception does not block an IPv4-only run.
expect ipv6_only ipv4 @default native standard true direct_egress
expect ipv6_only both @default unsupported blocked false local_output_interception_unresolved

# An unknown condition that jumps into a proxy chain must never be skipped as
# if it could not match.
expect unknown_jump ipv4 "1.1.1.1" unsupported blocked false
# An unknown goto may skip any later interception, so it cannot prove direct.
expect unknown_goto ipv4 "1.1.1.1" unsupported blocked false rule_semantics_uncertain

# Negated destination matches must be applied, not recorded and ignored.
expect neg_daddr ipv4 "1.1.1.1" unsupported blocked false
expect neg_daddr ipv4 "104.16.5.5" native standard true direct_egress

# One candidate matching a socket exemption does not exempt the whole pool.
expect partial_exempt ipv4 "1.1.1.1 9.9.9.9" unsupported blocked false
expect partial_exempt ipv4 "1.1.1.1" identity exempt true identity_exempt

# Tunnel egress and the operator switch. A PPPoE WAN is a normal egress.
fixture_device=tun0 expect native ipv4 @default unsupported blocked false family_unusable
fixture_device=pppoe-wan expect native ipv4 @default native standard true direct_egress
fixture_device=ppp0 expect native ipv4 @default native standard true direct_egress
fixture_bypass=0 expect native ipv4 "" disabled off false bypass_disabled

# B3: every candidate, not one fixed address, participates in route proof.
fixture_route_by_target=$'1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.2\n104.16.5.5 via 198.51.100.1 dev wg0 src 198.51.100.2' \
    expect native ipv4 "1.1.1.1 104.16.5.5" unsupported blocked false family_unusable
fixture_route_by_target=$'1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.2\n104.16.5.5 via 198.51.100.1 dev eth0 src 192.168.1.3' \
    expect native ipv4 "1.1.1.1 104.16.5.5" unsupported blocked false route_evidence_uncertain
expect native ipv4 "not-an-ip" native standard false candidate_scope_pending

# Candidate scope, policy rules, route evidence and execution context change
# the fingerprint; nft counters/handles alone do not.
route_fp_a="$(CFIP_DP_NFT_JSON_FIXTURE="$fixtures/native.json" CFIP_IP_TYPE=ipv4 CFIP_MEASUREMENT_CANDIDATE_IPS=1.1.1.1 cfip_dp_capture >/dev/null; printf '%s' "$CFIP_DP_FINGERPRINT")"
route_fp_b="$(CFIP_DP_NFT_JSON_FIXTURE="$fixtures/native.json" CFIP_IP_TYPE=ipv4 CFIP_MEASUREMENT_CANDIDATE_IPS=1.1.1.2 cfip_dp_capture >/dev/null; printf '%s' "$CFIP_DP_FINGERPRINT")"
[[ -n "$route_fp_a" && "$route_fp_a" != "$route_fp_b" ]] || fail "candidate scope absent from route fingerprint"
route_fp_c="$(CFIP_TEST_ROUTE_RULES='32765: from all fwmark 0x10 lookup 100' CFIP_DP_NFT_JSON_FIXTURE="$fixtures/native.json" CFIP_IP_TYPE=ipv4 CFIP_MEASUREMENT_CANDIDATE_IPS=1.1.1.1 cfip_dp_capture >/dev/null; printf '%s' "$CFIP_DP_FINGERPRINT")"
[[ "$route_fp_a" != "$route_fp_c" ]] || fail "ip rule change absent from fingerprint"

# Legacy read failure cannot be hidden by valid nft JSON.
CFIP_DP_DISABLE_LEGACY_BACKEND_PROBE=1
iptables-save() { return 1; }
ip6tables-save() { return 1; }
expect native ipv4 "1.1.1.1" unsupported blocked false legacy_inventory_unreadable
iptables-save() { return 127; }
ip6tables-save() { return 127; }
# These function stubs model "executable missing" as the original suite did.
# shellcheck disable=SC2317
CFIP_DP_LEGACY_COMMAND_MISSING_RC=127
CFIP_MEASUREMENT_RULE_FIXTURE='*mangle
:OUTPUT ACCEPT
-A OUTPUT -p tcp --dport 443 -j MARK --set-xmark 0x10/0xffffffff
COMMIT' expect native ipv4 "1.1.1.1" unsupported blocked false legacy_inventory_unreadable
unset CFIP_MEASUREMENT_RULE_FIXTURE

# An IPv6-only socket exemption is found even though candidate scope parsing is
# IPv4-oriented; the identity rule lives in the ip6 family.
expect ipv6_identity ipv6 @default identity exempt true identity_exempt
[[ "$CFIP_DP_GID" == 65534 ]] || fail "IPv6 identity gid ${CFIP_DP_GID} != 65534"

# Real nft JSON: a mangle mark write under an unknown condition may change
# routing and must not disappear as an empty expression.
expect_chain_uncertain() {
    local fixture="$1" type="$2" scope="$3"
    CFIP_DP_NFT_JSON_FIXTURE="$sim_fixtures/$fixture.json" CFIP_IP_TYPE="$type" \
        CFIP_MEASUREMENT_CANDIDATE_IPS="$scope" CFIP_BYPASS_PROXY=1 cfip_dp_capture
    [[ "$CFIP_DP_MODE" == unsupported && "$CFIP_DP_PROVEN" == false ]] ||
        fail "$fixture: unsafe rule was trusted ($CFIP_DP_MODE/$CFIP_DP_REASON)"
}
expect_chain_uncertain unknown_cgroup_mangle ipv4 "1.1.1.1"
expect_chain_uncertain negated_dport_redirect ipv4 "1.1.1.1"
expect_chain_uncertain dual_ipv6_blocked both "1.1.1.1 2606:4700::1111"
jq -e '.ip4.state != "direct" and .ip6.state == "blocked"' <<<"$CFIP_DP_FAMILIES_JSON" >/dev/null ||
    fail "dual-stack final family evidence was not retained: $CFIP_DP_FAMILIES_JSON"

# Enforcement must fail closed: no drop capability means no identity claim.
CFIP_DP_NFT_JSON_FIXTURE="$fixtures/openclash.json" CFIP_PROBE_EXEC=/bin/false \
    CFIP_IP_TYPE=both cfip_dp_capture
[[ "$CFIP_DP_MODE" == unsupported && "$CFIP_DP_REASON" == local_output_interception_unresolved ]] ||
    fail "unusable identity was still claimed: $CFIP_DP_MODE/$CFIP_DP_REASON"
CFIP_PROBE_EXEC="$tmp/probe-exec"

# Status surface mirrors the resolver and never invents proven=true.
CFIP_DP_NFT_JSON_FIXTURE="$fixtures/native.json" CFIP_IP_TYPE=ipv4 CFIP_MEASUREMENT_CANDIDATE_IPS=1.1.1.1 cfip_dp_capture authoritative
jq -e '.mode=="native" and .proven==true and .families.ip4.state=="direct" and (.checkedAt|type)=="number"' \
    "$CFIP_RUNTIME_DIR/measurement-path.json" >/dev/null || fail "status record incomplete"

# A firewall change between the decision and the end of the run is detected.
CFIP_PROBE_GUARD="$(cfip_dp_legacy_mode)"
CFIP_MEASUREMENT_PATH_FINGERPRINT="$CFIP_DP_FINGERPRINT"
export CFIP_DP_NFT_JSON_FIXTURE="$fixtures/native.json"
cfip_dp_check || fail "unchanged ruleset was reported as changed"
CFIP_MEASUREMENT_PATH_FINGERPRINT=""
if cfip_dp_check >/dev/null 2>&1; then fail "empty fingerprint baseline was accepted"; fi
CFIP_MEASUREMENT_PATH_FINGERPRINT="$CFIP_DP_FINGERPRINT"
# Same mode, different ruleset: the run must not trust the earlier decision.
CFIP_DP_NFT_JSON_FIXTURE="$fixtures/unrelated.json"
set +e
cfip_dp_check
changed_rc=$?
set -e
[[ "$changed_rc" == 2 ]] || fail "changed ruleset returned $changed_rc, expected 2"

# Disabled bypass keeps measurement on the normal path and adds no identity.
CFIP_BYPASS_PROXY=0 CFIP_MEASUREMENT_PATH_FINGERPRINT="" CFIP_DP_NFT_JSON_FIXTURE="$fixtures/native.json" \
    cfip_dp_capture
[[ "$CFIP_PROBE_GUARD" == off && "$CFIP_DP_MODE" == disabled ]] || fail "bypass switch ignored"
[[ -z "${CFIP_DP_GID:-}" ]] || fail "disabled mode exported an identity"

# Text-inventory fallback: changing counters or handles is not a rule change.
text_a=$'table inet fw4 {\n\tchain output {\n\t\tcounter packets 1 bytes 2 meta skgid 65534 return # handle 7\n\t\tcounter packets 9 bytes 9 redirect to :7892 # handle 8\n\t}\n}'
text_b=$'table inet fw4 {\n\tchain output {\n\t\tcounter packets 100 bytes 200 meta skgid 65534 return # handle 7\n\t\tcounter packets 900 bytes 900 redirect to :7892 # handle 8\n\t}\n}'
text_c=${text_a/65534/65533}
[[ "$(cfip_dp_fingerprint_text "$text_a" x)" == "$(cfip_dp_fingerprint_text "$text_b" x)" ]] ||
    fail "live counters changed the text fingerprint"
[[ "$(cfip_dp_fingerprint_text "$text_a" x)" != "$(cfip_dp_fingerprint_text "$text_c" x)" ]] ||
    fail "a real text rule change was not detected"

echo 'PASS direct-path resolver: native/identity/uid/mark/combined, masks, goto, both hooks, scopes, families, fail-closed and change detection'
