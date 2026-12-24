#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Validation probe adapter contract using the restricted helper test double
# and a deterministic curl double. No network access is required.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"
source package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/validation-probes.sh

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
assert() { local json="$1" filter="$2" msg="$3"; jsonq -e "$filter" >/dev/null 2>&1 <<<"$json" || { printf '%s\n' "$json" >&2; fail "$msg"; }; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cp tests/fixtures/fake-cfip-mark-curl.py "$tmp/bin/cfip-mark-curl"
chmod +x "$tmp/bin/cfip-mark-curl"
FAKE="$tmp/bin/cfip-mark-curl"
export FAKE_LOG="$tmp/argv.log" FAKE_SCENARIO="ws-ok" CFIP_VP_CAPTURE_HEADERS=0

# Production resolvers are not present in a host shell; inject the test double.
cfip_mark_curl_bin() { printf '%s' "$FAKE"; }
CFIP_CURL_BIN="$FAKE"
CFIP_DP_MODE=native
unset CFIP_PROBE_EXEC CFIP_AUTH_PASSWORD || true

target() { # adapter host port path extra-json-merged
    local adapter="$1" host="$2" port="$3" path="$4" extra='{}' sni="$2"
    if [[ $# -ge 5 ]]; then extra="$5"; fi
    if [[ "$host" =~ ^[0-9.]+$ || "$host" == *:* ]]; then sni=""; fi
    jsonq -cn --arg adapter "$adapter" --arg host "$host" --argjson port "$port" --arg path "$path" --arg sni "$sni" --argjson extra "$extra" '
      {id:"t",name:$host,enabled:true,host:$host,port:$port,adapter:$adapter,ipFamily:"auto",
       path:$path,method:(if $adapter=="grpc" or $adapter=="grpcs" then "POST" elif $adapter=="tcp" or $adapter=="tls" then null else "GET" end),
       httpVersion:(if $adapter=="grpc" or $adapter=="grpcs" then null else "1.1" end),
       expectedStatus:(if $adapter=="ws" or $adapter=="wss" then [101] elif $adapter=="grpc" or $adapter=="grpcs" then [200] elif $adapter=="tcp" or $adapter=="tls" then [] else ["200-499"] end),
       expectContentTypePrefix:(if $adapter=="grpc" or $adapter=="grpcs" then "application/grpc" else null end),
       expectHeader:null,headers:{},sni:(if $sni=="" then null else $sni end),alpn:[],timeoutSec:null,
       dnsAnchor:false,subprotocol:null,auth:{mode:"none"},
       validationLevel:(if $adapter=="tcp" then "tcp" elif $adapter=="tls" then "tls" elif $adapter=="ws" or $adapter=="wss" then "ws-upgrade" elif $adapter=="grpc" or $adapter=="grpcs" then "grpc-h2" else "http-status" end)} + $extra'
}
last_argv() { tail -1 "$FAKE_LOG"; }
arg_has() { last_argv | jsonq -e --arg a "$1" '.argv|index($a)!=null' >/dev/null; }
arg_pair() { last_argv | jsonq -e --arg k "$1" --arg v "$2" '[.argv as $a | range(0;($a|length)-1) | select($a[.]==$k and $a[.+1]==$v)]|length>0' >/dev/null; }

# --- WebSocket protocol contract ---
: >"$FAKE_LOG"; export FAKE_SCENARIO="ws-ok"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target ws example.com 80 /ws '{"subprotocol":"chat","headers":{"X-Test":"one"}}')" 3)"
assert "$rec" '.success==true and .adapter=="ws" and .httpCode==101 and .errorClass=="none" and .totalMs==50 and .colo=="LHR"' "WS 101 handshake accepted with CF-RAY colo"
arg_has "--abort-after-headers" || fail "WS helper must abort after headers"
arg_has "--http1.1" || fail "WS probe must force HTTP/1.1"
arg_pair "--resolve" "example.com:80:203.0.113.10" || fail "WS must pin candidate IP"
arg_pair "-H" "Upgrade: websocket" || fail "WS must send Upgrade: websocket"
arg_pair "-H" "Sec-WebSocket-Protocol: chat" || fail "WS must send subprotocol"
arg_has "-k" && fail "TLS verification bypass flag must never be passed"
last_argv | jsonq -e '.mark=="0"' >/dev/null || fail "native helper must run with CFIP_SO_MARK=0"
last_argv | jsonq -e '[.argv[]|select(startswith("Sec-WebSocket-Key: "))]|length==1 and (.[0]|length)>19' >/dev/null || fail "WS must send one generated key"

FAKE_SCENARIO="ws-noaccept"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target ws example.com 80 /ws)" 3)"
assert "$rec" '.success==false and .errorClass=="ws_accept_mismatch"' "WS rejects omitted Sec-WebSocket-Accept"
FAKE_SCENARIO="ws-wrongaccept"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target ws example.com 80 /ws)" 3)"
assert "$rec" '.success==false and .errorClass=="ws_accept_mismatch"' "WS rejects wrong Sec-WebSocket-Accept"
FAKE_SCENARIO="ws-wrongsubprotocol"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target ws example.com 80 /ws '{"subprotocol":"chat"}')" 3)"
assert "$rec" '.success==false and .errorClass=="ws_subprotocol_mismatch"' "WS rejects a response that did not echo the requested subprotocol"
FAKE_SCENARIO="ws-ok"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target ws example.com 80 /ws '{"subprotocol":"chat"}')" 3)"
assert "$rec" '.success==true' "WS accepts the echoed subprotocol"
FAKE_SCENARIO="ws-noupgrade"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target ws example.com 80 /ws)" 3)"
assert "$rec" '.success==false and .errorClass=="ws_upgrade_missing"' "WS 101 without Upgrade is ws_upgrade_missing"
FAKE_SCENARIO="ws-badconn"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target ws example.com 80 /ws)" 3)"
assert "$rec" '.success==false and .errorClass=="ws_upgrade_missing"' "WS Connection token must include upgrade"
FAKE_SCENARIO="ws-404"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target ws example.com 80 /ws)" 3)"
assert "$rec" '.success==false and .errorClass=="http_status_mismatch" and .httpCode==404' "WS non-101 is a status mismatch"

