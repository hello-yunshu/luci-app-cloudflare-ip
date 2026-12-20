#!/usr/bin/env bash
# Optional Mark executor capability and fixed-purpose installation helper.
#
# This is deliberately not a generic package/URL runner. The package name,
# trust anchors, repository host/path, architectures and ABI are constants.
# Package metadata comes from a signed Yun index; the RPC caller only supplies
# a short-lived confirmation token returned by --mark-info.

CFIP_LIB_DIR="${CFIP_LIB_DIR:-/usr/libexec/cf-ip}"
CFIP_MARK_PACKAGE="cloudflare-ip-mark-exec"
CFIP_MARK_ABI=1
CFIP_MARK_CFST_VERSION="v2.3.5-cfi-mark"
CFIP_MARK_MAX_INDEX_BYTES=16777216
CFIP_MARK_MAX_PACKAGE_BYTES=16777216
CFIP_MARK_TOKEN_TTL=300
CFIP_MARK_INFO_TTL=3600
CFIP_MARK_KEY_ID="e58db45ab792599d"
CFIP_MARK_IPK_KEY_SHA256="0aba6fd7125bc4f66226104e88e7decd288246864c7e47a3751ac8d1030fe714"
CFIP_MARK_APK_KEY_SHA256="78ca0069e07903f303ff04f598bedd8749e152487735e3b53662864c28591df2"
CFIP_MARK_FEED_HOST="hello-yunshu.github.io"
CFIP_MARK_FEED_ROOT="https://hello-yunshu.github.io/yun-openwrt-packages"
CFIP_MARK_RUNTIME_DIR="${CFIP_MARK_RUNTIME_DIR:-${CFIP_RUNTIME_DIR:-/tmp/cf_ip}/mark-install}"
CFIP_MARK_KEY_DIR="${CFIP_MARK_KEY_DIR:-/usr/share/cf-ip}"
CFIP_MARK_AUTO_BIN="${CFIP_MARK_AUTO_BIN:-/usr/bin/cf-ip-auto}"
# Two different clients, two different variables. Downloads of the signed index
# and of the package itself use the ordinary system curl; measurements use the
# packaged Mark client resolved by cfip_mark_curl_bin(). This module is sourced
# after direct-path.sh/observe.sh, so it must never assign the measurement
# variable: doing so silently replaced the packaged client with a bare `curl`.
CFIP_MARK_DOWNLOAD_CURL_BIN="${CFIP_MARK_DOWNLOAD_CURL_BIN:-curl}"
# Package-manager paths are constants in production. They are overridable only
# so a host test can exercise the real parser without writing to /etc.
CFIP_OPKG_CONF="${CFIP_OPKG_CONF:-/etc/opkg.conf}"
CFIP_OPKG_CONF_DIR="${CFIP_OPKG_CONF_DIR:-/etc/opkg}"
CFIP_OPKG_KEYS_DIR="${CFIP_OPKG_KEYS_DIR:-/etc/opkg/keys}"

cfip_mark_now() { date +%s; }

# Load the same live UCI configuration and complete candidate scope as status.
# This is read-only and never starts CFST. Older status records without an
# explicit completeness marker stay limited and therefore cannot unlock install.
cfip_mark_context() {
    local resolve="${1:-authoritative}" fragment='{}'
    load_config aux >/dev/null 2>&1 || return 1
    CFIP_BYPASS_PROXY="$(uci_get cf_ip.main.bypass_proxy 1)"
    # The only scope selector. Status, mark-info, the confirmation token and the
    # pre-transaction recheck must agree on the same range; an explicit
    # diagnostic record wins over older run history and a rejected record never
    # silently falls back, so a fresh check cannot be answered with old evidence.
    fragment="$(cfip_scope_select "${CFIP_STATUS_FILE:-}" \
        "${CFIP_STATUS_DIR:-/etc/cf_ip}/mark-path.json" \
        "${CFIP_IP_TYPE:-ipv4}" "${CFIP_CANDIDATE_BUDGET:-128}" "${CFIP_BYPASS_PROXY:-1}" 2>/dev/null)" || fragment='{}'
    jq -e 'type=="object"' <<<"$fragment" >/dev/null 2>&1 || fragment='{}'
    unset CFIP_MEASUREMENT_CANDIDATE_IPS CFIP_MEASUREMENT_CANDIDATES CFIP_MEASUREMENT_CANDIDATES_FILE
    export CFIP_MEASUREMENT_SCOPE_COMPLETE=false
    export CFIP_MEASUREMENT_POOL_COMPLETE=false
    unset CFIP_MEASUREMENT_TOTAL_COUNT CFIP_MEASUREMENT_SCOPE_TOTAL
    CFIP_MARK_SCOPE_ID=""; CFIP_MARK_SCOPE_CHECKED_AT=0; CFIP_MARK_SCOPE_STALE=true
    if [[ "$(jq -r '.measurementScopeComplete // false' <<<"$fragment")" == true ]]; then
        export CFIP_MEASUREMENT_CANDIDATE_IPS="$(jq -r '(.candidateScope.authoritativeIps // []) | map(tostring) | join(",")' <<<"$fragment")"
        export CFIP_MEASUREMENT_SCOPE_TOTAL="$(jq -r '.measurementScopeTotal' <<<"$fragment")"
        export CFIP_MEASUREMENT_TOTAL_COUNT="$CFIP_MEASUREMENT_SCOPE_TOTAL"
        export CFIP_MEASUREMENT_POOL_COMPLETE=true
        export CFIP_MEASUREMENT_SCOPE_COMPLETE=true
        CFIP_MARK_SCOPE_ID="$(jq -r '.measurementScopeId // empty' <<<"$fragment")"
        CFIP_MARK_SCOPE_CHECKED_AT="$(jq -r '.measurementScopeCheckedAt // 0' <<<"$fragment")"
        CFIP_MARK_SCOPE_STALE="$(jq -r '.measurementScopeStale // false' <<<"$fragment")"
    fi
    # The stored range is only the destination scope for this live, read-only
    # path check. Measured, learned or published data still comes from an
    # actual run.
    #
    # `stored` is the polling/readback mode: it rebuilds the direct-path view
    # from the persisted diagnostic, so an ordinary page load or task poll never
    # parses the ruleset, queries candidate routes or asks a package index. The
    # authoritative resolve stays on the confirmation and installation paths.
    if [ "$resolve" = stored ]; then
        cfip_dp_load_evidence >/dev/null 2>&1 || true
    else
        CFIP_DP_NO_WRITE=1 cfip_dp_resolve >/dev/null 2>&1 || true
    fi
    return 0
}

cfip_mark_json() { jq -c "$@"; }

cfip_mark_active() {
    case "${1:-}" in queued|waiting_lock|downloading|verifying|installing|rechecking) return 0 ;; *) return 1 ;; esac
}

cfip_mark_safe_runtime() {
    local root="$CFIP_MARK_RUNTIME_DIR"
    case "$root" in /*) ;; *) return 1 ;; esac
    [ "$root" != / ] || return 1
    [ ! -L "$root" ] || return 1
    if [ -d "$root" ]; then
        [ -O "$root" ] || return 1
    else
        mkdir -p "$root" 2>/dev/null || return 1
        chmod 700 "$root" 2>/dev/null || true
    fi
    return 0
}

cfip_mark_platform() {
    local release="" arch=""
    CFIP_MARK_FORMAT=""; CFIP_MARK_ARCH=""; CFIP_MARK_RELEASE=""
    if [ -r /etc/openwrt_release ]; then
        # shellcheck disable=SC1091
        . /etc/openwrt_release
        release="${DISTRIB_RELEASE:-}"
        arch="${DISTRIB_ARCH:-}"
    fi
    [ -n "$release" ] || release="$(sed -n "s/^VERSION_ID=['\"]\?\([^'\"]*\).*/\1/p" /etc/os-release 2>/dev/null | head -n1)"
    [ -n "$arch" ] || arch="$(sed -n 's/^OPENWRT_ARCH=//p' /etc/os-release 2>/dev/null | head -n1)"
    # Query only this exact release/architecture feed. A package built for a
    # different patch release is never substituted merely because its CPU name
    # matches; no matching package means no automatic installation.
    case "$release" in
        24.10.[0-9]*)
            command -v opkg >/dev/null 2>&1 || return 1
            [ -n "$arch" ] || arch="$(opkg print-architecture 2>/dev/null | awk '$1=="arch" && $2!="all" && $2!="noarch" {a=$2} END{print a}')"
            opkg print-architecture 2>/dev/null | awk -v a="$arch" '$1=="arch" && $2==a {found=1} END{exit !found}' || return 1
            CFIP_MARK_FORMAT=ipk
            ;;
        25.12.[0-9]*)
            command -v apk >/dev/null 2>&1 || return 1
            [ -n "$arch" ] || arch="$(apk --print-arch 2>/dev/null)"
            [ "$(apk --print-arch 2>/dev/null)" = "$arch" ] || return 1
            CFIP_MARK_FORMAT=apk
            ;;
        *) return 1 ;;
    esac
    case "$arch" in
        ''|all|noarch|*[!A-Za-z0-9_.-]*) return 1 ;;
    esac
    CFIP_MARK_ARCH="$arch"
    CFIP_MARK_RELEASE="$release"
    CFIP_MARK_FEED_BASE="$CFIP_MARK_FEED_ROOT/$release/$arch"
    return 0
}

