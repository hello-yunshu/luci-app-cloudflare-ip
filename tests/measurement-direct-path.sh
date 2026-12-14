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
export CFIP_LIB_DIR="$libdir" CFIP_RUNTIME_DIR="$tmp/rt" CFIP_STATUS_DIR="$tmp/st"
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR"
source "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"

ip() {
    case "$2 $3" in
        "-o addr") echo "6: wan inet6 240e::1/64 scope global" ;;
        "route get") echo "1.1.1.1 via 192.168.1.1 dev ${fixture_device:-eth0} src 192.168.1.2" ;;
        *) : ;;
    esac
}
uci() { echo 0; }
iptables-save() { return 127; }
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
if grep -qE 'test\(|match\(|capture\(|sub\(|gsub\(' <<<"$program"; then
    fail "compile program uses jq regex functions (unsupported by OpenWrt jq)"
fi

# $1 fixture name, $2 ip type, $3 candidate scope, $4 expected mode,
# $5 expected legacy value, $6 expected proven, $7 optional expected reason
expect() {
    local fixture="$1" type="${2:-ipv4}" scope="${3:-}" want_mode="$4" want_guard="$5" want_proven="$6" want_reason="${7:-}"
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

# Native: unrelated OUTPUT rules only.
expect native ipv4 "" native standard true direct_egress
# An installed-but-not-running proxy leaves no interception.
expect native ipv4 "1.1.1.1 1.1.1.2" native standard true

# OpenClash-style socket-group exemption, both families, before the redirect.
expect openclash both "" identity openclash true openclash_exempt_identity
[[ "$CFIP_DP_UID" == 0 && "$CFIP_DP_GID" == 65534 ]] ||
    fail "openclash identity ${CFIP_DP_UID}:${CFIP_DP_GID} != 0:65534"

# socket-user exemption still resolves, but the uid is borrowed too.
expect passwall_uid ipv4 "" identity exempt true identity_exempt
[[ "$CFIP_DP_UID" == 65534 && "$CFIP_DP_GID" == 0 ]] ||
    fail "passwall uid identity ${CFIP_DP_UID}:${CFIP_DP_GID} != 65534:0"

# Mark-only exemptions are detected, never claimed as usable.
expect mark_only ipv4 "" unsupported blocked false socket_mark_not_enforceable
expect masked_mark ipv4 "" unsupported blocked false socket_mark_not_enforceable
expect mark_only ipv4 "" unsupported blocked false socket_mark_not_enforceable
[[ "$CFIP_DP_MARK_DETECTED" == true ]] || fail "mark bypass not reported"

# Rules that cannot touch the measurement traffic must not block it.
expect unrelated ipv4 "1.1.1.1 1.1.1.2" native standard true direct_egress
expect daddr_scope ipv4 "1.1.1.1" native standard true direct_egress
# ...but a rule that covers the candidate pool does block it.
expect daddr_scope ipv4 "104.16.5.5 104.16.6.6" unsupported blocked false
# Without a candidate scope the destination-scoped rule stays unproven.
expect daddr_scope ipv4 "" native standard false candidate_scope_pending

# goto semantics: the exempt chain ends the traversal, the redirect after the
# goto is never reached for the exempt identity.
expect goto_order ipv4 "" identity exempt true identity_exempt
# accept in one base chain does not stop another base chain at the same hook.
expect two_hooks ipv4 "" unsupported blocked false local_output_interception_unresolved
# Root is redirected, and no dedicated identity is exempt.
expect root_exempt ipv4 "" unsupported blocked false local_output_interception_unresolved

# Family scoping: an IPv6-only interception does not block an IPv4-only run.
expect ipv6_only ipv4 "" native standard true direct_egress
expect ipv6_only both "" unsupported blocked false local_output_interception_unresolved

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
fixture_device=tun0 expect native ipv4 "" unsupported blocked false family_unusable
fixture_device=pppoe-wan expect native ipv4 "" native standard true direct_egress
fixture_device=ppp0 expect native ipv4 "" native standard true direct_egress
fixture_bypass=0 expect native ipv4 "" disabled off false bypass_disabled

# An IPv6-only socket exemption is found even though candidate scope parsing is
# IPv4-oriented; the identity rule lives in the ip6 family.
expect ipv6_identity ipv6 "" identity exempt true identity_exempt
[[ "$CFIP_DP_GID" == 65534 ]] || fail "IPv6 identity gid ${CFIP_DP_GID} != 65534"

# Enforcement must fail closed: no drop capability means no identity claim.
CFIP_DP_NFT_JSON_FIXTURE="$fixtures/openclash.json" CFIP_PROBE_EXEC=/bin/false \
    CFIP_IP_TYPE=both cfip_dp_capture
[[ "$CFIP_DP_MODE" == unsupported && "$CFIP_DP_REASON" == local_output_interception_unresolved ]] ||
    fail "unusable identity was still claimed: $CFIP_DP_MODE/$CFIP_DP_REASON"
CFIP_PROBE_EXEC="$tmp/probe-exec"

# Status surface mirrors the resolver and never invents proven=true.
CFIP_DP_NFT_JSON_FIXTURE="$fixtures/native.json" CFIP_IP_TYPE=ipv4 cfip_dp_capture
jq -e '.mode=="native" and .proven==true and .families.ip4.state=="direct" and (.checkedAt|type)=="number"' \
    "$CFIP_RUNTIME_DIR/measurement-path.json" >/dev/null || fail "status record incomplete"

# A firewall change between the decision and the end of the run is detected.
CFIP_PROBE_GUARD="$(cfip_dp_legacy_mode)"
CFIP_MEASUREMENT_PATH_FINGERPRINT="$CFIP_DP_FINGERPRINT"
export CFIP_DP_NFT_JSON_FIXTURE="$fixtures/native.json"
cfip_dp_check || fail "unchanged ruleset was reported as changed"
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
