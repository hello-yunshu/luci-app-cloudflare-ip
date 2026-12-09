#!/usr/bin/env bash
# Normalize legacy UCI values before the new engine starts. The original
# config is copied to /etc/cf_ip/backups before the first mutation.
set -u

CONFIG=${CFIP_UCI_CONFIG:-/etc/config/cf_ip}
BACKUP_ROOT=${CFIP_STATUS_DIR:-/etc/cf_ip}/backups
MIGRATION_STATE=${CFIP_STATUS_DIR:-/etc/cf_ip}/managed-config-migration
BACKUP_DIR=""
CHANGED=false
# Upgrade-only pause marker. It is written in the same UCI commit as the
# enabled=0 change, so a later package reinstall does not pause a config the
# user deliberately re-enabled after reviewing the new validation targets.
PAUSE_MARKER="$MIGRATION_STATE.proxy-pause-v1"
PROXY_PAUSE_PENDING=false

[ -f "$CONFIG" ] || exit 0
# A leftover old-proxy transaction directory is not safe to delete or ignore:
# the removed runtime adapters cannot finish its recovery. Block migration and
# leave every snapshot/journal in place for manual recovery. Current Hosts
# journals live under /etc/cf_ip and are intentionally not matched here.
for legacy_txn in "${CFIP_RUNTIME_DIR:-/tmp/cf_ip}"/txn-*; do
    [ -d "$legacy_txn" ] || continue
    if find "$legacy_txn" -maxdepth 1 -type f \( -name '*.uci' -o -name '*.yaml' -o -name '*.json' -o -name '*.state' -o -name '*.enable' \) -print -quit 2>/dev/null | grep -q .; then
        logger -t cf_ip -p daemon.err "legacy proxy transaction recovery is unresolved: $legacy_txn; upgrade configuration migration blocked, journal retained"
        exit 1
    fi
done
# shellcheck source=common.sh
. "${CFIP_LIB_DIR:-/usr/libexec/cf-ip}/common.sh"
# Only the Hosts alias validator is reused here; sourcing the library is
# side-effect free and keeps migration and runtime on one normaliser.
# shellcheck source=hosts.sh
. "${CFIP_LIB_DIR:-/usr/libexec/cf-ip}/hosts.sh"

ensure_backup() {
    local stamp
    [[ -n "$BACKUP_DIR" ]] && return 0
    stamp="$(date +%Y%m%d%H%M%S)"
    BACKUP_DIR="$BACKUP_ROOT/pre-upgrade-${stamp}.$$"
    mkdir -p "$BACKUP_DIR" || return 1
    chmod 700 "$BACKUP_DIR" 2>/dev/null || true
    cp -p "$CONFIG" "$BACKUP_DIR/cf_ip" || return 1
    : >"$BACKUP_DIR/changes.tsv" || return 1
}

set_value() {
    local key="$1" old="$2" new="$3"
    [[ "$old" == "$new" ]] && return 0
    ensure_backup || return 1
    uci -q set "$key=$new" || return 1
    printf '%s\t%s\t%s\n' "$key" "$old" "$new" >>"$BACKUP_DIR/changes.tsv"
    CHANGED=true
}

# Record a mutation that is not a simple `key=value` assignment.
record_change() {
    local key="$1" from="$2" to="$3"
    ensure_backup || return 1
    printf '%s\t%s\t%s\n' "$key" "$from" "$to" >>"$BACKUP_DIR/changes.tsv"
    CHANGED=true
}