# IPv6 pinning and SNI stay separate.
: >"$FAKE_LOG"; FAKE_SCENARIO="ws-ok"
rec="$(cfip_vp_probe_target 2001:db8::10 ipv6 "$(target wss example.com 8443 /ws '{"sni":"edge.example.com"}')" 3)"
assert "$rec" '.success==true and .family=="ipv6" and .adapter=="wss"' "wss IPv6 success"
arg_pair "--resolve" "edge.example.com:8443:[2001:db8::10]" || fail "IPv6 candidate must use bracketed --resolve"
arg_has "https://edge.example.com:8443/ws" || fail "wss must use https URL and SNI hostname"
arg_has "-6" || fail "IPv6 family must select -6"

# --- gRPC HTTP/2 contract ---
: >"$FAKE_LOG"; export FAKE_SCENARIO="grpc-ok"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target grpc example.com 80 /svc)" 3)"
assert "$rec" '.success==true and .adapter=="grpc" and .httpCode==200 and .httpVersion=="2" and .successful==null' "gRPC h2c detected"
arg_has "--http2-prior-knowledge" || fail "grpc h2c must use prior knowledge"
arg_has "--abort-after-headers" || fail "gRPC helper must stop after response headers"
arg_pair "-X" "POST" || fail "gRPC must POST"
arg_pair "-H" "Content-Type: application/grpc" || fail "gRPC must send application/grpc"
arg_pair "-H" "TE: trailers" || fail "gRPC must send TE: trailers"
last_argv | jsonq -e '[.argv[]|select(.=="--data-binary")]|length==1' >/dev/null || fail "gRPC must send request body file"

FAKE_SCENARIO="grpc-nostatus"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target grpc example.com 80 /svc)" 3)"
assert "$rec" '.success==true' "gRPC does not require grpc-status 0 or any grpc-status"
FAKE_SCENARIO="grpc-badtype"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target grpc example.com 80 /svc)" 3)"
assert "$rec" '.success==false and .errorClass=="content_type_mismatch"' "gRPC rejects non-gRPC content type"
FAKE_SCENARIO="grpc-404"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target grpc example.com 80 /svc)" 3)"
assert "$rec" '.success==false and .errorClass=="http_status_mismatch"' "gRPC 404 is a status mismatch"
FAKE_SCENARIO="grpc-http1"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target grpc example.com 80 /svc)" 3)"
assert "$rec" '.success==false and .errorClass=="http2_unsupported"' "gRPC over HTTP/1.1 is http2_unsupported, never downgraded"
FAKE_SCENARIO="grpc-timeout"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target grpc example.com 80 /svc)" 3)"
assert "$rec" '.success==false and .errorClass=="grpc_no_response"' "gRPC timeout without headers is grpc_no_response"
FAKE_SCENARIO="grpc-timeout-headers"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target grpc example.com 80 /svc)" 3)"
assert "$rec" '.success==true' "gRPC headers received before timeout prove reachability"

