#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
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
# Identity eligibility reads the installed upstream generator and local group
# database. Unit tests use a synthetic, dedicated root; live VM tests do not.
identity_root="$tmp/identity-root"
mkdir -p "$identity_root/etc" "$identity_root/usr/share/openclash" \
    "$identity_root/usr/share/passwall" "$identity_root/usr/share/passwall2"
cat >"$identity_root/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin
EOF
cat >"$identity_root/etc/group" <<'EOF'
root:x:0:
nogroup:x:65534:
EOF
printf 'DIRECT_GID=9911\n' >"$identity_root/usr/share/passwall/utils.sh"
printf 'nft add rule meta skgid $DIRECT_GID return\n' >"$identity_root/usr/share/passwall/nftables.sh"
printf 'DIRECT_GID=9912\n' >"$identity_root/usr/share/passwall2/utils.sh"
printf 'nft add rule meta skgid $DIRECT_GID return\n' >"$identity_root/usr/share/passwall2/nftables.sh"
mkdir -p "$identity_root/etc/init.d"
printf 'procd_set_param group "nogroup"\nnft add rule openclash_output skgid == 65534 counter return\n' >"$identity_root/etc/init.d/openclash"
export CFIP_DP_IDENTITY_ROOT="$identity_root"
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR"
source "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"

