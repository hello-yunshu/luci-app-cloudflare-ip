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
    local fragment="{}" scope_ips="" total="" checked_path=""
    load_config aux >/dev/null 2>&1 || return 1
    CFIP_BYPASS_PROXY="$(uci_get cf_ip.main.bypass_proxy 1)"
    if [ -s "$CFIP_STATUS_FILE" ] && jq -e 'type=="object"' "$CFIP_STATUS_FILE" >/dev/null 2>&1; then
        # Reuse the exact read-side validator as ubus status. measurementScope
        # is an array, while completeness lives at the top level and inside the
        # separately validated candidateScope object.
        fragment="$(cfip_status_candidate_scope_fragment "$CFIP_STATUS_FILE" \
            "${CFIP_IP_TYPE:-ipv4}" "${CFIP_CANDIDATE_BUDGET:-128}" 2>/dev/null)" || fragment="{}"
    fi
    scope_ips="$(jq -r 'if .measurementScopeComplete==true then (.candidateScope.authoritativeIps // []) else [] end | map(tostring) | join(",")' <<<"$fragment" 2>/dev/null)" || scope_ips=""
    # A scope check (or a run that stopped for the missing component) persists
    # the complete checked range before any optimisation has completed. It is
    # valid evidence for installing the component, never for measuring: the
    # package worker re-resolves the live path before touching the package
    # manager, so a changed configuration or ruleset still aborts.
    if [ -z "$scope_ips" ] && [ -s "${CFIP_STATUS_DIR:-/etc/cf_ip}/mark-path.json" ]; then
        checked_path="$(jq -c --arg ipType "${CFIP_IP_TYPE:-ipv4}" --argjson budget "${CFIP_CANDIDATE_BUDGET:-128}" '
            select(.scopeComplete==true and .config.ipType==$ipType and .config.budget==$budget and
                   ((.addresses|length)>=1) and ((.config.bypassEnabled//true)==true)) |
            {measurementScope:.addresses,measurementScopeTotal:(.addresses|length),
             measurementScopeComplete:true,measurementScopeCheckedCount:(.addresses|length),
             measurementScopePoolComplete:true,measurementScopeLimitedHistory:false,
             measurementScopeConfigMatches:true,
             candidateScope:{schemaVersion:1,source:"path_check",totalCount:(.addresses|length),
               checkedCount:(.addresses|length),poolComplete:true,scopeComplete:true,
               historyOnly:false,authoritativeIps:.addresses,
               config:{ipType:$ipType,budget:$budget},configMatches:true,reasonCode:null}}' \
            "${CFIP_STATUS_DIR:-/etc/cf_ip}/mark-path.json" 2>/dev/null)" || checked_path=""
        if [ -n "$checked_path" ]; then
            fragment="$checked_path"
            scope_ips="$(jq -r '(.candidateScope.authoritativeIps // []) | map(tostring) | join(",")' <<<"$checked_path" 2>/dev/null)" || scope_ips=""
        fi
    fi
    total="$(jq -r '.measurementScopeTotal // empty' <<<"$fragment" 2>/dev/null)" || total=""
    unset CFIP_MEASUREMENT_CANDIDATE_IPS CFIP_MEASUREMENT_CANDIDATES CFIP_MEASUREMENT_CANDIDATES_FILE
    export CFIP_MEASUREMENT_SCOPE_COMPLETE=false
    export CFIP_MEASUREMENT_POOL_COMPLETE=false
    unset CFIP_MEASUREMENT_TOTAL_COUNT
    if [ -n "$scope_ips" ]; then
        export CFIP_MEASUREMENT_CANDIDATE_IPS="$scope_ips"
        if [[ "$total" =~ ^[0-9]+$ ]] && [ "$total" -ge 1 ] && [ "$total" -le 512 ] &&
           [ "$(jq -r '.measurementScopeComplete==true and (.candidateScope.historyOnly==false) and (.candidateScope.configMatches==true)' <<<"$fragment")" = true ]; then
            export CFIP_MEASUREMENT_SCOPE_TOTAL="$total"
            export CFIP_MEASUREMENT_TOTAL_COUNT="$total"
            export CFIP_MEASUREMENT_POOL_COMPLETE=true
            export CFIP_MEASUREMENT_SCOPE_COMPLETE=true
        fi
    fi
    CFIP_DP_NO_WRITE=1 cfip_dp_resolve >/dev/null 2>&1 || true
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
    if [ "$applicability" = candidate_verified ] && [ "$availability" = available ] &&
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
    jq -cn --argjson platformOk "$platform_ok" --arg format "$format" --arg arch "$arch" --arg release "$release" \
        --argjson component "$component" --arg availability "$availability" --arg applicability "$applicability" \
        --arg reasonCode "$reason_code" --argjson eligible "$install_eligible" --argjson info "$info" \
        --argjson checked "$checked" --argjson total "$total" --argjson complete "$complete" \
        --argjson scope "$scope_json" --argjson analysis "$analysis" '
        {schemaVersion:1,applicability:$applicability,component:$component.state,
         componentDetail:$component,packageAvailability:$availability,reasonCode:$reasonCode,
         checkedScope:{checkedCount:$checked,totalCount:$total,scopeComplete:$complete,
           addresses:(if ($scope|type)=="array" then $scope else [] end)},
         installedVersion:$component.installedVersion,compatibleVersion:(if ($info|type)=="object" then $info.package.version else null end),
         packageFormat:(if $format=="" then null else $format end),architecture:(if $arch=="" then null else $arch end),
         openwrtRelease:(if $release=="" then null else $release end),platformSupported:$platformOk,
         installEligible:$eligible,
         package:(if ($info|type)=="object" then $info.package else null end),
         manualInstructions:(if ($info|type)=="object" then $info.manualInstructions else null end),
         mark:($analysis.value // null | if .==null then null else {value:.,mask:($analysis.mask//null)} end),
         checkedAt:(now|floor)}'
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
         filename:$info.package.filename,sourceBase:$info.package.sourceBase}' |
        cfip_atomic_write "$token_file" object || return 1
    printf '%s' "$token"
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
        elif ! usign -V -m "$compressed" -p "$CFIP_MARK_KEY_DIR/yun-openwrt-feed-usign.pub" -x "$sig" -q >/dev/null 2>&1; then
            reason="source_signature_invalid"
        elif ! gzip -dc "$compressed" 2>/dev/null | head -c $((CFIP_MARK_MAX_INDEX_BYTES+1)) >"$work/Packages"; then
            reason="index_invalid"
        elif [ "$(wc -c <"$work/Packages" 2>/dev/null || printf 99999999)" -gt "$CFIP_MARK_MAX_INDEX_BYTES" ]; then
            reason="index_too_large"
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
        --arg feedHost "$CFIP_MARK_FEED_HOST" '{
        schemaVersion:1,checkedAt:$checkedAt,packageAvailability:"available",trusted:true,compatible:true,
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
    local task="$1" phase pid start boot now age installed
    phase="$(jq -r '.phase // empty' <<<"$task")"
    cfip_mark_active "$phase" || return 0
    if [ "${CFIP_MARK_NO_RECOVER:-0}" = 1 ]; then return 0; fi
    pid="$(jq -r '.worker.pid // empty' <<<"$task" 2>/dev/null)"
    start="$(jq -r '.startedAt // 0' <<<"$task" 2>/dev/null)"
    boot="$(jq -r '.worker.bootId // empty' <<<"$task" 2>/dev/null)"
    case "$start" in ''|*[!0-9]*) start=0 ;; esac
    now="$(cfip_mark_now)"; age=$((now-start))
    if [ -n "$boot" ] && [ "$boot" != "$(cfip_mark_boot_id)" ]; then
        cfip_mark_recover_finish worker_lost_reboot; return 0
    fi
    case "$pid" in ''|*[!0-9]*) pid="" ;; esac
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then return 0; fi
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
        jq -c --argjson now "$now" '.worker=((.worker // {})+{alive:false,transactionObserved:true}) | .updatedAt=$now' \
            <<<"$task" | cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/task.json" object || true
        return 0
    fi
    cfip_mark_recover_finish worker_lost
}

