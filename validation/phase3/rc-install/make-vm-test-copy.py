#!/usr/bin/env python3
"""Create a clearly marked VM-only diagnostic copy; never edits product source."""
from pathlib import Path
import hashlib

ROOT = Path(__file__).resolve().parents[3]
src = ROOT / "package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh"
out = Path(__file__).resolve().parent / "raw/mark-install.TEST_ONLY.sh"
text = src.read_text()
replacements = {
    'CFIP_MARK_KEY_ID="e58db45ab792599d"':
        'CFIP_MARK_KEY_ID="c47e473e0c161c48" # TEST_ONLY',
    'CFIP_MARK_IPK_KEY_SHA256="0aba6fd7125bc4f66226104e88e7decd288246864c7e47a3751ac8d1030fe714"':
        'CFIP_MARK_IPK_KEY_SHA256="6d16dbd0f14ee8ca5576430fb1ea44e523b76423c998037b718e3821593d8a59" # TEST_ONLY',
    'CFIP_MARK_FEED_HOST="hello-yunshu.github.io"':
        'CFIP_MARK_FEED_HOST="10.0.2.2" # TEST_ONLY',
    'CFIP_MARK_FEED_ROOT="https://hello-yunshu.github.io/yun-openwrt-packages"':
        'CFIP_MARK_FEED_ROOT="https://10.0.2.2:8443/TEST_ONLY/yun-openwrt-packages" # TEST_ONLY',
    'CFIP_MARK_MAX_PACKAGE_BYTES=16777216':
        'CFIP_MARK_MAX_PACKAGE_BYTES=4194304 # TEST_ONLY conservative overlay preflight; actual IPK 3017511 bytes',
    "--proto '=https' --connect-timeout 10":
        "--proto '=https' --cacert /root/cfi-rc-install-test-only/feed-ca.crt --connect-timeout 10",
    '"yun-signed-feed",sourceBase':
        '"TEST_ONLY-signed-feed",sourceBase',
}
for old, new in replacements.items():
    if text.count(old) != 1:
        raise SystemExit(f"expected exactly one match: {old}")
    text = text.replace(old, new)
header = "# TEST_ONLY: isolated HomeProxy VM diagnostic copy. Not production trust/feed.\n"
text = header + text
out.parent.mkdir(parents=True, exist_ok=True)
out.write_text(text)
print("source_sha256", hashlib.sha256(src.read_bytes()).hexdigest())
print("test_copy", out)
print("test_copy_sha256", hashlib.sha256(out.read_bytes()).hexdigest())
