#!/usr/bin/env bash
# Small, independent consumer for the last committed and revalidated CFI result.

CFIP_HOSTS_FILE="${CFIP_HOSTS_FILE:-/etc/hosts}"
CFIP_HOSTS_RESULT_FILE="${CFIP_HOSTS_RESULT_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/hosts-result.json}"
CFIP_HOSTS_STATUS_FILE="${CFIP_HOSTS_STATUS_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/hosts-status.json}"
CFIP_HOSTS_OWNERSHIP_FILE="${CFIP_HOSTS_OWNERSHIP_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/hosts-block.sha256}"
CFIP_HOSTS_PREIMAGE_FILE="${CFIP_HOSTS_PREIMAGE_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/hosts-preimage}"
CFIP_HOSTS_PREIMAGE_META_FILE="${CFIP_HOSTS_PREIMAGE_META_FILE:-${CFIP_STATUS_DIR:-/etc/cf_ip}/hosts-preimage.meta}"
# Minimal cross-run commit record: "<preimage hash> <new hash> <previous ownership>".
CFIP_HOSTS_PENDING_FILE="${CFIP_HOSTS_PENDING_FILE:-${CFIP_HOSTS_OWNERSHIP_FILE%/*}/hosts-transaction}"
# A committed replacement that still needs its DNS reload. Written after the
# ownership commit and cleared only once the refresh has been handled, so a
# crash between the file replacement and the reload is recovered on the next
# normal entry. A marker that no longer matches the live file is stale.
CFIP_HOSTS_REFRESH_FILE="${CFIP_HOSTS_REFRESH_FILE:-${CFIP_HOSTS_PENDING_FILE}.refresh}"
CFIP_HOSTS_REFRESH_PENDING=false
CFIP_HOSTS_POST_FINGERPRINT=""
CFIP_HOSTS_FILE_ROLLED_BACK=false
CFIP_HOSTS_BEGIN='# BEGIN CFI MANAGED HOSTS'
CFIP_HOSTS_END='# END CFI MANAGED HOSTS'
CFIP_HOSTS_MAX_DOMAINS=32
CFIP_HOSTS_MAX_LINE=253
CFIP_HOSTS_DNS_CHECKED=0
CFIP_HOSTS_DNS_TOTAL=0
CFIP_HOSTS_DNS_CHECKED_AT=""
CFIP_HOSTS_DNS_RELOAD=skipped
CFIP_HOSTS_FORCE_DNS_VERIFY=false
CFIP_HOSTS_DNS_MAX_CHECK="${CFIP_HOSTS_DNS_MAX_CHECK:-8}"
CFIP_HOSTS_DNS_TIMEOUT="${CFIP_HOSTS_DNS_TIMEOUT:-2}"

CFIP_HOSTS_ENABLED=false
CFIP_HOSTS_IP_COUNT=1

cfip_hosts_atomic_json() {
    local target="$1" tmp
    mkdir -p "${target%/*}" || return 1
    tmp="$(mktemp "${target}.tmp.XXXXXX")" || return 1
    cat >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$target" || { rm -f "$tmp"; return 1; }
}

# Production keeps the rollback preimage root-owned and unreadable. A non-root
# test/dev harness cannot chown to root; ownership is already the safest one
# available there, so keep it and rely on the 0600 mode set by the caller.
cfip_hosts_own_preimage() {
    local file="$1"
    [[ "$(id -u)" == 0 ]] || return 0
    chown 0:0 "$file"
}

cfip_hosts_error() {
    jq -cn --arg state "${1:-failed}" --arg error "${2:-unknown}" '{success:false,state:$state,error:$error,observedAt:(now|floor)}' | cfip_hosts_atomic_json "$CFIP_HOSTS_STATUS_FILE"
}