cfip_mark_recover_finish() {
    local reason="$1" task installed=""
    task="$(CFIP_MARK_NO_RECOVER=1 cfip_mark_task_read)"
    [ "$task" != null ] || return 0
    installed="$(cfip_mark_installed_version 2>/dev/null || true)"
    jq -c --arg reason "$reason" --arg version "$installed" --argjson now "$(cfip_mark_now)" '
        .phase="failed" | .state="failed" | .errorCode=$reason | .retryable=true
        | .recoveredAt=$now | .finishedAt=$now
        | .installed=($version!="")
        | .installedVersion=(if $version=="" then null else $version end)
        | .worker=((.worker // {}) + {alive:false})' <<<"$task" |
        cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/task.json" object || return 1
    return 0
}

cfip_mark_task_write() {
    local task="$1"
    printf '%s\n' "$task" | jq -c '.updatedAt=(now|floor)' | cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/task.json" object || return 1
}

cfip_mark_set_phase() {
    local phase="$1" error="${2:-}" extra="${3:-}" task updated
    [ -n "$extra" ] || extra='{}'
    task="$(cfip_mark_task_read)" || return 1
    [ "$task" != null ] || return 1
    updated="$(jq -c --arg phase "$phase" --arg error "$error" --argjson now "$(cfip_mark_now)" --argjson extra "$extra" '
        .phase=$phase |
        if $error!="" then .state="failed" elif ($phase=="complete" or $phase=="done") then .state="done"
        elif $phase=="recheck_failed" then .state="recheck_failed"
        elif $phase=="canceled" then .state="canceled" else .state="running" end |
        .errorCode=(if $error=="" then null else $error end) |
        if ($phase=="complete" or $phase=="done" or $phase=="recheck_failed" or $phase=="canceled" or $error!="") then .finishedAt=$now else . end |
        . + $extra
    ' <<<"$task")" || return 1
    printf '%s\n' "$updated" | cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/task.json" object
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
    cfip_mark_context >/dev/null 2>&1 || true
    capability="$(cfip_mark_capability_json)"
    jq -cn --argjson task "$task" --argjson capability "$capability" '{success:true,task:$task,markCapability:$capability}'
}

cfip_mark_cancel() {
    local task
    cfip_mark_safe_runtime || { jq -cn '{success:false,errorCode:"runtime_unsafe"}'; return 0; }
    task="$(cfip_mark_task_read)"
    if [ "$task" = null ]; then
        jq -cn '{success:false,errorCode:"no_install_task"}'; return 0
    fi
    if ! jq -e '.phase=="queued" or .phase=="waiting_lock"' <<<"$task" >/dev/null; then
        jq -cn '{success:false,errorCode:"cancellation_unavailable",retryable:false}'; return 0
    fi
    jq -c '.cancelRequested=true' <<<"$task" | cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/task.json" object
    cfip_mark_set_phase canceled ""
    jq -cn '{success:true,cancelled:true}'
}

cfip_mark_validate_confirmation() {
    local input token token_file now request_hash
    input="$(head -c 16385)"
    if [ "${#input}" -gt 16384 ] || ! jq -e 'type=="object" and (.confirmed==true) and (.confirmationToken|type=="string") and ((.confirmationToken|length)==48) and ((keys|sort)==["confirmationToken","confirmed"])' >/dev/null 2>&1 <<<"$input"; then
        printf 'invalid_request'; return 1
    fi
    token="$(jq -r '.confirmationToken' <<<"$input")"
    case "$token" in *[!0-9a-f]*) printf 'invalid_request'; return 1 ;; esac
    cfip_mark_safe_runtime || { printf 'runtime_unsafe'; return 1; }
    token_file="$CFIP_MARK_RUNTIME_DIR/token.json"
    [ -s "$token_file" ] || { printf 'confirmation_expired'; return 1; }
    expected="$(jq -r '.tokenHash // empty' "$token_file")"
    now="$(cfip_mark_now)"
    if ! jq -e --arg hash "$(printf '%s' "$token" | sha256sum | awk '{print $1}')" --argjson now "$now" \
        --arg fp "${CFIP_DP_FINGERPRINT:-}" --arg arch "$CFIP_MARK_ARCH" --arg format "$CFIP_MARK_FORMAT" \
        '.tokenHash==$hash and (.expiresAt|type)=="number" and .expiresAt>=$now and .used!=true and
         .pathFingerprint==$fp and .architecture==$arch and .format==$format and
         (.version|type)=="string" and (.version|length)>0' "$token_file" >/dev/null 2>&1; then
        printf 'confirmation_expired'; return 1
    fi
    request_hash="$(printf '%s' "$token" | sha256sum | awk '{print $1}')"
    printf '%s' "$request_hash"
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
    token_hash="$validation"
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
    # Snapshot the confirmed package identity exactly once, from the file that
    # was just validated. Reading it again after marking it used would let a
    # concurrent request swap the package behind this task.
    confirmed="$(jq -c '{version,sha256,filename,sourceBase,pathFingerprint,architecture,format}' "$CFIP_MARK_RUNTIME_DIR/token.json")" ||
        { jq -cn '{success:false,errorCode:"confirmation_expired",accepted:false}'; return 0; }
    jq -e '(.version|type)=="string" and (.version|length)>0 and (.architecture|type)=="string" and
           (.format|type)=="string" and (.pathFingerprint|type)=="string"' <<<"$confirmed" >/dev/null 2>&1 ||
        { jq -cn '{success:false,errorCode:"confirmation_expired",accepted:false}'; return 0; }
    task_id="$(head -c 32 /dev/urandom | sha256sum | awk '{print substr($1,1,24)}')"
    now="$(cfip_mark_now)"
    jq -cn --arg id "$task_id" --arg hash "$token_hash" --argjson now "$now" \
        --argjson confirmed "$confirmed" --arg boot "$(cfip_mark_boot_id)" '{
        schemaVersion:1,taskId:$id,tokenHash:$hash,phase:"queued",state:"running",
        startedAt:$now,updatedAt:$now,finishedAt:null,installed:false,pathProven:false,
        errorCode:null,cancelRequested:false,worker:{pid:null,bootId:$boot,alive:false},
        confirmed:$confirmed}' >"$CFIP_MARK_RUNTIME_DIR/request.json" ||
        { jq -cn '{success:false,errorCode:"task_write_failed",accepted:false}'; return 0; }
    chmod 600 "$CFIP_MARK_RUNTIME_DIR/request.json" 2>/dev/null || true
    jq -c '.used=true' "$CFIP_MARK_RUNTIME_DIR/token.json" | cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/token.json" object || true
    cp "$CFIP_MARK_RUNTIME_DIR/request.json" "$CFIP_MARK_RUNTIME_DIR/task.json" ||
        { jq -cn '{success:false,errorCode:"task_write_failed",accepted:false}'; return 0; }
    if [ "${CFIP_MARK_NO_SPAWN:-0}" != 1 ]; then
        setsid "$CFIP_MARK_AUTO_BIN" --mark-install-worker "$task_id" </dev/null >>"$CFIP_MARK_RUNTIME_DIR/worker.log" 2>&1 &
    fi
    jq -cn --arg id "$task_id" '{success:true,accepted:true,running:true,taskId:$id,phase:"queued"}'
}

