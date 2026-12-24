#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Generic validation target configuration contract (no network, no router).
set -euo pipefail
cd "$(dirname "$0")/.."
source package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/validation-targets.sh

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
json_assert() { # json jsonq-filter message
    local json="$1" filter="$2" msg="$3"
    jsonq -e "$filter" >/dev/null 2>&1 <<<"$json" || { printf '%s\n' "$json" >&2; fail "$msg"; }
}

# Defaults and aliases.
res="$(cfip_vt_normalize_targets '[{"id":"t1","host":"Example.COM","adapter":"HTTPS","path":"/ws"}]')" || fail "normalize default target"
json_assert "$res" '.[0].adapter=="https" and .[0].port==443 and .[0].path=="/ws" and .[0].expectedStatus==["200-499"] and .[0].dnsAnchor==true and .[0].enabled==true' "https default contract"
res="$(cfip_vt_normalize_targets '[{"host":"1.2.3.4","adapter":"tcp","port":"8443"}]')" || fail "normalize tcp"
json_assert "$res" '.[0].adapter=="tcp" and .[0].port==8443 and .[0].method==null and .[0].expectedStatus==[]' "tcp normalization"
res="$(cfip_vt_normalize_targets '[{"host":"ex.com","adapter":"ws"}]')" || fail "ws defaults"
json_assert "$res" '.[0].port==80 and .[0].expectedStatus==[101] and .[0].method=="GET"' "ws defaults"
res="$(cfip_vt_normalize_targets '[{"host":"ex.com","adapter":"grpcs","port":9443}]')" || fail "grpcs defaults"
json_assert "$res" '.[0].port==9443 and .[0].expectedStatus==[200] and .[0].method=="POST" and .[0].expectContentTypePrefix=="application/grpc" and .[0].validationLevel=="grpc-h2"' "grpcs defaults"
res="$(cfip_vt_normalize_targets '[{"host":"ex.com","adapter":"tls","port":8443,"sni":"edge.ex.com","alpn":["h2","http/1.1"]}]')" || fail "tls target"
json_assert "$res" '.[0].expectedStatus==[] and .[0].validationLevel=="tls"' "tls target"

# Single numeric status codes are accepted as numbers or strings; empty lists
# for HTTP-like adapters are rejected.
for single in '[{"host":"ex.com","adapter":"https","expectedStatus":[400]}]' '[{"host":"ex.com","adapter":"https","expectedStatus":["400"]}]'; do
    res="$(cfip_vt_normalize_targets "$single")" || fail "single numeric status should normalize"
    json_assert "$res" '.[0].expectedStatus|all(.[]; type=="number")' "expected status entries normalized to numbers"
done
res="$(cfip_vt_normalize_targets '[{"host":"ex.com","adapter":"https","expectedStatus":["400"]}]')"
json_assert "$res" '.[0].expectedStatus==[400]' "string single status becomes number"
res="$(cfip_vt_normalize_targets '[{"host":"ex.com","adapter":"https","expectedStatus":["200-299","101"]}]')" || fail "mixed range/status should normalize"
json_assert "$res" '.[0].expectedStatus==["200-299",101]' "mixed range/status keeps range and converts single status"
for bad in     '[{"host":"ex.com","adapter":"https","expectedStatus":[]}]'     '[{"host":"ex.com","adapter":"ws","expectedStatus":[]}]'     '[{"host":"ex.com","adapter":"https","expectedStatus":["700"]}]'; do
    if cfip_vt_normalize_targets "$bad" >/dev/null 2>&1; then fail "accepted invalid expectedStatus: $bad"; fi
done
CFIP_VT_LAST_ERROR=""
if cfip_vt_normalize_targets '[{"host":"ex.com","adapter":"https","expectedStatus":[]}]' >/dev/null 2>&1; then fail "empty expectedStatus accepted"; fi
[[ "$CFIP_VT_LAST_ERROR" == *"expectedStatus must contain at least one"* ]] || fail "empty expectedStatus error detail lost: $CFIP_VT_LAST_ERROR"
# Non-subshell calls expose the normalized JSON globally, keeping the concrete error.
cfip_vt_normalize_targets '[{"host":"ex.com","adapter":"https","expectedStatus":["400"]}]' >/dev/null || fail "non-subshell normalization failed"
json_assert "$CFIP_VT_NORMALIZED_JSON" '.[0].expectedStatus==[400]' "global normalized JSON"