cfip_mark_feed_configured() {
    case "$CFIP_MARK_FORMAT" in
        ipk)
            grep -RqsE "^[[:space:]]*src/gz[[:space:]]+[^[:space:]]+[[:space:]]+${CFIP_MARK_FEED_BASE}/?[[:space:]]*$" \
                "$CFIP_OPKG_CONF" "$CFIP_OPKG_CONF_DIR"/*.conf "$CFIP_OPKG_CONF_DIR/customfeeds.conf" 2>/dev/null
            ;;
        apk)
            grep -RqsF "$CFIP_MARK_FEED_BASE/packages.adb" /etc/apk/repositories /etc/apk/repositories.d 2>/dev/null
            ;;
        *) return 1 ;;
    esac
}

cfip_mark_apk_keys_dir() {
    local dir="$1"
    # Mark metadata, fetch and package verification trust only the pinned Yun
    # key. System keys are added separately for ordinary dependency resolution.
    mkdir -p "$dir" || return 1
    cp "$CFIP_MARK_KEY_DIR/yun-feed.rsa.pub" "$dir/yun-feed.rsa.pub" || return 1
}

cfip_mark_apk_install_keys_dir() {
    local dir="$1" key
    mkdir -p "$dir" || return 1
    for key in /etc/apk/keys/*.pem /etc/apk/keys/*.pub; do
        [ -f "$key" ] && cp "$key" "$dir/" 2>/dev/null || true
    done
    cp "$CFIP_MARK_KEY_DIR/yun-feed.rsa.pub" "$dir/yun-feed.rsa.pub" || return 1
}

cfip_mark_apk_repositories() {
    local output="$1"
    # Metadata and the Mark package itself must come only from the fixed Yun
    # feed. Including all system repositories would allow a same-name package
    # from another trusted source to satisfy info/fetch.
    : >"$output" || return 1
    printf '%s/packages.adb\n' "$CFIP_MARK_FEED_BASE" >>"$output"
}

cfip_mark_apk_install_repositories() {
    local output="$1" file
    # The downloaded Mark package is local; other native dependencies may use
    # the operator's normal repositories. Never use this combined list for
    # Mark metadata discovery or fetch.
    : >"$output" || return 1
    for file in /etc/apk/repositories /etc/apk/repositories.d/*.list; do
        [ -f "$file" ] || continue
        awk '{line=$0; sub(/^[[:space:]]+/,"",line); if (line!="" && line !~ /^#/) print}' "$file" >>"$output" || return 1
    done
    printf '%s/packages.adb\n' "$CFIP_MARK_FEED_BASE" >>"$output"
}

cfip_mark_trust_anchor_ok() {
    local file expected actual signature_values signature_count
    cfip_mark_feed_configured || return 3
    if [ "$CFIP_MARK_FORMAT" = ipk ]; then
        # OpenWrt commonly writes a bare `option check_signature`, which means
        # "verify feed signatures"; `option check_signature 1` is equivalent.
        # Presence is what matters, so count the option instead of requiring a
        # value: the stock /etc/opkg.conf ships the bare form, and treating that
        # as missing made every real installation fail the trust anchor check.
        # Explicit 0/off/false/no is still rejected below.
        signature_count="$(awk '$1=="option" && $2=="check_signature" {n++} END {print n+0}' \
            "$CFIP_OPKG_CONF" "$CFIP_OPKG_CONF_DIR"/*.conf 2>/dev/null)" || return 2
        case "$signature_count" in ''|*[!0-9]*) return 2 ;; esac
        [ "$signature_count" -ge 1 ] || return 2
        signature_values="$(awk '$1=="option" && $2=="check_signature" {print tolower($3)}' \
            "$CFIP_OPKG_CONF" "$CFIP_OPKG_CONF_DIR"/*.conf 2>/dev/null)" || return 2
        while IFS= read -r value; do
            case "$value" in ''|1|on|true|yes) ;; *) return 2 ;; esac
        done <<<"$signature_values"
        [ -r "$CFIP_OPKG_KEYS_DIR/$CFIP_MARK_KEY_ID" ] || return 2
        file="$CFIP_MARK_KEY_DIR/yun-openwrt-feed-usign.pub"
        expected="$CFIP_MARK_IPK_KEY_SHA256"
        [ -r "$file" ] || return 1
        actual="$(sha256sum "$file" 2>/dev/null | awk '{print $1}')" || return 1
        [ "$actual" = "$expected" ] || return 1
        command -v usign >/dev/null 2>&1 || return 1
        [ "$(usign -F -p "$file" 2>/dev/null)" = "$CFIP_MARK_KEY_ID" ] || return 1
    else
        file="$CFIP_MARK_KEY_DIR/yun-feed.rsa.pub"
        expected="$CFIP_MARK_APK_KEY_SHA256"
        [ -r "$file" ] || return 1
        actual="$(sha256sum "$file" 2>/dev/null | awk '{print $1}')" || return 1
        [ "$actual" = "$expected" ] || return 1
    fi
}

cfip_mark_pending_config() {
    local changes
    command -v uci >/dev/null 2>&1 || return 2
    changes="$(uci changes cf_ip 2>/dev/null)" || return 2
    [ -z "$changes" ] || return 1
    return 0
}

# Return the installed package version, or an empty string when absent. Unknown
# package-database errors are distinct from "not installed".
cfip_mark_installed_version() {
    local version=""
    if [ "$CFIP_MARK_FORMAT" = ipk ]; then
        version="$(opkg status "$CFIP_MARK_PACKAGE" 2>/dev/null | awk -F': ' '$1=="Version"{print $2; exit}')" || return 2
    else
        version="$(apk list -I "$CFIP_MARK_PACKAGE" 2>/dev/null | awk -v p="$CFIP_MARK_PACKAGE-" 'index($1,p)==1 {v=$1; sub("^" p,"",v); print v; exit}')" || return 2
    fi
    printf '%s' "$version"
}

cfip_mark_component_json() {
    local version="$1" state="absent" abi="" cfst="" manifest="$CFIP_LIB_DIR/mark-exec-compat.json"
    local curl_bin="$CFIP_LIB_DIR/cfip-mark-curl" cfst_bin="$CFIP_LIB_DIR/cfst-mark"
    local managed=false
    # Detect a half-removed component from the packaged paths, but decide
    # usability only through the shared client resolvers so an inherited
    # ordinary curl can never make a broken component look installed.
    if [ -e "${CFIP_MARK_CURL_BIN:-$curl_bin}" ] || [ -e "${CFIP_MARK_CFST_BIN:-$cfst_bin}" ]; then
        managed=true
    fi
    if [ -n "$version" ]; then
        if ! cfip_mark_curl_bin >/dev/null 2>&1 || ! cfip_mark_cfst_bin >/dev/null 2>&1 || [ ! -r "$manifest" ]; then
            state="incomplete"
        else
            abi="$(jq -r '.executorAbi // empty' "$manifest" 2>/dev/null)" || abi=""
            cfst="$(jq -r '.cfstVersion // empty' "$manifest" 2>/dev/null)" || cfst=""
            if [ "$abi" != "$CFIP_MARK_ABI" ] || [ "$cfst" != "$CFIP_MARK_CFST_VERSION" ]; then
                state="incompatible"
            else
                state="installed"
            fi
        fi
    elif $managed; then
        state="unknown"
    fi
    if [ "$state" = installed ] && [ "${CFIP_DP_REASON:-}" = mark_execution_not_proven ]; then
        state="preflight_failed"
    fi
    jq -cn --arg component "$state" --arg version "$version" --arg abi "$abi" --arg cfst "$cfst" \
        '{state:$component,installedVersion:(if $version=="" then null else $version end),executorAbi:(if $abi=="" then null else $abi end),cfstVersion:(if $cfst=="" then null else $cfst end)}'
}

cfip_mark_cached_info() {
    local file="$CFIP_MARK_RUNTIME_DIR/info.json" now age
    [ -s "$file" ] || { printf 'null'; return 0; }
    now="$(cfip_mark_now)"
    age="$(jq -r '.checkedAt // 0' "$file" 2>/dev/null)" || { printf 'null'; return 0; }
    case "$age" in ''|*[!0-9]*) printf 'null'; return 0 ;; esac
    if ((now-age > CFIP_MARK_INFO_TTL)); then printf 'null'; return 0; return; fi
    if [ -n "${CFIP_DP_FINGERPRINT:-}" ] &&
       ! jq -e --arg fp "$CFIP_DP_FINGERPRINT" '.pathFingerprint==$fp' "$file" >/dev/null 2>&1; then
        printf 'null'; return 0
    fi
    # Package information belongs to the scope it was fetched for. After a new
    # check the old size/version must not be presented as if it were current.
    if [ -n "${CFIP_MARK_SCOPE_ID:-}" ] &&
       ! jq -e --arg id "$CFIP_MARK_SCOPE_ID" '(.scopeId//"")==$id' "$file" >/dev/null 2>&1; then
        printf 'null'; return 0
    fi
    cat "$file"
}

# Static applicability is produced by the resolver and deliberately does not
# imply enforcement proof. No candidate is "verified" merely because a Mark
# rule exists.
cfip_mark_applicability() {
    local analysis="${CFIP_DP_MARK_ANALYSIS_JSON:-}"
    [ -n "$analysis" ] || analysis='{}'
    if [ "${CFIP_BYPASS_PROXY:-1}" = 0 ] || [ "${CFIP_DP_MODE:-}" = disabled ]; then
        printf 'not_needed'; return
    fi
    if [ "${CFIP_DP_PROVEN:-false}" = true ] && { [ "${CFIP_DP_MODE:-}" = native ] || [ "${CFIP_DP_MODE:-}" = identity ]; }; then
        printf 'not_needed'; return
    fi
    jq -r '.applicability // "unknown"' <<<"$analysis" 2>/dev/null || printf 'unknown'
}

cfip_mark_capability_json() {
    local platform_ok=true format="" arch="" release="" version="" component info availability=unknown
    local applicability reason_code install_eligible=false scope_json='null' checked=0 total=0 complete=false analysis
    local scope_id="${CFIP_MARK_SCOPE_ID:-}" scope_stale="${CFIP_MARK_SCOPE_STALE:-true}"
    local scope_checked_at="${CFIP_MARK_SCOPE_CHECKED_AT:-0}"
    case "$scope_checked_at" in ''|*[!0-9]*) scope_checked_at=0 ;; esac
    [ "$scope_stale" = true ] || [ "$scope_stale" = false ] || scope_stale=true
    if ! cfip_mark_platform; then platform_ok=false; else format="$CFIP_MARK_FORMAT"; arch="$CFIP_MARK_ARCH"; release="$CFIP_MARK_RELEASE"; fi
    if $platform_ok; then version="$(cfip_mark_installed_version 2>/dev/null)" || version=""; fi
    component="$(cfip_mark_component_json "$version")"
    info="$(cfip_mark_cached_info)"
    if [ "$info" != null ]; then
        availability="$(jq -r '.packageAvailability // "unknown"' <<<"$info")" || availability=unknown
    fi
    applicability="$(cfip_mark_applicability)"
    analysis="${CFIP_DP_MARK_ANALYSIS_JSON:-}"
    [ -n "$analysis" ] || analysis='{}'
    reason_code="$(jq -r '.reasonCode // empty' <<<"$analysis" 2>/dev/null)" || reason_code=""
    [ -n "$reason_code" ] || reason_code="${CFIP_DP_REASON:-candidate_scope_pending}"
    scope_json="${CFIP_DP_SCOPE_JSON:-[]}"
    checked="$(jq -r '.checkedCount // 0' <<<"$analysis" 2>/dev/null)" || checked=0
    total="$(jq -r '.totalCount // 0' <<<"$analysis" 2>/dev/null)" || total=0
    complete="$(jq -r 'if .scopeComplete==true then "true" else "false" end' <<<"$analysis" 2>/dev/null)" || complete=false
    # Installation is authorised only for the exact scope the operator checked,
    # while it is fresh, and only when the component is genuinely absent.
    if [ "$applicability" = candidate_verified ] && [ "$availability" = available ] &&
       [ -n "$scope_id" ] && [ "$scope_stale" != true ] &&
       jq -e --arg format "$format" '.trusted==true and .compatible==true and (.package.version|type)=="string" and
          (.package.format==(if $format=="" then .package.format else $format end)) and
          ((.package.format=="ipk" and (.package.sha256|type)=="string") or .package.format=="apk")' \
          <<<"$info" >/dev/null 2>&1; then
        case "$(jq -r '.state' <<<"$component")" in
            absent) install_eligible=true ;;
            incompatible|preflight_failed) install_eligible=false ;;
            installed|incomplete|unknown) install_eligible=false ;;
        esac
    fi
    if [ "$applicability" = candidate_verified ] && [ "$scope_stale" = true ]; then
        # An expired check is not installation authority: the operator must
        # recheck the current range instead of installing against old evidence.
        reason_code=scope_stale
    fi
    jq -cn --argjson platformOk "$platform_ok" --arg format "$format" --arg arch "$arch" --arg release "$release" \
        --argjson component "$component" --arg availability "$availability" --arg applicability "$applicability" \
        --arg reasonCode "$reason_code" --argjson eligible "$install_eligible" --argjson info "$info" \
        --argjson checked "$checked" --argjson total "$total" --argjson complete "$complete" \
        --argjson scope "$scope_json" --argjson analysis "$analysis" \
        --arg scopeId "$scope_id" --argjson scopeStale "$scope_stale" --argjson scopeCheckedAt "${scope_checked_at:-0}" '
        {schemaVersion:1,applicability:$applicability,component:$component.state,
         componentDetail:$component,packageAvailability:$availability,reasonCode:$reasonCode,
         checkedScope:{checkedCount:$checked,totalCount:$total,scopeComplete:$complete,
           addresses:(if ($scope|type)=="array" then $scope else [] end),
           scopeId:(if $scopeId=="" then null else $scopeId end),
           stale:$scopeStale,checkedAt:(if $scopeCheckedAt>0 then $scopeCheckedAt else null end)},
         installedVersion:$component.installedVersion,compatibleVersion:(if ($info|type)=="object" then $info.package.version else null end),
         packageFormat:(if $format=="" then null else $format end),architecture:(if $arch=="" then null else $arch end),
         openwrtRelease:(if $release=="" then null else $release end),platformSupported:$platformOk,
         installEligible:$eligible,
         package:(if ($info|type)=="object" then $info.package else null end),
         manualInstructions:(if ($info|type)=="object" then $info.manualInstructions else null end),
         mark:($analysis.value // null | if .==null then null else {value:.,mask:($analysis.mask//null)} end),
         checkedAt:(if $scopeCheckedAt>0 then $scopeCheckedAt else (now|floor) end)}'
}

cfip_mark_http_fetch() {
    local url="$1" output="$2" max_bytes="${3:-$CFIP_MARK_MAX_INDEX_BYTES}" curl_bin
    [ -n "$url" ] && [ -n "$output" ] || return 2
    curl_bin="$(cfip_mark_download_curl_bin)" || return 2
    unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
    "$curl_bin" --fail --silent --show-error --no-location \
        --proto '=https' --connect-timeout 10 --max-time 90 \
        --max-filesize "$max_bytes" --output "$output" "$url" >/dev/null 2>&1
}

cfip_mark_parse_ipk_index() {
    local index="$1"
    awk -v pkg="$CFIP_MARK_PACKAGE" -v arch="$CFIP_MARK_ARCH" '
        BEGIN{RS=""; FS="\n"; found=0}
        {
            name=""; version=""; architecture=""; filename=""; sha=""; size=""; provides=""; depends=""
            for(i=1;i<=NF;i++) {
                if ($i ~ /^Package: /) {name=substr($i,10)}
                else if ($i ~ /^Version: /) {version=substr($i,10)}
                else if ($i ~ /^Architecture: /) {architecture=substr($i,15)}
                else if ($i ~ /^Filename: /) {filename=substr($i,11)}
                else if ($i ~ /^SHA256sum: /) {sha=substr($i,12)}
                else if ($i ~ /^SHA256: /) {sha=substr($i,9)}
                else if ($i ~ /^Size: /) {size=substr($i,7)}
                else if ($i ~ /^Provides: /) {provides=substr($i,11)}
                else if ($i ~ /^Depends: /) {depends=substr($i,10)}
            }
            if (name==pkg && architecture==arch) {
                found++
                printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", version, filename, sha, size, provides, depends, architecture
            }
        }
        END{if(found>1) exit 3; if(found!=1) exit 4}
    ' "$index"
}

cfip_mark_parse_apk_info() {
    local json="$1"
    jq -er --arg pkg "$CFIP_MARK_PACKAGE" '
        if type!="array" then error("invalid apk info") else . end
        | map(select(.name==$pkg))
        | if length!=1 then error("package_count") else .[0] end
        | select((.version|type)=="string" and (.version|length)>0)
        | [.version, ((.["installed-size"] // 0)|tostring), ((.provides // [])|join(","))] | @tsv
    ' <<<"$json"
}

cfip_mark_apk_abi_ok() {
    local provides="$1" item
    IFS=',' read -r -a items <<<"$provides"
    for item in "${items[@]}"; do
        item="${item//[[:space:]]/}"
        case "$item" in
            "cfip-mark-exec-abi-$CFIP_MARK_ABI"|"cfip-mark-exec-abi-$CFIP_MARK_ABI="*) return 0 ;;
        esac
    done
    return 1
}

cfip_mark_write_token() {
    local info_json="$1" token token_hash expires token_file
    cfip_mark_safe_runtime || return 1
    # Keep the required 48 hex characters without relying on optional od or
    # hexdump applets/format flags. sha256sum is already required by CFI.
    token="$(head -c 32 /dev/urandom 2>/dev/null | sha256sum | awk '{print substr($1,1,48)}')" || return 1
    [ "${#token}" -eq 48 ] || return 1
    token_hash="$(printf '%s' "$token" | sha256sum | awk '{print $1}')"
    expires=$(( $(cfip_mark_now) + CFIP_MARK_TOKEN_TTL ))
    token_file="$CFIP_MARK_RUNTIME_DIR/token.json"
    jq -cn --arg hash "$token_hash" --argjson expires "$expires" --argjson info "$info_json" '
        {schemaVersion:1,tokenHash:$hash,expiresAt:$expires,package:$info.package,
         pathFingerprint:$info.pathFingerprint,architecture:$info.package.architecture,
         format:$info.package.format,version:$info.package.version,sha256:$info.package.sha256,
         filename:$info.package.filename,sourceBase:$info.package.sourceBase,
         scopeId:($info.scopeId//""),scopeCheckedAt:($info.scopeCheckedAt//0)}' |
        cfip_atomic_write "$token_file" object || return 1
    printf '%s' "$token"
}

cfip_mark_claim_token() {
    local hash="$1" claim
    case "$hash" in ''|*[!0-9a-f]*) return 1 ;; esac
    claim="$CFIP_MARK_RUNTIME_DIR/claim.$hash"
    # noclobber `>` is an exclusive create: exactly one confirmation can claim a
    # given token hash, even when two privileged calls are not serialised.
    ( set -C; : >"$claim" ) 2>/dev/null || return 1
    return 0
}

cfip_mark_info() {
    local platform_ok=true reason="" format arch version="" filename="" sha="" size="" provides="" depends=""
    local work compressed sig candidates candidate_rc=0 info token applicability apk_info
    local path_fingerprint="${CFIP_DP_FINGERPRINT:-}" checked total complete
    if ! cfip_mark_platform; then
        cfip_mark_capability_json | jq -c '. + {success:false,errorCode:"platform_unsupported",installEligible:false}'
        return 0
    fi
    format="$CFIP_MARK_FORMAT"; arch="$CFIP_MARK_ARCH"
    applicability="$(cfip_mark_applicability)"
    if [ "$applicability" != candidate_verified ]; then
        cfip_mark_capability_json | jq -c --arg applicability "$applicability" '. + {success:true,packageAvailability:"unknown",installEligible:false,errorCode:(if $applicability=="pending_scope" then "candidate_scope_pending" elif $applicability=="not_needed" then "not_needed" else "path_not_candidate_verified" end)}'
        return 0
    fi
    if [ -z "${CFIP_MARK_SCOPE_ID:-}" ] || [ "${CFIP_MARK_SCOPE_STALE:-true}" = true ]; then
        # Lookup is still allowed, but a missing or expired check can never grant
        # installation authority. The operator simply rechecks the range.
        if [ -n "${CFIP_MARK_SCOPE_ID:-}" ]; then scope_reason=scope_stale; else scope_reason=candidate_scope_pending; fi
        cfip_mark_capability_json | jq -c --arg errorCode "$scope_reason" '. + {success:true,packageAvailability:"unknown",installEligible:false,errorCode:$errorCode}'
        return 0
    fi
    if ! cfip_mark_trust_anchor_ok; then
        cfip_mark_capability_json | jq -c '. + {success:false,errorCode:"trust_anchor_invalid",installEligible:false,retryable:false}'
        return 0
    fi
    if ! cfip_mark_safe_runtime; then
        cfip_mark_capability_json | jq -c '. + {success:false,errorCode:"runtime_unsafe",installEligible:false}'
        return 0
    fi
    work="$(mktemp -d "$CFIP_MARK_RUNTIME_DIR/info.XXXXXX")" || {
        cfip_mark_capability_json | jq -c '. + {success:false,errorCode:"temporary_directory_failed"}'; return 0; }
    chmod 700 "$work" 2>/dev/null || true
    if [ "$format" = ipk ]; then
        compressed="$work/Packages.gz"; sig="$work/Packages.sig"
        if ! cfip_mark_http_fetch "$CFIP_MARK_FEED_BASE/Packages.gz" "$compressed"; then
            reason="source_unavailable"
        elif ! cfip_mark_http_fetch "$CFIP_MARK_FEED_BASE/Packages.sig" "$sig" 1048576; then
            reason="source_unavailable"
        elif ! gzip -dc "$compressed" 2>/dev/null | head -c $((CFIP_MARK_MAX_INDEX_BYTES+1)) >"$work/Packages"; then
            reason="index_invalid"
        elif [ "$(wc -c <"$work/Packages" 2>/dev/null || printf 99999999)" -gt "$CFIP_MARK_MAX_INDEX_BYTES" ]; then
            reason="index_too_large"
        # opkg verifies Packages.sig against the decompressed index, and the
        # published OpenWrt feeds sign exactly that object: a real 24.10.8
        # device accepts the plain-index signature and rejects a gz-signed one.
        # Verifying the .gz here would reject every correctly signed feed.
        elif ! usign -V -m "$work/Packages" -p "$CFIP_MARK_KEY_DIR/yun-openwrt-feed-usign.pub" -x "$sig" -q >/dev/null 2>&1; then
            reason="source_signature_invalid"
        else
            candidates="$(cfip_mark_parse_ipk_index "$work/Packages")" || candidate_rc=$?
            if [ "$candidate_rc" -ne 0 ]; then
                [ "$candidate_rc" -eq 3 ] && reason="package_identity_ambiguous" || reason="no_matching_package"
            else
                IFS="$(printf '\t')" read -r version filename sha size provides depends _ <<<"$candidates"
            fi
        fi
    else
        mkdir -p "$work/cache"
        cfip_mark_apk_keys_dir "$work/keys" || reason="trust_anchor_invalid"
        cfip_mark_apk_repositories "$work/repositories" || reason="repository_config_invalid"
        if [ -z "$reason" ] && ! apk --repositories-file "$work/repositories" --keys-dir "$work/keys" --cache-dir "$work/cache" update >/dev/null 2>&1; then
            reason="source_unavailable"
        elif [ -z "$reason" ]; then
            apk_info="$(apk --repositories-file "$work/repositories" --keys-dir "$work/keys" --cache-dir "$work/cache" info -P -s --format json "$CFIP_MARK_PACKAGE" 2>/dev/null)" || apk_info='[]'
            if ! candidates="$(cfip_mark_parse_apk_info "$apk_info")"; then
                reason="no_matching_package"
            else
                IFS="$(printf '\t')" read -r version size provides <<<"$candidates"
                cfip_mark_apk_abi_ok "$provides" || reason="abi_incompatible"
            fi
        fi
    fi
    if [ -n "$reason" ]; then
        cfip_mark_capability_json | jq -c --arg errorCode "$reason" --arg feedBase "$CFIP_MARK_FEED_BASE" --arg pkg "$CFIP_MARK_PACKAGE" --arg format "$format" '. + {success:false,errorCode:$errorCode,packageAvailability:(if $errorCode=="no_matching_package" then "unavailable" elif $errorCode=="source_unavailable" or $errorCode=="source_signature_invalid" then "unknown" else "unavailable" end),installEligible:false,retryable:($errorCode=="source_unavailable"),manualInstructions:{package:$pkg,feedBase:$feedBase,format:$format}}'
        rm -rf "$work"
        return 0
    fi
    case "$version" in ''|*[!A-Za-z0-9._~+:-]*) reason="package_identity_invalid" ;; esac
    if [ -z "$reason" ] && [ "$format" = ipk ]; then
        case "$filename" in ''|/*|*..*|*[!A-Za-z0-9._+-]*) reason="package_identity_invalid" ;; esac
        case "$sha" in *[!0-9a-fA-F]*|'') reason="package_hash_invalid" ;; esac
        [ "${#sha}" -eq 64 ] || reason="package_hash_invalid"
        case "$size" in ''|*[!0-9]*) size=0 ;; esac
        [ "$size" -le "$CFIP_MARK_MAX_PACKAGE_BYTES" ] || reason="package_too_large"
        case ",$provides," in *",cfip-mark-exec-abi-$CFIP_MARK_ABI,"*) ;; *) reason="abi_incompatible" ;; esac
    fi
    if [ -n "$reason" ]; then
        cfip_mark_capability_json | jq -c --arg errorCode "$reason" '. + {success:false,errorCode:$errorCode,packageAvailability:"available",installEligible:false}'
        rm -rf "$work"
        return 0
    fi
    [ "${size:-0}" -gt 0 ] || size=0
    info="$(jq -cn --argjson checkedAt "$(cfip_mark_now)" --arg format "$format" --arg arch "$arch" \
        --arg release "$CFIP_MARK_RELEASE" --arg version "$version" --arg filename "$filename" \
        --arg sha "$sha" --argjson size "$size" --arg provides "$provides" --arg depends "$depends" \
        --arg sourceBase "$CFIP_MARK_FEED_BASE" --arg pathFingerprint "$path_fingerprint" \
        --arg scopeId "${CFIP_MARK_SCOPE_ID:-}" --argjson scopeCheckedAt "${CFIP_MARK_SCOPE_CHECKED_AT:-0}" \
        --arg feedHost "$CFIP_MARK_FEED_HOST" '{
        schemaVersion:1,checkedAt:$checkedAt,packageAvailability:"available",trusted:true,compatible:true,
        scopeId:$scopeId,scopeCheckedAt:$scopeCheckedAt,
        package:{name:"cloudflare-ip-mark-exec",version:$version,format:$format,architecture:$arch,
          release:$release,filename:(if $filename=="" then null else $filename end),
          sha256:(if $sha=="" then null else $sha end),sizeBytes:(if $size>0 then $size else null end),
          source:"yun-signed-feed",sourceBase:$sourceBase},
        pathFingerprint:$pathFingerprint,manualInstructions:{package:"cloudflare-ip-mark-exec",
          feedBase:$sourceBase,format:$format}}')"
    printf '%s' "$info" | cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/info.json" object || true
    token="$(cfip_mark_write_token "$info")" || token=""
    if [ -z "$token" ]; then
        printf '%s' "$info" | jq -c '. + {success:false,errorCode:"confirmation_token_failed",installEligible:false}'
        rm -rf "$work"
        return 0
    fi
    printf '%s' "$info" | jq -c --arg token "$token" '. + {success:true,confirmationToken:$token,installEligible:true,errorCode:null}'
    rm -rf "$work"
    return 0
}

cfip_mark_boot_id() { cat /proc/sys/kernel/random/boot_id 2>/dev/null || printf ''; }

# Is a native package transaction still running? A killed worker can leave its
# opkg/apk child alive; that must never be reported as an interrupted install
# and must never be killed by this helper.
cfip_mark_package_transaction_running() {
    local file name
    for file in /proc/[0-9]*/comm; do
        [ -r "$file" ] || continue
        read -r name <"$file" 2>/dev/null || continue
        case "$name" in opkg|apk|apk.static) return 0 ;; esac
    done
    return 1
}

