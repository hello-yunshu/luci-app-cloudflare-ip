#!/usr/bin/env bash
# Contract for the signed-feed metadata the installer consumes.
#
# Real OpenWrt indexes carry `SHA256sum:` (scripts/ipkg-make-index.sh) and
# opkg verifies Packages.sig against the decompressed index. A parser that
# only knew `SHA256:` produced package_hash_invalid for every real feed, and a
# verifier that signed/checked the .gz produced source_signature_invalid.
set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
lib="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cat >"$work/Packages" <<'EOF'
Package: cloudflare-ip-mark-exec
Version: 3.1.0-r1
Depends: libc, libcurl4
Provides: cfip-mark-exec-abi-1
Architecture: x86_64
Filename: cloudflare-ip-mark-exec_3.1.0-r1_x86_64.ipk
Size: 3017511
SHA256sum: 04d362aeb20d1940c5864c7ad94717fd768b1dedd8fdce305fea585e283f40e2
Description: Required CFI Mark dependency executables
 multi-line description
EOF

parsed="$(CFIP_MARK_PACKAGE=cloudflare-ip-mark-exec CFIP_MARK_ARCH=x86_64 bash -c '
    . "$1" >/dev/null 2>&1
    cfip_mark_parse_ipk_index "$2"' _ "$lib" "$work/Packages")"

IFS=$'\t' read -r version filename sha size provides _ <<<"$parsed"
[ "$version" = 3.1.0-r1 ] || { echo "FAIL version=$version"; exit 1; }
[ "$sha" = 04d362aeb20d1940c5864c7ad94717fd768b1dedd8fdce305fea585e283f40e2 ] || { echo "FAIL sha=$sha"; exit 1; }
[ "$size" = 3017511 ] || { echo "FAIL size=$size"; exit 1; }
[ "$provides" = cfip-mark-exec-abi-1 ] || { echo "FAIL provides=$provides"; exit 1; }

case ",$provides," in
    *",cfip-mark-exec-abi-1,"*) ;;
    *) echo "FAIL abi match"; exit 1 ;;
esac

# The verifier must sign/check the decompressed index, like opkg does.
grep -q 'gzip -dc "\$compressed"' "$lib" || { echo "FAIL no decompressed index"; exit 1; }
grep -q 'usign -V -m "\$work/Packages"' "$lib" || { echo "FAIL signature not checked on plain index"; exit 1; }
if grep -q 'usign -V -m "\$compressed"' "$lib"; then
    echo "FAIL signature still checked on the gz index"; exit 1
fi

echo "signed-feed index metadata contract passed"