cfip_hosts_normalize_domains() {
    local input="$1" output="$2" domain label labels tmp
    local LC_ALL=C
    [[ -s "$input" && "$(wc -c <"$input")" -le 16384 ]] || { CFIP_HOSTS_ERROR=domain_input_size; return 1; }
    jq -e --argjson max "$CFIP_HOSTS_MAX_DOMAINS" 'type=="array" and length<=$max and all(.[];type=="string")' "$input" >/dev/null 2>&1 || {
        CFIP_HOSTS_ERROR=domain_count; return 1;
    }
    jq -e 'all(.[];all(explode[]; .>=32 and (. < 127 or . > 159)))' "$input" >/dev/null 2>&1 || { CFIP_HOSTS_ERROR=domain_syntax; return 1; }
    tmp="$(mktemp "${output}.tmp.XXXXXX")" || { CFIP_HOSTS_ERROR=temp_unavailable; return 1; }
    : >"$tmp" || { rm -f "$tmp"; return 1; }
    while IFS= read -r domain; do
        domain="${domain#"${domain%%[![:space:]]*}"}"
        domain="${domain%"${domain##*[![:space:]]}"}"
        [[ -n "$domain" ]] || continue
        domain="${domain,,}"
        [[ "$domain" != *..* ]] || { rm -f "$tmp"; CFIP_HOSTS_ERROR=domain_syntax; return 1; }
        [[ "$domain" != *. ]] || domain="${domain%.}"
        ((${#domain}<=CFIP_HOSTS_MAX_LINE)) || { rm -f "$tmp"; CFIP_HOSTS_ERROR=domain_length; return 1; }
        [[ "$domain" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]] || { rm -f "$tmp"; CFIP_HOSTS_ERROR=domain_syntax; return 1; }
        labels="${domain//./ }"
        for label in $labels; do ((${#label}<=63)) || { rm -f "$tmp"; CFIP_HOSTS_ERROR=domain_length; return 1; }; done
        case "$domain" in
            localhost|local|invalid|test|example|example.com|example.net|example.org|*.localhost|*.local|*.invalid|*.test|*.example|*.example.com|*.example.net|*.example.org|*.arpa|*.onion)
                rm -f "$tmp"; CFIP_HOSTS_ERROR=reserved_domain; return 1 ;;
        esac
        if cfip_is_ipv4 "$domain" || cfip_is_ipv6 "$domain"; then rm -f "$tmp"; CFIP_HOSTS_ERROR=ip_literal_not_domain; return 1; fi
        printf '%s\n' "$domain" >>"$tmp" || { rm -f "$tmp"; return 1; }
    done < <(jq -r '.[]' "$input")
    sort -u "$tmp" | jq -Rsc 'split("\n")|map(select(length>0))' >"$output" || { rm -f "$tmp"; CFIP_HOSTS_ERROR=invalid_domains; return 1; }
    rm -f "$tmp"
    [[ "$(jq 'length' "$output")" -le "$CFIP_HOSTS_MAX_DOMAINS" ]]
}

cfip_hosts_validate_selection() {
    local selected="$1" output="$2"
    jq -e 'type=="array" and length>0 and all(.[]; type=="object" and (.ip|type)=="string" and (.family=="ipv4" or .family=="ipv6"))' "$selected" >/dev/null 2>&1 || return 1
    : >"$output" || return 1
    local ip family
    declare -A seen_ips=()
    while IFS=$'\t' read -r family ip; do
        if [[ "$family" == ipv4 ]]; then cfip_is_ipv4 "$ip" || return 1
        else cfip_is_ipv6 "$ip" || return 1; fi
        [[ -z "${seen_ips[$ip]+x}" ]] || continue
        seen_ips[$ip]=1
        printf '%s\t%s\n' "$family" "$ip" >>"$output" || return 1
    done < <(jq -r '.[]|[.family,.ip]|@tsv' "$selected")
    [[ -s "$output" ]]
}

cfip_hosts_result_is_current() {
    local fp now at max_age
    [[ -f "$CFIP_HOSTS_RESULT_FILE" && ! -L "$CFIP_HOSTS_RESULT_FILE" ]] || return 1
    jq -e 'type=="object" and .schemaVersion==1 and (.runId|type)=="string" and (.ips|type)=="array" and (.ips|length)>0 and (.contextFingerprint|type)=="string" and (.createdAt|type)=="number"' "$CFIP_HOSTS_RESULT_FILE" >/dev/null 2>&1 || return 1
    fp="$(cfip_reuse_config_fingerprint)" || return 1
    [[ "$(jq -r '.contextFingerprint' "$CFIP_HOSTS_RESULT_FILE")" == "$fp" ]] || return 1
    at="$(jq -r '.createdAt' "$CFIP_HOSTS_RESULT_FILE")"; now="$(date +%s)"; max_age="${CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL:-86400}"
    [[ "$at" =~ ^[0-9]+$ && "$max_age" =~ ^[0-9]+$ ]] && ((at>0 && at<=now && now-at<=max_age))
}

cfip_hosts_check_structure() {
    local file="$1" begins ends
    begins="$(grep -Fxc "$CFIP_HOSTS_BEGIN" "$file" 2>/dev/null || true)"
    ends="$(grep -Fxc "$CFIP_HOSTS_END" "$file" 2>/dev/null || true)"
    [[ "$begins" =~ ^[0-9]+$ && "$ends" =~ ^[0-9]+$ ]] || return 1
    ((begins==ends && begins<=1)) || return 1
    if ((begins==1)); then
        awk -v b="$CFIP_HOSTS_BEGIN" -v e="$CFIP_HOSTS_END" '($0==b){if(s)exit 2;s=1;next}($0==e){if(!s)exit 2;s=0;seen=1;next}END{if(s||!seen)exit 2}' "$file" || return 1
    fi
}

cfip_hosts_block_fingerprint() {
    local file="$1"
    awk -v b="$CFIP_HOSTS_BEGIN" -v e="$CFIP_HOSTS_END" '$0==b{s=1} s{print} $0==e{s=0}' "$file" | sha256sum | awk '{print $1}'
}

cfip_hosts_discard_journal() {
    rm -f "$CFIP_HOSTS_PREIMAGE_FILE" "$CFIP_HOSTS_PREIMAGE_META_FILE" "$CFIP_HOSTS_PENDING_FILE"
}

# Clear the whole transaction, including the pending-refresh marker. Only call
# this after the DNS refresh (or the decision that none is needed) is done.
cfip_hosts_discard_preimage() {
    cfip_hosts_discard_journal
    rm -f "$CFIP_HOSTS_REFRESH_FILE"
}

cfip_hosts_rollback_write() {
    local current_hash expected mode owner old_owner temp meta
    [[ -f "$CFIP_HOSTS_PREIMAGE_FILE" && ! -L "$CFIP_HOSTS_PREIMAGE_FILE" && -f "$CFIP_HOSTS_PREIMAGE_META_FILE" && ! -L "$CFIP_HOSTS_PREIMAGE_META_FILE" ]] || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    expected="$(cat "$CFIP_HOSTS_PREIMAGE_META_FILE")"
    [[ "$expected" =~ ^(none|[0-9a-f]{64})\ ([0-7]{3,4})\ ([0-9]+:[0-9]+)$ ]] || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    old_owner="${BASH_REMATCH[1]}"; mode="${BASH_REMATCH[2]}"; owner="${BASH_REMATCH[3]}"
    current_hash="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    [[ -n "$CFIP_HOSTS_POST_FINGERPRINT" && "$current_hash" == "$CFIP_HOSTS_POST_FINGERPRINT" ]] || { CFIP_HOSTS_ERROR=rollback_conflict; return 1; }
    temp="$(mktemp "${CFIP_HOSTS_FILE}.cfi-rollback.XXXXXX")" || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    cat "$CFIP_HOSTS_PREIMAGE_FILE" >"$temp" && chmod "$mode" "$temp" && chown "$owner" "$temp" || { rm -f "$temp"; CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    [[ ! -L "$CFIP_HOSTS_FILE" && "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$current_hash" ]] || { rm -f "$temp"; CFIP_HOSTS_ERROR=rollback_conflict; return 1; }
    mv -f "$temp" "$CFIP_HOSTS_FILE" || { rm -f "$temp"; CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    cmp -s "$CFIP_HOSTS_PREIMAGE_FILE" "$CFIP_HOSTS_FILE" || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    if [[ "$old_owner" == none ]]; then rm -f "$CFIP_HOSTS_OWNERSHIP_FILE" || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    else
        temp="$(mktemp "${CFIP_HOSTS_OWNERSHIP_FILE}.tmp.XXXXXX")" || { CFIP_HOSTS_ERROR=rollback_failed; return 1; }
        printf '%s\n' "$old_owner" >"$temp" && chmod 600 "$temp" && mv -f "$temp" "$CFIP_HOSTS_OWNERSHIP_FILE" || { rm -f "$temp"; CFIP_HOSTS_ERROR=rollback_failed; return 1; }
    fi
    CFIP_HOSTS_FILE_ROLLED_BACK=true
    cfip_hosts_discard_preimage
}

cfip_hosts_external_conflicts() {
    local file="$1" domains_json="$2" output="$3"
    awk -v b="$CFIP_HOSTS_BEGIN" -v e="$CFIP_HOSTS_END" '
      $0==b{s=1;next} $0==e{s=0;next} s{next}
      {
        line=$0
        sub(/#.*/, "", line)
        $0=line
        if (NF < 2) next
        for(i=2;i<=NF;i++){name=tolower($i);sub(/\.$/,"",name);print name}
      }
    ' "$file" | sort -u >"$output.external" || return 1
    jq --rawfile ext "$output.external" '($ext|split("\n")) as $all | map(. as $d | select(($all|index($d))!=null))' "$domains_json" >"$output" || return 1
    rm -f "$output.external"
}

cfip_hosts_render_block() {
    local domains_json="$1" selected="$2" count="$3" output="$4" actual
    local -a addresses=()
    actual="$(jq 'length' "$selected")" || return 1
    if [[ "$count" == all ]]; then count="$actual"; fi
    [[ "$count" =~ ^[1-9][0-9]*$ ]] || return 1
    ((count>actual)) && count="$actual"
    while IFS= read -r ip; do addresses+=("$ip"); done < <(jq -r --argjson n "$count" '.[0:$n][].ip' "$selected")
    {
        printf '%s\n' "$CFIP_HOSTS_BEGIN"
        local ip domain
        for ip in "${addresses[@]}"; do
            jq -r '.[]' "$domains_json" | while IFS= read -r domain; do printf '%s %s\n' "$ip" "$domain"; done
        done
        printf '%s\n' "$CFIP_HOSTS_END"
    } >"$output"
}

cfip_hosts_read_metadata() {
    local file="$1" listing permissions owner group index char bit weight value mode special=0
    listing="$(LC_ALL=C ls -ldn "$file" 2>/dev/null)" || return 1
    permissions="$(printf '%s\n' "$listing" | awk '{print $1}')"
    owner="$(printf '%s\n' "$listing" | awk '{print $3}')"
    group="$(printf '%s\n' "$listing" | awk '{print $4}')"
    [[ "$permissions" =~ ^-[rwxStTs-]{9}$ && "$owner" =~ ^[0-9]+$ && "$group" =~ ^[0-9]+$ ]] || return 1
    value=0
    for index in 1 2 3 4 5 6 7 8 9; do
        char="${permissions:index:1}"
        bit=0
        case "$char" in
            r) bit=4 ;;
            w) bit=2 ;;
            x|s|t) bit=1 ;;
        esac
        case $(( (index-1)/3 )) in
            0) weight=64 ;;
            1) weight=8 ;;
            *) weight=1 ;;
        esac
        value=$((value+bit*weight))
        case "$index:$char" in
            3:s|3:S) special=$((special+4)) ;;
            6:s|6:S) special=$((special+2)) ;;
            9:t|9:T) special=$((special+1)) ;;
        esac
    done
    printf -v mode '%04o' "$((special*512+value))"
    CFIP_HOSTS_FILE_MODE="$mode"
    CFIP_HOSTS_FILE_OWNER="$owner:$group"
}

