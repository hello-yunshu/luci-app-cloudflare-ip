#!/usr/bin/env bash
# The Mark trust anchor must accept the opkg configuration real routers ship.
#
# /etc/opkg.conf on a stock OpenWrt release contains a bare
# `option check_signature` line, which means "verify feed signatures". The
# checker used to require a non-empty value, so every real router answered
# trust_anchor_invalid and the required Mark component could never be installed,
# while the host tests passed because they stubbed the checker out.
#
# The exit codes are the contract:
#   3  the Yun feed is not configured at all
#   2  signature checking is disabled, or the pinned key is not in opkg's keys
#   1  the signature configuration was accepted; the pinned key material does
#      not match (checked after the option is understood)
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/opkg/keys" "$tmp/keys"
source "$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh"

export CFIP_OPKG_CONF="$tmp/opkg/opkg.conf"
export CFIP_OPKG_CONF_DIR="$tmp/opkg"
export CFIP_OPKG_KEYS_DIR="$tmp/opkg/keys"
export CFIP_MARK_KEY_DIR="$tmp/keys"
CFIP_MARK_FORMAT=ipk
CFIP_MARK_ARCH=x86_64
CFIP_MARK_RELEASE=24.10.8
CFIP_MARK_FEED_BASE="https://hello-yunshu.github.io/yun-openwrt-packages/24.10.8/x86_64"

fail=0
pass=0
check() {
    local name="$1" expected="$2" actual="$3"
    if [ "$actual" = "$expected" ]; then
        pass=$((pass + 1)); printf 'ok %s\n' "$name"
    else
        fail=$((fail + 1)); printf 'FAIL %s expected=<%s> actual=<%s>\n' "$name" "$expected" "$actual"
    fi
}

write_opkg() {
    local signature_line="$1"
    {
        printf 'dest root /\n'
        printf 'lists_dir ext /var/opkg-lists\n'
        [ -z "$signature_line" ] || printf '%s\n' "$signature_line"
    } >"$CFIP_OPKG_CONF"
}

add_feed() {
    printf 'src/gz yun %s\n' "$CFIP_MARK_FEED_BASE" >"$CFIP_OPKG_CONF_DIR/customfeeds.conf"
}

rc_of() {
    local rc=0
    cfip_mark_trust_anchor_ok || rc=$?
    printf '%s' "$rc"
}

# No feed line yet: the anchor is not even applicable.
write_opkg 'option check_signature'
rc_of >/dev/null
check "missing feed reports 3" 3 "$(rc_of)"

add_feed
check "exact feed line is recognised" 0 "$(cfip_mark_feed_configured && printf 0 || printf 'rc='$?)"
check "feed line with trailing slash is recognised" 0 \
    "$(printf 'src/gz yun %s/\n' "$CFIP_MARK_FEED_BASE" >"$CFIP_OPKG_CONF_DIR/customfeeds.conf"
       cfip_mark_feed_configured && printf 0 || printf 'rc='$?)"
add_feed

# The pinned key file must exist for the option parsing to be observable: the
# presence check runs after it, so a missing key answers 2 either way.
: >"$CFIP_OPKG_KEYS_DIR/$CFIP_MARK_KEY_ID"

# The stock form: bare option, nothing after it.
write_opkg 'option check_signature'
check "bare check_signature reaches the key check" 1 "$(rc_of)"

# An explicit enable is equivalent.
write_opkg 'option check_signature 1'
check "check_signature 1 reaches the key check" 1 "$(rc_of)"
write_opkg 'option check_signature yes'
check "check_signature yes reaches the key check" 1 "$(rc_of)"

# Explicit disable must still be refused.
write_opkg 'option check_signature 0'
check "check_signature 0 is refused" 2 "$(rc_of)"
write_opkg 'option check_signature off'
check "check_signature off is refused" 2 "$(rc_of)"
write_opkg 'option check_signature false'
check "check_signature false is refused" 2 "$(rc_of)"

# No option at all keeps the previous behaviour.
write_opkg ''
check "absent check_signature is refused" 2 "$(rc_of)"

# A missing pinned key in opkg's key directory is refused before the option is
# even considered complete.
rm -f "$CFIP_OPKG_KEYS_DIR/$CFIP_MARK_KEY_ID"
write_opkg 'option check_signature'
check "pinned key absent from opkg keys is refused" 2 "$(rc_of)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