# Short-lived task-state lock. Cancel, phase updates and crash recovery all
# mutate task.json; without one lock a cancel can report "canceled" while the
# worker keeps advancing the very same task.
CFIP_MARK_STATE_LOCKED=0
cfip_mark_state_lock() {
    local lock="$CFIP_MARK_RUNTIME_DIR/task.lock" i pid
    [ "$CFIP_MARK_STATE_LOCKED" = 1 ] && return 0
    for ((i=0; i<40; i++)); do
        if mkdir "$lock" 2>/dev/null; then
            printf '%s\n' "$$" >"$lock/pid" 2>/dev/null || true
            CFIP_MARK_STATE_LOCKED=1
            return 0
        fi
        pid="$(cat "$lock/pid" 2>/dev/null || true)"
        case "$pid" in
            ''|*[!0-9]*) ;;
            *) kill -0 "$pid" 2>/dev/null || { rm -rf "$lock" 2>/dev/null || true; continue; } ;;
        esac
        sleep 0.1 2>/dev/null || true
    done
    return 1
}

cfip_mark_state_unlock() {
    [ "$CFIP_MARK_STATE_LOCKED" = 1 ] || return 0
    rm -rf "$CFIP_MARK_RUNTIME_DIR/task.lock" 2>/dev/null || true
    CFIP_MARK_STATE_LOCKED=0
}