cfip_hosts_file_safe() {
    [[ "$CFIP_HOSTS_FILE" == /* && "$CFIP_HOSTS_FILE" != / && ! -L "$CFIP_HOSTS_FILE" && -f "$CFIP_HOSTS_FILE" ]] || return 1
    [[ "${CFIP_HOSTS_TESTING:-0}" == 1 || "$CFIP_HOSTS_FILE" == /etc/hosts ]] || return 1
    cfip_path_symlink_component "$CFIP_HOSTS_FILE" && return 1
    if [[ -r /proc/mounts ]] && awk -v path="$CFIP_HOSTS_FILE" '$2==path{found=1} END{exit !found}' /proc/mounts; then return 1; fi
    return 0
}

cfip_hosts_pending_write() {
    local pre="$1" post="$2" old_owner="$3" tmp
    mkdir -p "${CFIP_HOSTS_PENDING_FILE%/*}" || return 1
    tmp="$(mktemp "${CFIP_HOSTS_PENDING_FILE}.tmp.XXXXXX")" || return 1
    printf '%s %s %s\n' "$pre" "$post" "$old_owner" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$CFIP_HOSTS_PENDING_FILE" || { rm -f "$tmp"; return 1; }
}

# Record the hash of a committed replacement that still needs its DNS reload.
cfip_hosts_refresh_mark() {
    local hash="$1" tmp
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || { CFIP_HOSTS_ERROR=refresh_state_failed; return 1; }
    mkdir -p "${CFIP_HOSTS_REFRESH_FILE%/*}" || { CFIP_HOSTS_ERROR=refresh_state_failed; return 1; }
    tmp="$(mktemp "${CFIP_HOSTS_REFRESH_FILE}.tmp.XXXXXX")" || { CFIP_HOSTS_ERROR=refresh_state_failed; return 1; }
    printf '%s\n' "$hash" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$CFIP_HOSTS_REFRESH_FILE" || { rm -f "$tmp"; CFIP_HOSTS_ERROR=refresh_state_failed; return 1; }
}

# A pending refresh is only meaningful while the live file still has the hash
# that was committed. Anything else (missing, malformed, stale) is discarded so
# a normal sync never sends an extra HUP.
cfip_hosts_refresh_pending() {
    local hash current
    [[ -e "$CFIP_HOSTS_REFRESH_FILE" || -L "$CFIP_HOSTS_REFRESH_FILE" ]] || return 1
    if [[ ! -f "$CFIP_HOSTS_REFRESH_FILE" || -L "$CFIP_HOSTS_REFRESH_FILE" || ! -f "$CFIP_HOSTS_FILE" || -L "$CFIP_HOSTS_FILE" ]]; then
        rm -f "$CFIP_HOSTS_REFRESH_FILE"; return 1
    fi
    hash="$(cat "$CFIP_HOSTS_REFRESH_FILE" 2>/dev/null || true)"
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || { rm -f "$CFIP_HOSTS_REFRESH_FILE"; return 1; }
    current="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" || { rm -f "$CFIP_HOSTS_REFRESH_FILE"; return 1; }
    [[ "$current" == "$hash" ]] || { rm -f "$CFIP_HOSTS_REFRESH_FILE"; return 1; }
    return 0
}

# Finish the ownership half of a Hosts replacement that was interrupted, or
# discard a journal whose replacement never landed. Anything else is external
# interference and must not be overwritten.
cfip_hosts_recover_pending() {
    local pre post old_owner current block_fp existing
    [[ -e "$CFIP_HOSTS_PENDING_FILE" || -L "$CFIP_HOSTS_PENDING_FILE" ]] || return 0
    [[ -f "$CFIP_HOSTS_PENDING_FILE" && ! -L "$CFIP_HOSTS_PENDING_FILE" ]] || { CFIP_HOSTS_ERROR=transaction_recovery_failed; return 1; }
    read -r pre post old_owner <"$CFIP_HOSTS_PENDING_FILE" || { CFIP_HOSTS_ERROR=transaction_recovery_failed; return 1; }
    [[ "$pre" =~ ^[0-9a-f]{64}$ && "$post" =~ ^[0-9a-f]{64}$ && "$old_owner" =~ ^(none|[0-9a-f]{64})$ ]] || { CFIP_HOSTS_ERROR=transaction_recovery_failed; return 1; }
    current="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" || { CFIP_HOSTS_ERROR=transaction_recovery_failed; return 1; }
    if [[ "$current" == "$pre" ]]; then
        cfip_hosts_discard_preimage
        return 0
    fi
    [[ "$current" == "$post" ]] || { CFIP_HOSTS_ERROR=transaction_conflict; return 1; }
    cfip_hosts_check_structure "$CFIP_HOSTS_FILE" || { CFIP_HOSTS_ERROR=transaction_recovery_failed; return 1; }
    if grep -Fqx "$CFIP_HOSTS_BEGIN" "$CFIP_HOSTS_FILE"; then
        block_fp="$(cfip_hosts_block_fingerprint "$CFIP_HOSTS_FILE")"
        existing=""
        [[ -f "$CFIP_HOSTS_OWNERSHIP_FILE" && ! -L "$CFIP_HOSTS_OWNERSHIP_FILE" ]] && existing="$(cat "$CFIP_HOSTS_OWNERSHIP_FILE" 2>/dev/null || true)"
        if [[ "$existing" != "$block_fp" ]]; then
            local tmp
            tmp="$(mktemp "${CFIP_HOSTS_OWNERSHIP_FILE}.tmp.XXXXXX")" || { CFIP_HOSTS_ERROR=ownership_state_failed; return 1; }
            printf '%s\n' "$block_fp" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$CFIP_HOSTS_OWNERSHIP_FILE" || { rm -f "$tmp"; CFIP_HOSTS_ERROR=ownership_state_failed; return 1; }
        fi
    else
        rm -f "$CFIP_HOSTS_OWNERSHIP_FILE" || { CFIP_HOSTS_ERROR=ownership_state_failed; return 1; }
    fi
    # The replacement landed but its DNS reload may not have run. Keep a marker
    # so the next normal entry refreshes exactly once; the journal itself is done.
    cfip_hosts_refresh_mark "$post" || { CFIP_HOSTS_ERROR=refresh_state_failed; return 1; }
    cfip_hosts_refresh_pending || { CFIP_HOSTS_ERROR=refresh_state_failed; return 1; }
    CFIP_HOSTS_REFRESH_PENDING=true
    cfip_hosts_discard_journal
}

cfip_hosts_block_mappings() {
    local file="${CFIP_HOSTS_FILE:-}"
    [[ -n "$file" && -f "$file" && ! -L "$file" ]] || { printf '[]\n'; return 0; }
    awk -v b="$CFIP_HOSTS_BEGIN" -v e="$CFIP_HOSTS_END" '
      $0==b{s=1;next} $0==e{s=0;next}
      s && $0 !~ /^[[:space:]]*$/ && $0 !~ /^[[:space:]]*#/ {for(i=2;i<=NF;i++){name=tolower($i);sub(/\.$/,"",name);print $1 "\t" name}}
    ' "$file" | jq -R 'split("\t")|select(length==2)|{ip:.[0],domain:.[1]}' | jq -s '.' 2>/dev/null || printf '[]\n'
}

# With no usable current result, still honour removals: keep only domains that
# already have an old mapping, and drop deleted domains. New domains wait.
cfip_hosts_prune_stale_domains() {
    local domains="$1" tempdir keep selected ips
    [[ -f "$CFIP_HOSTS_FILE" && ! -L "$CFIP_HOSTS_FILE" ]] || return 0
    grep -Fqx "$CFIP_HOSTS_BEGIN" "$CFIP_HOSTS_FILE" || return 0
    cfip_hosts_check_structure "$CFIP_HOSTS_FILE" || { CFIP_HOSTS_ERROR=managed_block_malformed; return 1; }
    tempdir="$(mktemp -d "${CFIP_RUNTIME_DIR:-/tmp/cf_ip}/hosts-prune.XXXXXX")" || { CFIP_HOSTS_ERROR=temp_unavailable; return 1; }
    cfip_hosts_block_mappings >"$tempdir/mappings.json"
    jq '[.[].domain]|unique' "$tempdir/mappings.json" >"$tempdir/old-domains.json" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    keep="$tempdir/keep.json"
    jq --slurpfile old "$tempdir/old-domains.json" 'map(. as $d | select(($old[0]|index($d))!=null))' "$domains" >"$keep" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    ips="$tempdir/ips.tsv"
    : >"$ips"
    while IFS= read -r ip; do
        if cfip_is_ipv4 "$ip"; then printf 'ipv4\t%s\n' "$ip" >>"$ips"
        elif cfip_is_ipv6 "$ip"; then printf 'ipv6\t%s\n' "$ip" >>"$ips"; fi
    done < <(jq -r '.[].ip' "$tempdir/mappings.json" | sort -u)
    selected="$tempdir/selected.json"
    jq -R 'split("\t")|{family:.[0],ip:.[1]}' "$ips" | jq -s '.' >"$selected" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    cfip_hosts_update_file "$keep" "$selected" all || { rm -rf "$tempdir"; return 1; }
    rm -rf "$tempdir"
}

cfip_hosts_update_file() {
    local domains_json="$1" selected="$2" count="$3" tempdir current next conflicts selection
    CFIP_HOSTS_FILE_CHANGED=false
    CFIP_HOSTS_REFRESH_PENDING=false
    cfip_hosts_file_safe || { CFIP_HOSTS_ERROR=hosts_file_unsafe; return 1; }
    jq -e 'type=="array" and all(.[]; type=="string")' "$domains_json" >/dev/null 2>&1 || { CFIP_HOSTS_ERROR=invalid_domains; return 1; }
    jq -e 'type=="array"' "$selected" >/dev/null 2>&1 || { CFIP_HOSTS_ERROR=result_invalid; return 1; }
    cfip_hosts_recover_pending || return 1
    # A commit from a previous run may still owe a DNS reload.
    if cfip_hosts_refresh_pending; then CFIP_HOSTS_REFRESH_PENDING=true; fi
    tempdir="$(mktemp -d "${CFIP_RUNTIME_DIR:-/tmp/cf_ip}/hosts.XXXXXX")" || { CFIP_HOSTS_ERROR=temp_unavailable; return 1; }
    current="$tempdir/current"; next="$tempdir/next"; conflicts="$tempdir/conflicts"
    selection="$tempdir/selected.json"
    # Snapshot first: structure, ownership and metadata must all describe the
    # same bytes that were actually rendered and replaced.
    cp -p "$CFIP_HOSTS_FILE" "$current" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_read_failed; return 1; }
    cfip_hosts_check_structure "$current" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=managed_block_malformed; return 1; }
    local has_block=false prior_fingerprint current_fingerprint
    grep -Fqx "$CFIP_HOSTS_BEGIN" "$current" && has_block=true
    if [[ "$has_block" == true ]]; then
        [[ -f "$CFIP_HOSTS_OWNERSHIP_FILE" && ! -L "$CFIP_HOSTS_OWNERSHIP_FILE" ]] || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=managed_block_unowned; return 1; }
        prior_fingerprint="$(cat "$CFIP_HOSTS_OWNERSHIP_FILE" 2>/dev/null || true)"
        current_fingerprint="$(cfip_hosts_block_fingerprint "$current")"
        [[ "$prior_fingerprint" =~ ^[0-9a-f]{64}$ && "$prior_fingerprint" == "$current_fingerprint" ]] || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=managed_block_edited; return 1; }
    elif [[ -e "$CFIP_HOSTS_OWNERSHIP_FILE" || -L "$CFIP_HOSTS_OWNERSHIP_FILE" ]]; then
        rm -rf "$tempdir"; CFIP_HOSTS_ERROR=managed_block_missing; return 1
    fi
    if [[ "$(jq 'length' "$selected")" == 0 ]]; then
        printf '[]\n' >"$selection"
    else
        local selected_tsv="$tempdir/selected.tsv"
        cfip_hosts_validate_selection "$selected" "$selected_tsv" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=result_invalid; return 1; }
        jq -R 'split("\t")|{family:.[0],ip:.[1]}' "$selected_tsv" | jq -s '.' >"$selection" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=result_invalid; return 1; }
    fi
    cfip_hosts_external_conflicts "$current" "$domains_json" "$conflicts" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=conflict_scan_failed; return 1; }
    CFIP_HOSTS_CONFLICTS="$(cat "$conflicts")"
    local allowed="$tempdir/allowed"
    jq --slurpfile conflicts "$conflicts" 'map(. as $d | select(($conflicts[0]|index($d))==null))' "$domains_json" >"$allowed" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    cfip_hosts_render_block "$allowed" "$selection" "$count" "$tempdir/block" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    awk -v b="$CFIP_HOSTS_BEGIN" -v e="$CFIP_HOSTS_END" -v block="$tempdir/block" '
      $0==b {while ((getline line < block)>0) print line; close(block); s=1; next}
      $0==e {s=0; next}
      !s {print}
    ' "$current" >"$next" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    if [[ ! -s "$allowed" || "$(jq 'length' "$allowed")" == 0 ]]; then
        awk -v b="$CFIP_HOSTS_BEGIN" -v e="$CFIP_HOSTS_END" '$0==b{s=1;next}$0==e{s=0;next}!s{print}' "$current" >"$next" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    elif ! grep -Fqx "$CFIP_HOSTS_BEGIN" "$current"; then
        [[ ! -s "$next" || "$(tail -c1 "$next" | wc -l | tr -d ' ')" == 1 ]] || printf '\n' >>"$next"
        cat "$tempdir/block" >>"$next" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=render_failed; return 1; }
    fi
    if cmp -s "$current" "$next"; then
        rm -rf "$tempdir"
        return 0
    fi
    local mode owner before after old_owner rollback_tmp meta_tmp staged_hash replacement
    cfip_hosts_read_metadata "$current" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_metadata_unavailable; return 1; }
    mode="$CFIP_HOSTS_FILE_MODE"; owner="$CFIP_HOSTS_FILE_OWNER"
    mkdir -p "${CFIP_HOSTS_PREIMAGE_FILE%/*}" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=backup_unavailable; return 1; }
    old_owner=none; [[ -f "$CFIP_HOSTS_OWNERSHIP_FILE" && ! -L "$CFIP_HOSTS_OWNERSHIP_FILE" ]] && old_owner="$(cat "$CFIP_HOSTS_OWNERSHIP_FILE")"
    rollback_tmp="$(mktemp "${CFIP_HOSTS_PREIMAGE_FILE}.tmp.XXXXXX")" && cat "$current" >"$rollback_tmp" && chmod 600 "$rollback_tmp" && cfip_hosts_own_preimage "$rollback_tmp" && mv -f "$rollback_tmp" "$CFIP_HOSTS_PREIMAGE_FILE" || { rm -f "${rollback_tmp:-}"; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=backup_unavailable; return 1; }
    meta_tmp="$(mktemp "${CFIP_HOSTS_PREIMAGE_META_FILE}.tmp.XXXXXX")" && printf '%s %s %s\n' "$old_owner" "$mode" "$owner" >"$meta_tmp" && chmod 600 "$meta_tmp" && mv -f "$meta_tmp" "$CFIP_HOSTS_PREIMAGE_META_FILE" || { rm -f "${meta_tmp:-}"; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=backup_unavailable; return 1; }
    # Compare against the snapshot that was actually rendered. Re-reading the
    # live file here would adopt a concurrent external edit as the baseline.
    before="$(sha256sum "$current" | awk '{print $1}')" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_fingerprint_failed; return 1; }
    [[ -f "$CFIP_HOSTS_FILE" && ! -L "$CFIP_HOSTS_FILE" ]] && [[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$before" ]] || { cfip_hosts_discard_journal; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_changed_concurrently; return 1; }
    chmod "$mode" "$next" && chown "$owner" "$next" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_metadata_failed; return 1; }
    staged_hash="$(sha256sum "$next" | awk '{print $1}')" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_fingerprint_failed; return 1; }
    replacement="$(mktemp "${CFIP_HOSTS_FILE}.cfi.XXXXXX")" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_stage_failed; return 1; }
    (umask 077; cat "$next" >"$replacement") && chmod "$mode" "$replacement" && chown "$owner" "$replacement" || { rm -f "$replacement"; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_stage_failed; return 1; }
    # The staged file must still be exactly the staged_hash we will publish.
    [[ "$(sha256sum "$replacement" | awk '{print $1}')" == "$staged_hash" ]] || { rm -f "$replacement"; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_stage_failed; return 1; }
    cfip_hosts_pending_write "$before" "$staged_hash" "$old_owner" || { rm -f "$replacement"; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=backup_unavailable; return 1; }
    [[ -f "$CFIP_HOSTS_FILE" && ! -L "$CFIP_HOSTS_FILE" ]] && [[ "$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')" == "$before" ]] || { rm -f "$replacement"; cfip_hosts_discard_journal; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_changed_concurrently; return 1; }
    mv -f "$replacement" "$CFIP_HOSTS_FILE" || { rm -f "$replacement"; cfip_hosts_discard_journal; rm -rf "$tempdir"; CFIP_HOSTS_ERROR=hosts_replace_failed; return 1; }
    after="$(sha256sum "$CFIP_HOSTS_FILE" | awk '{print $1}')"
    # Only the content we staged may authorise a rollback.
    CFIP_HOSTS_POST_FINGERPRINT="$staged_hash"
    if [[ "$after" != "$staged_hash" ]] || ! cmp -s "$next" "$CFIP_HOSTS_FILE"; then
        if cfip_hosts_rollback_write; then CFIP_HOSTS_ERROR=hosts_readback_failed; fi
        rm -rf "$tempdir"
        return 1
    fi
    if grep -Fqx "$CFIP_HOSTS_BEGIN" "$CFIP_HOSTS_FILE"; then
        local block_fingerprint ownership_tmp
        block_fingerprint="$(cfip_hosts_block_fingerprint "$next")"
        ownership_tmp="$(mktemp "${CFIP_HOSTS_OWNERSHIP_FILE}.tmp.XXXXXX")" || { rm -rf "$tempdir"; CFIP_HOSTS_ERROR=ownership_state_failed; return 1; }
        printf '%s\n' "$block_fingerprint" >"$ownership_tmp" && chmod 600 "$ownership_tmp" && mv -f "$ownership_tmp" "$CFIP_HOSTS_OWNERSHIP_FILE" || { rm -f "$ownership_tmp"; CFIP_HOSTS_ERROR=ownership_state_failed; cfip_hosts_rollback_write || true; rm -rf "$tempdir"; return 1; }
    else
        rm -f "$CFIP_HOSTS_OWNERSHIP_FILE" || { CFIP_HOSTS_ERROR=ownership_state_failed; cfip_hosts_rollback_write || true; rm -rf "$tempdir"; return 1; }
    fi
    # Commit landed: remember that its DNS reload is still owed, then retire the
    # journal. The preimage is kept until the reload (or rollback) is handled.
    cfip_hosts_refresh_mark "$staged_hash" || { rm -rf "$tempdir"; return 1; }
    CFIP_HOSTS_REFRESH_PENDING=true
    rm -f "$CFIP_HOSTS_PENDING_FILE"
    rm -rf "$tempdir"
    CFIP_HOSTS_FILE_CHANGED=true
}

cfip_hosts_dns_reload() {
    local pids pid daemon_pid="" count=0 argv0 prog cmdline conf
    CFIP_HOSTS_DNS_RELOAD=skipped
    pids="$(pidof dnsmasq 2>/dev/null || true)"
    [[ -n "$pids" ]] || { CFIP_HOSTS_DNS_STATE=unverified; return 0; }
    # OpenWrt 25.12 starts dnsmasq inside a ujail sandbox, so pidof also matches the
    # wrapper (/sbin/ujail -n dnsmasq ... -- /usr/sbin/dnsmasq ...). Identify the
    # daemon by its own argv[0] and ignore the wrapper: counting the sandbox as a
    # second instance skipped the reload and pinned the state to unverified.
    for pid in $pids; do
        [[ -r "/proc/$pid/cmdline" ]] || continue
        argv0="$(tr '\0' '\n' <"/proc/$pid/cmdline" 2>/dev/null | head -n 1)"
        prog="${argv0%% *}"
        [[ "${prog##*/}" == dnsmasq ]] || continue
        count=$((count+1))
        daemon_pid="$pid"
    done
    if ((count!=1)) || [[ -z "$daemon_pid" ]]; then CFIP_HOSTS_DNS_STATE=unverified; return 0; fi
    pid="$daemon_pid"
    cmdline="$(tr '\0' ' ' <"/proc/$pid/cmdline")"
    [[ "$cmdline" == *dnsmasq* && "$cmdline" != *--no-hosts* && "$cmdline" != *' -h '* ]] || { CFIP_HOSTS_DNS_STATE=unverified; return 0; }
    conf="$(printf '%s\n' "$cmdline" | sed -n 's/.*--conf-file=\([^ ]*\).*/\1/p')"
    if [[ -z "$conf" ]]; then
        # procd passes the configuration with the short -C form.
        conf="$(printf '%s\n' "$cmdline" | sed -n 's/.* -C \([^ ]*\).*/\1/p')"
    fi
    if [[ -n "$conf" ]]; then
        [[ -r "$conf" ]] || { CFIP_HOSTS_DNS_STATE=unverified; return 0; }
        grep -Eq '^[[:space:]]*(no-hosts|no-hosts=)[[:space:]]*$' "$conf" && { CFIP_HOSTS_DNS_STATE=unverified; return 0; }
    fi
    kill -HUP "$pid" 2>/dev/null || {
        if cfip_hosts_rollback_write; then CFIP_HOSTS_DNS_STATE=refresh_failed; CFIP_HOSTS_ERROR=dns_refresh_failed
        else CFIP_HOSTS_DNS_STATE=rollback_failed; CFIP_HOSTS_ERROR="${CFIP_HOSTS_ERROR:-rollback_failed}"; fi
        return 1
    }
    CFIP_HOSTS_DNS_RELOAD=ok
}

# Print only answer-section addresses. The first Address line belongs to the
# Server section and must never be treated as a DNS answer.
cfip_hosts_parse_nslookup_addresses() {
    awk '
      /^Server:/ {server=1; next}
      /^Address([[:space:]]+[0-9]+)?:/ {
        if (server) {server=0; next}
        line=$0
        sub(/^Address([[:space:]]+[0-9]+)?:[[:space:]]*/, "", line)
        sub(/[[:space:]].*$/, "", line)
        sub(/#.*$/, "", line)
        if (line != "") print line
      }
    '
}

cfip_hosts_nslookup_unavailable() {
    [[ -z "$1" ]] && return 0
    case "$1" in
        *"timed out"*|*"no servers could be reached"*|*"connection refused"*|*"read error"*|*"unrecognized option"*|*"invalid option"*) return 0 ;;
    esac
    return 1
}

# A genuine negative answer (NXDOMAIN / NODATA) is evidence, not a failed query.
cfip_hosts_nslookup_negative() {
    printf '%s\n' "$1" | grep -Eqi 'NXDOMAIN|NODATA|no answer|can.t find'
}

# Query with the timeout/retry options first; retry without them when the local
# nslookup (e.g. an old BusyBox build) rejects those options.
cfip_hosts_nslookup_query() {
    local domain="$1" family="$2" server="$3" timeout="$4" response rc
    response="$(nslookup -timeout="$timeout" -retry=1 -type="$family" "$domain" "$server" 2>&1)"; rc=$?
    if printf '%s\n' "$response" | grep -Eqi 'unrecognized option|invalid option'; then
        response="$(nslookup -type="$family" "$domain" "$server" 2>&1)"; rc=$?
    fi
    CFIP_HOSTS_NSLOOKUP_RESPONSE="$response"
    return "$rc"
}

cfip_hosts_dns_verify() {
    local domains="${1:-/dev/null}" conflicts="${2:-[]}" server domain family response rc actual_v4 actual_v6
    local checked=0 total=0 mismatch=false query_failed=false unverified=false failed_a failed_aaaa expected_v4 expected_v6 max_check timeout
    local -a expected_ips=() domain_v4=() domain_v6=()
    CFIP_HOSTS_DNS_CHECKED=0; CFIP_HOSTS_DNS_TOTAL=0; CFIP_HOSTS_DNS_CHECKED_AT=""
    server="$(awk '$1=="nameserver"{print $2;exit}' /etc/resolv.conf 2>/dev/null || true)"
    [[ "$server" == 127.* || "$server" == ::1 ]] || { CFIP_HOSTS_DNS_STATE=unverified; return 0; }
    command -v nslookup >/dev/null 2>&1 || { CFIP_HOSTS_DNS_STATE=unverified; return 0; }
    while IFS= read -r ip; do [[ -n "$ip" ]] && expected_ips+=("$ip"); done < <(jq -r '.[]' <<<"${CFIP_HOSTS_APPLIED_IPS:-[]}")
    ((${#expected_ips[@]})) || { CFIP_HOSTS_DNS_STATE=unverified; return 0; }
    expected_v4="$(printf '%s\n' "${expected_ips[@]}" | while IFS= read -r ip; do cfip_is_ipv4 "$ip" && printf '%s\n' "$ip"; done | sort -u)"
    expected_v6="$(printf '%s\n' "${expected_ips[@]}" | while IFS= read -r ip; do cfip_is_ipv6 "$ip" && cfip_expand_ipv6_hex "$ip"; done | sort -u)"
    [[ -n "$expected_v4" || -n "$expected_v6" ]] || { CFIP_HOSTS_DNS_STATE=unverified; return 0; }
    max_check="${CFIP_HOSTS_DNS_MAX_CHECK:-8}"; [[ "$max_check" =~ ^[1-9][0-9]*$ ]] || max_check=8
    timeout="${CFIP_HOSTS_DNS_TIMEOUT:-2}"; [[ "$timeout" =~ ^[1-9][0-9]*$ ]] || timeout=2
    while IFS= read -r domain; do
        [[ -n "$domain" ]] || continue
        jq -e --arg domain "$domain" 'index($domain)!=null' <<<"$conflicts" >/dev/null 2>&1 && continue
        total=$((total+1))
        ((checked < max_check)) || continue
        checked=$((checked+1)); domain_v4=(); domain_v6=(); failed_a=false; failed_aaaa=false
        for family in A AAAA; do
            case "$family" in
                A) [[ -n "$expected_v4" ]] || continue ;;
                AAAA) [[ -n "$expected_v6" ]] || continue ;;
            esac
            rc=0
            cfip_hosts_nslookup_query "$domain" "$family" "$server" "$timeout" || rc=$?
            response="$CFIP_HOSTS_NSLOOKUP_RESPONSE"
            if cfip_hosts_nslookup_unavailable "$response"; then
                query_failed=true
                case "$family" in A) failed_a=true ;; *) failed_aaaa=true ;; esac
                continue
            fi
            # A non-zero exit without a negative answer is a failed query, not a
            # real mismatch; keep it out of the comparison for this family.
            if [[ "$rc" != 0 ]] && ! cfip_hosts_nslookup_negative "$response"; then
                query_failed=true
                case "$family" in A) failed_a=true ;; *) failed_aaaa=true ;; esac
                continue
            fi
            if ! cfip_hosts_nslookup_negative "$response" \
                && ! printf '%s\n' "$response" | grep -Eq '^Name:' \
                && [[ -z "$(cfip_hosts_parse_nslookup_addresses <<<"$response")" ]]; then
                unverified=true
                case "$family" in A) failed_a=true ;; *) failed_aaaa=true ;; esac
                continue
            fi
            while IFS= read -r ip; do
                [[ -n "$ip" ]] || continue
                if [[ "$family" == A ]]; then
                    cfip_is_ipv4 "$ip" && domain_v4+=("$ip")
                else
                    cfip_is_ipv6 "$ip" && domain_v6+=("$ip")
                fi
            done < <(cfip_hosts_parse_nslookup_addresses <<<"$response")
        done
        if [[ -n "$expected_v4" && "$failed_a" == false ]]; then
            actual_v4="$(printf '%s\n' "${domain_v4[@]}" | sort -u)"
            [[ "$actual_v4" == "$expected_v4" ]] || mismatch=true
        fi
        if [[ -n "$expected_v6" && "$failed_aaaa" == false ]]; then
            actual_v6="$(printf '%s\n' "${domain_v6[@]}" | while IFS= read -r ip; do [[ -n "$ip" ]] && cfip_expand_ipv6_hex "$ip"; done | sort -u)"
            [[ "$actual_v6" == "$expected_v6" ]] || mismatch=true
        fi
    done < <(jq -r '.[]' "$domains")
    CFIP_HOSTS_DNS_CHECKED="$checked"
    CFIP_HOSTS_DNS_TOTAL="$total"
    if ((checked==0)); then CFIP_HOSTS_DNS_STATE=unverified; return 0; fi
    CFIP_HOSTS_DNS_CHECKED_AT="$(date +%s)"
    if [[ "$mismatch" == true ]]; then CFIP_HOSTS_DNS_STATE=mismatch
    elif [[ "$query_failed" == true || "$unverified" == true ]]; then CFIP_HOSTS_DNS_STATE=unverified
    else CFIP_HOSTS_DNS_STATE=verified; fi
}

