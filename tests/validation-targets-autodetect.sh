#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Backend auto-detection contract with deterministic probe and DNS doubles.
# Exercises HTTP/WS/gRPC discrimination, catch-all fallbacks, multi-IP
# stability, DNS path proof failures, resolver precedence, redaction and
# read-only behavior without touching a router or network.
set -euo pipefail
cd "$(dirname "$0")/.."
source package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/validation-probes.sh
source package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/validation-targets.sh

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
json_assert() { local json="$1" filter="$2" msg="$3"; jsonq -e "$filter" >/dev/null 2>&1 <<<"$json" || { printf '%s\n' "$json" >&2; fail "$msg"; }; }

CFIP_VT_RESOLV_CONF_AUTO="/nonexistent/resolv.conf.auto"
CFIP_DNS_RESOLVER="203.0.113.53"
MOCK_WS="fail"; MOCK_GRPC="fail"; MOCK_HTTP="app"; MOCK_TLS="ok"; MOCK_TCP="ok"
MOCK_DNS="single"; MOCK_DNS_STATE="resolved"; MOCK_PROOF="ok"; MOCK_QUERY_LOG=""; MOCK_MULTI_STATUS="503"; MOCK_MULTI_BUDGET="0"

cfip_vt_dns_path_prove() {
    local r="$1" f="$2"
    if [[ "$MOCK_PROOF" != ok ]]; then
        jsonq -cn --arg r "$r" --arg f "$f" '{resolver:$r,family:$f,proven:false,mode:"unsupported",reason:"dns_53_unsupported_in_mode",transports:{}}'
        return 0
    fi
    jsonq -cn --arg r "$r" --arg f "$f" '{resolver:$r,family:$f,proven:true,mode:"native",reason:"direct_egress",transports:{udp:{proven:true,mode:"native"},tcp:{proven:true,mode:"native"}}}'
}
cfip_is_public_candidate() { case "$1" in 10.*|127.*|192.168.*|0.*|::1) return 1 ;; esac; return 0; }
cfip_dns_query_json() {
    local domain="$1" resolver="$2" family="$3"
    [[ -z "$MOCK_QUERY_LOG" ]] || printf '%s|%s\n' "$resolver" "$family" >>"$MOCK_QUERY_LOG"
    if [[ "$MOCK_DNS_STATE" == negative ]]; then
        jsonq -cn --arg d "$domain" --arg r "$resolver" '{domain:$d,resolver:$r,state:"negative",addresses:[],queryTransport:"udp+tcp",transportVerified:["udp","tcp"]}'
        return 0
    fi
    if [[ "$family" == ipv4 ]]; then
        local addrs='["203.0.113.10"]'
        [[ "$MOCK_DNS" == multi ]] && addrs='["203.0.113.10","203.0.113.11"]'
        [[ "$MOCK_DNS_STATE" == filtered ]] && addrs='["10.0.0.7"]'
        jsonq -cn --arg d "$domain" --arg r "$resolver" --argjson a "$addrs" '{domain:$d,resolver:$r,state:"resolved",addresses:$a,queryTransport:"udp+tcp",transportVerified:["udp","tcp"]}'
    else
        jsonq -cn --arg d "$domain" --arg r "$resolver" '{domain:$d,resolver:$r,state:"negative",addresses:[],queryTransport:"udp+tcp",transportVerified:["udp","tcp"]}'
    fi
}
mkrec() { # ip adapter code success err ct total headers
    local ip="$1" adapter="$2" code="$3" success="$4" err="$5" ct="$6" total="${7:-110}" headers='{}'
    if [[ $# -ge 8 ]]; then headers="$8"; fi
    jsonq -cn --arg ip "$ip" --arg adapter "$adapter" --argjson code "$code" --argjson success "$success" \
      --arg err "$err" --arg ct "$ct" --argjson total "$total" --argjson headers "$headers" \
      '{ip:$ip,family:"ipv4",domain:"t.example",targetId:"autodetect",adapter:$adapter,host:"t.example",port:443,
        success:$success,errorClass:$err,httpCode:$code,responseHeaders:($headers + (if $ct=="" then {} else {"content-type":$ct} end)),
        totalMs:$total,detail:"sensitive-detail-must-be-removed"}'
}
cfip_vp_probe_target() {
    local ip="$1" fam="$2" target="$3" timeout="$4" adapter path
    adapter="$(jsonq -r '.adapter' <<<"$target")"; path="$(jsonq -r '.path // "/"' <<<"$target")"
    case "$adapter" in
      tcp)
        if [[ "$MOCK_TCP" == fail ]]; then mkrec "$ip" tcp 0 false connect "" 10; else mkrec "$ip" tcp 0 true none "" 10; fi ;;
      tls)
        if [[ "$MOCK_TLS" == ok ]]; then mkrec "$ip" tls 0 true none "" 40; else mkrec "$ip" tls 0 false certificate_invalid "" 25; fi ;;
      ws|wss)
        if [[ "$adapter" == wss && "$MOCK_TLS" == fail ]]; then
            mkrec "$ip" "$adapter" 0 false certificate_invalid "" 25 '{}'
        elif [[ "$MOCK_WS" == catch ]]; then
            mkrec "$ip" "$adapter" 101 true none "" 80 '{"upgrade":"websocket","connection":"Upgrade","set-cookie":"sid=secret","x-api-key":"secret"}'
        elif [[ "$MOCK_WS" == ok && "$path" == "/ws" ]]; then
            mkrec "$ip" "$adapter" 101 true none "" 80 '{"upgrade":"websocket","connection":"Upgrade","set-cookie":"sid=secret","x-api-key":"secret","authorization":"Bearer secret","x-trace":"ok"}'
        else
            mkrec "$ip" "$adapter" 404 false http_status_mismatch "" 30 '{}'
        fi ;;
      grpc|grpcs)
        local target_path="/svc"
        if [[ "$adapter" == grpcs && "$MOCK_TLS" == fail ]]; then
            mkrec "$ip" "$adapter" 0 false certificate_invalid "" 25 '{}'
        elif [[ "$MOCK_GRPC" == ok && "$path" == "$target_path" ]]; then
            mkrec "$ip" "$adapter" 200 true none "application/grpc" 90 '{"content-type":"application/grpc","set-cookie":"sid=secret"}'
        elif [[ "$MOCK_GRPC" == catch ]]; then
            mkrec "$ip" "$adapter" 200 true none "application/grpc" 90 '{"content-type":"application/grpc","set-cookie":"sid=secret"}'
        elif [[ "$MOCK_GRPC" == none && "$path" != /cfi-probe-* ]]; then
            mkrec "$ip" "$adapter" 0 false grpc_no_response "" 400 '{}'
        elif [[ "$MOCK_GRPC" == noh2 ]]; then
            mkrec "$ip" "$adapter" 0 false http2_unsupported "" 15 '{}'
        else
            mkrec "$ip" "$adapter" 404 false http_status_mismatch "" 30 '{}'
        fi ;;
      http|https)
        case "$MOCK_HTTP" in
          app)
            if [[ "$path" == "/app" ]]; then
                if [[ "$MOCK_DNS" == multi && "$ip" == "203.0.113.11" && "$MOCK_MULTI_BUDGET" == 1 ]]; then
                    mkrec "$ip" "$adapter" 0 false measurement_budget "" 400 '{}'
                elif [[ "$MOCK_DNS" == multi && "$ip" == "203.0.113.11" && "$MOCK_MULTI_STATUS" == 503 ]]; then
                    mkrec "$ip" "$adapter" 503 true none "application/x-app" 130 '{"content-type":"application/x-app"}'
                else
                    mkrec "$ip" "$adapter" 200 true none "application/x-app" 120 '{"content-type":"application/x-app","set-cookie":"sid=secret","authorization":"Bearer secret"}'
                fi
            elif [[ "$path" == "/" ]]; then
                mkrec "$ip" "$adapter" 200 true none "text/html" 100 '{"content-type":"text/html"}'
            else
                mkrec "$ip" "$adapter" 404 true none "text/html" 30 '{"content-type":"text/html"}'
            fi ;;
          catchall)
            mkrec "$ip" "$adapter" 302 true none "text/html" 50 '{"content-type":"text/html","set-cookie":"sid=secret"}' ;;
          timeout)
            mkrec "$ip" "$adapter" 0 false timeout "" 400 '{}' ;;
        esac ;;
    esac
}