# Field 22 of /proc/PID/stat is the process start time in clock ticks. Together
# with the boot id it identifies one process without trusting a reusable pid.
cfip_mark_proc_start_ticks() {
    local pid="$1" stat
    [ -n "$pid" ] && [ -r "/proc/$pid/stat" ] || return 1
    stat="$(cat "/proc/$pid/stat" 2>/dev/null)" || return 1
    stat="${stat##*)}"
    # shellcheck disable=SC2086
    set -- $stat
    [ -n "${20:-}" ] || return 1
    printf '%s' "${20}"
}

# Read the install task, recovering a task whose worker disappeared. Only state
# is changed: the actual package and executors are read back, no retry, lock
# cleanup or package-manager kill is performed.
cfip_mark_task_read() {
    local file="$CFIP_MARK_RUNTIME_DIR/task.json" task
    if [ -s "$file" ] && jq -e 'type=="object" and (.taskId|type)=="string"' "$file" >/dev/null 2>&1; then
        task="$(jq -c 'del(.tokenHash)' "$file")"
    else
        printf 'null'
        return 0
    fi
    if [ "${CFIP_MARK_RECOVERING:-0}" != 1 ]; then
        CFIP_MARK_RECOVERING=1 cfip_mark_recover_task "$task" >/dev/null 2>&1 || true
        task="$(jq -c 'del(.tokenHash)' "$file" 2>/dev/null || printf '%s' "$task")"
    fi
    printf '%s' "$task"
}