cfip_hosts_dns_refresh() {
    local domains="${1:-/dev/null}" conflicts="${2:-[]}"
    cfip_hosts_dns_reload || return 1
    [[ "$CFIP_HOSTS_DNS_RELOAD" == ok ]] || return 0
    cfip_hosts_dns_verify "$domains" "$conflicts"
}

cfip_hosts_render_status() {
    local state="$1" error="${2:-}" conflicts="${3:-[]}" domains="$4" mapped_domains='[]' mappings='[]'
    local ips="${CFIP_HOSTS_APPLIED_IPS:-[]}" checked_at="${CFIP_HOSTS_DNS_CHECKED_AT:-}"
    if [[ "$state" == synced || "$state" == conflict || "$state" == dns_mismatch || "$state" == verified ]]; then
        mapped_domains="$(jq -cn --argjson domains "$(cat "$domains")" --argjson conflicts "$conflicts" '[ $domains[] as $d | select(($conflicts|index($d))==null) | $d ]')" || mapped_domains='[]'
        mappings="$(jq -cn --argjson domains "$mapped_domains" --argjson ips "$ips" '[ $ips[] as $ip | $domains[] | {ip:$ip,domain:.} ]')" || mappings='[]'
    fi
    [[ -n "$error" || "${CFIP_HOSTS_DNS_STATE:-}" != refresh_failed ]] || error=dns_refresh_failed
    jq -cn --arg state "$state" --arg error "$error" --argjson conflicts "$conflicts" --argjson domains "$(cat "$domains")" \
      --arg updated "$(date +%s)" --argjson changed "${CFIP_HOSTS_FILE_CHANGED:-false}" --arg dns "${CFIP_HOSTS_DNS_STATE:-unverified}" \
      --argjson ips "$ips" --argjson mappedDomains "$mapped_domains" --argjson mappings "$mappings" \
      --arg requestedIpCount "${CFIP_HOSTS_IP_COUNT:-1}" \
      --argjson checked "${CFIP_HOSTS_DNS_CHECKED:-0}" --argjson total "${CFIP_HOSTS_DNS_TOTAL:-0}" --arg checkedAt "$checked_at" \
      --argjson rolledBack "${CFIP_HOSTS_FILE_ROLLED_BACK:-false}" \
      '{success:($state!="failed"),state:$state,error:(if $error=="" then null else $error end),conflicts:$conflicts,domains:$domains,mappedDomains:$mappedDomains,ips:$ips,mappings:$mappings,actualIpCount:($ips|length),requestedIpCount:(if $requestedIpCount=="all" then "all" else ($requestedIpCount|tonumber? // 1) end),fileChanged:$changed,rolledBack:$rolledBack,dnsState:$dns,dnsCheckedDomains:$checked,dnsTotalDomains:$total,dnsCheckedAt:(if $checkedAt=="" then null else ($checkedAt|tonumber? // null) end),updatedAt:($updated|tonumber)}' | cfip_hosts_atomic_json "$CFIP_HOSTS_STATUS_FILE"
}