run_auto() { cfip_vt_autodetect "$1"; }

# --- Input grammar and forced adapters/ports. ---
for inp in 'http://user@example.com/x' 'https://example.com/x?y=1' 'https://example.com/x#f' 'https://example.com/a b' 'example.com:99999/x' 'cf-pool.home.arpa/x' 'localhost/x' '127.0.0.1/x' 127.0.0.1/x "$(printf 'example.com/a\tb')"; do
    out="$(run_auto "$(jsonq -cn --arg i "$inp" '{input:$i}')")"
    [[ "$(jsonq -r '.success' <<<"$out")" == false ]] || fail "invalid input accepted: $inp"
done
out="$(run_auto '{"input":"example.com/'$(printf 'a%.0s' $(seq 1 1025))'"}')"
[[ "$(jsonq -r '.errorCode' <<<"$out")" == invalid_input || "$(jsonq -r '.errorCode' <<<"$out")" == invalid_path ]] || fail "overlong path accepted"

MOCK_WS="ok"; MOCK_HTTP="app"
out="$(run_auto '{"input":"example.com/ws"}')"
json_assert "$out" '.success==true and .mode=="read-only" and .config.adapter=="wss" and .config.port==443 and .config.path=="/ws" and .config.expectedStatus==[101] and .config.method=="GET" and .config.validationLevel=="ws-upgrade" and .config.auth.mode=="none" and .config.dnsAnchor==true and (.message|contains("not saved"))' "WS detected over default TLS"
json_assert "$out" '.summary.validationLevel=="ws-upgrade" and .summary.samples>=4 and .summary.successfulSamples>=1 and .summary.tlsAvailable==true and .summary.chosenIp=="203.0.113.10" and .summary.dnsResolver=="203.0.113.53"' "WS summary fields"
json_assert "$out" '(.summary.responseHeaders|has("set-cookie")|not) and (.summary.responseHeaders|has("authorization")|not) and (.summary.responseHeaders|has("x-api-key")|not) and .summary.responseHeaders["x-trace"]=="ok"' "summary header redaction"
json_assert "$out" '(.probes|map(.detail)|all(.==null)) and (.probes|map(.responseHeaders // {})|map(has("set-cookie") or has("authorization") or has("x-api-key"))|any|not)' "probe redaction"