cfip_mark_worker_fail() {
    local error="$1" rc="${2:-0}" retryable="${3:-false}" task
    task="$(cfip_mark_task_read)"
    jq -c --arg error "$error" --argjson rc "$rc" --argjson retry "$retryable" --argjson now "$(cfip_mark_now)" \
        '.phase="failed" | .state="failed" | .errorCode=$error | .managerRc=$rc | .retryable=$retry | .finishedAt=$now' <<<"$task" |
        cfip_atomic_write "$CFIP_MARK_RUNTIME_DIR/task.json" object
}

cfip_mark_install_worker() {
    local task_id="$1" request token_file version filename sha source_base work pkg rc=0 installed_version
    local size available_kb tmp_available_kb required_kb manifest path_ok=false manager_log work=""
    cfip_mark_safe_runtime || return 1
    request="$CFIP_MARK_RUNTIME_DIR/request.json"
    [ -s "$request" ] || { cfip_mark_worker_fail invalid_request; return 1; }
    [ "$(jq -r '.taskId // empty' "$request")" = "$task_id" ] || { cfip_mark_worker_fail invalid_request; return 1; }
    # The start RPC returns before the worker is scheduled. A cancel request in
    # that window belongs to this task and must survive the initial request copy.
    if [ -s "$CFIP_MARK_RUNTIME_DIR/task.json" ] &&
       [ "$(jq -r --arg id "$task_id" '.taskId==$id and .cancelRequested==true' "$CFIP_MARK_RUNTIME_DIR/task.json" 2>/dev/null)" = "true" ]; then
        jq -c '.cancelRequested=true' "$request" >"$request.cancel" && mv "$request.cancel" "$request"
    fi
    cp "$request" "$CFIP_MARK_RUNTIME_DIR/task.json"
    # Publish a reliably identifiable worker identity (PID plus the boot it
    # belongs to), so a later status read can tell "still working" from "gone"
    # without trusting a recycled PID.
    jq -c --argjson pid "$$" --arg boot "$(cfip_mark_boot_id)" --argjson now "$(cfip_mark_now)" \
        '.worker=((.worker // {}) + {pid:$pid,bootId:$boot,alive:true}) | .updatedAt=$now' \
        "$CFIP_MARK_RUNTIME_DIR/task.json" >"$CFIP_MARK_RUNTIME_DIR/task.worker" &&
        mv "$CFIP_MARK_RUNTIME_DIR/task.worker" "$CFIP_MARK_RUNTIME_DIR/task.json" ||
        cfip_log "mark installer: failed to record the worker identity"
    # The worker is a fresh CLI process. Recompute platform/feed instead of
    # relying on shell variables inherited from the RPC invocation.
    cfip_mark_platform >/dev/null 2>&1 || { cfip_mark_worker_fail platform_unsupported; return 0; }
    trap '' HUP INT TERM
    cfip_mark_set_phase waiting_lock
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
    cfip_mark_set_phase downloading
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
    cfip_mark_set_phase verifying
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
    cfip_mark_context >/dev/null 2>&1 || { cfip_mark_worker_fail path_evidence_unavailable; return 0; }
    if [ "$(jq -r '.applicability // "unknown"' <<<"${CFIP_DP_MARK_ANALYSIS_JSON:-null}" 2>/dev/null)" != candidate_verified ]; then
        cfip_mark_worker_fail path_changed 0 false; return 0
    fi
    if [ -n "$(jq -r '.confirmed.pathFingerprint // empty' "$request")" ] &&
       [ "$(jq -r '.confirmed.pathFingerprint' "$request")" != "${CFIP_DP_FINGERPRINT:-}" ]; then
        cfip_mark_worker_fail path_changed 0 false; return 0
    fi
    cfip_mark_set_phase installing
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
    cfip_mark_set_phase rechecking "" "$(jq -cn --arg v "$installed_version" '{installed:true,installedVersion:$v}')"
    # Reuse the authoritative resolver with the same complete scope. This is a
    # path/executor check only; it never publishes a measurement result.
    cfip_dp_resolve >/dev/null 2>&1 || true
    if [ "${CFIP_DP_MODE:-}" = mark ] && [ "${CFIP_DP_PROVEN:-false}" = true ]; then
        path_ok=true
    fi
    if [ "$path_ok" != true ]; then
        cfip_mark_set_phase recheck_failed path_not_proven "$(jq -cn '{installed:true,pathProven:false}')"
        return 0
    fi
    cfip_mark_set_phase complete "" "$(jq -cn '{installed:true,pathProven:true}')"
    rm -rf "$work"
    return 0
}
