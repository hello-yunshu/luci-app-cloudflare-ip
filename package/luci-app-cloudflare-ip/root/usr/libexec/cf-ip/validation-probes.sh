#!/usr/bin/env bash
# shellcheck shell=bash
# Generic validation probe adapters.
#
# One target is described by a normalized object from validation-targets.sh.
# Every probe pins the candidate address, verifies only the configured
# protocol/status/header contract, records the connected address evidence, and
# returns one stable record shape. A multi-target run is an aggregate over all
# enabled targets: every target must pass and the slowest target supplies the
# latency used for ranking and reuse limits.

cfip_vp_lower() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }

CFIP_VP_WANT_FORMAT='%{http_code},%{time_connect},%{time_appconnect},%{time_starttransfer},%{time_total},%{remote_ip},%{http_version}'

cfip_vp_now_ms() {
    if declare -F cfip_now_millis >/dev/null 2>&1; then cfip_now_millis; return; fi
    local value
    value="$(date +%s%3N 2>/dev/null || true)"
    if [[ "$value" =~ ^[0-9]{13,}$ ]]; then printf '%s' "$value"; else printf '%s000' "$(date +%s)"; fi
}

cfip_vp_is_ip_literal() {
    local host="$1" o
    if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        if declare -F cfip_is_ipv4 >/dev/null 2>&1 && cfip_is_ipv4 "$host"; then return 0; fi
        for o in "${BASH_REMATCH[@]:1}"; do
            (( 10#$o <= 255 )) || return 1
        done
        return 0
    fi
    [[ "$host" == *:*:* && "$host" != *[!0-9A-Fa-f:.]* ]]
}

cfip_vp_ipv6_normalize() {
    local ip="$1"
    ip="${ip#[}"; ip="${ip%]}"; cfip_vp_lower "$ip"
}

cfip_vp_ips_equal() {
    local a="$1" b="$2"
    [[ "$a" == *:* || "$b" == *:* ]] || { [[ "$a" == "$b" ]]; return; }
    if declare -F cfip_expand_ipv6_hex >/dev/null 2>&1; then
        [[ "$(cfip_expand_ipv6_hex "$a" 2>/dev/null || printf '%s' "$a")" == \
           "$(cfip_expand_ipv6_hex "$b" 2>/dev/null || printf '%s' "$b")" ]]
        return
    fi
    [[ "$(cfip_vp_ipv6_normalize "$a")" == "$(cfip_vp_ipv6_normalize "$b")" ]]
}

cfip_vp_remaining_seconds() {
    local remaining
    remaining="$(cfip_deadline_remaining 2>/dev/null || printf 86400)"
    [[ "$remaining" =~ ^[0-9]+$ ]] || remaining=86400
    printf '%s' "$remaining"
}

cfip_vp_effective_timeout() {
    local requested="$1" target_timeout="${2:-0}" deadline_s
    [[ "$requested" =~ ^[0-9]+$ && "$requested" -gt 0 ]] || requested=5
    [[ "$target_timeout" =~ ^[0-9]+$ && "$target_timeout" -gt 0 ]] || target_timeout="$requested"
    ((target_timeout < requested)) && requested="$target_timeout"
    deadline_s="$(cfip_vp_remaining_seconds)"
    ((deadline_s > 0)) || { printf '0'; return; }
    ((requested > deadline_s)) && requested="$deadline_s"
    printf '%s' "$requested"
}

cfip_vp_status_matches() {
    local code="$1" expected_json="$2"
    jq -en --argjson code "${code:-0}" --argjson expected "$expected_json" '
      def sm($c; $e):
        if ($e|type)=="number" then ($e==$c)
        elif ($e|type)=="string" and $e=="1xx" then ($c>=100 and $c<200)
        elif ($e|type)=="string" and $e=="2xx" then ($c>=200 and $c<300)
        elif ($e|type)=="string" and $e=="3xx" then ($c>=300 and $c<400)
        elif ($e|type)=="string" and $e=="4xx" then ($c>=400 and $c<500)
        elif ($e|type)=="string" and $e=="5xx" then ($c>=500 and $c<600)
        elif ($e|type)=="string" then
          ($e|split("-")) as $p
          | (($p|length)==2) and ($p[0]|tonumber? // -1)>=100 and ($p[1]|tonumber? // -1)<=599
            and ($c>=($p[0]|tonumber)) and ($c<=($p[1]|tonumber))
        else false end;
      any($expected[]; sm($code; .))' 2>/dev/null
}

# Header files come from `curl -D`; keep the first matching field, case
# insensitive, without CR. HTTP/2 emits lowercase names.
cfip_vp_header_value() {
    local file="$1" name="$2"
    [[ -f "$file" && -r "$file" ]] || return 1
    awk -v want="$(printf '%s' "$name" | tr 'A-Z' 'a-z')" '
      { sub(/\r$/, "") }
      /^HTTP\// { next }
      /:/ {
        key=$0; sub(/:.*/, "", key); key=tolower(key)
        if (key==want) { val=$0; sub(/^[^:]*:[[:space:]]*/, "", val); print val; exit }
      }' "$file"
}

cfip_vp_header_contains() {
    local value
    value="$(cfip_vp_header_value "$1" "$2" 2>/dev/null)" || return 1
    [[ "$(cfip_vp_lower "$value")" == *"$(cfip_vp_lower "$3")"* ]]
}

cfip_vp_header_prefix() {
    local value
    value="$(cfip_vp_header_value "$1" "$2" 2>/dev/null)" || return 1
    [[ "$(cfip_vp_lower "$value")" == "$(cfip_vp_lower "$3")"* ]]
}

# CF-RAY ends in the serving colo, e.g. "...-FRA". 302/404 responses carry it
# too, so this is independent of whether the target contract passed.
cfip_vp_header_colo() {
    local ray suffix
    ray="$(cfip_vp_header_value "$1" CF-RAY 2>/dev/null)" || return 1
    ray="${ray//$'\r'/}"; ray="${ray// /}"
    [[ "$ray" == *-* ]] || return 1
    suffix="${ray##*-}"
    [[ "$suffix" =~ ^[A-Za-z0-9]{2,8}$ ]] || return 1
    printf '%s' "$suffix" | tr 'a-z' 'A-Z'
}

cfip_vp_curl_bin() {
    if [[ "${CFIP_DP_MODE:-native}" == mark ]]; then
        declare -F cfip_mark_curl_bin >/dev/null 2>&1 || return 1
        cfip_mark_curl_bin 2>/dev/null
    elif [[ -n "${CFIP_CURL_BIN:-}" ]]; then
        [[ -x "$CFIP_CURL_BIN" ]] || return 1
        printf '%s' "$CFIP_CURL_BIN"
    else
        command -v curl 2>/dev/null || return 1
    fi
}

# WS/gRPC must stop as soon as the response header block is complete. Stock
# curl cannot do that reliably for an upgraded or streaming connection, so
# these adapters require the restricted cfip-mark-curl helper in every mode.
# In native/identity it runs with CFIP_SO_MARK=0 (no socket mark).
cfip_vp_protocol_helper_bin() {
    local bin=""
    if declare -F cfip_mark_curl_bin >/dev/null 2>&1; then
        bin="$(cfip_mark_curl_bin 2>/dev/null || true)"
    elif [[ -n "${CFIP_MARK_CURL_BIN:-}" ]]; then
        bin="$CFIP_MARK_CURL_BIN"
    fi
    [[ -n "$bin" && -x "$bin" ]] || return 1
    printf '%s' "$bin"
}

cfip_vp_probe_exec() {
    local helper="${CFIP_PROBE_EXEC:-${CFIP_LIB_DIR:-/usr/libexec/cf-ip}/probe-exec}"
    if [[ -x "$helper" ]]; then printf '%s' "$helper"; fi
}

# Run through probe-exec (proxy stripping + identity/mark enforcement) when it
# is available; unit shells without the packaged helper still strip proxies.
cfip_vp_run() {
    local helper
    helper="$(cfip_vp_probe_exec)"
    if [[ -n "$helper" ]]; then
        "$helper" "$@"
    else
        ( unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy FTP_PROXY ftp_proxy NO_PROXY no_proxy
          "$@" )
    fi
}

# Emit the minimal probe record. JSON values are passed as --argjson where they
# are already computed numbers/booleans.
cfip_vp_record_json() {
    jq -cn \
      --arg ip "$1" --arg family "$2" --arg domain "$3" --arg targetId "$4" --arg targetName "$5" \
      --arg adapter "$6" --arg host "$7" --argjson port "${8:-0}" --argjson success "${9:-false}" \
      --arg errorClass "${10:-none}" --argjson curlExit "${11:-0}" --argjson httpCode "${12:-0}" \
      --argjson connectMs "${13:-0}" --argjson tlsMs "${14:-0}" --argjson ttfbMs "${15:-0}" --argjson totalMs "${16:-0}" \
      --arg remoteIp "${17:-}" --arg expectedIp "${18:-$1}" --arg pathEvidence "${19:-unavailable}" \
      --argjson pathBlocked "${20:-false}" --argjson executorFailure "${21:-false}" --arg detail "${22:-}" \
      --arg httpVersion "${23:-}" --arg validationLevel "${24:-}" \
      '{schemaVersion:1,ip:$ip,family:$family,domain:$domain,targetId:$targetId,targetName:$targetName,
        adapter:$adapter,host:$host,port:$port,success:$success,errorClass:$errorClass,curlExit:$curlExit,
        httpCode:$httpCode,connectMs:$connectMs,tlsMs:$tlsMs,ttfbMs:$ttfbMs,totalMs:$totalMs,
        remoteIp:$remoteIp,expectedIp:$expectedIp,pathEvidence:$pathEvidence,
        pathInterventionSuspected:$pathBlocked,executorFailure:$executorFailure,detail:$detail,
        httpVersion:$httpVersion,validationLevel:$validationLevel}'
}

cfip_vp_ms_from_seconds() {
    awk -v x="${1:-0}" 'BEGIN { if (x !~ /^[0-9.]+$/) x=0; printf "%.3f", x*1000 }'
}

# TCP connect probe. Mark mode has no restricted TCP helper, so it fails
# explicitly instead of silently using an unmarked path.
cfip_vp_probe_tcp() {
    local ip="$1" family="$2" target_json="$3" timeout_s="$4"
    local port host target_id target_name start elapsed rc=0 path_evidence="pinned-endpoint"
    port="$(jq -r '.port' <<<"$target_json")"
    host="$(jq -r '.host' <<<"$target_json")"
    target_id="$(jq -r '.id // ""' <<<"$target_json")"
    target_name="$(jq -r '.name // .host' <<<"$target_json")"
    if [[ "${CFIP_DP_MODE:-native}" == mark ]]; then
        cfip_vp_record_json "$ip" "$family" "$host" "$target_id" "$target_name" tcp "$host" "$port" \
            false protocol_unsupported_in_mode 0 0 0 0 0 0 "" "$ip" "$path_evidence" false true "mark helper has no TCP adapter" "" tcp
        return 0
    fi
    local connect_target="$ip"
    [[ "$family" == ipv6 ]] && connect_target="$ip"
    local helper bash_bin
    helper="$(cfip_vp_probe_exec)"
    bash_bin="$(command -v bash 2>/dev/null || printf '/bin/bash')"
    local timeout_bin
    timeout_bin="$(command -v timeout 2>/dev/null || true)"
    start="$(cfip_vp_now_ms)"
    if [[ -n "$timeout_bin" ]]; then
        if [[ "${CFIP_DP_MODE:-native}" == identity && -n "$helper" ]]; then
            "$helper" "$timeout_bin" "$timeout_s" "$bash_bin" -c 'exec 3<>"/dev/tcp/$1/$2"' cfip-tcp "$connect_target" "$port" >/dev/null 2>&1 || rc=$?
        else
            "$timeout_bin" "$timeout_s" "$bash_bin" -c 'exec 3<>"/dev/tcp/$1/$2"' cfip-tcp "$connect_target" "$port" >/dev/null 2>&1 || rc=$?
        fi
    else
        # BusyBox sleep may reject fractional seconds; use one-second polling
        # only as a fallback when the timeout applet is unavailable.
        if [[ "${CFIP_DP_MODE:-native}" == identity && -n "$helper" ]]; then
            ( "$helper" "$bash_bin" -c 'exec 3<>"/dev/tcp/$1/$2"' cfip-tcp "$connect_target" "$port" ) >/dev/null 2>&1 &
        else
            ( exec 3<>"/dev/tcp/$connect_target/$port" ) >/dev/null 2>&1 &
        fi
        local pid=$! waited=0
        while kill -0 "$pid" 2>/dev/null; do
            if (( waited >= timeout_s )); then
                kill "$pid" 2>/dev/null || true
                wait "$pid" 2>/dev/null || true
                rc=124
                break
            fi
            sleep 1
            waited=$((waited + 1))
        done
        if (( rc == 0 )); then
            wait "$pid" 2>/dev/null || rc=$?
        fi
    fi
    elapsed=$(( $(cfip_vp_now_ms) - start ))
    (( elapsed < 0 )) && elapsed=0
    local success=false err=none
    if (( rc == 0 )); then success=true
    elif (( rc == 124 )); then err=timeout
    else err=connect; fi
    # A failed wait in bash reports 1 for connection refused; timeout is 124
    # from our own loop. Executor failure (125) is preserved.
    if (( rc == 125 || rc == 126 || rc == 127 )); then err=measurement_executor_failed; fi
    cfip_vp_record_json "$ip" "$family" "$host" "$target_id" "$target_name" tcp "$host" "$port" \
        "$success" "$err" "$rc" 0 "$elapsed" 0 "$elapsed" "$elapsed" "" "$ip" "$path_evidence" false \
        "$([[ "$err" == measurement_executor_failed ]] && printf true || printf false)" "" "" tcp
}

cfip_vp_ws_accept() {
    # RFC 6455 accept: base64(SHA1(key + GUID)). Encode from the hex digest
    # directly so shell variables never need to carry NUL bytes.
    local key="$1" hex i j k b0 b1 b2 out chars
    hex="$(printf '%s258EAFA5-E914-47DA-95CA-C5AB0DC85B11' "$key" | sha1sum 2>/dev/null | awk '{print $1}')"
    if [[ ! "$hex" =~ ^[0-9a-fA-F]{40}$ ]]; then
        hex="$(printf '%s258EAFA5-E914-47DA-95CA-C5AB0DC85B11' "$key" | openssl dgst -sha1 2>/dev/null | awk '{print $NF}')"
    fi
    [[ "$hex" =~ ^[0-9a-fA-F]{40}$ ]] || return 1
    chars='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
    out=""
    i=0
    while (( i < 36 )); do
        j=$((i + 2)); k=$((i + 4))
        b0=$((16#${hex:$i:2})); b1=$((16#${hex:$j:2})); b2=$((16#${hex:$k:2}))
        out="${out}${chars:$((b0 >> 2)):1}${chars:$((((b0 & 3) << 4) | (b1 >> 4))):1}"
        out="${out}${chars:$((((b1 & 15) << 2) | (b2 >> 6))):1}${chars:$((b2 & 63)):1}"
        i=$((i + 6))
    done
    b0=$((16#${hex:36:2})); b1=$((16#${hex:38:2}))
    out="${out}${chars:$((b0 >> 2)):1}${chars:$((((b0 & 3) << 4) | (b1 >> 4))):1}${chars:$(((b1 & 15) << 2)):1}"
    printf '%s=' "$out"
}

# Core curl adapter. $1 ip, $2 family, $3 target JSON, $4 timeout seconds.
cfip_vp_probe_curl() {
    local ip="$1" family="$2" target_json="$3" timeout_s="$4"
    local adapter host port path method http_version expected_json ct_prefix expect_header_name expect_header_contains
    local sni auth_mode auth_user auth_pass subprotocol
    adapter="$(jq -r '.adapter' <<<"$target_json")"
    host="$(jq -r '.host' <<<"$target_json")"
    port="$(jq -r '.port' <<<"$target_json")"
    path="$(jq -r '.path // "/"' <<<"$target_json")"
    method="$(jq -r '.method // "GET"' <<<"$target_json")"
    http_version="$(jq -r '.httpVersion // "auto"' <<<"$target_json")"
    expected_json="$(jq -c '.expectedStatus // []' <<<"$target_json")"
    ct_prefix="$(jq -r '.expectContentTypePrefix // ""' <<<"$target_json")"
    expect_header_name="$(jq -r '.expectHeader.name // ""' <<<"$target_json")"
    expect_header_contains="$(jq -r '.expectHeader.contains // ""' <<<"$target_json")"
    sni="$(jq -r '.sni // ""' <<<"$target_json")"
    auth_mode="$(jq -r '.auth.mode // "none"' <<<"$target_json")"
    auth_user="$(jq -r '.auth.username // ""' <<<"$target_json")"
    auth_pass="$(jq -r '.auth.password // ""' <<<"$target_json")"
    subprotocol="$(jq -r '.subprotocol // ""' <<<"$target_json")"
    local target_id target_name validation_level
    target_id="$(jq -r '.id // ""' <<<"$target_json")"
    target_name="$(jq -r '.name // .host' <<<"$target_json")"
    validation_level="$(jq -r '.validationLevel // "http-status"' <<<"$target_json")"

    local protocol_adapter=false
    case "$adapter" in ws|wss|grpc|grpcs) protocol_adapter=true ;; esac
    local curl_bin=""
    if [[ "$protocol_adapter" == true ]]; then
        curl_bin="$(cfip_vp_protocol_helper_bin 2>/dev/null || true)"
        if [[ -z "$curl_bin" || ! -x "$curl_bin" ]]; then
            cfip_vp_record_json "$ip" "$family" "$host" "$target_id" "$target_name" "$adapter" "$host" "$port" \
                false protocol_unsupported_in_mode 0 0 0 0 0 0 "" "$ip" unavailable false true \
                "WS/gRPC requires the restricted response-header helper" "" "$validation_level"
            return 0
        fi
    else
        curl_bin="$(cfip_vp_curl_bin 2>/dev/null || true)"
        if [[ -z "$curl_bin" || ! -x "$curl_bin" ]]; then
            cfip_vp_record_json "$ip" "$family" "$host" "$target_id" "$target_name" "$adapter" "$host" "$port" \
                false measurement_executor_failed 125 0 0 0 0 0 "" "$ip" unavailable false true "curl unavailable" "" "$validation_level"
            return 0
        fi
    fi

    local schema url_host pin_host url scheme
    case "$adapter" in
        https|wss|grpcs|tls) scheme=https ;;
        *) scheme=http ;;
    esac
    if [[ -n "$sni" ]]; then
        url_host="$sni"
    else
        url_host="$host"
    fi
    if cfip_vp_is_ip_literal "$url_host"; then
        if [[ "$url_host" == *:* ]]; then url_host="[$url_host]"; fi
    fi
    local default_port=80
    [[ "$scheme" == https ]] && default_port=443
    if [[ "$port" == "$default_port" ]]; then
        url="${scheme}://${url_host}${path}"
    else
        url="${scheme}://${url_host}:${port}${path}"
    fi

    # Always pin the connection to the candidate address. Hostname URLs use
    # --resolve; literal-IP URLs cannot be pinned through --resolve, so they
    # use --connect-to instead. No lookup of the target hostname can bypass
    # the tested address.
    local pin_needed=true pin_kind=resolve pin_host_raw pin_addr
    local connect_ip="$ip"
    pin_host_raw="${sni:-$host}"
    if cfip_vp_is_ip_literal "$pin_host_raw"; then
        pin_kind=connect-to
        pin_host="$pin_host_raw"
        [[ "$pin_host" == *:* ]] && pin_host="[$pin_host]"
    else
        pin_kind=resolve
        pin_host="$pin_host_raw"
    fi
    pin_addr="$connect_ip"
    [[ "$pin_addr" == *:* ]] && pin_addr="[$pin_addr]"

    local tmpdir hdrfile bodyfile authfile stderrfile rawfile
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/cfip-vp.XXXXXX")" || {
        cfip_vp_record_json "$ip" "$family" "$host" "$target_id" "$target_name" "$adapter" "$host" "$port" \
            false measurement_executor_failed 125 0 0 0 0 0 "" "$ip" unavailable false true "tempdir unavailable" "" "$validation_level"
        return 0
    }
    hdrfile="$tmpdir/headers"; : >"$hdrfile"
    bodyfile="$tmpdir/body"; stderrfile="$tmpdir/stderr"; rawfile="$tmpdir/raw"
    local -a args
    args=(-q -sS)
    if [[ "$family" == ipv6 ]]; then args+=(-6); else args+=(-4); fi
    args+=(--noproxy '*' --connect-timeout "$timeout_s" --max-time "$timeout_s")
    if [[ "$pin_needed" == true ]]; then
        if [[ "$pin_kind" == connect-to ]]; then
            local pin_target="$connect_ip"; [[ "$pin_target" == *:* ]] && pin_target="[$pin_target]"
            args+=(--connect-to "${pin_host}:${port}:${pin_target}:${port}")
        else
            args+=(--resolve "${pin_host}:${port}:${pin_addr}")
        fi
    fi
    args+=(-D "$hdrfile" -o /dev/null)

    local mark_mode=false
    [[ "${CFIP_DP_MODE:-native}" == mark ]] && mark_mode=true

    case "$adapter" in
        tls)
            ;;

        ws|wss)
            local ws_key
            ws_key="$(head -c 16 /dev/urandom 2>/dev/null | base64 2>/dev/null | tr -d '\n' || true)"
            if [[ ${#ws_key} -ne 24 ]] && command -v openssl >/dev/null 2>&1; then
                ws_key="$(openssl rand -base64 16 2>/dev/null | tr -d '\n' || true)"
            fi
            [[ ${#ws_key} -eq 24 ]] || ws_key="dGhlIHNhbXBsZSBub25jZQ=="
            args+=(--http1.1 -X GET -H 'Connection: Upgrade' -H 'Upgrade: websocket'
                   -H "Sec-WebSocket-Key: $ws_key" -H 'Sec-WebSocket-Version: 13')
            [[ -n "$subprotocol" ]] && args+=(-H "Sec-WebSocket-Protocol: $subprotocol")
            args+=(--abort-after-headers)
            ;;
        grpc|grpcs)
            printf '\0\0\0\0\0' >"$bodyfile"
            if [[ "$adapter" == grpcs ]]; then args+=(--http2); else args+=(--http2-prior-knowledge); fi
            args+=(-X POST -H 'Content-Type: application/grpc' -H 'TE: trailers' --data-binary "@${bodyfile}" --abort-after-headers)
            ;;
        *)
            case "$http_version" in
                1.1) args+=(--http1.1) ;;
                2) args+=(--http2) ;;
                *) ;;
            esac
            if [[ "$method" == HEAD ]]; then args+=(-I); else args+=(-X "$method"); fi
            ;;
    esac
    # Custom non-sensitive headers configured by the user.
    while IFS=$'\t' read -r hname hvalue; do
        [[ -n "$hname" ]] || continue
        args+=(-H "${hname}: ${hvalue}")
    done < <(jq -r '(.headers // {}) | to_entries[] | [.key, (.value|tostring)] | @tsv' <<<"$target_json")

    local auth_env=false
    if [[ "$auth_mode" == basic || "$auth_mode" == digest ]]; then
        if [[ "$mark_mode" == true ]]; then
            args+=(--auth-mode "$auth_mode" --auth-user "$auth_user" --auth-env CFIP_AUTH_PASSWORD)
            auth_env=true
        else
            authfile="$tmpdir/curl-auth"
            ( umask 077; printf 'user = "%s:%s"\n' \
                "$(printf '%s' "$auth_user" | sed 's/[\\"]/\\&/g')" \
                "$(printf '%s' "$auth_pass" | sed 's/[\\"]/\\&/g')" >"$authfile" )
            args+=(-K "$authfile")
        fi
    fi

    local alpn_csv
    alpn_csv="$(jq -r '(.alpn // []) | join(",")' <<<"$target_json")"
    if [[ -n "$alpn_csv" ]] && "$curl_bin" --help all 2>/dev/null | grep -q -- '--alpn'; then
        args+=(--alpn "$alpn_csv")
    elif [[ "$alpn_csv" == "h2" ]]; then
        args+=(--http2)
    elif [[ "$alpn_csv" == "http/1.1" ]]; then
        args+=(--http1.1)
    fi
    args+=(-w "$CFIP_VP_WANT_FORMAT" "$url")
    local rc=0 raw='' err_text=''
    local protocol_mark_zero=false
    [[ "$protocol_adapter" == true && "$mark_mode" != true ]] && protocol_mark_zero=true
    if [[ "$auth_env" == true ]]; then
        if [[ "$protocol_mark_zero" == true ]]; then
            raw="$(CFIP_SO_MARK=0 CFIP_AUTH_PASSWORD="$auth_pass" cfip_vp_run "$curl_bin" "${args[@]}" 2>"$stderrfile")" || rc=$?
        else
            raw="$(CFIP_AUTH_PASSWORD="$auth_pass" cfip_vp_run "$curl_bin" "${args[@]}" 2>"$stderrfile")" || rc=$?
        fi
    else
        if [[ "$protocol_mark_zero" == true ]]; then
            raw="$(CFIP_SO_MARK=0 cfip_vp_run "$curl_bin" "${args[@]}" 2>"$stderrfile")" || rc=$?
        else
            raw="$(cfip_vp_run "$curl_bin" "${args[@]}" 2>"$stderrfile")" || rc=$?
        fi
    fi
    [[ -f "$stderrfile" ]] && err_text="$(tr '\n' ' ' <"$stderrfile" 2>/dev/null | cut -c1-240)"
    printf '%s' "$raw" >"$rawfile"
    local code=0 connect=0 tls=0 ttfb=0 total=0 remote_ip='' http_ver='' field_count=0
    IFS=',' read -r code connect tls ttfb total remote_ip http_ver _ <<<"$raw"
    field_count="$(awk -F',' '{print NF}' <<<"$raw" 2>/dev/null || printf 0)"
    # Support a mock/older adapter that prints only the first six fields.
    if [[ -z "$http_ver" ]]; then http_ver=""; fi
    [[ "$code" =~ ^[0-9]+$ ]] || code=0
    [[ "$connect" =~ ^[0-9.]+$ ]] || connect=0
    [[ "$tls" =~ ^[0-9.]+$ ]] || tls=0
    [[ "$ttfb" =~ ^[0-9.]+$ ]] || ttfb=0
    [[ "$total" =~ ^[0-9.]+$ ]] || total=0
    local connect_ms tls_ms ttfb_ms total_ms
    connect_ms="$(cfip_vp_ms_from_seconds "$connect")"
    tls_ms="$(cfip_vp_ms_from_seconds "$tls")"
    ttfb_ms="$(cfip_vp_ms_from_seconds "$ttfb")"
    total_ms="$(cfip_vp_ms_from_seconds "$total")"

    local success=false err=none path_blocked=false path_evidence=unavailable expected_ip="$ip"
    if [[ -n "$remote_ip" ]]; then
        path_evidence=connected-address
        if ! cfip_vp_ips_equal "$remote_ip" "$expected_ip"; then
            path_blocked=true
            success=false
            err=measurement_path_intervention
        fi
    fi

    if [[ "$path_blocked" != true ]]; then
        case "$adapter" in
            ws|wss)
                if (( rc == 0 || rc == 28 || rc == 42 )) && [[ "$code" == 101 ]] \
                   && cfip_vp_header_contains "$hdrfile" Upgrade websocket \
                   && cfip_vp_header_contains "$hdrfile" Connection upgrade; then
                    local ws_accept ws_expected
                    ws_accept="$(cfip_vp_header_value "$hdrfile" Sec-WebSocket-Accept 2>/dev/null || true)"
                    ws_accept="${ws_accept// /}"
                    ws_expected="$(cfip_vp_ws_accept "${ws_key:-dGhlIHNhbXBsZSBub25jZQ==}" 2>/dev/null || true)"
                    ws_expected="${ws_expected// /}"
                    local ws_subproto
                    ws_subproto="$(cfip_vp_header_value "$hdrfile" Sec-WebSocket-Protocol 2>/dev/null || true)"
                    ws_subproto="${ws_subproto// /}"
                    if [[ -z "$ws_accept" || -z "$ws_expected" || "$ws_accept" != "$ws_expected" ]]; then
                        err=ws_accept_mismatch
                    elif [[ -n "$subprotocol" && "$ws_subproto" != "${subprotocol// /}" ]]; then
                        err=ws_subprotocol_mismatch
                    else
                        success=true
                        # Handshake latency is time to the first response byte.
                        total_ms="$ttfb_ms"
                    fi
                elif [[ "$code" == 101 ]]; then
                    err=ws_upgrade_missing
                elif (( rc == 0 || rc == 28 || rc == 42 )); then
                    err=http_status_mismatch
                fi
                ;;
            grpc|grpcs)
                local grpc_status
                grpc_status="$(cfip_vp_header_value "$hdrfile" grpc-status 2>/dev/null || true)"
                # Business RPC success is intentionally not required: any
                # well-formed HTTP/2 gRPC response head proves reachability.
                if (( rc == 0 || rc == 28 || rc == 42 )) && [[ "$code" == 200 ]] \
                   && { [[ -z "$ct_prefix" ]] || cfip_vp_header_prefix "$hdrfile" Content-Type "$ct_prefix"; } \
                   && [[ "${http_ver%%.*}" == 2 ]]; then
                    success=true
                    total_ms="$ttfb_ms"
                elif [[ -n "$http_ver" && "${http_ver%%.*}" != 2 ]] && (( rc == 0 || rc == 28 || rc == 42 )); then
                    err=http2_unsupported
                elif (( rc == 0 || rc == 28 || rc == 42 )) && [[ "$code" == 200 ]]; then
                    if [[ -n "$ct_prefix" ]] && ! cfip_vp_header_prefix "$hdrfile" Content-Type "$ct_prefix"; then err=content_type_mismatch
                    else err=http_status_mismatch; fi
                elif (( rc == 0 || rc == 42 )); then err=http_status_mismatch
                elif (( rc == 28 )); then err=grpc_no_response
                elif (( rc == 52 || rc == 56 )); then err=grpc_no_response
                fi
                ;;
            tls)
                if (( rc == 0 || rc == 28 || rc == 52 || rc == 56 )) && awk -v x="$tls" 'BEGIN{exit !(x>0)}'; then
                    # curl --http2 negotiates and may fall back to HTTP/1.1.
                    # When ALPN only allows h2, a successful HTTP/1.1 response
                    # means ALPN was not satisfied and must not pass as TLS
                    # ALPN proof.
                    if [[ "$alpn_csv" == "h2" && "${http_ver%%.*}" != 2 ]]; then
                        err=alpn_mismatch
                    else
                        success=true
                    fi
                elif (( rc == 60 || rc == 51 || rc == 77 || rc == 90 || rc == 91 )); then
                    err=certificate_invalid
                elif (( rc == 35 || rc == 53 || rc == 54 || rc == 58 || rc == 59 || rc == 66 || rc == 80 || rc == 83 )); then
                    err=tls_handshake_failed
                fi
                ;;
            *)
                if (( rc == 0 )) && [[ "$code" =~ ^[0-9]+$ ]] \
                   && [[ "$(cfip_vp_status_matches "$code" "$expected_json")" == true ]]; then
                    if [[ -n "$ct_prefix" ]] && ! cfip_vp_header_prefix "$hdrfile" Content-Type "$ct_prefix"; then
                        err=content_type_mismatch
                    elif [[ -n "$expect_header_name" ]] && ! cfip_vp_header_contains "$hdrfile" "$expect_header_name" "$expect_header_contains"; then
                        err=header_mismatch
                    else
                        success=true
                    fi
                elif (( rc == 0 )); then err=http_status_mismatch; fi
                ;;
        esac
    fi

    local executor_failure=false
    if [[ "$success" != true && "$path_blocked" != true && "$err" == none ]]; then
        case "$rc" in
            125|126|127) executor_failure=true; err=measurement_executor_failed ;;
            6) err=dns ;;
            7) err=connect ;;
            28) err=timeout ;;
            60|51|77|90|91) err=certificate_invalid ;;
            35|53|54|58|59|66|80|83) err=tls_handshake_failed ;;
            1)
                if grep -Eqi 'http/2|h2c' "$stderrfile" 2>/dev/null && [[ "$adapter" == grpc || "$adapter" == grpcs ]]; then
                    err=http2_unsupported
                elif grep -Eqi 'http/2|h2c|unsupported protocol' "$stderrfile" 2>/dev/null; then
                    err=adapter_unsupported
                else
                    err=http_or_transport
                fi ;;
            *) err=http_or_transport ;;
        esac
    fi
    # Preserve the original curl exit even when the semantic failure is a
    # status mismatch; curlExit=0 shows the transport worked.
    local detail="$err_text" record headers_json='{}'
    record="$(cfip_vp_record_json "$ip" "$family" "$host" "$target_id" "$target_name" "$adapter" "$host" "$port" \
        "$success" "$err" "$rc" "$code" "$connect_ms" "$tls_ms" "$ttfb_ms" "$total_ms" \
        "$remote_ip" "$expected_ip" "$path_evidence" "$path_blocked" "$executor_failure" "$detail" "$http_ver" "$validation_level")"
    if [[ -f "$hdrfile" ]]; then
        local colo=""
        colo="$(cfip_vp_header_colo "$hdrfile" 2>/dev/null || true)"
        record="$(jq -cn --argjson r "$record" --arg colo "$colo" '$r + {colo:(if $colo=="" then null else $colo end)}')"
    fi
    if [[ "${CFIP_VP_CAPTURE_HEADERS:-0}" == 1 && -f "$hdrfile" ]]; then
        headers_json="$(awk '
          { sub(/\r$/, "") }
          /^HTTP\// { next }
          /:/ {
            key=$0; sub(/:.*/, "", key); key=tolower(key)
            val=$0; sub(/^[^:]*:[[:space:]]*/, "", val)
            if (val != "") vals[key] = (key in vals && vals[key] != "" ? vals[key] " | " val : val)
          }
          END { for (k in vals) printf "%s\t%s\n", k, vals[k] }
        ' "$hdrfile" | jq -Rn '[inputs | select(length>0) | split("\t") | {(.[0]): .[1]}] | add // {}' 2>/dev/null || printf '{}')"
        record="$(jq -cn --argjson r "$record" --argjson h "$headers_json" '$r + {responseHeaders:$h}')"
    fi
    printf '%s' "$record"
    rm -rf "$tmpdir"
}