: >"$FAKE_LOG"; FAKE_SCENARIO="grpc-ok"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target grpcs example.com 443 /svc)" 3)"
assert "$rec" '.success==true and .adapter=="grpcs"' "grpcs success"
arg_has "--http2" || fail "grpcs must negotiate HTTP/2 over TLS"
arg_has "https://example.com/svc" || fail "grpcs must use https URL"

# --- Helper requirement in every mode ---
unset -f cfip_mark_curl_bin
unset CFIP_MARK_CURL_BIN CFIP_PROBE_EXEC
for mode in native identity mark; do
    rec="$(CFIP_DP_MODE="$mode" cfip_vp_probe_target 203.0.113.10 ipv4 "$(target ws example.com 80 /ws)" 3)"
    assert "$rec" '.success==false and .errorClass=="protocol_unsupported_in_mode" and .executorFailure==true and .curlExit==0' "missing helper must return protocol_unsupported_in_mode ($mode)"
done
export FAKE_SCENARIO="grpc-ok"
rec="$(CFIP_DP_MODE=native cfip_vp_probe_target 203.0.113.10 ipv4 "$(target grpc example.com 80 /svc)" 3)"
assert "$rec" '.success==false and .errorClass=="protocol_unsupported_in_mode"' "missing helper on gRPC is protocol_unsupported_in_mode"

# Helper fail-closed: unsupported arguments exit 125 from the helper and are
# reported as executor failure, never as a protocol mismatch.
cfip_mark_curl_bin() { printf '%s' "$FAKE"; }
rec="$(FAKE_UNSUPPORTED=1 cfip_vp_probe_target 203.0.113.10 ipv4 "$(target ws example.com 80 /ws)" 3)"
assert "$rec" '.success==false and .errorClass=="measurement_executor_failed" and .executorFailure==true and .curlExit==125' "helper argument failure must fail closed"

# Mark mode runs the same protocol rules through probe-exec's whitelist and
# passes the configured SO_MARK value; a malformed mark fails before exec.
: >"$FAKE_LOG"; export FAKE_SCENARIO="ws-ok"
rec="$(CFIP_DP_MODE=mark CFIP_DP_MARK=42 CFIP_PROBE_EXEC="$REPO/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/probe-exec" \
    cfip_vp_probe_target 203.0.113.10 ipv4 "$(target ws example.com 80 /ws)" 3)"
assert "$rec" '.success==true and .adapter=="ws"' "mark mode WS succeeds through whitelisted helper"
last_argv | jsonq -e '.mark=="42"' >/dev/null || fail "mark helper must receive CFIP_SO_MARK from probe-exec"
rec="$(CFIP_DP_MODE=mark CFIP_DP_MARK=notnum CFIP_PROBE_EXEC="$REPO/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/probe-exec" \
    cfip_vp_probe_target 203.0.113.10 ipv4 "$(target ws example.com 80 /ws)" 3)"
assert "$rec" '.success==false and .executorFailure==true' "invalid mark value fails closed"

# Identity mode still uses SO_MARK=0 when probe-exec is not present in a host test.
: >"$FAKE_LOG"
unset CFIP_PROBE_EXEC
rec="$(CFIP_DP_MODE=identity cfip_vp_probe_target 203.0.113.10 ipv4 "$(target ws example.com 80 /ws)" 3)"
assert "$rec" '.success==true' "identity mode WS helper runs with mark 0"
last_argv | jsonq -e '.mark=="0"' >/dev/null || fail "identity helper without probe-exec must pass mark 0"