cfip_mark_recover_task() {
    local task="$1" phase pid start boot now age ticks stored_ticks
    phase="$(jq -r '.phase // empty' <<<"$task")"
    cfip_mark_active "$phase" || return 0
    if [ "${CFIP_MARK_NO_RECOVER:-0}" = 1 ]; then return 0; fi
    pid="$(jq -r '.worker.pid // empty' <<<"$task" 2>/dev/null)"
    start="$(jq -r '.startedAt // 0' <<<"$task" 2>/dev/null)"
    boot="$(jq -r '.worker.bootId // empty' <<<"$task" 2>/dev/null)"
    stored_ticks="$(jq -r '.worker.startTicks // empty' <<<"$task" 2>/dev/null)"
    case "$start" in ''|*[!0-9]*) start=0 ;; esac
    now="$(cfip_mark_now)"; age=$((now-start))
    if [ -n "$boot" ] && [ "$boot" != "$(cfip_mark_boot_id)" ]; then
        cfip_mark_recover_finish "$(jq -r '.taskId' <<<"$task")" worker_lost_reboot; return 0
    fi
    case "$pid" in ''|*[!0-9]*) pid="" ;; esac
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        # A live pid whose start time does not match is a recycled pid, not our
        # worker. Without a stored start time the pid alone is accepted.
        if [ -n "$stored_ticks" ]; then
            ticks="$(cfip_mark_proc_start_ticks "$pid" 2>/dev/null || true)"
            [ -n "$ticks" ] && [ "$ticks" != "$stored_ticks" ] || return 0
        else
            return 0
        fi
    fi
    if [ -z "$pid" ]; then
        # Without a recorded start time there is no evidence to date the task,
        # so it is not guessed to be dead (an older-format record keeps its
        # active state and is still bounded by the package transaction check).
        [ "$start" -gt 0 ] || return 0
        # A worker that has not published its pid yet is still starting up.
        [ "$age" -lt 30 ] && return 0
    fi
    # An orphaned package transaction is "unknown", not "interrupted".
    if cfip_mark_package_transaction_running; then
        cfip_mark_state_lock || true
        jq -c --argjson now "$now" --arg id "$(jq -r '.taskId' <<<"$task")" '
            select(.taskId==$id) |
            .worker=((.worker // {})+{alive:false,transactionObserved:true}) | .updatedAt=$now' \
            <<<"$(cat "$CFIP_MARK_RUNTIME_DIR/task.json" 2>/dev/null || printf '{}')" |
            cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/task.json" object 2>/dev/null || true
        cfip_mark_state_unlock
        return 0
    fi
    cfip_mark_recover_finish "$(jq -r '.taskId' <<<"$task")" worker_lost
}

cfip_mark_recover_finish() {
    local task_id="$1" reason="$2" task installed="" current
    [ -n "$task_id" ] || return 0
    cfip_mark_state_lock || return 1
    current="$(cat "$CFIP_MARK_RUNTIME_DIR/task.json" 2>/dev/null || printf 'null')"
    # Recover only the generation that was inspected: a newer task must not be
    # reported as the old worker's crash.
    if ! jq -e --arg id "$task_id" 'type=="object" and .taskId==$id' >/dev/null 2>&1 <<<"$current"; then
        cfip_mark_state_unlock
        return 0
    fi
    installed="$(cfip_mark_installed_version 2>/dev/null || true)"
    jq -c --arg reason "$reason" --arg version "$installed" --argjson now "$(cfip_mark_now)" '
        .phase="failed" | .state="failed" | .errorCode=$reason | .retryable=true
        | .recoveredAt=$now | .finishedAt=$now
        | .installed=($version!="")
        | .installedVersion=(if $version=="" then null else $version end)
        | .worker=((.worker // {}) + {alive:false})' <<<"$current" |
        cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/task.json" object
    local rc=$?
    cfip_mark_state_unlock
    return "$rc"
}

cfip_mark_task_write() {
    local task="$1"
    printf '%s\n' "$task" | jq -c --arg id "${CFIP_MARK_TASK_ID:-}" '
        select(($id=="" ) or (.taskId==$id)) | .updatedAt=(now|floor)' |
        cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/task.json" object || return 1
}

cfip_mark_set_phase() {
    local phase="$1" error="${2:-}" extra="${3:-}" task updated current_phase rc
    [ -n "$extra" ] || extra='{}'
    cfip_mark_state_lock || return 1
    task="$(CFIP_MARK_NO_RECOVER=1 cfip_mark_task_read)" || { cfip_mark_state_unlock; return 1; }
    if [ "$task" = null ]; then cfip_mark_state_unlock; return 1; fi
    # A worker may only advance its own task (taskId generation), and no update
    # may revive a task that was canceled or already finished. A late write from
    # a stale worker therefore cannot overwrite a newer task or a cancel.
    if [ -n "${CFIP_MARK_TASK_ID:-}" ] &&
       [ "$(jq -r '.taskId // empty' <<<"$task")" != "$CFIP_MARK_TASK_ID" ]; then
        cfip_mark_state_unlock
        return 1
    fi
    current_phase="$(jq -r '.phase // ""' <<<"$task")"
    case "$current_phase" in
        canceled|failed|complete|done|recheck_failed)
            # A terminal phase is final. A late worker, a second failure report,
            # a recovery or a user retry must never rewrite the error code, the
            # finish time or the evidence of a finished task, and no terminal
            # phase may turn into another one (canceled -> failed, complete ->
            # failed, recheck_failed -> complete). An identical request is only
            # an idempotent readback: it returns success without touching the
            # record.
            if [ "$phase" = "$current_phase" ]; then
                cfip_mark_state_unlock
                return 0
            fi
            cfip_mark_state_unlock
            return 1
            ;;
    esac
    updated="$(jq -c --arg phase "$phase" --arg error "$error" --argjson now "$(cfip_mark_now)" --argjson extra "$extra" '
        .phase=$phase |
        .state=(if ($phase=="complete" or $phase=="done") then "done"
                elif $phase=="recheck_failed" then "recheck_failed"
                elif $phase=="canceled" then "canceled"
                elif $phase=="failed" then "failed"
                else "running" end) |
        .errorCode=(if $error=="" then null else $error end) |
        if ($phase=="complete" or $phase=="done" or $phase=="recheck_failed" or $phase=="canceled" or $error!="") then .finishedAt=$now else . end |
        .updatedAt=$now | . + $extra
    ' <<<"$task")" || { cfip_mark_state_unlock; return 1; }
    printf '%s\n' "$updated" | cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/task.json" object
    rc=$?
    cfip_mark_state_unlock
    return "$rc"
}

cfip_mark_task_status() {
    local task capability
    cfip_mark_safe_runtime || true
    task="$(cfip_mark_task_read)"
    # While a download/install transaction is active, polling must not rerun
    # firewall resolution or race the package transaction. Terminal states are
    # enriched by the status RPC's separate current-path query.
    if [ "$task" != null ] && cfip_mark_active "$(jq -r '.phase // empty' <<<"$task")"; then
        jq -cn --argjson task "$task" '{success:true,task:$task,markCapability:null}'
        return 0
    fi
    # Terminal (or absent) task: report from the persisted diagnostic and the
    # shared scope selector only. Confirmation and installation re-run the
    # authoritative checks on their own paths, so polling never parses the full
    # ruleset or the routing table.
    cfip_mark_context stored >/dev/null 2>&1 || true
    capability="$(cfip_mark_capability_json)"
    jq -cn --argjson task "$task" --argjson capability "$capability" '{success:true,task:$task,markCapability:$capability}'
}

cfip_mark_cancel() {
    local task updated now
    cfip_mark_safe_runtime || { jq -cn '{success:false,errorCode:"runtime_unsafe"}'; return 0; }
    cfip_mark_state_lock || { jq -cn '{success:false,errorCode:"task_state_busy",retryable:true}'; return 0; }
    task="$(CFIP_MARK_NO_RECOVER=1 cfip_mark_task_read)"
    if [ "$task" = null ]; then
        cfip_mark_state_unlock
        jq -cn '{success:false,errorCode:"no_install_task"}'; return 0
    fi
    now="$(cfip_mark_now)"
    # Cancel request and phase transition are one atomic transformation: a page
    # can never read "canceled" while the same task keeps installing.
    updated="$(jq -c --argjson now "$now" '
        if (.phase=="queued" or .phase=="waiting_lock") then
          .phase="canceled" | .state="canceled" | .cancelRequested=true
          | .canceledAt=$now | .finishedAt=$now | .updatedAt=$now | .errorCode=null
        else . end' <<<"$task")"
    if [ "$(jq -r '.phase // empty' <<<"$updated")" != canceled ]; then
        cfip_mark_state_unlock
        jq -cn '{success:false,errorCode:"cancellation_unavailable",retryable:false}'; return 0
    fi
    printf '%s\n' "$updated" | cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/task.json" object
    local rc=$?
    cfip_mark_state_unlock
    if [ "$rc" -ne 0 ]; then
        jq -cn '{success:false,errorCode:"task_write_failed",retryable:true}'; return 0
    fi
    jq -cn '{success:true,cancelled:true}'
}

cfip_mark_validate_confirmation() {
    local input token token_file token_json now request_hash
    input="$(head -c 16385)"
    # rpcd appends ubus_rpc_session to the call arguments, so ignore exactly that
    # transport field. Any other extra key is still a rejected request.
    if [ "${#input}" -gt 16384 ] || ! jq -e 'type=="object" and (.confirmed==true) and (.confirmationToken|type=="string") and ((.confirmationToken|length)==48) and (((keys - ["ubus_rpc_session"])|sort)==["confirmationToken","confirmed"])' >/dev/null 2>&1 <<<"$input"; then
        printf 'invalid_request'; return 1
    fi
    token="$(jq -r '.confirmationToken' <<<"$input")"
    case "$token" in *[!0-9a-f]*) printf 'invalid_request'; return 1 ;; esac
    cfip_mark_safe_runtime || { printf 'runtime_unsafe'; return 1; }
    token_file="$CFIP_MARK_RUNTIME_DIR/token.json"
    [ -s "$token_file" ] || { printf 'confirmation_expired'; return 1; }
    # Read the record once: what was validated is also the package snapshot the
    # task is built from, so a concurrent mark-info cannot swap the package
    # between validation and task creation.
    token_json="$(cat "$token_file" 2>/dev/null)" || { printf 'confirmation_expired'; return 1; }
    now="$(cfip_mark_now)"
    if ! jq -e --arg hash "$(printf '%s' "$token" | sha256sum | awk '{print $1}')" --argjson now "$now" \
        --arg fp "${CFIP_DP_FINGERPRINT:-}" --arg arch "$CFIP_MARK_ARCH" --arg format "$CFIP_MARK_FORMAT" \
        --arg scopeId "${CFIP_MARK_SCOPE_ID:-}" '
        .tokenHash==$hash and (.expiresAt|type)=="number" and .expiresAt>=$now and .used!=true and
         .pathFingerprint==$fp and .architecture==$arch and .format==$format and
         (.scopeId//"")==$scopeId and
         (.version|type)=="string" and (.version|length)>0' >/dev/null 2>&1 <<<"$token_json"; then
        printf 'confirmation_expired'; return 1
    fi
    request_hash="$(printf '%s' "$token" | sha256sum | awk '{print $1}')"
    jq -c --arg hash "$request_hash" '{requestHash:$hash,
        confirmed:{version,sha256,filename,sourceBase,pathFingerprint,architecture,format,scopeId}}' <<<"$token_json"
    return 0
}

cfip_mark_install_start() {
    local start_gate start_pid=""
    cfip_mark_safe_runtime || { jq -cn '{success:false,errorCode:"runtime_unsafe"}'; return 0; }
    start_gate="$CFIP_MARK_RUNTIME_DIR/start.lock"
    if ! mkdir "$start_gate" 2>/dev/null; then
        start_pid="$(cat "$start_gate/pid" 2>/dev/null || true)"
        case "$start_pid" in ''|*[!0-9]*) start_pid=0 ;; esac
        if [ "$start_pid" -gt 1 ] && ! kill -0 "$start_pid" 2>/dev/null; then
            rm -f "$start_gate/pid"; rmdir "$start_gate" 2>/dev/null || true
        fi
        if [ -d "$start_gate" ] || ! mkdir "$start_gate" 2>/dev/null; then
            jq -cn '{success:false,errorCode:"install_already_running",accepted:false,running:true}'; return 0
        fi
    fi
    printf '%s\n' "$$" >"$start_gate/pid"
    # Token validation, token consumption, the active-task decision and task
    # creation happen as one mutually exclusive step: a concurrent mark-info or
    # a second confirmation can neither replace the token that was validated nor
    # observe a half-created task.
    cfip_mark_install_start_locked
    local rc=$?
    rm -f "$start_gate/pid"; rmdir "$start_gate" 2>/dev/null || true
    return "$rc"
}