cfip_vp_probe_target() {
    local ip="$1" family="$2" target_json="$3" timeout_s="${4:-5}"
    local adapter target_timeout effective
    adapter="$(jq -r '.adapter' <<<"$target_json")"
    target_timeout="$(jq -r '.timeoutSec // 0' <<<"$target_json")"
    effective="$(cfip_vp_effective_timeout "$timeout_s" "$target_timeout")"
    if (( effective <= 0 )); then
        local host target_id target_name level
        host="$(jq -r '.host' <<<"$target_json")"
        target_id="$(jq -r '.id // ""' <<<"$target_json")"
        target_name="$(jq -r '.name // .host' <<<"$target_json")"
        level="$(jq -r '.validationLevel // ""' <<<"$target_json")"
        cfip_vp_record_json "$ip" "$family" "$host" "$target_id" "$target_name" "$adapter" "$host" \
            "$(jq -r '.port' <<<"$target_json")" false measurement_budget 124 0 0 0 0 0 "" "$ip" unavailable false false "" "" "$level"
        return 0
    fi
    if [[ "$adapter" == tcp ]]; then
        cfip_vp_probe_tcp "$ip" "$family" "$target_json" "$effective"
    else
        cfip_vp_probe_curl "$ip" "$family" "$target_json" "$effective"
    fi
}