cfip_hosts_waiting_status() {
    local reason="$1" domains="$2" previous='{}' mappings='[]' ips='[]' mapped='[]'
    if [[ -s "$CFIP_HOSTS_STATUS_FILE" ]] && jq -e 'type=="object"' "$CFIP_HOSTS_STATUS_FILE" >/dev/null 2>&1; then
        previous="$(cat "$CFIP_HOSTS_STATUS_FILE")"
    fi
    # Derive the visible mappings from the actual managed block, not from an
    # older status snapshot that may still list a deleted domain.
    mappings="$(cfip_hosts_block_mappings)"
    ips="$(jq -c '[.[].ip]|unique' <<<"$mappings" 2>/dev/null || printf '[]')"
    mapped="$(jq -c '[.[].domain]|unique' <<<"$mappings" 2>/dev/null || printf '[]')"
    jq -cn --argjson old "$previous" --argjson domains "$(cat "$domains")" --arg reason "$reason" \
      --argjson mappings "$mappings" --argjson ips "$ips" --argjson mapped "$mapped" \
      '$old + {success:true,state:"waiting",error:(if $reason=="" then null else $reason end),domains:$domains,mappingStale:(($mappings|length)>0),canSync:false,mappings:$mappings,ips:$ips,mappedDomains:$mapped,actualIpCount:($ips|length),dnsState:"unverified",dnsCheckedDomains:0,dnsTotalDomains:0,dnsCheckedAt:null,fileChanged:false}' \
      | cfip_hosts_atomic_json "$CFIP_HOSTS_STATUS_FILE"
}