out="$(run_auto '{"input":"ws://example.com/ws"}')"
json_assert "$out" '.success==true and .config.adapter=="ws" and .config.port==80 and .summary.tlsAvailable==false' "forced ws plaintext port 80"

# http:// fixes transport only; WS is still auto-detected.
MOCK_WS="fail"; MOCK_GRPC="fail"; MOCK_HTTP="app"; MOCK_TLS="fail"
out="$(run_auto '{"host":"example.com","port":80,"path":"/app","scheme":"http"}')"
json_assert "$out" '.success==true and .config.adapter=="http" and .config.port==80 and .config.path=="/app" and .config.expectedStatus==[200]' "structured scheme http fixes transport"
MOCK_TLS="ok"

MOCK_WS="ok"; MOCK_GRPC="ok"; MOCK_HTTP="app"
out="$(run_auto '{"input":"http://example.com:80/ws","input":"http://example.com/ws"}')"
json_assert "$out" '.success==true and .config.adapter=="ws" and .config.port==80' "http scheme still detects WebSocket"
out="$(run_auto '{"input":"http://example.com/svc"}')"
json_assert "$out" '.success==true and .config.adapter=="grpc" and .config.port==80 and .config.expectedStatus==[200] and .config.expectContentTypePrefix=="application/grpc" and .config.method=="POST"' "http scheme still detects gRPC plaintext"

MOCK_WS="fail"; MOCK_GRPC="ok"; MOCK_HTTP="app"
out="$(run_auto '{"input":"grpcs://example.com/svc"}')"
json_assert "$out" '.success==true and .config.adapter=="grpcs" and .config.port==443 and .config.path=="/svc" and .config.expectedStatus==[200] and .config.expectContentTypePrefix=="application/grpc" and .config.httpVersion==null and .config.validationLevel=="grpc-h2" and .summary.tlsAvailable==true' "gRPC h2 detected"
out="$(run_auto '{"input":"grpc://example.com/svc"}')"
json_assert "$out" '.success==true and .config.adapter=="grpc" and .config.port==80' "gRPC h2c detected"

