#!/usr/bin/env bash
# TEST_ONLY: build a signed-index input directory from the exact Mark IPK.
# This does not use or claim the production Yun signing key.
set -euo pipefail
E=/mnt/storage/cfi-rc-install
IPK=/mnt/storage/cfi-phase3-artifacts/mark-apk/final-matrix/ipk-x86_64/cloudflare-ip-mark-exec_3.1.0-r1_x86_64.ipk
D="$E/feed/TEST_ONLY/yun-openwrt-packages/24.10.8/x86_64"
mkdir -p "$D"
cp -f "$IPK" "$D/"
sha256sum "$IPK" | awk '{print $1}' >"$E/work/mark-ipk.sha256"
tar -xOzf "$IPK" ./control.tar.gz >"$E/work/mark-control.tar.gz"
if tar -tzf "$E/work/mark-control.tar.gz" | grep -q '^\./control$'; then
  tar -xOzf "$E/work/mark-control.tar.gz" ./control >"$E/work/mark-control"
else
  tar -xOzf "$E/work/mark-control.tar.gz" control >"$E/work/mark-control"
fi
{
  cat "$E/work/mark-control"
  printf 'Filename: %s\n' "$(basename "$IPK")"
  printf 'Size: %s\n' "$(wc -c <"$IPK" | tr -d ' ')"
  printf 'SHA256: %s\n' "$(cat "$E/work/mark-ipk.sha256")"
  printf '\n'
} >"$E/work/Packages.good"
cp "$E/work/Packages.good" "$E/work/Packages.bad-hash"
sed -i -E 's/^SHA256: [0-9a-fA-F]{64}$/SHA256: 0000000000000000000000000000000000000000000000000000000000000000/' "$E/work/Packages.bad-hash"
gzip -n -9 -c "$E/work/Packages.good" >"$E/work/Packages.good.gz"
gzip -n -9 -c "$E/work/Packages.bad-hash" >"$E/work/Packages.bad-hash.gz"
cp "$E/work/Packages.good.gz" "$D/Packages.good.gz"
cp "$E/work/Packages.bad-hash.gz" "$D/Packages.bad-hash.gz"
cp "$E/work/Packages.good" "$D/Packages.good"
cp "$E/work/Packages.bad-hash" "$D/Packages.bad-hash"
# Initial active index is the deliberate hash-failure variant.
cp "$E/work/Packages.bad-hash.gz" "$D/Packages.gz"
echo "TEST_ONLY feed staged: $D"
grep -E '^(Package|Version|Architecture|Provides|Depends|Filename|Size|SHA256):' "$E/work/Packages.good"
