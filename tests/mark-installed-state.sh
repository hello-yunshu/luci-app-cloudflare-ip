#!/usr/bin/env bash
# Installed-component state must be independent of online feed installation
# eligibility. A component present on a platform without a matching feed entry
# still reports installed/version and is usable by runtime preflight; the
# platform flag only governs repair/install for a missing component.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
lib="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
tmp="$(mktemp -d)"
trap 'test -n "$tmp" && test "$tmp" != / && rm -rf -- "$tmp"' EXIT
export CFIP_MARK_RUNTIME_DIR="$tmp/runtime" CFIP_MARK_KEY_DIR="$tmp/keys" CFIP_LIB_DIR="$tmp/lib"
export CFIP_DP_MODE=mark CFIP_DP_PROVEN=false CFIP_BYPASS_PROXY=1
export CFIP_DP_MARK_ANALYSIS_JSON='{"applicability":"candidate_verified","reasonCode":"candidate_verified","value":255,"mask":255,"checkedCount":1,"totalCount":1,"scopeComplete":true}'
export CFIP_DP_SCOPE_JSON='["104.16.1.1"]'
mkdir -p "$CFIP_MARK_RUNTIME_DIR" "$CFIP_MARK_KEY_DIR" "$tmp/lib"
printf '#!/bin/sh\nexit 0\n' >"$tmp/lib/cfip-mark-curl"; printf '#!/bin/sh\nexit 0\n' >"$tmp/lib/cfst-mark"
chmod +x "$tmp/lib/cfip-mark-curl" "$tmp/lib/cfst-mark"
printf '%s\n' '{"executorAbi":1,"cfstVersion":"v2.3.5-cfi-mark"}' >"$tmp/lib/mark-exec-compat.json"
# shellcheck source=/dev/null
source "$lib/common.sh"
# shellcheck source=/dev/null
source "$lib/mark-install.sh"
fail=0
check() { if [[ "$3" == "$2" ]]; then printf 'ok %s\n' "$1"; else printf 'FAIL %s expected=<%s> actual=<%s>\n' "$1" "$2" "$3"; fail=$((fail+1)); fi; }
json_get() {
    python3 -c 'import json,sys
value=json.loads(sys.argv[1])
for key in sys.argv[2].split("."):
    value=value[int(key)] if isinstance(value,list) else value[key]
print("true" if value is True else "false" if value is False else "" if value is None else json.dumps(value,separators=(",",":"),ensure_ascii=False) if isinstance(value,(dict,list)) else value)' "$1" "$2"
}

# Simulate a supported local install environment, but an unsupported/missing
# online installation feed (platformSupported=false).
cfip_mark_detect_environment() { CFIP_MARK_FORMAT=ipk; CFIP_MARK_ARCH=x86_64; CFIP_MARK_RELEASE=24.10.5; return 0; }
cfip_mark_platform() { return 1; }
cfip_mark_pending_config() { return 0; }
cfip_mark_trust_anchor_ok() { return 0; }
cfip_mark_installed_version() { printf '3.1.0-r1'; }
cap="$(cfip_mark_capability_json)"
check installed-component installed "$(json_get "$cap" component)"
check installed-version 3.1.0-r1 "$(json_get "$cap" installedVersion)"
check platform-still-false false "$(json_get "$cap" platformSupported)"
check installed-not-repair-eligible false "$(json_get "$cap" installEligible)"
check local-release 24.10.5 "$(json_get "$cap" openwrtRelease)"

# Installed-version lookup itself detects the environment when the caller has
# not pre-populated CFIP_MARK_FORMAT (e.g. ensure/status paths).
# Restore the original implementation after sourcing again.
# shellcheck source=/dev/null
source "$lib/mark-install.sh"
cfip_mark_platform() { return 1; }
cfip_mark_pending_config() { return 0; }
cfip_mark_trust_anchor_ok() { return 0; }
rm -f "$tmp/detect-called"
cfip_mark_detect_environment() { : >"$tmp/detect-called"; CFIP_MARK_FORMAT=ipk; CFIP_MARK_ARCH=x86_64; CFIP_MARK_RELEASE=24.10.5; return 0; }
CFIP_MARK_FORMAT=""
mkdir -p "$tmp/bin"
cat >"$tmp/bin/opkg" <<'SH'
#!/bin/sh
case "$1" in
  status) printf 'Package: cloudflare-ip-mark-exec\nVersion: 3.1.0-r1\n' ;;
  print-architecture) printf 'arch x86_64 10\n' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$tmp/bin/opkg"
out="$(PATH="$tmp/bin:$PATH" cfip_mark_installed_version)"
[[ -e "$tmp/detect-called" ]] && check detect-invoked true true || check detect-invoked true false
check detected-version 3.1.0-r1 "$out"

# A genuinely absent component on an unsupported online platform still has no
# installed state, but remains distinguishable from "unknown".
cfip_mark_installed_version() { printf ''; }
cfip_mark_platform() { return 1; }
CFIP_LIB_DIR="$tmp/absent"; mkdir -p "$CFIP_LIB_DIR"
CFIP_MARK_CURL_BIN="$CFIP_LIB_DIR/cfip-mark-curl" CFIP_MARK_CFST_BIN="$CFIP_LIB_DIR/cfst-mark"
cap="$(cfip_mark_capability_json)"
check absent-component absent "$(json_get "$cap" component)"
check absent-platform-false false "$(json_get "$cap" platformSupported)"

if (( fail > 0 )); then printf 'FAILED: %d\n' "$fail" >&2; exit 1; fi
printf 'PASS Mark installed-state decoupled from online install eligibility\n'