# --- Catch-all responses never become rules. ---
MOCK_WS="catch"; MOCK_GRPC="fail"; MOCK_HTTP="catchall"; MOCK_TLS="ok"
out="$(run_auto '{"input":"example.com/ws"}')"
json_assert "$out" '.success==false and .errorCode=="path_indistinguishable" and .uncertain==true and .tlsAvailable==true' "WS catch-all is uncertain"
MOCK_WS="fail"; MOCK_GRPC="catch"; MOCK_HTTP="catchall"
out="$(run_auto '{"input":"example.com/svc"}')"
json_assert "$out" '.success==false and .errorCode=="path_indistinguishable" and .uncertain==true' "gRPC catch-all is uncertain"
MOCK_WS="fail"; MOCK_GRPC="fail"; MOCK_HTTP="catchall"
out="$(run_auto '{"input":"example.com/ws"}')"
json_assert "$out" '.success==false and .errorCode=="path_indistinguishable" and .uncertain==true and .tlsAvailable==true' "HTTP catch-all/indistinguishable path is uncertain"
MOCK_HTTP="timeout"; MOCK_TLS="ok"
out="$(run_auto '{"input":"example.com/ws"}')"
json_assert "$out" '.success==false and .errorCode=="path_indistinguishable" and .uncertain==true and .tlsAvailable==true' "TLS fallback capability reported when only TLS works"
MOCK_TLS="fail"
out="$(run_auto '{"input":"example.com/ws"}')"
json_assert "$out" '.success==false and .tlsAvailable==false' "TLS fallback false when handshake fails"

# Forced WebSocket failures preserve the real error and TLS capability.
MOCK_WS="fail"; MOCK_HTTP="app"; MOCK_TLS="ok"; MOCK_GRPC="fail"
out="$(run_auto '{"input":"wss://example.com/ws"}')"
json_assert "$out" '.success==false and .errorCode=="http_status_mismatch" and .tlsAvailable==true' "forced wss failure keeps status mismatch and TLS capability"
out="$(run_auto '{"input":"ws://example.com/ws"}')"
json_assert "$out" '.success==false and .tlsAvailable==false' "forced ws failure has no TLS fallback"

# --- gRPC uncertainty fallbacks. ---
MOCK_GRPC="noh2"; MOCK_WS="fail"
out="$(run_auto '{"input":"grpc://example.com/svc"}')"
json_assert "$out" '.success==false and .errorCode=="http2_unsupported" and (.uncertain // false)==false' "forced gRPC without HTTP/2 does not downgrade"
MOCK_GRPC="none"; MOCK_HTTP="app"; MOCK_TLS="ok"
out="$(run_auto '{"input":"example.com/app"}')"
json_assert "$out" '.success==true and .config.adapter=="https" and .config.expectedStatus==[200] and (.summary.notes|index("grpc_no_response")!=null)' "stable distinguishable HTTP saved while noting gRPC no response"
MOCK_GRPC="none"; MOCK_WS="fail"; MOCK_HTTP="catchall"; MOCK_TLS="ok"
out="$(run_auto '{"input":"example.com/svc"}')"
json_assert "$out" '.success==false and .errorCode=="grpc_no_response" and .uncertain==true and .tlsAvailable==true' "gRPC no response without HTTP distinction is uncertain"
MOCK_GRPC="none"; MOCK_HTTP="app"; MOCK_TLS="ok"
out="$(run_auto '{"input":"grpc://example.com/svc"}')"
json_assert "$out" '.success==false and .errorCode=="grpc_no_response" and .uncertain==true and .tlsAvailable==false' "forced grpc no response is uncertain without TLS capability"
out="$(run_auto '{"input":"grpcs://example.com/svc"}')"
json_assert "$out" '.success==false and .errorCode=="grpc_no_response" and .uncertain==true and .tlsAvailable==true' "forced grpcs no response reports TLS capability"

