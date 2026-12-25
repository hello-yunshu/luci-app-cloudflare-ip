#!/usr/bin/env bash
# Every shipped file that carries a build-time version placeholder must be
# rewritten by the package Makefile; otherwise the installed file leaks
# @PKG_VERSION@ / @PKG_RELEASE@ / @PKG_FULL_VERSION@ to the router.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/package/luci-app-cloudflare-ip"
MAKEFILE="$PKG/Makefile"

covered="$(sed -n 's/.*for file in \(.*\); do.*/\1/p' "$MAKEFILE" | tr ' ' '\n' | sed '/^$/d')"
[ -n "$covered" ] || { echo 'package Makefile has no placeholder rewrite list' >&2; exit 1; }

found=0
while IFS= read -r path; do
    [ -n "$path" ] || continue
    rel="${path#"$PKG/"}"
    found=$((found + 1))
    if ! grep -Fxq "$rel" <<<"$covered"; then
        echo "placeholder file is not rewritten by package Makefile: $rel" >&2
        exit 1
    fi
done < <(grep -rlE '@PKG_(VERSION|RELEASE|FULL_VERSION)@' "$PKG/root" "$PKG/htdocs")

[ "$found" -gt 0 ] || { echo 'no version placeholder files found; contract scan is stale' >&2; exit 1; }
grep -Fxq 'root/usr/libexec/cf-ip/support.sh' <<<"$covered" || {
    echo 'support.sh must be covered by the package Makefile placeholder rewrite' >&2
    exit 1
}
echo "package placeholder rewrite contract passed ($found files)"
