#!/usr/bin/env bash
# TEST_ONLY: sign the exact currently staged Packages.gz inside the isolated VM.
# Run on the MacBook; stdin is relayed through windows-ubuntu to the VM.
set -euo pipefail
ssh windows-ubuntu 'bash -s' <<'REMOTE'
set -euo pipefail
K=/mnt/storage/cfi-phase3-env/assets/cfi_ed25519
SSH=(ssh -i "$K" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p 12280 root@127.0.0.1)
D=/mnt/storage/cfi-rc-install/feed/TEST_ONLY/yun-openwrt-packages/24.10.8/x86_64
[ -f "$D/Packages.gz" ]
"${SSH[@]}" "cat >/tmp/index-to-sign-current.gz" <"$D/Packages.gz"
"${SSH[@]}" "usign -S -m /tmp/index-to-sign-current.gz -s /root/cfi-rc-install-test-only/key/test.secret -x /tmp/index-to-sign-current.sig && usign -V -m /tmp/index-to-sign-current.gz -p /usr/share/cf-ip/yun-openwrt-feed-usign.pub -x /tmp/index-to-sign-current.sig"
"${SSH[@]}" "cat /tmp/index-to-sign-current.sig" >"$D/Packages.sig"
sha256sum "$D/Packages.gz" "$D/Packages.sig"
REMOTE
