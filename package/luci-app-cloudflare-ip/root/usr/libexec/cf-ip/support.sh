#!/usr/bin/env bash
# shellcheck shell=bash
# Non-proxy runtime support: environment inventory, CFST installer, IP history.
# Proxy-client configuration is intentionally outside this library.

_support_log() {
    if declare -F cfip_log >/dev/null 2>&1; then
        cfip_log "$*"
    elif declare -F log >/dev/null 2>&1; then
        log "$*"
    fi
}

_support_die() {
    _support_log "ERROR: $*"
    printf '[cloudflare-ip] ERROR: %s\n' "$*" >&2
    exit 1
}

_support_lower() {
    printf '%s' "$1" | tr 'A-F' 'a-f'
}

_support_cfst_dir() {
    if [[ -n "${CFST_DIR:-}" ]]; then
        printf '%s' "$CFST_DIR"
    else
        printf '%s/cfst' "${CFIP_WORK_DIR:-/usr/bin}"
    fi
}

_support_status_dir() {
    if [[ -n "${STATUS_DIR:-}" ]]; then
        printf '%s' "$STATUS_DIR"
    else
        printf '%s' "${CFIP_STATUS_DIR:-/etc/cf_ip}"
    fi
}

curl_fetch() {
    local output="$1" url="$2" attempt retries="${DOWNLOAD_RETRIES:-${CFIP_DOWNLOAD_RETRIES:-3}}" delay="${DOWNLOAD_RETRY_DELAY:-${CFIP_DOWNLOAD_RETRY_DELAY:-5}}"
    local user_agent="${GITHUB_USER_AGENT:-cf-ip-auto/${SCRIPT_VERSION:-@PKG_VERSION@}}"

    for ((attempt = 1; attempt <= retries; attempt++)); do
        if curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 30 --max-time 600 -A "$user_agent" -o "$output" "$url"; then
            return 0
        fi
        ((attempt < retries)) || break
        _support_log "download failed, retrying in ${delay}s (${attempt}/${retries}): $url"
        sleep "$delay"
    done

    return 1
}

mirror_url() {
    local mirror="${CFIP_GITHUB_MIRROR:-${GITHUB_MIRROR:-}}"
    if [[ -n "$mirror" && "$1" == https://*github.com/* ]]; then
        printf '%s%s\n' "$mirror" "$1"
    else
        printf '%s\n' "$1"
    fi
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || _support_die "missing command: $1"
}

ensure_jq() {
    if command -v jq >/dev/null 2>&1; then
        return
    fi

    if command -v apk >/dev/null 2>&1; then
        _support_log "jq not found, installing it with apk"
        apk add jq >/dev/null
    elif command -v opkg >/dev/null 2>&1; then
        _support_log "jq not found, installing it with opkg"
        opkg install jq >/dev/null
    else
        _support_die "jq not found and no supported package manager (apk or opkg) available"
    fi
    need_cmd jq
}

detect_arch_tag() {
    local arch
    arch="$(uname -m)"
    case "$arch" in
        x86_64|amd64) printf 'amd64' ;;
        i386|i686) printf '386' ;;
        aarch64|arm64) printf 'arm64' ;;
        armv7l|armv7*) printf 'armv7' ;;
        armv6l|armv6*) printf 'armv6' ;;
        armv5*|arm) printf 'armv5' ;;
        mips64el|mips64le) printf 'mips64le' ;;
        mips64) printf 'mips64' ;;
        mipsel|mipsle) printf 'mipsle' ;;
        mips) printf 'mips' ;;
        *) return 1 ;;
    esac
}