# --- TLS adapter verifies certificates; never passes -k ---
export CFIP_DP_MODE=native FAKE_SCENARIO="tls-ok"
: >"$FAKE_LOG"
rec="$(CFIP_VP_CAPTURE_HEADERS=0 cfip_vp_probe_target 203.0.113.10 ipv4 "$(target tls example.com 443 / '{"expectedStatus":[]}')" 3)"
assert "$rec" '.success==true and .adapter=="tls"' "TLS handshake success"
FAKE_SCENARIO="cert"
rec="$(CFIP_VP_CAPTURE_HEADERS=0 cfip_vp_probe_target 203.0.113.10 ipv4 "$(target tls example.com 443 / '{"expectedStatus":[]}')" 3)"
assert "$rec" '.success==false and .errorClass=="certificate_invalid"' "certificate failure is certificate_invalid"
FAKE_SCENARIO="tls-handshake"
rec="$(CFIP_VP_CAPTURE_HEADERS=0 cfip_vp_probe_target 203.0.113.10 ipv4 "$(target tls example.com 443 / '{"expectedStatus":[]}')" 3)"
assert "$rec" '.success==false and .errorClass=="tls_handshake_failed"' "TLS handshake failure is tls_handshake_failed"
FAKE_SCENARIO="tls-ok"
: >"$FAKE_LOG"
rec="$(CFIP_VP_CAPTURE_HEADERS=0 cfip_vp_probe_target 203.0.113.10 ipv4 "$(target tls example.com 443 / '{"expectedStatus":[],"alpn":["h2"]}')" 3)"
arg_has "-k" && fail "TLS probe must never bypass verification"
arg_pair "--resolve" "example.com:443:203.0.113.10" || fail "TLS must pin candidate IP"
FAKE_SCENARIO="tls-alpn-http1"
rec="$(CFIP_VP_CAPTURE_HEADERS=0 cfip_vp_probe_target 203.0.113.10 ipv4 "$(target tls example.com 443 / '{"expectedStatus":[],"alpn":["h2"]}')" 3)"
assert "$rec" '.success==false and .errorClass=="alpn_mismatch"' "TLS ALPN h2 must not pass after falling back to HTTP/1.1"
FAKE_SCENARIO="tls-ok"

# --- Plain HTTP(S) contract, headers, ranges, path pinning ---
export FAKE_SCENARIO="http-ok" CFIP_VP_CAPTURE_HEADERS=0
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target https example.com 443 /app)" 3)"
assert "$rec" '.success==true and .adapter=="https" and .httpCode==200 and .responseHeaders==null' "HTTPS status rule succeeds"
rec="$(FAKE_SCENARIO=http-ok FAKE_CODE=301 cfip_vp_probe_target 203.0.113.10 ipv4 "$(target https example.com 443 /app '{"expectedStatus":["200-399"]}')" 3)"
assert "$rec" '.success==true' "status range matches 301"
rec="$(FAKE_SCENARIO=http-ok FAKE_CODE=302 cfip_vp_probe_target 203.0.113.10 ipv4 "$(target https example.com 443 /app '{"expectedStatus":[200]}')" 3)"
assert "$rec" '.success==false and .errorClass=="http_status_mismatch"' "status mismatch is reported"
FAKE_SCENARIO="http-ct"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target https example.com 443 /app '{"expectContentTypePrefix":"application/grpc"}')" 3)"
assert "$rec" '.success==false and .errorClass=="content_type_mismatch"' "content-type prefix mismatch"
FAKE_SCENARIO="http-ok"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target https example.com 443 /app '{"expectHeader":{"name":"X-Contract","contains":"ready"}}')" 3)"
assert "$rec" '.success==true' "expectHeader match succeeds"
FAKE_SCENARIO="http-noheader"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target https example.com 443 /app '{"expectHeader":{"name":"X-Contract","contains":"ready"}}')" 3)"
assert "$rec" '.success==false and .errorClass=="header_mismatch"' "missing expectHeader is header_mismatch"

export FAKE_SCENARIO="http-ok" CFIP_VP_CAPTURE_HEADERS=1
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target https example.com 443 /app)" 3)"
assert "$rec" '.success==true and .responseHeaders["content-type"]=="application/x-app" and .responseHeaders["x-contract"]=="ready"' "header capture returns lowercase map"
export CFIP_VP_CAPTURE_HEADERS=0

rec="$(FAKE_REMOTE=198.51.100.9 FAKE_SCENARIO=http-ok cfip_vp_probe_target 203.0.113.10 ipv4 "$(target https example.com 443 /app)" 3)"
assert "$rec" '.success==false and .errorClass=="measurement_path_intervention" and .pathInterventionSuspected==true' "remote IP mismatch flags path intervention"

: >"$FAKE_LOG"
rec="$(cfip_vp_probe_target 203.0.113.10 ipv4 "$(target https 203.0.113.20 443 /app '{"sni":null}')" 3)"
assert "$rec" '.success==true' "literal host target succeeds"
arg_pair "--connect-to" "203.0.113.20:443:203.0.113.10:443" || fail "IP host must pin through --connect-to"
arg_has "https://203.0.113.20/app" || fail "literal host URL must stay literal"