# Rejections and safety boundaries.
for bad in \
    '[{"host":"cf-best.home.arpa","adapter":"https"}]' \
    '[{"host":"cf-pool.home.arpa","adapter":"tcp"}]' \
    '[{"host":"example.com/path","adapter":"https"}]' \
    '[{"host":"example.com","adapter":"https","path":"no-slash"}]' \
    '[{"host":"example.com","adapter":"https","path":"/bad path"}]' \
    '[{"host":"example.com","adapter":"https","headers":{"Host":"x"}}]' \
    '[{"host":"example.com","adapter":"https","headers":{"Authorization":"Bearer x"}}]' \
    '[{"host":"example.com","adapter":"https","headers":{"Cookie":"x"}}]' \
    '[{"host":"example.com","adapter":"https","expectHeader":{"name":"bad name"}}]' \
    '[{"host":"example.com","adapter":"socks5"}]' \
    '[{"host":"example.com","adapter":"https","auth":{"mode":"bearer"}}]' \
    '[{"host":"example.com","adapter":"https","timeoutSec":31}]'; do
    if cfip_vt_normalize_targets "$bad" >/dev/null 2>&1; then fail "accepted invalid target: $bad"; fi
done

# Auth is redacted in status output and fingerprint changes with target or resolver.
auth="$(cfip_vt_normalize_targets '[{"id":"a","host":"ex.com","adapter":"https","dnsAnchor":true,"headers":{"Accept":"application/json"},"auth":{"mode":"basic","username":"user","password":"secret-pass"}}]')"
json_assert "$auth" '.[0].auth.mode=="basic" and .[0].auth.password=="secret-pass" and .[0].dnsAnchor==true' "auth normalization"
red="$(cfip_vt_redact_targets "$auth")"
json_assert "$red" '.[0].auth.hasPassword==true and (.[0].auth.password==null) and (.[0].auth.username==null) and (tostring|contains("secret-pass")|not)' "auth redaction"
fp1="$(cfip_vt_fingerprint "$auth" "")"; fp2="$(cfip_vt_fingerprint "$auth" "1.1.1.1")"
fp3="$(cfip_vt_fingerprint "$(cfip_vt_normalize_targets '[{"id":"a","host":"ex.com","adapter":"https","dnsAnchor":true,"headers":{"Accept":"text/plain"},"auth":{"mode":"none"}}]')" "")"
[[ "$fp1" != "$fp2" ]] || fail "resolver must change fingerprint"
[[ "$fp1" != "$fp3" ]] || fail "headers/auth must change fingerprint"

# Legacy domains stay read-only and keep the legacy user agent contract.
legacy="$(cfip_vt_legacy_targets '["www.cloudflare.com","one.example.org"]')"
json_assert "$legacy" 'length==2 and .[0].origin=="legacy" and .[0].adapter=="https" and .[0].port==443 and .[0].expectedStatus==["200-499"] and (.[0].id|startswith("legacy-"))' "legacy migration view"