cfip_mark_install_start_locked() {
    local validation token_hash task_id now existing confirmed
    cfip_mark_platform >/dev/null 2>&1 || { jq -cn '{success:false,errorCode:"platform_unsupported"}'; return 0; }
    validation="$(cfip_mark_validate_confirmation)" || {
        jq -cn --arg errorCode "${validation:-invalid_request}" '{success:false,errorCode:$errorCode,accepted:false}'; return 0; }
    case "$validation" in
        '{'*) ;;
        *) jq -cn --arg errorCode "${validation:-invalid_request}" '{success:false,errorCode:$errorCode,accepted:false}'; return 0 ;;
    esac
    token_hash="$(jq -r '.requestHash // empty' <<<"$validation")"
    # Snapshot the confirmed package identity from the same read that passed
    # validation; re-reading token.json here would let a concurrent mark-info
    # substitute another package after this request was authorised.
    confirmed="$(jq -c '.confirmed // empty' <<<"$validation")"
    [ -n "$token_hash" ] && [ -n "$confirmed" ] || {
        jq -cn '{success:false,errorCode:"confirmation_expired",accepted:false}'; return 0; }
    if ! cfip_mark_pending_config; then
        jq -cn '{success:false,errorCode:"configuration_pending",accepted:false,retryable:false}'; return 0
    fi
    existing="$(cfip_mark_task_read)"
    if [ "$existing" != null ] && cfip_mark_active "$(jq -r '.phase // empty' <<<"$existing")"; then
        jq -cn '{success:false,errorCode:"install_already_running",accepted:false,running:true}'; return 0
    fi
    if [ "$(jq -r '.applicability // "unknown"' <<<"${CFIP_DP_MARK_ANALYSIS_JSON:-null}" 2>/dev/null)" != candidate_verified ]; then
        jq -cn '{success:false,errorCode:"path_not_candidate_verified",accepted:false,retryable:false}'; return 0
    fi
    # One confirmation authorises at most one task. The claim is an exclusive
    # create keyed by the validated token hash, so two privileged calls that
    # arrive at the same instant cannot both consume the same authorisation even
    # if they are not serialised by the start gate.
    if ! cfip_mark_claim_token "$token_hash"; then
        jq -cn '{success:false,errorCode:"install_already_running",accepted:false,running:true}'; return 0
    fi
    jq -e '(.version|type)=="string" and (.version|length)>0 and (.architecture|type)=="string" and
           (.format|type)=="string" and (.pathFingerprint|type)=="string" and
           ((.scopeId//"")|length)>0' <<<"$confirmed" >/dev/null 2>&1 ||
        { jq -cn '{success:false,errorCode:"confirmation_expired",accepted:false}'; return 0; }
    task_id="$(head -c 32 /dev/urandom | sha256sum | awk '{print substr($1,1,24)}')"
    now="$(cfip_mark_now)"
    jq -cn --arg id "$task_id" --arg hash "$token_hash" --argjson now "$now" \
        --argjson confirmed "$confirmed" --arg boot "$(cfip_mark_boot_id)" '{
        schemaVersion:1,taskId:$id,tokenHash:$hash,phase:"queued",state:"running",
        startedAt:$now,updatedAt:$now,finishedAt:null,installed:false,pathProven:false,
        errorCode:null,cancelRequested:false,worker:{pid:null,bootId:$boot,alive:false},
        confirmed:$confirmed}' >"$CFIP_MARK_RUNTIME_DIR/request.json" ||
        { rm -f "$CFIP_MARK_RUNTIME_DIR/claim.$token_hash"
          jq -cn '{success:false,errorCode:"task_write_failed",accepted:false}'; return 0; }
    chmod 600 "$CFIP_MARK_RUNTIME_DIR/request.json" 2>/dev/null || true
    # Consume only the token that was actually validated. A concurrent mark-info
    # may have written a newer token meanwhile; that one stays valid for its own
    # request instead of being silently burned by this one.
    if ! jq -c --arg hash "$token_hash" 'if .tokenHash==$hash then .used=true else . end' "$CFIP_MARK_RUNTIME_DIR/token.json" |
        cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/token.json" object; then
        # The validated token could not be consumed. Never spawn a worker that
        # would install against a request whose authorisation was not recorded,
        # and release the claim so the operator can retry this authorisation.
        rm -f "$CFIP_MARK_RUNTIME_DIR/claim.$token_hash"
        jq -cn '{success:false,errorCode:"token_write_failed",accepted:false,retryable:true}'
        return 0
    fi
    # A storage failure leaves no task and no consumed token, so release the
    # claim as well: the operator may retry the same authorisation instead of
    # being told an installation is already running.
    if ! jq -c '.' "$CFIP_MARK_RUNTIME_DIR/request.json" |
        cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/task.json" object; then
        rm -f "$CFIP_MARK_RUNTIME_DIR/claim.$token_hash"
        jq -cn '{success:false,errorCode:"task_write_failed",accepted:false}'; return 0
    fi
    if [ "${CFIP_MARK_NO_SPAWN:-0}" != 1 ]; then
        setsid "$CFIP_MARK_AUTO_BIN" --mark-install-worker "$task_id" </dev/null >>"$CFIP_MARK_RUNTIME_DIR/worker.log" 2>&1 &
    fi
    jq -cn --arg id "$task_id" '{success:true,accepted:true,running:true,taskId:$id,phase:"queued"}'
}