ip() {
    local i route_uid=0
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
            for ((i=1;i<=$#;i++)); do
                if [[ "${!i}" == uid ]]; then
                    ((i++)); route_uid="${!i}"
                fi
            done
            if [[ "$route_uid" != 0 && -n "${fixture_route_by_uid:-}" ]]; then
                awk -v ip="$target" -v uid="$route_uid" '
                    $1=="uid" && $2==uid {active=1; next}
                    $1=="uid" {active=0}
                    active && $1==ip {print; found=1}
                    END {exit(found?0:1)}' <<<"$fixture_route_by_uid"
            elif [[ -n "${fixture_route_by_target:-}" ]]; then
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
    identity)
        uid="${CFIP_DP_UID:-0}"; gid="${CFIP_DP_GID:-}"
        caps=0000000000000000
        [ "$uid" = 0 ] && caps=000001ffffffffff
        printf 'Uid=%s\nGid=%s\nGroups=%s\nCapEff=%s\n' "$uid" "$gid" "$gid" "$caps"
        exit 0 ;;
esac
exec "$@"
SH
chmod +x "$tmp/probe-exec"
CFIP_PROBE_EXEC="$tmp/probe-exec"

fail() { echo "FAIL: $*" >&2; exit 1; }

# The ruleset compiler lives in cfip-runtime-dp-compile.uc; it must avoid regex
# helpers that are unavailable in the OpenWrt ucode runtime.
compiler_src="$(cat "$libdir/cfip-runtime-dp-compile.uc")"
regex_hits="$(grep -oE '\b(test|match|capture|gsub|scan|splits)\(' <<<"$compiler_src" | sort -u | tr '\n' ' ' || true)"
if [[ -n "$regex_hits" ]]; then
    fail "compiler uses regex functions unavailable to the ucode runtime: $regex_hits"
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
    if [[ "$fixture" = /* ]]; then fixture_json="$fixture.json"; else fixture_json="$fixtures/$fixture.json"; fi
    CFIP_DP_NFT_JSON_FIXTURE="$fixture_json" CFIP_IP_TYPE="$type" \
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

# The conventional nobody UID is paired with nogroup and no capabilities.
expect passwall_uid ipv4 @default identity exempt true identity_exempt
[[ "$CFIP_DP_UID" == 65534 && "$CFIP_DP_GID" == 65534 ]] ||
    fail "nobody uid identity ${CFIP_DP_UID}:${CFIP_DP_GID} != 65534:65534"
jsonq -e '.identity.kind=="unprivileged-identity" and .identity.role=="unprivileged-nobody"' \
    <<<"$(cfip_dp_json_from_globals)" >/dev/null || fail "unprivileged identity evidence missing"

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
jsonq -e '.ip4.state == "direct"' <<<"$CFIP_DP_FAMILIES_JSON" >/dev/null ||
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
# Multiple route replies are ambiguous and must not collapse into one route.
CFIP_MEASUREMENT_CANDIDATE_IPS='1.1.1.1' \
    CFIP_TEST_ROUTE_GET=$'1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.2\n1.1.1.1 via 192.168.1.254 dev eth0 src 192.168.1.2' \
    expect native ipv4 @default unsupported blocked false route_evidence_uncertain
unset CFIP_TEST_ROUTE_GET CFIP_MEASUREMENT_CANDIDATE_IPS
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
    jsonq -cn --arg right "$right" --arg op "$op" '{nftables:[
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
jsonq -e '.ip4.state != "direct" and .ip6.state == "blocked"' <<<"$CFIP_DP_FAMILIES_JSON" >/dev/null ||
    fail "dual-stack final family evidence was not retained: $CFIP_DP_FAMILIES_JSON"

# Dedicated PassWall2 GID 9912 is accepted only with matching installed
# generator evidence. The number itself is never a universal trust value.
make_gid_fixture() {
    local gid="$1" out="$2"
    jsonq -c --argjson gid "$gid" '
        .nftables |= map(if .rule then .rule.expr |= map(
            if (.match.left.meta.key? == "skuid") then .match.left.meta.key="skgid" | .match.right=$gid else . end)
            else . end)' "$fixtures/passwall_uid.json" >"$out"
}
make_gid_fixture 9912 "$tmp/gid9912.json"
make_gid_fixture 9911 "$tmp/gid9911.json"
make_gid_fixture 12345 "$tmp/gid12345.json"
make_gid_fixture 0 "$tmp/gid0.json"
make_gid_fixture 27 "$tmp/gid27.json"
expect "$tmp/gid9912" ipv4 @default identity exempt true identity_exempt
[[ "$CFIP_DP_UID:$CFIP_DP_GID" == 0:9912 ]] || fail "9912 was not used: $CFIP_DP_UID:$CFIP_DP_GID"
jsonq -e '.identity.kind=="root-group-exemption" and .identity.role=="passwall2"' \
    <<<"$(cfip_dp_json_from_globals)" >/dev/null || fail "9912 identity evidence: $(cfip_dp_json_from_globals)"
# Eligibility is derived from the actual upstream assignment.
printf 'DIRECT_GID=9913\n' >"$identity_root/usr/share/passwall2/utils.sh"
expect "$tmp/gid9912" ipv4 @default unsupported blocked false local_output_interception_unresolved
printf 'DIRECT_GID=9912\n' >"$identity_root/usr/share/passwall2/utils.sh"
# PassWall's distinct current dedicated GID is also evidence-driven.
expect "$tmp/gid9911" ipv4 @default identity exempt true identity_exempt
[[ "$CFIP_DP_GID" == 9911 ]] || fail "9911 was not used"
jsonq -e '.identity.role=="passwall"' <<<"$(cfip_dp_json_from_globals)" >/dev/null || fail "9911 role mismatch"
# Unknown low/high ids and a privileged named group are rejected.
printf 'root:x:0:\nsudo:x:27:\nnogroup:x:65534:\n' >"$identity_root/etc/group"
expect "$tmp/gid12345" ipv4 @default unsupported blocked false local_output_interception_unresolved
expect "$tmp/gid27" ipv4 @default unsupported blocked false local_output_interception_unresolved
printf 'root:x:0:\nnogroup:x:65534:\n' >"$identity_root/etc/group"
# ID 0 already matches the initial root socket, so Native is the truthful
# result; it must never be serialized as a borrowed identity.
expect "$tmp/gid0" ipv4 @default native standard true direct_egress
[[ -z "$CFIP_DP_GID" ]] || fail "GID 0 was claimed as a dedicated identity"
jsonq -e '.identity==null' <<<"$(cfip_dp_json_from_globals)" >/dev/null || fail "native GID0 result exported identity"
jsonq -c '.nftables |= map(if .rule then .rule.expr |= map(
    if (.match.left.meta.key? == "skuid") then .match.right=0 else . end) else . end)' \
    "$fixtures/passwall_uid.json" >"$tmp/uid0.json"
expect "$tmp/uid0" ipv4 @default native standard true direct_egress
[[ -z "$CFIP_DP_UID$CFIP_DP_GID" ]] || fail "UID 0 was claimed as a dedicated identity"

# A candidate whose exact route fails must not prevent trying the next safe
# identity. Ordering is lexical: 65534 before 9912. Make 65534 route to a
# tunnel and prove 9912 is then selected.
make_two_identity_fixture() {
    jsonq -c '.nftables |= (map(if .rule and (.rule.expr[0].match.left.meta.key? == "skuid") then
        . as $uidrule |
        [$uidrule,
         ($uidrule | .rule.expr[0].match.left.meta.key="skgid" | .rule.expr[0].match.right=9912)]
      else . end) | flatten)' "$fixtures/passwall_uid.json" >"$tmp/two-identity.json"
}
make_two_identity_fixture
fixture_route_by_uid=$'uid 65534\n1.1.1.1 via 192.168.1.1 dev tun0 src 192.168.1.2\nuid 0\n1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.2' \
    expect "$tmp/two-identity" ipv4 @default identity exempt true identity_exempt
[[ "$CFIP_DP_GID" == 9912 ]] || fail "route-failed 65534 candidate did not continue to 9912"
unset fixture_route_by_uid
# If every safe candidate has a bad route, fail closed rather than publishing
# a firewall-only match. With a Mark exemption present, fallback Mark is still
# allowed only after its own walk and route checks.
fixture_route_by_target=$'1.1.1.1 via 192.168.1.1 dev tun0 src 192.168.1.2' \
    expect "$tmp/gid9912" ipv4 @default unsupported blocked false family_unusable
unset fixture_route_by_target

# Static Mark analysis needs no executor and never changes top-level proven.
CFIP_PROBE_EXEC=/bin/false expect mark_only ipv4 @default unsupported blocked false socket_mark_not_enforceable
jsonq -e '.markAnalysis.applicability=="unknown" and
        .markAnalysis.reasonCode=="scope_incomplete" and
        .markAnalysis.scopeComplete==false and .proven==false' \
    <<<"$(cfip_dp_json_from_globals)" >/dev/null || fail "known incomplete scope was not unknown"
CFIP_MEASUREMENT_SCOPE_COMPLETE=1 CFIP_PROBE_EXEC=/bin/false \
    expect mark_only ipv4 @default unsupported blocked false socket_mark_not_enforceable
[[ "$CFIP_DP_PROVEN" == false ]] || fail "static Mark analysis set proven=true"
jsonq -e '.markAnalysis.applicability=="candidate_verified" and
        .markAnalysis.value==354 and .markAnalysis.mask==4294967295 and
        .markAnalysis.checkedCount==1 and .markAnalysis.totalCount==1 and
        .markAnalysis.familyCounts.ip4==1 and .markAnalysis.scopeComplete==true' \
    <<<"$(cfip_dp_json_from_globals)" >/dev/null || fail "static Mark candidate evidence incomplete: $(cfip_dp_json_from_globals)"
# Unknown route evidence cannot become candidate_verified.
CFIP_MEASUREMENT_SCOPE_COMPLETE=1 CFIP_TEST_ROUTE_RULES='32765: from all fwmark 0x162 lookup 100' \
    CFIP_TEST_ROUTE_GET='42.0.0.0 via 192.168.1.1 dev eth0 src 192.168.1.2' \
    expect mark_only ipv4 @default unsupported blocked false socket_mark_not_enforceable
jsonq -e '.markAnalysis.applicability=="unknown" and .markAnalysis.scopeComplete==true' \
    <<<"$(cfip_dp_json_from_globals)" >/dev/null || fail "bad marked route became verified"
unset CFIP_TEST_ROUTE_RULES CFIP_TEST_ROUTE_GET CFIP_MEASUREMENT_SCOPE_COMPLETE
# No exact scope means pending_scope even when a literal mark exists.
CFIP_PROBE_EXEC=/bin/false expect mark_only ipv4 @none unsupported blocked false socket_mark_not_enforceable
jsonq -e '.markAnalysis.applicability=="pending_scope" and .markAnalysis.scopeComplete==false' \
    <<<"$(cfip_dp_json_from_globals)" >/dev/null || fail "unscoped Mark analysis was not pending"

# Enforcement must fail closed: no drop capability means no identity claim.
CFIP_DP_NFT_JSON_FIXTURE="$fixtures/openclash.json" CFIP_PROBE_EXEC=/bin/false \
    CFIP_IP_TYPE=both cfip_dp_capture
[[ "$CFIP_DP_MODE" == unsupported && "$CFIP_DP_REASON" == local_output_interception_unresolved ]] ||
    fail "unusable identity was still claimed: $CFIP_DP_MODE/$CFIP_DP_REASON"
CFIP_PROBE_EXEC="$tmp/probe-exec"

# Status surface mirrors the resolver and never invents proven=true.
CFIP_DP_NFT_JSON_FIXTURE="$fixtures/native.json" CFIP_IP_TYPE=ipv4 CFIP_MEASUREMENT_CANDIDATE_IPS=1.1.1.1 cfip_dp_capture authoritative
jsonq -e '.mode=="native" and .proven==true and .families.ip4.state=="direct" and (.checkedAt|type)=="number"' \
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