# Simple domains and custom rules combine instead of replacing each other.
generic_one="$(cfip_vt_normalize_targets '[{"id":"custom-rule","host":"api.example.org","adapter":"https","path":"/health"}]')"
combined="$(cfip_vt_combine_targets 'www.cloudflare.com,one.example.org' "$generic_one")"
json_assert "$combined" 'length==3 and .[0].origin=="legacy" and .[1].origin=="legacy" and .[2].id=="custom-rule" and .[2].origin=="generic" and ([.[].id]|length)==([.[].id]|unique|length)' "complementary domain and rule merge"
legacy_id="$(jsonq -r '.[0].id' <<<"$combined")"
collision="$(cfip_vt_normalize_targets "[{\"id\":\"$legacy_id\",\"host\":\"api.example.org\",\"adapter\":\"https\"}]")"
combined_collision="$(cfip_vt_combine_targets 'www.cloudflare.com' "$collision")"
json_assert "$combined_collision" 'length==2 and .[0].origin=="legacy" and .[0].id != .[1].id and .[1].id=="'"$legacy_id"'"' "legacy id collision keeps user rule id"

# Resolver validation.
cfip_vt_validate_resolver "1.1.1.1" || fail "public v4 resolver accepted"
cfip_vt_validate_resolver "223.5.5.5" || fail "public v4 resolver accepted"
cfip_vt_validate_resolver "192.168.1.1" || fail "WAN private resolver accepted"
cfip_vt_validate_resolver "2400:3200::1" || fail "public v6 resolver accepted"
cfip_vt_validate_resolver "auto" || fail "auto resolver accepted"
cfip_vt_validate_resolver "" || fail "empty resolver accepted"
for bad in 127.0.0.1 127.1.2.3 0.0.0.0 224.0.0.1 239.1.1.1 255.255.255.255 ::1 :: ff02::1 fe80::1 "fe80::1%" 1.1.1.1:53 1.1.1.1,8.8.8.8 https://1.1.1.1 resolver.example "fe80::1%"; do
    if cfip_vt_validate_resolver "$bad"; then fail "accepted invalid resolver: $bad"; fi
done
cfip_vt_validate_resolver "fe80::1%br-lan" || fail "rejected scoped link-local resolver"
test "$CFIP_VT_RESOLVER_NORMALIZED" = "fe80::1%br-lan" || fail "scoped link-local resolver normalization"

# Resolver discovery fallback and precedence.
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
printf 'nameserver 127.0.0.1\nnameserver 192.0.2.53\nnameserver 2001:db8::53\n' >"$tmp/resolv.auto"
export CFIP_VT_RESOLV_CONF_AUTO="$tmp/resolv.auto"
CFIP_DNS_RESOLVER="" rj="$(cfip_vt_resolvers_json)"
json_assert "$rj" '.fallback==false and (.resolvers|length)==2 and .resolvers[0].ip=="192.0.2.53" and .resolvers[0].source=="wan" and .resolvers[1].ip=="2001:db8::53"' "WAN resolv.conf fallback skips loopback"
CFIP_DNS_RESOLVER="203.0.113.53" rj="$(cfip_vt_resolvers_json)"
json_assert "$rj" '(.resolvers|length)==1 and .resolvers[0].ip=="203.0.113.53" and .resolvers[0].source=="configured"' "configured resolver only"
printf 'nameserver 127.0.0.1\n' >"$tmp/only-loopback"
export CFIP_VT_RESOLV_CONF_AUTO="$tmp/only-loopback"
CFIP_DNS_RESOLVER="" rj="$(cfip_vt_resolvers_json)"
json_assert "$rj" '.resolvers==[]' "no loopback/system fallback"

# DNS answer parsing keeps only the answer section and ignores the server line.
export CFIP_VT_RESOLV_CONF_AUTO="$tmp/resolv.auto"
parse_out="$(printf 'Server:\t192.0.2.53\nAddress 1:\t192.0.2.53#53\n\nName:\texample.com\nAddress: 203.0.113.7\nName:\texample.com\nAddress: 2001:db8::7\n' | cfip_vt_parse_nslookup_addresses)"
grep -qx '203.0.113.7' <<<"$parse_out" || fail "answer address missing"
grep -qx '2001:db8::7' <<<"$parse_out" || fail "AAAA answer missing"
if grep -q '192.0.2.53' <<<"$parse_out"; then fail "server address leaked into answers"; fi

# Validation status is ignored unless it was written for the current config.
CFIP_RUNTIME_DIR="$tmp/runtime"; mkdir -p "$CFIP_RUNTIME_DIR"
cur="$(cfip_vt_normalize_targets '[{"id":"r1","host":"ex.com","adapter":"https"}]')"
cur_fp="$(cfip_vt_fingerprint "$cur" "")"
printf '{"fingerprint":"old","completedAt":1,"targetStatus":[]}' >"$CFIP_RUNTIME_DIR/validation-targets-status.json"
summary="$(CFIP_VALIDATION_TARGETS_FINGERPRINT="$cur_fp" cfip_vt_status_summary_json "$cur" generic "")"
json_assert "$summary" '.lastValidation==null' "stale validation status must be hidden"
printf '{"completedAt":1,"targetStatus":[]}' >"$CFIP_RUNTIME_DIR/validation-targets-status.json"
summary="$(CFIP_VALIDATION_TARGETS_FINGERPRINT="$cur_fp" cfip_vt_status_summary_json "$cur" generic "")"
json_assert "$summary" '.lastValidation==null' "legacy status without fingerprint must be hidden"
printf '{"fingerprint":"%s","completedAt":1,"targetStatus":[]}' "$cur_fp" >"$CFIP_RUNTIME_DIR/validation-targets-status.json"
summary="$(CFIP_VALIDATION_TARGETS_FINGERPRINT="$cur_fp" cfip_vt_status_summary_json "$cur" generic "")"
json_assert "$summary" '.lastValidation!=null and .lastValidation.completedAt==1' "matching fingerprint status stays visible"

printf 'PASS generic validation target config, redaction, fingerprint, resolver validation and legacy view\n'
