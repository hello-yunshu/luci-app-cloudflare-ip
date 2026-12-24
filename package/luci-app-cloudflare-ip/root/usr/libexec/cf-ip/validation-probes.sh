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

# ucode backend resolution (private to this file; mirrors common.sh).
cfip_vp_lib_dir() {
    printf '%s' "${CFIP_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)}"
}
cfip_vp_self_dir() {
    cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd
}
cfip_vp_cli_path() {
    local lib self
    lib="$(cfip_vp_lib_dir)"; self="$(cfip_vp_self_dir)"
    if [ -f "$lib/cfip-probes-cli.uc" ]; then printf '%s' "$lib/cfip-probes-cli.uc"
    else printf '%s' "$self/cfip-probes-cli.uc"; fi
}
cfip_vp_export_env() {
    if declare -F cfip_export_cfip_env >/dev/null 2>&1; then cfip_export_cfip_env; fi
}
cfip_vp_cli() {
    local bin
    bin="${CFIP_UCODE_BIN:-$(command -v ucode 2>/dev/null || true)}"
    [[ -n "$bin" && -x "$bin" ]] || bin=/usr/bin/ucode
    [[ -x "$bin" ]] || { echo 'ucode is required for CFI JSON operations' >&2; return 1; }
    cfip_vp_export_env
    "$bin" "$(cfip_vp_cli_path)" "$@"
}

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
    cfip_vp_cli status-match "${code:-0}" "$expected_json" 2>/dev/null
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
    cfip_vp_cli record "$1" "$2" "$3" "$4" "$5" "$6" "$7" "${8:-0}" "${9:-false}" \
        "${10:-none}" "${11:-0}" "${12:-0}" "${13:-0}" "${14:-0}" "${15:-0}" "${16:-0}" \
        "${17:-}" "${18:-$1}" "${19:-unavailable}" "${20:-false}" "${21:-false}" "${22:-}" \
        "${23:-}" "${24:-}"
}

cfip_vp_ms_from_seconds() {
    awk -v x="${1:-0}" 'BEGIN { if (x !~ /^[0-9.]+$/) x=0; printf "%.3f", x*1000 }'
}

# TCP connect probe. Mark mode has no restricted TCP helper, so it fails
# explicitly instead of silently using an unmarked path.
cfip_vp_probe_tcp() {
    local ip="$1" family="$2" target_json="$3" timeout_s="$4"
    local port host target_id target_name start elapsed rc=0 path_evidence="pinned-endpoint"
    port="$(cfip_vp_cli get-num "$target_json" port 0)"
    host="$(cfip_vp_cli get-str "$target_json" host "")"
    target_id="$(cfip_vp_cli get-str "$target_json" id "")"
    target_name="$(cfip_vp_cli get-name "$target_json" host)"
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
    adapter="$(cfip_vp_cli get-str "$target_json" adapter "")"
    host="$(cfip_vp_cli get-str "$target_json" host "")"
    port="$(cfip_vp_cli get-num "$target_json" port 0)"
    path="$(cfip_vp_cli get-str "$target_json" path "/")"
    method="$(cfip_vp_cli get-str "$target_json" method "GET")"
    http_version="$(cfip_vp_cli get-str "$target_json" httpVersion "auto")"
    expected_json="$(cfip_vp_cli get-json "$target_json" expectedStatus "[]")"
    ct_prefix="$(cfip_vp_cli get-str "$target_json" expectContentTypePrefix "")"
    expect_header_name="$(cfip_vp_cli get-str "$target_json" expectHeader.name "")"
    expect_header_contains="$(cfip_vp_cli get-str "$target_json" expectHeader.contains "")"
    sni="$(cfip_vp_cli get-str "$target_json" sni "")"
    auth_mode="$(cfip_vp_cli get-str "$target_json" auth.mode "none")"
    auth_user="$(cfip_vp_cli get-str "$target_json" auth.username "")"
    auth_pass="$(cfip_vp_cli get-str "$target_json" auth.password "")"
    subprotocol="$(cfip_vp_cli get-str "$target_json" subprotocol "")"
    local target_id target_name validation_level
    target_id="$(cfip_vp_cli get-str "$target_json" id "")"
    target_name="$(cfip_vp_cli get-name "$target_json" host)"
    validation_level="$(cfip_vp_cli get-str "$target_json" validationLevel "http-status")"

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
    done < <(cfip_vp_cli headers-tsv "$target_json")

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
    alpn_csv="$(cfip_vp_cli alpn-csv "$target_json")"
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
        record="$(cfip_vp_cli add-colo "$record" "$colo")"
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
        ' "$hdrfile" | cfip_vp_cli capture-headers 2>/dev/null || printf '{}')"
        record="$(cfip_vp_cli add-headers "$record" "$headers_json")"
    fi
    printf '%s' "$record"
    rm -rf "$tmpdir"
}

cfip_vp_probe_target() {
    local ip="$1" family="$2" target_json="$3" timeout_s="${4:-5}"
    local adapter target_timeout effective
    adapter="$(cfip_vp_cli get-str "$target_json" adapter "")"
    target_timeout="$(cfip_vp_cli get-num "$target_json" timeoutSec 0)"
    effective="$(cfip_vp_effective_timeout "$timeout_s" "$target_timeout")"
    if (( effective <= 0 )); then
        local host target_id target_name level
        host="$(cfip_vp_cli get-str "$target_json" host "")"
        target_id="$(cfip_vp_cli get-str "$target_json" id "")"
        target_name="$(cfip_vp_cli get-name "$target_json" host)"
        level="$(cfip_vp_cli get-str "$target_json" validationLevel "")"
        cfip_vp_record_json "$ip" "$family" "$host" "$target_id" "$target_name" "$adapter" "$host" \
            "$(cfip_vp_cli get-num "$target_json" port 0)" false measurement_budget 124 0 0 0 0 0 "" "$ip" unavailable false false "" "" "$level"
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
    total="$(cfip_vp_cli count-enabled "$targets" 2>/dev/null || printf 0)"
    [[ "$total" =~ ^[0-9]+$ ]] || total=0
    # Cheapest contract first: TCP -> TLS -> plain HTTP -> Upgrade -> gRPC.
    # A clear failure ends the candidate early; only network-transient errors
    # (timeout / reset-like transport failures) get a single retry.
    while IFS= read -r target; do
        [[ -n "$target" ]] || continue
        rec="$(cfip_vp_probe_target "$ip" "$family" "$target" "$timeout_s")"
        if cfip_vp_cli is-retry "$rec" >/dev/null 2>&1; then
            rec="$(cfip_vp_probe_target "$ip" "$family" "$target" "$timeout_s")"
        fi
        results="$(cfip_vp_cli append "$results" "$rec")"
        count=$((count+1))
        if ! cfip_vp_cli is-success "$rec" >/dev/null 2>&1; then
            break
        fi
    done < <(cfip_vp_cli order-targets "$targets" 2>/dev/null)
    if (( total == 0 )); then
        cfip_vp_cli empty-record "$ip" "$family"
        return 0
    fi
    cfip_vp_cli aggregate "$results" "$ip" "$family" "$total"
}