cfip_mark_worker_fail() {
    local error="$1" rc="${2:-0}" retryable="${3:-false}" extra
    extra="$(jq -cn --argjson rc "$rc" --argjson retry "$retryable" '{managerRc:$rc,retryable:$retry}')"
    cfip_mark_set_phase failed "$error" "$extra" || true
}

cfip_mark_install_worker() {
    local task_id="$1" request token_file version filename sha source_base work pkg rc=0 installed_version current_id
    local size available_kb tmp_available_kb required_kb manifest path_ok=false manager_log work="" start_ticks init_ok=0 context_ok=false
    cfip_mark_safe_runtime || return 1
    # Every state write from here on is guarded by this generation: a late write
    # from an old worker can never overwrite a newer task.
    CFIP_MARK_TASK_ID="$task_id"
    request="$CFIP_MARK_RUNTIME_DIR/request.json"
    [ -s "$request" ] || { cfip_mark_worker_fail invalid_request; return 1; }
    [ "$(jq -r '.taskId // empty' "$request")" = "$task_id" ] || { cfip_mark_worker_fail invalid_request; return 1; }
    # Worker initialisation is one atomic, lock-protected step: the supersede
    # decision, the cancel flag carried over from the start window and the
    # publication of the worker identity happen together. An older worker can
    # therefore never overwrite a newer task, and a poll never observes a torn
    # record. No cfip_mark_set_phase call may run while this lock is held (that
    # helper releases it), so failures are reported after unlocking.
    cfip_mark_state_lock || { cfip_mark_worker_fail task_state_busy 0 true; return 0; }
    init_ok=0
    if [ -s "$CFIP_MARK_RUNTIME_DIR/task.json" ]; then
        current_id="$(jq -r '.taskId // empty' "$CFIP_MARK_RUNTIME_DIR/task.json" 2>/dev/null || true)"
        if [ -n "$current_id" ] && [ "$current_id" != "$task_id" ]; then
            cfip_mark_state_unlock
            cfip_log "mark installer: task $task_id was superseded by $current_id; worker exits without touching it"
            return 0
        fi
        if [ "$(jq -r --arg id "$task_id" '.taskId==$id and .cancelRequested==true' "$CFIP_MARK_RUNTIME_DIR/task.json" 2>/dev/null)" = "true" ]; then
            jq -c '.cancelRequested=true' "$request" >"$request.cancel" && mv "$request.cancel" "$request"
        fi
    fi
    # Publish a reliably identifiable worker identity (PID, the boot it belongs
    # to and its kernel start time), so a later status read can tell "still
    # working" from "gone" without trusting a recycled PID.
    start_ticks="$(cfip_mark_proc_start_ticks "$$" 2>/dev/null || true)"
    if jq -c --arg id "$task_id" --argjson pid "$$" --arg boot "$(cfip_mark_boot_id)" \
        --arg ticks "${start_ticks:-}" --argjson now "$(cfip_mark_now)" '
        select(.taskId==$id) |
        .worker=((.worker // {}) + {pid:$pid,bootId:$boot,alive:true})
        | if $ticks=="" then . else .worker.startTicks=($ticks|tonumber) end
        | .updatedAt=$now' "$request" >"$request.worker" 2>/dev/null &&
       cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/task.json" object <"$request.worker"; then
        init_ok=1
    fi
    rm -f "$request.worker"
    cfip_mark_state_unlock
    if [ "$init_ok" != 1 ]; then
        cfip_mark_worker_fail task_write_failed 0 true
        return 0
    fi
    # The worker is a fresh CLI process. Recompute platform/feed instead of
    # relying on shell variables inherited from the RPC invocation.
    cfip_mark_platform >/dev/null 2>&1 || { cfip_mark_worker_fail platform_unsupported; return 0; }
    trap '' HUP INT TERM
    cfip_mark_set_phase waiting_lock || { cfip_mark_worker_fail task_state_write_failed 0 true; return 0; }
    if ! acquire_lock; then
        cfip_mark_worker_fail busy 0 true
        return 0
    fi
    cfip_mark_cleanup() {
        if [ -n "${work:-}" ] && [ -d "$work" ] && [ "${work#"$CFIP_MARK_RUNTIME_DIR/package."}" != "$work" ]; then
            rm -rf -- "$work"
        fi
        release_lock || true
    }
    trap cfip_mark_cleanup EXIT
    if ! cfip_mark_pending_config; then
        cfip_mark_worker_fail configuration_pending
        return 0
    fi
    if [ "$(jq -r '.cancelRequested // false' "$CFIP_MARK_RUNTIME_DIR/task.json")" = true ]; then
        cfip_mark_set_phase canceled canceled
        return 0
    fi
    version="$(jq -r '.confirmed.version // empty' "$request")"
    sha="$(jq -r '.confirmed.sha256 // empty' "$request")"
    filename="$(jq -r '.confirmed.filename // empty' "$request")"
    source_base="$(jq -r '.confirmed.sourceBase // empty' "$request")"
    confirmed_arch="$(jq -r '.confirmed.architecture // empty' "$request")"
    confirmed_format="$(jq -r '.confirmed.format // empty' "$request")"
    if [ -z "$version" ] || [ -z "$source_base" ] || [ "$source_base" != "$CFIP_MARK_FEED_BASE" ] ||
       [ "$confirmed_arch" != "$CFIP_MARK_ARCH" ] || [ "$confirmed_format" != "$CFIP_MARK_FORMAT" ]; then
        cfip_mark_worker_fail confirmation_invalid
        return 0
    fi
    if [ "$CFIP_MARK_FORMAT" = ipk ]; then
        case "$filename" in ''|/*|*..*|*[!A-Za-z0-9._+-]*) cfip_mark_worker_fail package_identity_invalid; return 0 ;; esac
        case "$sha" in *[!0-9a-fA-F]*|'') cfip_mark_worker_fail package_hash_invalid; return 0 ;; esac
    fi
    # Re-check the current path immediately before any network or root package
    # operation. This uses the last complete candidate scope, not selected IPs.
    cfip_mark_context >/dev/null 2>&1 || { cfip_mark_worker_fail path_evidence_unavailable; return 0; }
    if [ "$(jq -r '.applicability // "unknown"' <<<"${CFIP_DP_MARK_ANALYSIS_JSON:-null}" 2>/dev/null)" != candidate_verified ]; then
        cfip_mark_worker_fail path_changed
        return 0
    fi
    if [ -n "$(jq -r '.confirmed.pathFingerprint // empty' "$request")" ] &&
       [ "$(jq -r '.confirmed.pathFingerprint' "$request")" != "${CFIP_DP_FINGERPRINT:-}" ]; then
        cfip_mark_worker_fail path_changed
        return 0
    fi
    work="$(mktemp -d "$CFIP_MARK_RUNTIME_DIR/package.XXXXXX")" || { cfip_mark_worker_fail temporary_directory_failed; return 0; }
    chmod 700 "$work"
    if [ "$CFIP_MARK_FORMAT" = ipk ]; then
        required_kb=$(( CFIP_MARK_MAX_PACKAGE_BYTES / 1024 + 2048 ))
    else
        required_kb=4096
    fi
    available_kb="$(df -Pk / 2>/dev/null | awk 'NR==2{print $4}')"
    tmp_available_kb="$(df -Pk "$CFIP_MARK_RUNTIME_DIR" 2>/dev/null | awk 'NR==2{print $4}')"
    case "$available_kb:$tmp_available_kb" in *[!0-9:]*|:*|*:) cfip_mark_worker_fail space_unknown; return 0 ;; esac
    if [ "$available_kb" -lt "$required_kb" ] || [ "$tmp_available_kb" -lt $((CFIP_MARK_MAX_PACKAGE_BYTES / 1024 + 1024)) ]; then
        cfip_mark_worker_fail insufficient_space 0 false
        return 0
    fi
    cfip_mark_set_phase downloading || { cfip_mark_worker_fail task_state_write_failed 0 true; return 0; }
    pkg="$work/package.${CFIP_MARK_FORMAT}"
    if [ "$CFIP_MARK_FORMAT" = ipk ]; then
        if ! cfip_mark_http_fetch "$source_base/$filename" "$pkg"; then
            cfip_mark_worker_fail download_failed 0 true
            return 0
        fi
        actual="$(sha256sum "$pkg" 2>/dev/null | awk '{print $1}')"
        [ "$actual" = "$sha" ] || { cfip_mark_worker_fail package_hash_mismatch; return 0; }
    else
        mkdir -p "$work/cache"
        cfip_mark_apk_keys_dir "$work/keys" || { cfip_mark_worker_fail trust_anchor_invalid; return 0; }
        cfip_mark_apk_repositories "$work/repositories" || { cfip_mark_worker_fail repository_config_invalid; return 0; }
        cfip_mark_apk_install_repositories "$work/install-repositories" || { cfip_mark_worker_fail repository_config_invalid; return 0; }
        cfip_mark_apk_install_keys_dir "$work/install-keys" || { cfip_mark_worker_fail trust_anchor_invalid; return 0; }
        if ! apk --repositories-file "$work/repositories" --keys-dir "$work/keys" --cache-dir "$work/cache" update >/dev/null 2>&1; then
            cfip_mark_worker_fail source_unavailable 0 true; return 0
        fi
        if ! apk --repositories-file "$work/repositories" --keys-dir "$work/keys" --cache-dir "$work/cache" fetch --output "$work" "$CFIP_MARK_PACKAGE=$version" >/dev/null 2>&1; then
            cfip_mark_worker_fail download_failed 0 true; return 0
        fi
        pkg="$(find "$work" -maxdepth 1 -type f -name '*.apk' -print | head -n1)"
        [ -n "$pkg" ] || { cfip_mark_worker_fail package_missing; return 0; }
    fi
    [ "$(wc -c <"$pkg" 2>/dev/null || printf 99999999)" -le "$CFIP_MARK_MAX_PACKAGE_BYTES" ] || {
        cfip_mark_worker_fail package_too_large; return 0; }
    cfip_mark_set_phase verifying || { cfip_mark_worker_fail task_state_write_failed 0 true; return 0; }
    if [ "$CFIP_MARK_FORMAT" = apk ]; then
        apk verify --keys-dir "$work/keys" "$pkg" >/dev/null 2>&1 || { cfip_mark_worker_fail package_signature_invalid; return 0; }
    fi
    # Verify the actual package identity from its control metadata before the
    # native transaction. No caller-supplied filename or version is trusted.
    if [ "$CFIP_MARK_FORMAT" = ipk ]; then
        if ! tar -xOzf "$pkg" ./control.tar.gz >"$work/control.tar.gz" 2>/dev/null; then
            cfip_mark_worker_fail package_metadata_invalid; return 0
        fi
        if ! tar -xOzf "$work/control.tar.gz" ./control >"$work/control" 2>/dev/null &&
           ! tar -xOzf "$work/control.tar.gz" control >"$work/control" 2>/dev/null; then
            cfip_mark_worker_fail package_metadata_invalid; return 0
        fi
        [ "$(awk -F': ' '$1=="Package"{print $2}' "$work/control" | head -n1)" = "$CFIP_MARK_PACKAGE" ] ||
            { cfip_mark_worker_fail package_identity_invalid; return 0; }
        [ "$(awk -F': ' '$1=="Version"{print $2}' "$work/control" | head -n1)" = "$version" ] ||
            { cfip_mark_worker_fail package_version_mismatch; return 0; }
        [ "$(awk -F': ' '$1=="Architecture"{print $2}' "$work/control" | head -n1)" = "$CFIP_MARK_ARCH" ] ||
            { cfip_mark_worker_fail package_arch_mismatch; return 0; }
    else
        # `apk info` without a repository does not inspect a local file on all
        # supported versions. adbdump reads the actual ADB package metadata;
        # parse only the top-level fields, never executable package content.
        apk adbdump "$pkg" >"$work/adb-metadata" 2>/dev/null ||
            { cfip_mark_worker_fail package_metadata_invalid; return 0; }
        awk -v pkg="$CFIP_MARK_PACKAGE" -v ver="$version" -v arch="$CFIP_MARK_ARCH" '
            /^  name: / { names++; if ($2 != pkg) bad=1 }
            /^  version: / { versions++; if ($2 != ver) bad=1 }
            /^  arch: / { arches++; if ($2 != arch) bad=1 }
            END { if (names!=1 || versions!=1 || arches!=1) bad=1; exit(bad ? 1 : 0) }
        ' "$work/adb-metadata" || { cfip_mark_worker_fail package_identity_mismatch; return 0; }
    fi
    if [ "$(jq -r '.cancelRequested // false' "$CFIP_MARK_RUNTIME_DIR/task.json")" = true ]; then
        cfip_mark_set_phase canceled canceled; return 0
    fi
    # Eligibility can change while a package downloads. Re-check the committed
    # configuration, the live path and the confirmed fingerprint before any root
    # package transaction, and stop with a diagnosis instead of installing into
    # a context the user already changed.
    if ! cfip_mark_pending_config; then
        cfip_mark_worker_fail configuration_pending 0 false; return 0
    fi
    cfip_mark_context >/dev/null 2>&1 && context_ok=true || context_ok=false
    # Another actor (or an earlier interrupted task) may have installed the
    # component while this package downloaded. The installed version is read
    # back from the package manager, the live path is rechecked once and the
    # task is finished with exactly one terminal write. Reading the component
    # before the applicability/fingerprint/scope checks is deliberate: installing
    # the Mark changes those very values, so the old order would report a
    # "changed path" failure instead of the true "already installed" outcome.
    installed_version="$(cfip_mark_installed_version 2>/dev/null)" || installed_version=""
    if [ -n "$installed_version" ]; then
        [ "$context_ok" = true ] && { CFIP_DP_NO_WRITE=1 cfip_dp_resolve >/dev/null 2>&1 || true; }
        if [ "$context_ok" = true ] && [[ "${CFIP_DP_MODE:-}" = mark && "${CFIP_DP_PROVEN:-false}" = true ]]; then
            cfip_write_mark_path_state ready path_proven_existing_component >/dev/null 2>&1 || true
            cfip_mark_set_phase complete "" "$(jq -cn --arg v "$installed_version" \
                '{installed:true,installedVersion:$v,alreadyInstalled:true,pathProven:true}')"
        else
            # Installed but not proven: report both facts, never a success.
            cfip_write_mark_path_state unsupported "${CFIP_DP_REASON:-path_not_proven}" >/dev/null 2>&1 || true
            cfip_mark_set_phase recheck_failed path_not_proven "$(jq -cn --arg v "$installed_version" \
                '{installed:true,installedVersion:$v,alreadyInstalled:true,pathProven:false}')"
        fi
        return 0
    fi
    [ "$context_ok" = true ] || { cfip_mark_worker_fail path_evidence_unavailable; return 0; }
    if [ "$(jq -r '.applicability // "unknown"' <<<"${CFIP_DP_MARK_ANALYSIS_JSON:-null}" 2>/dev/null)" != candidate_verified ]; then
        cfip_mark_worker_fail path_changed 0 false; return 0
    fi
    if [ -n "$(jq -r '.confirmed.pathFingerprint // empty' "$request")" ] &&
       [ "$(jq -r '.confirmed.pathFingerprint' "$request")" != "${CFIP_DP_FINGERPRINT:-}" ]; then
        cfip_mark_worker_fail path_changed 0 false; return 0
    fi
    if [ "$(jq -r '.confirmed.scopeId // empty' "$request")" != "${CFIP_MARK_SCOPE_ID:-}" ]; then
        # The checked range changed while the package downloaded; the
        # confirmation belongs to the old evidence.
        cfip_mark_worker_fail path_changed 0 false; return 0
    fi
    # The current task must own a successful "installing" transition before the
    # package manager runs. A lock, generation or write failure here means the
    # record is not ours any more, so the transaction must not start.
    if ! cfip_mark_set_phase installing; then
        cfip_log "mark installer: could not record the installing phase for $task_id; the package manager was not run"
        cfip_mark_worker_fail task_state_write_failed 0 true
        return 0
    fi
    manager_log="$CFIP_MARK_RUNTIME_DIR/package-manager.log"
    unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
    if [ "$CFIP_MARK_FORMAT" = ipk ]; then
        opkg install "$pkg" >>"$manager_log" 2>&1; rc=$?
    else
        apk --repositories-file "$work/install-repositories" --keys-dir "$work/install-keys" add "$pkg" >>"$manager_log" 2>&1; rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        cfip_mark_worker_fail package_manager_failed "$rc" true
        return 0
    fi
    installed_version="$(cfip_mark_installed_version 2>/dev/null)" || installed_version=""
    [ "$installed_version" = "$version" ] || { cfip_mark_worker_fail installed_version_mismatch "$rc" true; return 0; }
    cfip_mark_set_phase rechecking "" "$(jq -cn --arg v "$installed_version" '{installed:true,installedVersion:$v}')" ||
        { cfip_log "mark installer: task $task_id is no longer current; post-install recheck skipped"; return 0; }
    # Reuse the authoritative resolver with the same complete scope. This is a
    # path/executor check only; it never publishes a measurement result.
    CFIP_DP_NO_WRITE=1 cfip_dp_resolve >/dev/null 2>&1 || true
    if [ "${CFIP_DP_MODE:-}" = mark ] && [ "${CFIP_DP_PROVEN:-false}" = true ]; then
        path_ok=true
    fi
    if [ "$path_ok" != true ]; then
        # Persist the post-install diagnosis so a plain (cheap) status read shows
        # the real result without resolving the network again.
        cfip_write_mark_path_state unsupported "${CFIP_DP_REASON:-path_not_proven}" >/dev/null 2>&1 || true
        cfip_mark_set_phase recheck_failed path_not_proven "$(jq -cn '{installed:true,pathProven:false}')"
        return 0
    fi
    cfip_write_mark_path_state ready path_proven_after_install >/dev/null 2>&1 || true
    cfip_mark_set_phase complete "" "$(jq -cn '{installed:true,pathProven:true}')"
    rm -rf "$work"
    return 0
}