clamp_int() {
    local key="$1" minimum="$2" maximum="$3" old new
    old="$(uci -q get "$key" 2>/dev/null)" || return 0
    [[ "$old" =~ ^[0-9]+$ ]] || return 0
    new="$old"
    if ((10#$old < minimum)); then new="$minimum"; fi
    if ((10#$old > maximum)); then new="$maximum"; fi
    set_value "$key" "$old" "$new"
}

normalize_path() {
    local key="$1" default="$2" checker="$3" old
    old="$(uci -q get "$key" 2>/dev/null)" || old=""
    if [[ -z "$old" ]]; then
        set_value "$key" "$old" "$default"
        return 0
    fi
    "$checker" "$old" || set_value "$key" "$old" "$default"
}

normalize_runtime_channel() {
    local enabled
    enabled="$(uci -q get cf_ip.rill.enabled 2>/dev/null)" || return 0
    [[ "$(cfip_bool "$enabled")" == true ]] || return 0
    if ! cfip_rill_runtime_allowed; then
        set_value cf_ip.rill.enabled "$enabled" 0
        logger -t cf_ip -p daemon.warn "Rill disabled: runtime channel is $(cfip_rill_runtime_channel), not stable"
    fi
}

# Runtime paths are fixed or confined to package-owned directories.
normalize_path cf_ip.rill.runtime /usr/bin/rill-runtime cfip_managed_runtime_path_safe
normalize_path cf_ip.rill.state_file /etc/cf_ip/rill-state.json cfip_managed_rill_state_safe
normalize_path cf_ip.main.work_dir /usr/bin cfip_managed_work_dir_safe
normalize_runtime_channel

# Keep values accepted by the legacy engine within the new safety bounds.
clamp_int cf_ip.main.ip_count 1 32
clamp_int cf_ip.main.candidate_budget 100 512
clamp_int cf_ip.main.probe_top_count 1 32
clamp_int cf_ip.main.probe_concurrency 1 16
clamp_int cf_ip.main.probe_batch_size 1 16
clamp_int cf_ip.main.max_probe_count 1 32
clamp_int cf_ip.main.probe_timeout 1 30
clamp_int cf_ip.main.measurement_timeout 20 300
clamp_int cf_ip.main.recovery_timeout 10 120
clamp_int cf_ip.main.speedtest_dn 1 100
clamp_int cf_ip.main.speedtest_dt 1 60
clamp_int cf_ip.main.speedtest_threads 1 1000
clamp_int cf_ip.main.speedtest_ping_count 1 20
clamp_int cf_ip.main.adaptive_target_ratio_percent 1 100
clamp_int cf_ip.main.adaptive_min_probe_count 1 512
clamp_int cf_ip.main.adaptive_expansion_batch_size 1 32
clamp_int cf_ip.main.adaptive_exploration_ratio_percent 0 50
clamp_int cf_ip.main.adaptive_min_evidence 1 100
clamp_int cf_ip.main.adaptive_evidence_window 1 100
clamp_int cf_ip.main.adaptive_evaluation_max_age_seconds 3600 2592000
clamp_int cf_ip.main.adaptive_audit_interval 1 1000
clamp_int cf_ip.main.max_full_optimize_interval 300 604800
clamp_int cf_ip.main.reuse_validation_timeout 1 30
clamp_int cf_ip.lan.port 1024 65535
clamp_int cf_ip.rill.safe_top_k 1 8
clamp_int cf_ip.rill.min_feedback_samples 1 200
clamp_int cf_ip.rill.evaluation_max_age_seconds 1 604800
clamp_int cf_ip.rill.delayed_feedback_minutes 1 1440

normalize_enum() {
    local key="$1" old allowed
    old="$(uci -q get "$key" 2>/dev/null)" || return 0
    allowed=" $2 "
    [[ " $allowed " == *" $old "* ]] || set_value "$key" "$old" "$3"
}
normalize_enum cf_ip.main.ip_type "ipv4 ipv6 both" ipv4
normalize_enum cf_ip.main.speedtest_protocol "tcp http" tcp
normalize_enum cf_ip.main.source_policy "balanced official-heavy history-heavy diversity-heavy community-heavy" balanced
normalize_enum cf_ip.main.adaptive_measurement_mode "off shadow guarded" shadow
normalize_enum cf_ip.rill.mode "off shadow assisted" shadow

# The real verification targets used to live in the selected proxy section.
# Read exactly that section - never scan a proxy package's configuration - and
# carry a valid target_domain list forward into the independent setting.
legacy_mode="$(uci -q get cf_ip.main.mode 2>/dev/null)" || legacy_mode=""
legacy_proxy_mode=""
targets="$(uci -q get cf_ip.main.validation_domains 2>/dev/null)" || targets=""
# Write the carried targets as a UCI list, one domain per entry: the LuCI field
# is a DynamicList and a single comma-joined option would render as one row.
write_domain_list() {
    local key="$1" from="$2" words="$3" domain rc=0
    ensure_backup || return 1
    uci -q delete "$key" 2>/dev/null || true
    for domain in ${words//,/ }; do
        uci -q add_list "$key=$domain" || { rc=1; break; }
    done
    if ((rc != 0)); then
        uci -q revert cf_ip 2>/dev/null || true
        return 1
    fi
    record_change "$key" "$from" "${words//,/ }" || return 1
}
case "$legacy_mode" in
    passwall|passwall2|openclash|homeproxy)
        legacy_proxy_mode="$legacy_mode"
        if [[ -z "$(cfip_normalize_domain_list "$targets" 2>/dev/null || true)" ]]; then
            legacy_target="$(uci -q get "cf_ip.$legacy_mode.target_domain" 2>/dev/null)" || legacy_target=""
            carried="$(cfip_normalize_domain_list "$legacy_target" 2>/dev/null || true)"
            if [[ -n "$carried" ]]; then
                write_domain_list cf_ip.main.validation_domains "$targets" "$carried"
                targets="$carried"
            fi
        fi
        ;;
esac

# Legacy values that would fail the new start validator.
startup="$(uci -q get cf_ip.main.startup_delay 2>/dev/null)" || startup=""
if [[ -n "$startup" && "$startup" != random && ! "$startup" =~ ^[0-9]+$ ]]; then
    set_value cf_ip.main.startup_delay "$startup" ""
fi
tl="$(uci -q get cf_ip.main.speedtest_tl 2>/dev/null)" || tl=""
if [[ -n "$tl" && ! "$tl" =~ ^[0-9]+$ ]]; then set_value cf_ip.main.speedtest_tl "$tl" ""; fi
tll="$(uci -q get cf_ip.main.speedtest_tll 2>/dev/null)" || tll=""
if [[ -n "$tll" && ! "$tll" =~ ^[0-9]+$ ]]; then set_value cf_ip.main.speedtest_tll "$tll" "40"; fi
mirror="$(uci -q get cf_ip.main.github_mirror 2>/dev/null)" || mirror=""
if [[ -n "$mirror" && ("$mirror" != https://* || "$mirror" != */) ]]; then
    set_value cf_ip.main.github_mirror "$mirror" ""
fi

interval="$(uci -q get cf_ip.main.cron_interval 2>/dev/null)" || interval=""
custom="$(uci -q get cf_ip.main.cron_custom 2>/dev/null)" || custom=""
if [[ "$interval" == custom ]]; then
    # Legacy installs stored the expression in cron_custom; keep it rather
    # than silently replacing a user schedule with the 6h default.
    if [[ -z "$custom" ]] || ! /usr/bin/cf-ip-auto --to-cron custom "$custom" >/dev/null 2>&1; then
        set_value cf_ip.main.cron_interval "$interval" "6h"
    fi
elif [[ -z "$interval" ]] || ! /usr/bin/cf-ip-auto --to-cron "$interval" >/dev/null 2>&1; then
    set_value cf_ip.main.cron_interval "$interval" "6h"
fi

# Keep probe_top_count >= ip_count, max_probe_count within that range, and
# adaptive probe bounds consistent with the same candidate budget.
ip_count="$(uci -q get cf_ip.main.ip_count 2>/dev/null)" || ip_count=""
probe_top="$(uci -q get cf_ip.main.probe_top_count 2>/dev/null)" || probe_top=""
if [[ "$ip_count" =~ ^[0-9]+$ && "$probe_top" =~ ^[0-9]+$ ]] && ((10#$probe_top < 10#$ip_count)); then
    set_value cf_ip.main.probe_top_count "$probe_top" "$ip_count"
    probe_top="$ip_count"
fi
max_probe="$(uci -q get cf_ip.main.max_probe_count 2>/dev/null)" || max_probe=""
if [[ "$ip_count" =~ ^[0-9]+$ && "$probe_top" =~ ^[0-9]+$ && "$max_probe" =~ ^[0-9]+$ ]]; then
    if ((10#$max_probe < 10#$ip_count)); then
        set_value cf_ip.main.max_probe_count "$max_probe" "$ip_count"
    elif ((10#$max_probe > 10#$probe_top)); then
        set_value cf_ip.main.max_probe_count "$max_probe" "$probe_top"
    fi
fi
adaptive_min="$(uci -q get cf_ip.main.adaptive_min_probe_count 2>/dev/null)" || adaptive_min=""
adaptive_max="$(uci -q get cf_ip.main.adaptive_max_probe_count 2>/dev/null)" || adaptive_max=""
budget="$(uci -q get cf_ip.main.candidate_budget 2>/dev/null)" || budget=""
if [[ "$ip_count" =~ ^[0-9]+$ && "$adaptive_min" =~ ^[0-9]+$ && "$adaptive_max" =~ ^[0-9]+$ && "$budget" =~ ^[0-9]+$ ]]; then
    if ((10#$adaptive_min < 10#$ip_count)); then
        set_value cf_ip.main.adaptive_min_probe_count "$adaptive_min" "$ip_count"
        adaptive_min="$ip_count"
    fi
    if ((10#$adaptive_max < 10#$adaptive_min)); then
        set_value cf_ip.main.adaptive_max_probe_count "$adaptive_max" "$adaptive_min"
    elif ((10#$adaptive_max > 10#$budget)); then
        set_value cf_ip.main.adaptive_max_probe_count "$adaptive_max" "$budget"
    fi
fi

# Package upgrades preserve the existing UCI file. LuCI needs this section
# to render the Hosts switch even when the feature is disabled.
if ! uci -q get cf_ip.hosts >/dev/null; then
    ensure_backup || exit 1
    uci -q set cf_ip.hosts=hosts || exit 1
    record_change cf_ip.hosts "" "<created>" || exit 1
    set_value cf_ip.hosts.enabled "" 0 || exit 1
fi

# The single shared `hosts.ip_count` cannot express per-domain counts. The old
# list maps losslessly onto one binding per domain that keeps the same count,
# including the historic `all` intent; conflicting duplicates cannot exist in a
# UCI list, so nothing is guessed here. The old fields are only deleted once the
# binding list has been persisted, and the upgrade backup still holds the
# original bytes.
migrate_hosts_bindings() {
    local raw count count_rc=0 binding=() domain norm seen rc=0 entry norm_rc
    if [ -n "$(uci -q get cf_ip.hosts.binding 2>/dev/null || true)" ]; then
        # A new-format list is already authoritative. Validate it strictly;
        # malformed tokens must block deletion of legacy fields and postinst
        # Hosts reconciliation rather than being silently ignored.
        local check_json="${TMPDIR:-/tmp}/cfip-migration-bindings.$$.json"
        if ! cfip_hosts_read_configured_bindings "$check_json"; then
            logger -t cf_ip -p daemon.err "new Hosts binding configuration is invalid; migration paused: ${CFIP_HOSTS_ERROR:-invalid}"
            rm -f "$check_json" "$check_json.norm"
            return 1
        fi
        rm -f "$check_json" "$check_json.norm" "$check_json.uci-values"*
        return 0
    fi
    raw="$(uci -q get cf_ip.hosts.domains 2>/dev/null)" || raw=""
    count="$(uci -q get cf_ip.hosts.ip_count 2>/dev/null)" || count_rc=$?
    if ((count_rc!=0)); then count=""; fi
    if [ -z "$raw" ]; then
        # No legacy domains: an old count alone carries no mapping intent.
        if [ -n "$count" ]; then
            ensure_backup || return 1
            uci -q delete cf_ip.hosts.ip_count 2>/dev/null && record_change cf_ip.hosts.ip_count "$count" "<deleted>" || true
        fi
        return 0
    fi
    if ((count_rc!=0)); then
        # Absent ip_count used to mean the old default of 1. A present but
        # unreadable/empty value is not silently replaced.
        count=1
    elif [ -z "$count" ] || { [ "$count" != all ] && ! [[ "$count" =~ ^[1-9][0-9]{0,9}$ ]]; }; then
        logger -t cf_ip -p daemon.err "legacy Hosts ip_count='$count' is invalid; keeping domains and count for correction"
        return 1
    fi
    seen=" "
    for domain in $raw; do
        norm_rc=0; norm="$(cfip_hosts_normalize_one "$domain" 2>/dev/null)" || norm_rc=$?
        if ((norm_rc==2)); then continue; fi
        if ((norm_rc!=0)); then
            logger -t cf_ip -p daemon.err "legacy Hosts alias '$domain' is invalid; keeping original list instead of dropping it"
            return 1
        fi
        [ -n "$norm" ] || continue
        case "$seen" in *" $norm "*) continue ;; esac
        seen="$seen$norm "
        if ((${#binding[@]} >= CFIP_HOSTS_MAX_DOMAINS)); then
            logger -t cf_ip -p daemon.err "legacy Hosts alias list exceeds ${CFIP_HOSTS_MAX_DOMAINS}; keeping all original records for correction"
            return 1
        fi
        binding+=("$norm=$count")
    done
    if ((${#binding[@]} == 0)); then
        logger -t cf_ip -p daemon.err "legacy Hosts aliases contain no non-empty name; keeping the original list"
        return 1
    fi
    ensure_backup || return 1
    uci -q delete cf_ip.hosts.binding 2>/dev/null || true
    for entry in "${binding[@]}"; do
        uci -q add_list "cf_ip.hosts.binding=$entry" || { rc=1; break; }
    done
    if [ "$rc" -ne 0 ]; then
        logger -t cf_ip -p daemon.err "failed to persist migrated Hosts bindings; keeping the legacy fields"
        uci -q revert cf_ip 2>/dev/null || true
        return 1
    fi
    # Persist new bindings and delete legacy fields as one UCI transaction.
    # record_change is only the external audit log; a failure here must not
    # claim that deletion was committed.
    if ! record_change "cf_ip.hosts.binding" "$raw" "${binding[*]}"; then
        uci -q revert cf_ip 2>/dev/null || true
        return 1
    fi
    uci -q delete cf_ip.hosts.domains 2>/dev/null || true
    uci -q delete cf_ip.hosts.ip_count 2>/dev/null || true
    return 0
}
migrate_hosts_bindings || { uci -q revert cf_ip 2>/dev/null || true; exit 1; }

# The four proxy sections and their two dead main options have no remaining
# consumer. The original values stay readable in the upgrade backup.
for key in cf_ip.main.stop_service cf_ip.main.mode cf_ip.passwall cf_ip.passwall2 cf_ip.homeproxy cf_ip.openclash; do
    uci -q get "$key" >/dev/null 2>&1 || continue
    old_value="$(uci -q get "$key" 2>/dev/null)" || old_value=""
    ensure_backup || exit 1
    uci -q delete "$key" || exit 1
    printf '%s\t%s\t%s\n' "$key" "$old_value" "<deleted>" >>"$BACKUP_DIR/changes.tsv"
    CHANGED=true
done

# A scheduled run without real verification targets could only publish
# unverified candidates, so it is paused instead of silently downgraded. The
# user re-enables it after configuring main.validation_domains.
if [[ "$(cfip_bool "$(uci -q get cf_ip.main.enabled 2>/dev/null)")" == true ]]; then
    targets="$(uci -q get cf_ip.main.validation_domains 2>/dev/null)" || targets=""
    if [[ -z "$(cfip_normalize_domain_list "$targets" 2>/dev/null || true)" ]]; then
        set_value cf_ip.main.enabled "1" "0"
        logger -t cf_ip -p daemon.warn "cf_ip paused: set the real verification domains (main.validation_domains) and re-enable it"
    elif [[ -n "$legacy_proxy_mode" && ! -e "$PAUSE_MARKER" ]]; then
        set_value cf_ip.main.enabled "1" "0"
        PROXY_PAUSE_PENDING=true
        logger -t cf_ip -p daemon.warn "cf_ip paused after retiring $legacy_proxy_mode: configure the node connection domain yourself, verify main.validation_domains, then explicitly re-enable automatic optimization; third-party proxy settings were not changed"
    fi
fi

# Restore the publisher section when the package manager keeps an older config.
if ! uci -q get cf_ip.lan >/dev/null; then
    ensure_backup || exit 1
    uci -q set cf_ip.lan=lan || exit 1
    record_change cf_ip.lan "" "<created>" || exit 1
    set_value cf_ip.lan.enabled "" 0 || exit 1
    set_value cf_ip.lan.port "" 12345 || exit 1
fi

if [[ "$CHANGED" == true ]]; then
    if [[ "$PROXY_PAUSE_PENDING" == true ]]; then
        mkdir -p "${PAUSE_MARKER%/*}" || exit 1
        : >"$PAUSE_MARKER" || { logger -t cf_ip -p daemon.err "cannot record proxy migration pause marker"; exit 1; }
    fi
    if ! uci -q commit cf_ip; then
        [[ "$PROXY_PAUSE_PENDING" != true ]] || rm -f "$PAUSE_MARKER"
        exit 1
    fi
    logger -t cf_ip -p daemon.warn "legacy configuration migrated; backup=$BACKUP_DIR"
    printf '%s\n' "$BACKUP_DIR"
elif [[ "$PROXY_PAUSE_PENDING" == true ]]; then
    # Defensive: a pause request with no other changed value still needs its
    # one-time marker even though there is no UCI commit to perform.
    mkdir -p "${PAUSE_MARKER%/*}" || exit 1
    : >"$PAUSE_MARKER" || exit 1
fi
exit 0