# --- Plain HTTP detection and multi-IP stability. ---
MOCK_WS="fail"; MOCK_GRPC="fail"; MOCK_HTTP="app"; MOCK_DNS="single"
out="$(run_auto '{"input":"https://example.com/app"}')"
json_assert "$out" '.success==true and .config.adapter=="https" and .config.port==443 and .config.path=="/app" and .config.expectedStatus==[200] and .config.httpVersion=="1.1" and .summary.tlsAvailable==true' "HTTP status rule detected"
json_assert "$out" '.config.headers=={} and .config.expectHeader==null and .config.dnsAnchor==true and .config.ipFamily=="auto" and .config.sni=="example.com"' "detected config contains no auth/headers"
MOCK_DNS="multi"
out="$(run_auto '{"input":"https://example.com/app"}')"
json_assert "$out" '.success==false and .errorCode=="multi_ip_mismatch" and .uncertain==true and (.probes|length)>0 and (.probes|map(.detail)|all(.==null))' "multi-IP mismatch is uncertain and keeps safe probes"
MOCK_MULTI_BUDGET="1"
out="$(run_auto '{"input":"https://example.com/app"}')"
json_assert "$out" '.success==false and .errorCode=="measurement_budget" and .uncertain==true' "second-IP budget exhaustion is reported as budget exhaustion, not address mismatch"
MOCK_MULTI_BUDGET="0"
MOCK_DNS="single"; MOCK_HTTP="timeout"; MOCK_TCP="fail"
out="$(run_auto '{"input":"example.com/app"}')"
json_assert "$out" '.success==false and .errorCode=="tcp_unreachable"' "unreachable TCP fails"
MOCK_TCP="ok"

# --- DNS proof, explicit resolver behavior, no fallback, literal IP. ---
MOCK_HTTP="app"; MOCK_WS="ok"; MOCK_TLS="ok"
MOCK_PROOF="fail"
out="$(run_auto '{"input":"example.com/ws"}')"
json_assert "$out" '.success==false and .errorCode=="dns_path_unsupported" and (.dns.proofs[0].proven==false)' "explicit resolver without proven DNS 53 path fails without fallback"
MOCK_PROOF="ok"; MOCK_DNS_STATE="negative"
tmpdir="$(mktemp -d)"; trap 'rm -rf "$tmpdir"' EXIT
printf 'nameserver 198.51.100.53\n' >"$tmpdir/resolv.auto"
export CFIP_VT_RESOLV_CONF_AUTO="$tmpdir/resolv.auto"
MOCK_QUERY_LOG="$tmpdir/queries.log"; : >"$MOCK_QUERY_LOG"
out="$(run_auto '{"input":"example.com/ws"}')"
json_assert "$out" '.success==false and .errorCode=="resolution_failed" and .dns.state=="negative" and .dns.resolver=="203.0.113.53"' "explicit resolver negative answer fails"
[[ "$(cut -d'|' -f1 "$tmpdir/queries.log" | sort -u)" == "203.0.113.53" ]] || fail "explicit resolver fell back to another resolver"
MOCK_DNS_STATE="resolved"; MOCK_QUERY_LOG=""
CFIP_DNS_RESOLVER=""
export CFIP_VT_RESOLV_CONF_AUTO="$tmpdir/missing-auto"
out="$(run_auto '{"input":"example.com/ws"}')"
json_assert "$out" '.success==false and .errorCode=="resolution_failed" and .dns.error=="no_dns_resolver"' "empty resolver set never falls back to a hard-coded public resolver"
CFIP_DNS_RESOLVER="not-an-ip"
out="$(run_auto '{"input":"example.com/ws"}')"
json_assert "$out" '.success==false and .errorCode=="invalid_resolver"' "invalid configured resolver fails"
CFIP_DNS_RESOLVER="203.0.113.53"; MOCK_DNS_STATE="filtered"
out="$(run_auto '{"input":"example.com/ws"}')"
json_assert "$out" '.success==false and .errorCode=="resolution_failed"' "private-only answers are rejected"
MOCK_DNS_STATE="resolved"
out="$(run_auto '{"input":"https://203.0.113.20/app"}')"
json_assert "$out" '.success==true and .config.host=="203.0.113.20" and .summary.dns.literal==true and (.summary.dnsResolver==null)' "IP literal skips DNS and SNI"
MOCK_HTTP="catchall"; MOCK_WS="fail"; MOCK_GRPC="fail"
out="$(run_auto '{"input":"example.com/ws","resolver":"auto"}')"
json_assert "$out" '.success==false and .errorCode=="path_indistinguishable"' "resolver auto means WAN selection"

printf 'PASS generic validation target auto-detection grammar, adapters, fallbacks, DNS proof, stability and redaction\n'