cfip_hosts_apply_config() {
    local domains_json="$1" count="$2" enabled="$3" selected="$4" tmp_domains="$5" tmp_selected="$6" conflicts state previous_dns_state=unverified dns_rc=0
    CFIP_HOSTS_DNS_CHECKED=0; CFIP_HOSTS_DNS_TOTAL=0; CFIP_HOSTS_DNS_CHECKED_AT=""
    if [[ -s "$CFIP_HOSTS_STATUS_FILE" ]] && jq -e 'type=="object"' "$CFIP_HOSTS_STATUS_FILE" >/dev/null 2>&1; then
        previous_dns_state="$(jq -r '.dnsState // "unverified"' "$CFIP_HOSTS_STATUS_FILE" 2>/dev/null || printf unverified)"
        CFIP_HOSTS_DNS_CHECKED="$(jq -r '.dnsCheckedDomains // 0' "$CFIP_HOSTS_STATUS_FILE" 2>/dev/null || printf 0)"
        CFIP_HOSTS_DNS_TOTAL="$(jq -r '.dnsTotalDomains // 0' "$CFIP_HOSTS_STATUS_FILE" 2>/dev/null || printf 0)"
        CFIP_HOSTS_DNS_CHECKED_AT="$(jq -r '.dnsCheckedAt // ""' "$CFIP_HOSTS_STATUS_FILE" 2>/dev/null || true)"
    fi
    CFIP_HOSTS_ERROR=; CFIP_HOSTS_FILE_CHANGED=false; CFIP_HOSTS_FILE_ROLLED_BACK=false; CFIP_HOSTS_REFRESH_PENDING=false; CFIP_HOSTS_DNS_STATE=unverified; CFIP_HOSTS_APPLIED_IPS='[]'
    [[ "$enabled" == true ]] || {
        local has_managed_marker=false
        printf '[]\n' >"$tmp_domains"; printf '[]\n' >"$tmp_selected"
        # A fresh install with Hosts disabled has nothing to clean. Avoid even
        # attempting a system-file transaction in that default-off state.
        if [[ -f "$CFIP_HOSTS_FILE" && ! -L "$CFIP_HOSTS_FILE" && ( "${CFIP_HOSTS_TESTING:-0}" == 1 || "$CFIP_HOSTS_FILE" == /etc/hosts ) ]] && grep -Fqx "$CFIP_HOSTS_BEGIN" "$CFIP_HOSTS_FILE"; then
            has_managed_marker=true
        fi
        if [[ -e "$CFIP_HOSTS_OWNERSHIP_FILE" || -L "$CFIP_HOSTS_OWNERSHIP_FILE" || -e "$CFIP_HOSTS_PENDING_FILE" || -e "$CFIP_HOSTS_REFRESH_FILE" || -L "$CFIP_HOSTS_REFRESH_FILE" || "$has_managed_marker" == true ]]; then
            cfip_hosts_update_file "$tmp_domains" "$tmp_selected" 1 || { cfip_hosts_error failed "$CFIP_HOSTS_ERROR"; return 1; }
        fi
        if [[ "$CFIP_HOSTS_FILE_CHANGED" == true || "$CFIP_HOSTS_REFRESH_PENDING" == true ]]; then cfip_hosts_dns_reload || dns_rc=$?; fi
        if ((dns_rc!=0)); then
            [[ "$CFIP_HOSTS_FILE_ROLLED_BACK" == true ]] && CFIP_HOSTS_FILE_CHANGED=false
            cfip_hosts_render_status failed "$CFIP_HOSTS_ERROR" '[]' "$tmp_domains"
            return 1
        fi
        cfip_hosts_discard_preimage
        CFIP_HOSTS_DNS_CHECKED=0; CFIP_HOSTS_DNS_TOTAL=0; CFIP_HOSTS_DNS_CHECKED_AT=""
        cfip_hosts_render_status disabled '' '[]' "$tmp_domains"
        return 0
    }
    cfip_hosts_normalize_domains "$domains_json" "$tmp_domains" || { cfip_hosts_error failed "$CFIP_HOSTS_ERROR"; return 1; }
    if [[ "$(jq 'length' "$tmp_domains")" == 0 ]]; then
        printf '[]\n' >"$tmp_selected"
        cfip_hosts_update_file "$tmp_domains" "$tmp_selected" 1 || { cfip_hosts_error failed "$CFIP_HOSTS_ERROR"; return 1; }
        if [[ "$CFIP_HOSTS_FILE_CHANGED" == true || "$CFIP_HOSTS_REFRESH_PENDING" == true ]]; then cfip_hosts_dns_reload || dns_rc=$?; fi
        if ((dns_rc!=0)); then
            [[ "$CFIP_HOSTS_FILE_ROLLED_BACK" == true ]] && CFIP_HOSTS_FILE_CHANGED=false
            cfip_hosts_render_status failed "$CFIP_HOSTS_ERROR" '[]' "$tmp_domains"
            return 1
        fi
        cfip_hosts_discard_preimage
        CFIP_HOSTS_DNS_CHECKED=0; CFIP_HOSTS_DNS_TOTAL=0; CFIP_HOSTS_DNS_CHECKED_AT=""
        cfip_hosts_render_status waiting '' '[]' "$tmp_domains"
        return 0
    fi
    if ! cfip_hosts_result_is_current; then
        # A stale or context-mismatched snapshot cannot replace the last
        # validated mapping, but explicit removals still apply immediately.
        if ! cfip_hosts_prune_stale_domains "$tmp_domains"; then
            # A stale result cannot replace mappings, but a failed removal must
            # never be reported as a successful waiting state.
            cfip_hosts_error failed "${CFIP_HOSTS_ERROR:-no_current_result}"
            return 1
        fi
        if [[ "$CFIP_HOSTS_FILE_CHANGED" == true || "$CFIP_HOSTS_REFRESH_PENDING" == true ]]; then
            cfip_hosts_dns_reload || dns_rc=$?
            if ((dns_rc!=0)); then
                [[ "$CFIP_HOSTS_FILE_ROLLED_BACK" == true ]] && CFIP_HOSTS_FILE_CHANGED=false
                cfip_hosts_render_status failed "$CFIP_HOSTS_ERROR" '[]' "$tmp_domains"
                return 1
            fi
        fi
        cfip_hosts_discard_preimage
        cfip_hosts_waiting_status no_current_result "$tmp_domains"
        return 0
    fi
    jq -c '.ips' "$CFIP_HOSTS_RESULT_FILE" >"$tmp_selected" || { cfip_hosts_error failed result_invalid; return 1; }
    local valid="$tmp_selected.valid"
    cfip_hosts_validate_selection "$tmp_selected" "$valid" || { rm -f "$valid"; cfip_hosts_error failed result_invalid; return 1; }
    jq -R 'split("\t")|{family:.[0],ip:.[1]}' "$valid" | jq -s '.' >"$tmp_selected" || { rm -f "$valid"; cfip_hosts_error failed result_invalid; return 1; }
    rm -f "$valid"
    local available
    available="$(jq 'length' "$tmp_selected")"
    [[ "$count" == all ]] && count="$available"
    ((count>available)) && count="$available"
    CFIP_HOSTS_APPLIED_IPS="$(jq -c --argjson n "$count" '[.[0:$n][].ip]' "$tmp_selected")"
    cfip_hosts_update_file "$tmp_domains" "$tmp_selected" "$count" || { cfip_hosts_error failed "$CFIP_HOSTS_ERROR"; return 1; }
    conflicts="${CFIP_HOSTS_CONFLICTS:-[]}"
    jq -e 'type=="array" and all(.[];type=="string")' <<<"$conflicts" >/dev/null 2>&1 || { cfip_hosts_error failed conflict_scan_failed; return 1; }
    if [[ "$CFIP_HOSTS_FILE_CHANGED" == true || "$CFIP_HOSTS_REFRESH_PENDING" == true ]]; then
        cfip_hosts_dns_reload || dns_rc=$?
        if ((dns_rc==0)) && [[ "$CFIP_HOSTS_DNS_RELOAD" == ok ]]; then
            cfip_hosts_dns_verify "$tmp_domains" "$conflicts"
        fi
    elif [[ "${CFIP_HOSTS_FORCE_DNS_VERIFY:-false}" == true ]]; then
        cfip_hosts_dns_verify "$tmp_domains" "$conflicts"
    else
        CFIP_HOSTS_DNS_STATE="$previous_dns_state"
    fi
    if ((dns_rc!=0)); then
        [[ "$CFIP_HOSTS_FILE_ROLLED_BACK" == true ]] && CFIP_HOSTS_FILE_CHANGED=false
        cfip_hosts_render_status failed "$CFIP_HOSTS_ERROR" "$conflicts" "$tmp_domains"
        return 1
    fi
    cfip_hosts_discard_preimage
    state=synced
    [[ "$(jq 'length' <<<"$conflicts")" == 0 ]] || state=conflict
    [[ "$state" == conflict || "$CFIP_HOSTS_DNS_STATE" != mismatch ]] || state=dns_mismatch
    [[ "$state" == conflict || "$CFIP_HOSTS_DNS_STATE" != verified ]] || state=verified
    cfip_hosts_render_status "$state" '' "$conflicts" "$tmp_domains"
}