# Aggregate every enabled target for one candidate. $1 ip, $2 family, $3 timeout,
# $4 targets JSON array (defaults to CFIP_TARGETS_JSON).
cfip_vp_probe_targets() {
    local ip="$1" family="$2" timeout_s="${3:-5}" targets="${4:-${CFIP_TARGETS_JSON:-[]}}"
    local results='[]' target rec count=0 total=0
    total="$(jq -r '(if type=="array" then . else [.] end) | map(select(.enabled != false)) | length' <<<"$targets" 2>/dev/null || printf 0)"
    [[ "$total" =~ ^[0-9]+$ ]] || total=0
    # Cheapest contract first: TCP -> TLS -> plain HTTP -> Upgrade -> gRPC.
    # A clear failure ends the candidate early; only network-transient errors
    # (timeout / reset-like transport failures) get a single retry.
    while IFS= read -r target; do
        [[ -n "$target" ]] || continue
        rec="$(cfip_vp_probe_target "$ip" "$family" "$target" "$timeout_s")"
        if jq -e '.success != true and (.errorClass == "timeout" or .errorClass == "http_or_transport")' >/dev/null 2>&1 <<<"$rec"; then
            rec="$(cfip_vp_probe_target "$ip" "$family" "$target" "$timeout_s")"
        fi
        results="$(jq -cn --argjson a "$results" --argjson p "$rec" '$a+[$p]')"
        count=$((count+1))
        if ! jq -e '.success == true' >/dev/null 2>&1 <<<"$rec"; then
            break
        fi
    done < <(jq -c '
      def cost: if .adapter=="tcp" then 1
        elif .adapter=="tls" then 2
        elif (.adapter=="http" or .adapter=="https") then 3
        elif (.adapter=="ws" or .adapter=="wss") then 4
        elif (.adapter=="grpc" or .adapter=="grpcs") then 5
        else 9 end;
      (if type=="array" then . else [.] end)
      | map(select(type=="object" and .enabled != false) | . + {__cost: cost})
      | sort_by(.__cost, (.id // .host // ""))[]' <<<"$targets" 2>/dev/null)
    if (( total == 0 )); then
        jq -cn --arg ip "$ip" --arg family "$family" '{schemaVersion:1,ip:$ip,family:$family,domain:"",success:false,errorClass:"no_enabled_targets",curlExit:0,httpCode:0,connectMs:0,tlsMs:0,ttfbMs:0,totalMs:0,remoteIp:"",expectedIp:$ip,pathEvidence:"unavailable",pathInterventionSuspected:false,executorFailure:false,probeCount:0,successCount:0,targetResults:[]}'
        return 0
    fi
    jq -cn --argjson results "$results" --arg ip "$ip" --arg family "$family" --argjson total "$total" '
      ($results) as $r |
      ([ $r[] | select(.success==true) ]) as $ok |
      ([ $r[] | select(.success!=true) ]) as $bad |
      ($bad[0] // {}) as $firstBad |
      {
        schemaVersion:1, ip:$ip, family:$family,
        domain:("targets:"+(($r|length)|tostring)),
        adapter:"multi", targetCount:$total, successCount:($ok|length), probeCount:($r|length),
        notRunTargetCount:([$total-($r|length),0]|max),
        success: (($bad|length)==0 and ($r|length)==$total),
        errorClass: (if ($bad|length)==0 and ($r|length)==$total then "none" else (($firstBad.errorClass // "multi_target_failed")) end),
        failingTargetId: (if ($bad|length)==0 then null else ($firstBad.targetId // null) end),
        curlExit: (if ($bad|length)==0 then 0 else ($firstBad.curlExit // 0) end),
        httpCode: (if ($bad|length)==0 then 0 else ($firstBad.httpCode // 0) end),
        connectMs: (if ($r|length)>0 then ($r|map(.connectMs // 0)|max) else 0 end),
        tlsMs: (if ($r|length)>0 then ($r|map(.tlsMs // 0)|max) else 0 end),
        ttfbMs: (if ($r|length)>0 then ($r|map(.ttfbMs // 0)|max) else 0 end),
        totalMs: (if ($r|length)>0 then ($r|map(.totalMs // 0)|max) else 0 end),
        remoteIp: (($r|map(select(.remoteIp != ""))|.[0].remoteIp) // ""),
        colo: ([$r[] | .colo // empty] | (.[0] // null)),
        colos: ([$r[] | .colo // empty] | unique),
        expectedIp:$ip,
        pathEvidence: (if any($r[]; .pathEvidence=="connected-address") then "connected-address" elif any($r[]; .pathEvidence=="pinned-endpoint") then "pinned-endpoint" else "unavailable" end),
        pathInterventionSuspected: any($r[]; .pathInterventionSuspected==true),
        executorFailure: any($r[]; .executorFailure==true),
        targetResults: $r
      }'
}