: >"$FAKE_LOG"
rec="$(cfip_vp_probe_target 2001:db8::10 ipv6 "$(target https 2001:db8::20 443 /app '{"sni":null}')" 3)"
assert "$rec" '.success==true' "IPv6 literal host succeeds"
arg_pair "--connect-to" "[2001:db8::20]:443:[2001:db8::10]:443" || fail "IPv6 literal host connect-to must be bracketed"
arg_has "https://[2001:db8::20]/app" || fail "IPv6 literal URL must be bracketed"

# --- TCP adapter and mark-mode capability boundary ---
rec="$(CFIP_DP_MODE=mark cfip_vp_probe_target 203.0.113.10 ipv4 "$(target tcp example.com 443 /)" 3)"
assert "$rec" '.success==false and .errorClass=="protocol_unsupported_in_mode" and .executorFailure==true' "mark mode TCP is a whole-round mode error"
rec="$(CFIP_DP_MODE=native cfip_vp_probe_target 127.0.0.1 ipv4 "$(target tcp example.com 1 / '{"host":"127.0.0.1","sni":null}')" 1)"
assert "$rec" '.success==false and (.errorClass=="connect" or .errorClass=="timeout")' "TCP refused connection is a connection failure"

# Aggregate contract: any failing target fails the candidate, latency is the
# slowest target, and target results are preserved.
export FAKE_SCENARIO="ws-ok"
: >"$FAKE_LOG"
python3 - <<'PYSRV' &
import socket, time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0)); s.listen(5)
with open("/tmp/cfip-probe-test-port", "w") as f: f.write(str(s.getsockname()[1]))
time.sleep(3)
PYSRV
srv=$!
for _ in $(seq 1 50); do [[ -s /tmp/cfip-probe-test-port ]] && break; sleep 0.05; done
port="$(cat /tmp/cfip-probe-test-port)"; rm -f /tmp/cfip-probe-test-port
ok_tcp="$(target tcp 127.0.0.1 "$port" / '{"host":"127.0.0.1","sni":null}')"
ok_ws="$(target ws 127.0.0.1 80 /ws)"
agg="$(cfip_vp_probe_targets 127.0.0.1 ipv4 3 "[$ok_tcp,$ok_ws]")"
assert "$agg" '.success==true and .targetCount==2 and .successCount==2 and .probeCount==2 and (.targetResults|length)==2' "all targets pass"
kill "$srv" 2>/dev/null || true; wait "$srv" 2>/dev/null || true
export FAKE_SCENARIO="ws-404"
agg="$(cfip_vp_probe_targets 203.0.113.10 ipv4 3 "[$(target https example.com 443 /app),$(target ws example.com 80 /ws)]")"
assert "$agg" '.success==false and .errorClass=="http_status_mismatch" and .failingTargetId=="t" and (.targetCount==2)' "any failing target fails candidate"
agg="$(cfip_vp_probe_targets 203.0.113.10 ipv4 3 "[]")"
assert "$agg" '.success==false and .errorClass=="no_enabled_targets" and .probeCount==0' "empty target set is explicit"

# Targets run cheapest-first, and a clear failure stops the candidate early.
export FAKE_SCENARIO="ws-404"
: >"$FAKE_LOG"
t_ws="$(target ws example.com 80 /ws)"; t_http="$(target https example.com 443 /app '{"expectedStatus":[404]}')"
agg="$(cfip_vp_probe_targets 203.0.113.10 ipv4 3 "[$t_ws,$t_http]")"
assert "$agg" '.success==false and .errorClass=="http_status_mismatch" and .targetCount==2 and (.targetResults|length)==2' "HTTP runs before WS and WS 404 fails the candidate"
[[ "$(wc -l <"$FAKE_LOG")" -eq 2 ]] || fail "adapter-cost order must probe HTTP before WS"
: >"$FAKE_LOG"
t_http500="$(target https example.com 443 /app '{"expectedStatus":[200]}')"
agg="$(cfip_vp_probe_targets 203.0.113.10 ipv4 3 "[$t_ws,$t_http500]")"
assert "$agg" '.success==false and .errorClass=="http_status_mismatch" and (.targetResults|length)==1 and .targetCount==2 and .notRunTargetCount==1' "clear target failure stops remaining targets"
[[ "$(wc -l <"$FAKE_LOG")" -eq 1 ]] || fail "early stop must not invoke the later target helper"
export FAKE_SCENARIO="ws-ok"

printf 'PASS validation probe adapters: WS RFC6455, gRPC HTTP/2, TLS, TCP, helper pinning, redaction-boundary and aggregation\n'