cfip_hosts_read_configured_domains() {
    local output="$1" raw
    # A missing section or option means an empty list. A config that cannot be
    # read at all must not silently clear existing mappings.
    uci -q show cf_ip >/dev/null 2>&1 || { CFIP_HOSTS_ERROR=domain_read_failed; return 1; }
    raw="$(uci -q get cf_ip.hosts.domains 2>/dev/null)" || raw=""
    # `uci get` may print list values space- or newline-separated depending on
    # the uci version; validated domains never contain whitespace, so split both.
    printf '%s\n' "$raw" | tr ' ' '\n' | jq -R 'select(length>0)' | jq -s '.' >"$output" || { CFIP_HOSTS_ERROR=domain_read_failed; return 1; }
}

cfip_hosts_publish_final() {
    local selected="$1" run_id="$2" fingerprint="$3" temp validated clean_selected
    [[ "${CFIP_HOSTS_ENABLED:-false}" == true ]] || return 0
    temp="$(mktemp "${CFIP_HOSTS_RESULT_FILE}.tmp.XXXXXX")" || return 1
    validated="${temp}.validated"
    clean_selected="${validated}.json"
    jq -c '[.[]|{ip:.ip,family:.family}]' "$selected" >"$validated" && cfip_hosts_validate_selection "$validated" "${validated}.tsv" || { rm -f "$temp" "$validated" "$clean_selected" "${validated}.tsv"; return 1; }
    jq -R 'split("\t")|{family:.[0],ip:.[1]}' "${validated}.tsv" | jq -s '.' >"$clean_selected" || { rm -f "$temp" "$validated" "$clean_selected" "${validated}.tsv"; return 1; }
    [[ "$(cfip_reuse_config_fingerprint)" == "$fingerprint" ]] || { rm -f "$temp" "$validated" "$clean_selected" "${validated}.tsv"; return 1; }
    jq -c --arg runId "$run_id" --arg fp "$fingerprint" '{schemaVersion:1,runId:$runId,contextFingerprint:$fp,createdAt:(now|floor),ips:[.[]|{ip:.ip,family:.family}]}' "$clean_selected" >"$temp" || { rm -f "$temp" "$validated" "$clean_selected" "${validated}.tsv"; return 1; }
    rm -f "$validated" "$clean_selected" "${validated}.tsv"
    chmod 600 "$temp" && mv -f "$temp" "$CFIP_HOSTS_RESULT_FILE" || { rm -f "$temp"; return 1; }
    local cfg_domains="$CFIP_RUNTIME_DIR/hosts-domains.json" domains="$CFIP_RUNTIME_DIR/hosts-domains.normalized.json" chosen="$CFIP_RUNTIME_DIR/hosts-selected.json"
    cfip_hosts_read_configured_domains "$cfg_domains" || return 1
    cfip_hosts_apply_config "$cfg_domains" "${CFIP_HOSTS_IP_COUNT:-1}" true "$selected" "$domains" "$chosen"
}