install_speedtest_archive() {
    local archive="$1" version="${2:-unknown}" source="${3:-unknown}" digest="${4:-}" archive_target="${5:-$1}"
    local cfst_dir binary version_file metadata_file stage member actual_digest archive_destination
    local index snapshot_rc recovery_failed=false
    local -a targets backups present
    cfst_dir="$(_support_cfst_dir)"
    binary="${cfst_dir}/${BINARY_NAME:-cfst}"
    version_file="${cfst_dir}/${BINARY_NAME:-cfst}_version.txt"
    metadata_file="${archive_target}.meta"
    archive_destination="$archive_target"
    stage="$(mktemp -d "${cfst_dir}/.cfst-install.XXXXXX")" || _support_die "failed to create CFST staging directory"
    [[ "$digest" =~ ^[0-9a-fA-F]{64}$ ]] || { rm -rf "$stage"; _support_die "CFST archive has no valid expected SHA256 digest"; }
    actual_digest="$(sha256sum "$archive" | awk '{print $1}')" || { rm -rf "$stage"; _support_die "failed to hash CFST archive"; }
    [[ "$actual_digest" =~ ^[0-9a-fA-F]{64}$ && "$digest" =~ ^[0-9a-fA-F]{64}$ && "$(_support_lower "$actual_digest")" == "$(_support_lower "$digest")" ]] || { rm -rf "$stage"; _support_die "CFST archive SHA256 digest mismatch"; }
    if ! tar -tzf "$archive" >"$stage/list" 2>/dev/null; then rm -rf "$stage"; _support_die "CFST archive is not a valid tar.gz: $archive"; fi
    while IFS= read -r member; do
        [[ -n "$member" && "$member" != /* && "$member" != *$'\n'* ]] || { rm -rf "$stage"; _support_die "unsafe path in CFST archive"; }
        case "/$member/" in */../*|*/./../*) rm -rf "$stage"; _support_die "unsafe path in CFST archive" ;; esac
    done <"$stage/list"
    member="$(awk -v binary="${BINARY_NAME:-cfst}" '$0==binary || $0 ~ ("/" binary "$") { if (found!="") exit 2; found=$0 } END { if (found!="") print found; else exit 1 }' "$stage/list")" || { rm -rf "$stage"; _support_die "archive did not contain exactly one ${BINARY_NAME:-cfst}"; }
    mkdir "$stage/extract" || { rm -rf "$stage"; _support_die "failed to create CFST extraction directory"; }
    tar -xzf "$archive" -C "$stage/extract" -- "$member" 2>/dev/null || { rm -rf "$stage"; _support_die "failed to extract CFST binary"; }
    [[ -s "$stage/extract/$member" && ! -L "$stage/extract/$member" ]] || { rm -rf "$stage"; _support_die "CFST archive binary is missing or not a regular file"; }
    cp "$stage/extract/$member" "$stage/binary" || { rm -rf "$stage"; _support_die "failed to stage CFST binary"; }
    chmod +x "$stage/binary" || { rm -rf "$stage"; _support_die "failed to mark CFST binary executable"; }
    "$stage/binary" --version >/dev/null 2>&1 || "$stage/binary" -h >/dev/null 2>&1 || { rm -rf "$stage"; _support_die "staged CFST binary failed its execution check"; }
    printf '%s\n' "$version" >"$stage/version" || { rm -rf "$stage"; _support_die "failed to prepare CFST version"; }
    jq -cn --arg version "$version" --arg source "$source" --arg sha256 "$actual_digest" --arg installedAt "$(date +%s)" '{schemaVersion:1,version:$version,source:$source,sha256:$sha256,installedAt:($installedAt|tonumber)}' >"$stage/metadata" || { rm -rf "$stage"; _support_die "failed to prepare CFST metadata"; }
    # Every preimage must exist before the first live rename. Conditional callers
    # disable Bash errexit, so each operation needs an explicit error check.
    targets=("$binary" "$version_file" "$metadata_file")
    backups=("$stage/old-binary" "$stage/old-version" "$stage/old-metadata")
    if [[ "$archive_target" != "$archive" ]]; then targets+=("$archive_target"); backups+=("$stage/old-archive"); fi
    for ((index=0; index<${#targets[@]}; index++)); do
        present[index]=false
        if [[ -e "${targets[index]}" || -L "${targets[index]}" ]]; then
            [[ -f "${targets[index]}" && ! -L "${targets[index]}" ]] || { rm -rf "$stage"; _support_die "unsafe CFST installation target: ${targets[index]}"; }
            if cp -p "${targets[index]}" "${backups[index]}"; then present[index]=true
            else snapshot_rc=$?; rm -rf "$stage"; _support_die "failed to snapshot CFST target ${targets[index]} (rc=$snapshot_rc)"; fi
        fi
    done
    if ! mv "$stage/binary" "$binary" || ! mv "$stage/version" "$version_file" || { [[ "$archive_target" != "$archive" ]] && ! mv "$archive" "$archive_destination"; } || ! mv "$stage/metadata" "$metadata_file"; then
        for ((index=0; index<${#targets[@]}; index++)); do
            if [[ "${present[index]}" == true ]]; then
                if cp -p "${backups[index]}" "$stage/restore.$index" && mv "$stage/restore.$index" "${targets[index]}"; then :
                else recovery_failed=true; fi
            else rm -f "${targets[index]}" || recovery_failed=true; fi
        done
        if [[ "$recovery_failed" == true ]]; then _support_die "failed to commit CFST installation; recovery required, preimages retained at $stage"; fi
        rm -rf "$stage"
        _support_die "failed to commit staged CFST installation"
    fi
    rm -rf "$stage" || _support_die "CFST installed but staging cleanup failed: $stage"
    _support_log "installed verified CloudflareSpeedTest $version from $source"
}

install_cached_speedtest_archive() {
    local archive="$1" metadata="${1}.meta" version="unknown" source="cached archive" digest="" old_version="unknown" metadata_bytes=0 qualified="" actual_digest cfst_dir
    cfst_dir="$(_support_cfst_dir)"
    [[ -f "${cfst_dir}/${BINARY_NAME:-cfst}_version.txt" ]] && old_version="$(<"${cfst_dir}/${BINARY_NAME:-cfst}_version.txt")"
    [[ -f "$archive" && ! -L "$archive" ]] || return 1
    if [[ -f "$metadata" && ! -L "$metadata" ]]; then
        metadata_bytes="$(wc -c <"$metadata" 2>/dev/null)" || metadata_bytes=0
        metadata_bytes="${metadata_bytes//[[:space:]]/}"
    fi
    if [[ "$metadata_bytes" =~ ^[0-9]{1,5}$ ]] && ((10#$metadata_bytes > 0 && 10#$metadata_bytes <= 16384)) &&
        qualified="$(head -c 16385 "$metadata" 2>/dev/null | jq -ces '
          def token: type=="string" and length>0 and all(explode[];
            .>32 and (.<127 or .>160) and .!=5760 and (.<8192 or .>8202) and
            .!=8232 and .!=8233 and .!=8239 and .!=8287 and .!=12288);
          if length==1 and (.[0] | type=="object" and .schemaVersion==1 and
            (.version|token) and
            (.source|token and length>8 and (ascii_downcase|startswith("https://"))) and
            (.sha256|type=="string" and length==64 and all(explode[];
              (.>=48 and .<=57) or (.>=65 and .<=70) or (.>=97 and .<=102))))
          then .[0] else empty end' 2>/dev/null)"; then
        version="$(jq -r '.version' <<<"$qualified")"; source="$(jq -r '.source' <<<"$qualified")"; digest="$(jq -r '.sha256' <<<"$qualified")"
        actual_digest="$(sha256sum "$archive" | awk '{print $1}')" || { _support_log "failed to hash cached CFST archive"; return 1; }
        [[ "$(_support_lower "$actual_digest")" == "$(_support_lower "$digest")" ]] || { _support_log "cached CFST archive digest does not match its metadata"; return 1; }
    else
        if [[ -x "${cfst_dir}/${BINARY_NAME:-cfst}" ]]; then
            _support_log "cached archive has no qualified metadata; preserving existing binary ${old_version:-unknown}"
            return 0
        fi
        _support_log "cached CFST archive has no qualified digest metadata; refusing installation"
        return 1
    fi
    install_speedtest_archive "$archive" "$version" "$source" "$digest" "$archive"
}

cfst_update_check_due() {
    local status_dir stamp_file now last tmp
    status_dir="$(_support_status_dir)"
    stamp_file="${status_dir}/cfst-last-update-check"
    now="$(date +%s 2>/dev/null || true)"
    [[ "$now" =~ ^[0-9]+$ ]] || return 0

    if [[ -x "$(_support_cfst_dir)/${BINARY_NAME:-cfst}" && -f "$stamp_file" ]]; then
        IFS= read -r last <"$stamp_file" || true
        if [[ "$last" =~ ^[0-9]+$ ]] && ((now >= last && now - last < 86400)); then
            return 1
        fi
    fi

    # Persist every attempt, including failed release checks, so a transient
    # network error cannot trigger another check on every service start.
    mkdir -p "$status_dir" 2>/dev/null || return 0
    tmp="$(mktemp "${stamp_file}.XXXXXX" 2>/dev/null)" || return 0
    if ! printf '%s\n' "$now" >"$tmp" || ! mv -f "$tmp" "$stamp_file"; then
        rm -f "$tmp"
    fi
    return 0
}

download_speedtest() {
    local tag version old_version asset archive url download_url tmp_archive release_json release_tmp file_size expected_digest actual_digest
    local cfst_dir reuse_api="${RELEASE_API:-${CFIP_RELEASE_API:-https://api.github.com/repos/XIU2/CloudflareSpeedTest/releases/latest}}"
    local download_base="${RELEASE_DOWNLOAD_BASE:-${CFIP_RELEASE_DOWNLOAD_BASE:-https://github.com/XIU2/CloudflareSpeedTest/releases/download}}"
    cfst_dir="$(_support_cfst_dir)"

    need_cmd curl
    need_cmd tar
    ensure_jq
    if ! cfst_update_check_due; then
        local checked_at
        IFS= read -r checked_at <"$(_support_status_dir)/cfst-last-update-check" || true
        _support_log "skipping CloudflareSpeedTest release check; last checked within 24 hours (${checked_at})"
        return 0
    fi

    tag="$(detect_arch_tag)" || _support_die "unsupported architecture: $(uname -m)"
    asset="${BINARY_NAME:-cfst}_linux_${tag}.tar.gz"
    archive="${cfst_dir}/${BINARY_NAME:-cfst}_linux_${tag}.tar.gz"
    _support_log "detected architecture tag: $tag"
    _support_log "checking CloudflareSpeedTest release: $reuse_api"
    release_tmp="$(mktemp "${TMPDIR:-/tmp}/${BINARY_NAME:-cfst}_release.XXXXXX")" || _support_die "failed to create temporary release metadata file"
    if ! curl_fetch "$release_tmp" "$reuse_api"; then
        rm -f "$release_tmp"
        if [[ -f "$archive" ]]; then
            _support_log "release metadata unavailable, falling back to local archive"
            install_cached_speedtest_archive "$archive" && return
        fi
        if [[ -x "${cfst_dir}/${BINARY_NAME:-cfst}" ]]; then
            _support_log "release metadata unavailable, using existing ${BINARY_NAME:-cfst}"
            return
        fi
        _support_die "failed to fetch CloudflareSpeedTest release metadata: $reuse_api"
    fi
    release_json="$(<"$release_tmp")"
    rm -f "$release_tmp"
    version="$(printf '%s\n' "$release_json" | jq -r '.tag_name // empty')"
    [[ -n "$version" && "$version" != "null" ]] || _support_die "failed to get latest CloudflareSpeedTest version"

    old_version=""
    [[ -f "${cfst_dir}/${BINARY_NAME:-cfst}_version.txt" ]] && old_version="$(<"${cfst_dir}/${BINARY_NAME:-cfst}_version.txt")"

    url="$(printf '%s\n' "$release_json" | jq -r --arg name "$asset" '.assets[] | select(.name == $name) | .browser_download_url // empty' | head -n 1)"
    if [[ -z "$url" || "$url" == "null" ]]; then
        url="${download_base}/${version}/${asset}"
    fi
    download_url="$(mirror_url "$url")"
    expected_digest="$(printf '%s\n' "$release_json" | jq -r --arg name "$asset" '.assets[] | select(.name == $name) | .digest // empty' | head -n 1 | sed 's/^sha256://')"

    if [[ ! -x "${cfst_dir}/${BINARY_NAME:-cfst}" || "$version" != "$old_version" ]]; then
        _support_log "downloading CloudflareSpeedTest $version for $tag"
        tmp_archive="$(mktemp "${archive}.XXXXXX")" || _support_die "failed to create temporary archive"
        if ! curl_fetch "$tmp_archive" "$download_url"; then
            rm -f "$tmp_archive"
            if [[ -f "$archive" ]]; then
                _support_log "download failed, falling back to local archive"
                install_cached_speedtest_archive "$archive" && return
            fi
            if [[ -x "${cfst_dir}/${BINARY_NAME:-cfst}" ]]; then
                _support_log "download failed, using existing ${BINARY_NAME:-cfst}"
                return
            fi
            _support_die "failed to download CloudflareSpeedTest asset: $url"
        fi
        if [[ ! "$expected_digest" =~ ^[0-9a-fA-F]{64}$ ]]; then
            rm -f "$tmp_archive"
            if [[ -f "$archive" ]] && install_cached_speedtest_archive "$archive"; then return; fi
            [[ -x "${cfst_dir}/${BINARY_NAME:-cfst}" ]] && { _support_log "release metadata has no digest; retaining current CFST binary"; return; }
            _support_die "release metadata has no SHA256 digest for $asset"
        fi
        actual_digest="$(sha256sum "$tmp_archive" | awk '{print $1}')"
        if [[ "$(_support_lower "$actual_digest")" != "$(_support_lower "$expected_digest")" ]]; then
            rm -f "$tmp_archive"
            if [[ -f "$archive" ]] && install_cached_speedtest_archive "$archive"; then return; fi
            [[ -x "${cfst_dir}/${BINARY_NAME:-cfst}" ]] && { _support_log "download digest mismatch; retaining current CFST binary"; return; }
            _support_die "CloudflareSpeedTest SHA256 digest mismatch for $asset"
        fi
        if ! tar -tzf "$tmp_archive" >/dev/null 2>&1; then
            file_size="$(wc -c < "$tmp_archive" 2>/dev/null || printf 'unknown')"
            local invalid_download_error="downloaded CloudflareSpeedTest asset is not a valid tar.gz (size=${file_size} bytes): $url"
            if head -c 512 "$tmp_archive" 2>/dev/null | grep -qi '<!doctype\|<html'; then
                invalid_download_error="downloaded file is HTML instead of tar.gz (likely network interception); size=${file_size} bytes; url=$url"
            fi
            rm -f "$tmp_archive"
            if [[ -f "$archive" ]]; then
                _support_log "downloaded archive is invalid, falling back to local archive"
                install_cached_speedtest_archive "$archive" && return
            fi
            if [[ -x "${cfst_dir}/${BINARY_NAME:-cfst}" ]]; then
                _support_log "downloaded archive is invalid, using existing ${BINARY_NAME:-cfst}"
                return
            fi
            _support_die "$invalid_download_error"
        fi
        install_speedtest_archive "$tmp_archive" "$version" "$url" "$actual_digest" "$archive"
        _support_log "CloudflareSpeedTest $version installed successfully"
    else
        _support_log "CloudflareSpeedTest $version already exists"
    fi
}

cfip_env_inventory_json() {
    local deps="" missing="" missing_deps="" package_manager="unknown" arch="" cfst_installed=false cfst_version="" updated_at=""
    local cfst_dir cmd_name
    cfst_dir="$(_support_cfst_dir)"
    for cmd_name in bash curl tar jq; do
        if command -v "$cmd_name" >/dev/null 2>&1; then
            [[ -n "$deps" ]] && deps+=","
            deps+="\"${cmd_name}\":true"
        else
            [[ -n "$deps" ]] && deps+=","
            deps+="\"${cmd_name}\":false"
            [[ -n "$missing" ]] && missing+=","
            missing+="\"${cmd_name}\""
        fi
    done
    missing_deps="[${missing}]"
    if command -v apk >/dev/null 2>&1; then package_manager="apk"
    elif command -v opkg >/dev/null 2>&1; then package_manager="opkg"
    fi
    arch="$(detect_arch_tag 2>/dev/null || uname -m 2>/dev/null || printf '')"
    if [[ -x "${cfst_dir}/${BINARY_NAME:-cfst}" ]]; then
        cfst_installed=true
        [[ -f "${cfst_dir}/${BINARY_NAME:-cfst}_version.txt" ]] && cfst_version="$(<"${cfst_dir}/${BINARY_NAME:-cfst}_version.txt")"
        [[ -n "$cfst_version" ]] || cfst_version="$(cfip_cfst_version "${cfst_dir}/${BINARY_NAME:-cfst}" 2>/dev/null || true)"
    fi
    updated_at="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf '')"
    cfst_version="${cfst_version//\\/\\\\}"
    cfst_version="${cfst_version//\"/\\\"}"
    cfst_version="${cfst_version//$'\n'/}"
    printf '{"success":true,%s,"missing_deps":%s,"package_manager":"%s","arch":"%s","cfst_installed":%s,"cfst_version":"%s","updated_at":"%s"}\n' \
        "$deps" "$missing_deps" "$package_manager" "$arch" "$cfst_installed" "$cfst_version" "$updated_at"
}

cfip_refresh_env() {
    local result status_dir env_cache
    status_dir="$(_support_status_dir)"
    env_cache="${status_dir}/env_cache.json"
    result="$(cfip_env_inventory_json)" || return 1
    mkdir -p "$status_dir" || return 1
    if ! printf '%s\n' "$result" >"${env_cache}.tmp.$$" || ! mv -f "${env_cache}.tmp.$$" "$env_cache"; then
        rm -f "${env_cache}.tmp.$$"
        return 1
    fi
    printf '%s\n' "$result"
}

cfip_ip_history_ips_json() {
    local cfst_dir history_file lines reversed ips_json="[" first=true ip
    cfst_dir="$(_support_cfst_dir)"
    history_file="${cfst_dir}/ip-all.txt"
    if [[ ! -f "$history_file" ]]; then
        printf '[]'
        return 0
    fi
    lines="$(tail -n 10 "$history_file" 2>/dev/null)" || lines=""
    reversed="$(printf '%s\n' "$lines" | awk '{a[NR]=$0} END{for(i=NR;i>=1;i--) print a[i]}')" || reversed="$lines"
    while IFS= read -r ip; do
        [[ -n "$ip" ]] || continue
        $first || ips_json+=","
        first=false
        ip="${ip//\\/\\\\}"
        ip="${ip//\"/\\\"}"
        ips_json+="\"${ip}\""
    done <<<"$reversed"
    ips_json+="]"
    printf '%s' "$ips_json"
}
