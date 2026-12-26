#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
# Self-contained shell-layer behavior tests for validation-targets.sh.
#
# Sources validation-targets.sh standalone (no common.sh) and verifies the pure
# shell helpers: literal detection, CFI Hosts-alias / reserved-domain rejection,
# resolver validation, and that the ucode runners resolve the binary and lib dir
# and hand off to the new cfip-validation CLI. JSON is parsed with python3;
# jsonq is not required and no absolute local paths are referenced.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
TARGETS="$LIB/validation-targets.sh"

[[ -f "$TARGETS" ]] || { echo "FAIL $TARGETS missing"; exit 1; }

# Resolve ucode binary up front (same order as validation-targets.sh).
UCODE_BIN="${CFIP_UCODE_BIN:-}"
if [[ -z "$UCODE_BIN" ]]; then UCODE_BIN="$(command -v ucode 2>/dev/null || true)"; fi
if [[ -z "$UCODE_BIN" && -x /usr/bin/ucode ]]; then UCODE_BIN=/usr/bin/ucode; fi

# Standalone source: do not assume common.sh is loaded.
# shellcheck disable=SC1090
source "$TARGETS"

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

check_rc() { # name want rc
    local name="$1" want="$2" rc="$3"
    if [[ "$rc" -ne "$want" ]]; then fail "$name: rc=$rc want=$want"; fi
    echo "ok $name"
}

# pred <cmd> [args...] — run a boolean predicate without triggering set -e.
pred() {
    set +e
    "$@" >/dev/null 2>&1
    PRED_RC=$?
    set -e
    return 0
}

# --- Pure text / literal helpers ---------------------------------------------

[[ "$(cfip_vt_lower 'WWW.EXAMPLE.COM')" == "www.example.com" ]] && echo "ok lower" || fail "lower"

pred cfip_vt_is_ip_literal "1.1.1.1"; check_rc "ipv4 literal" 0 $PRED_RC
pred cfip_vt_is_ip_literal "2606:4700:4700::1111"; check_rc "ipv6 literal" 0 $PRED_RC
pred cfip_vt_is_ip_literal "www.example.com"; check_rc "hostname not literal" 1 $PRED_RC

# --- CFI Hosts alias / reserved domain rejection -----------------------------

export CFIP_HOSTS_MANAGED_ALIASES="node-a.home.arpa node-b.home.arpa dl.hey.run"

pred cfip_vt_host_is_cfi_alias "cf-anything.home.arpa"; check_rc "reserved cf-*.home.arpa rejected" 0 $PRED_RC
pred cfip_vt_host_is_cfi_alias "CF-OTHER.home.arpa"; check_rc "reserved case-insensitive rejected" 0 $PRED_RC
pred cfip_vt_host_is_cfi_alias "node-a.home.arpa"; check_rc "managed alias rejected" 0 $PRED_RC
pred cfip_vt_host_is_cfi_alias "node-a.home.arpa."; check_rc "managed alias trailing dot rejected" 0 $PRED_RC
pred cfip_vt_host_is_cfi_alias "dl.hey.run"; check_rc "public host with Hosts binding accepted" 1 $PRED_RC
pred cfip_vt_host_is_cfi_alias "www.example.com"; check_rc "public host accepted" 1 $PRED_RC

# --- Resolver validation (pure shell, no network) -----------------------------

pred cfip_vt_validate_resolver "auto"; check_rc "resolver auto accepted" 0 $PRED_RC
pred cfip_vt_validate_resolver "1.1.1.1"; check_rc "resolver public v4 accepted" 0 $PRED_RC
[[ "$CFIP_VT_RESOLVER_NORMALIZED" == "1.1.1.1" ]] || fail "resolver v4 normalized"

pred cfip_vt_validate_resolver "127.0.0.1"; check_rc "resolver loopback v4 rejected" 1 $PRED_RC
pred cfip_vt_validate_resolver "0.0.0.0"; check_rc "resolver zero rejected" 1 $PRED_RC
pred cfip_vt_validate_resolver "::1"; check_rc "resolver loopback v6 rejected" 1 $PRED_RC
pred cfip_vt_validate_resolver "fe80::1"; check_rc "resolver unscoped link-local rejected" 1 $PRED_RC
pred cfip_vt_validate_resolver "fe80::1%eth0"; check_rc "resolver scoped link-local accepted" 0 $PRED_RC
pred cfip_vt_validate_resolver "example.com"; check_rc "resolver hostname rejected" 1 $PRED_RC

# --- ucode runner handoff ------------------------------------------------------

if [[ -z "$UCODE_BIN" ]]; then
    echo "SKIP runner handoff: ucode binary not available"
    exit 0
fi

export CFIP_LIB_DIR="$LIB"
set +e
CFIP_OUT="$(printf '%s' '{"a":42}' | cfip_vt_vcli v-get a)"
CFIP_RC=$?
set -e
check_rc "vcli v-get exit" 0 $CFIP_RC
[[ "$CFIP_OUT" == "42" ]] || fail "vcli v-get value: $CFIP_OUT"

set +e
CFIP_OUT="$(printf '%s' '{"targets":[{"host":"x"}],"resolver":""}' | cfip_vt_cli vt-fingerprint)"
CFIP_RC=$?
set -e
check_rc "legacy cli vt-fingerprint still routes" 0 $CFIP_RC
[[ -n "$CFIP_OUT" ]] || fail "legacy cli fingerprint empty"

printf 'PASS cfip-validation shell: literals, alias/reserved rejection, resolver validation and runner handoff\n'