cfip_hosts_status_json() {
    local current=false snapshot
    if [[ -s "$CFIP_HOSTS_STATUS_FILE" ]] && jq -e 'type=="object"' "$CFIP_HOSTS_STATUS_FILE" >/dev/null 2>&1; then
        snapshot="$(cat "$CFIP_HOSTS_STATUS_FILE")"
    elif [[ "$CFIP_HOSTS_ENABLED" != true ]]; then
        snapshot='{"success":true,"state":"disabled","domains":[],"ips":[],"conflicts":[],"dnsState":"unverified"}'
    else
        snapshot='{"success":true,"state":"waiting","domains":[],"ips":[],"conflicts":[],"dnsState":"unverified"}'
    fi
    [[ "$CFIP_HOSTS_ENABLED" != true ]] || { cfip_hosts_result_is_current && current=true; }
    jq --argjson canSync "$current" '. + {canSync:$canSync}' <<<"$snapshot"
}

cfip_hosts_reconcile() {
    local cfg_domains="$CFIP_RUNTIME_DIR/hosts-domains.json" domains="$CFIP_RUNTIME_DIR/hosts-domains.normalized.json" selected="$CFIP_RUNTIME_DIR/hosts-selected.json"
    mkdir -p "$CFIP_RUNTIME_DIR" || return 1
    load_config aux >/dev/null || true
    cfip_hosts_read_configured_domains "$cfg_domains" || { cfip_hosts_error failed "${CFIP_HOSTS_ERROR:-domain_read_failed}"; return 1; }
    CFIP_HOSTS_ENABLED="$(cfip_bool "$(uci -q get cf_ip.hosts.enabled 2>/dev/null || printf 0)")"
    CFIP_HOSTS_IP_COUNT="$(uci -q get cf_ip.hosts.ip_count 2>/dev/null || printf 1)"
    cfip_hosts_apply_config "$cfg_domains" "$CFIP_HOSTS_IP_COUNT" "$CFIP_HOSTS_ENABLED" "$selected" "$domains" "$selected"
}

cfip_hosts_configure() {
    local input="$1" domains="$2" count="$3" enabled="$4" normalized="$5" selected="$6" applied_domains
    CFIP_HOSTS_CONFIG_SAVED=false
    cfip_hosts_normalize_domains "$input" "$normalized" || return 1
    [[ "$count" == all || ( "$count" =~ ^[1-9][0-9]*$ && "$count" -le 20 ) ]] || { CFIP_HOSTS_ERROR=invalid_ip_count; return 1; }
    uci -q set cf_ip.hosts=hosts || { CFIP_HOSTS_ERROR=config_write_failed; return 1; }
    uci -q delete cf_ip.hosts.domains || true
    local domain
    while IFS= read -r domain; do
        [[ -n "$domain" ]] || continue
        uci add_list "cf_ip.hosts.domains=$domain" || { uci -q revert cf_ip 2>/dev/null || true; CFIP_HOSTS_ERROR=config_write_failed; return 1; }
    done < <(jq -r '.[]' "$normalized")
    uci -q set "cf_ip.hosts.ip_count=$count" && uci -q commit cf_ip || { uci -q revert cf_ip 2>/dev/null || true; CFIP_HOSTS_ERROR=config_commit_failed; return 1; }
    CFIP_HOSTS_CONFIG_SAVED=true
    load_config aux >/dev/null || true
    applied_domains="${normalized}.applied"
    CFIP_HOSTS_IP_COUNT="$count" CFIP_HOSTS_ENABLED="$enabled" cfip_hosts_apply_config "$normalized" "$count" "$enabled" "$selected" "$applied_domains" "$selected"
    local apply_rc=$?
    rm -f "$applied_domains"
    return "$apply_rc"
}
