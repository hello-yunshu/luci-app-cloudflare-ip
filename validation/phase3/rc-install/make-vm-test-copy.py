#!/usr/bin/env python3
"""Create a clearly marked TEST_ONLY copy of mark-install.sh for an isolated guest.

The copy keeps every product behaviour (scope, token, lock, signature, hash, ABI,
permissions, version/arch, space, safety policy, CFST/HTTPS/transaction logic).
Only the trust root and the fixed source address may differ, plus an explicit
TEST_ONLY marker. The space limit is never changed here: the guest overlay is
grown instead.

Usage:
  make-vm-test-copy.py --key-id ID --key-sha256 SHA --feed-host HOST \
      --feed-root ROOT [--ca-cert PATH] [--out FILE]
"""
import argparse
import difflib
import hashlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]

parser = argparse.ArgumentParser()
parser.add_argument("--key-id", required=True)
parser.add_argument("--key-sha256", required=True)
parser.add_argument("--feed-host", required=True)
parser.add_argument("--feed-root", required=True)
parser.add_argument("--ca-cert", default="")
parser.add_argument("--out", default="")
args = parser.parse_args()

src = ROOT / "package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh"
out = Path(args.out) if args.out else Path(__file__).resolve().parent / "raw/mark-install.TEST_ONLY.sh"
text = src.read_text()

replacements = {
    'CFIP_MARK_KEY_ID="e58db45ab792599d"':
        f'CFIP_MARK_KEY_ID="{args.key_id}" # TEST_ONLY',
    'CFIP_MARK_IPK_KEY_SHA256="0aba6fd7125bc4f66226104e88e7decd288246864c7e47a3751ac8d1030fe714"':
        f'CFIP_MARK_IPK_KEY_SHA256="{args.key_sha256}" # TEST_ONLY',
    'CFIP_MARK_FEED_HOST="hello-yunshu.github.io"':
        f'CFIP_MARK_FEED_HOST="{args.feed_host}" # TEST_ONLY',
    'CFIP_MARK_FEED_ROOT="https://hello-yunshu.github.io/yun-openwrt-packages"':
        f'CFIP_MARK_FEED_ROOT="{args.feed_root}" # TEST_ONLY',
    '"yun-signed-feed",sourceBase':
        '"TEST_ONLY-signed-feed",sourceBase',
}
if args.ca_cert:
    replacements["--proto '=https' --connect-timeout 10"] = (
        f"--proto '=https' --cacert {args.ca_cert} --connect-timeout 10")

for old, new in replacements.items():
    if text.count(old) != 1:
        raise SystemExit(f"expected exactly one match: {old}")

new_text = text
for old, new in replacements.items():
    new_text = new_text.replace(old, new)
header = "# TEST_ONLY: isolated guest copy. Test trust root and test source only.\n"
new_text = header + new_text
out.parent.mkdir(parents=True, exist_ok=True)
out.write_text(new_text)

diff = list(difflib.unified_diff(text.splitlines(), new_text.splitlines(), "product", "test-only", lineterm=""))
changed = [line for line in diff
           if line[:1] in "+-" and not line.startswith(("+++", "---"))]
unexpected = []
for line in changed:
    body = line[1:]
    if body == header.strip():
        continue
    if any(old in body or new in body for old, new in replacements.items()):
        continue
    unexpected.append(line)
print("source_sha256", hashlib.sha256(src.read_bytes()).hexdigest())
print("test_copy", out)
print("test_copy_sha256", hashlib.sha256(out.read_bytes()).hexdigest())
print("changed_lines", len(changed))
print("expected_changed_lines", 1 + 2 * len(replacements))
print("unexpected_diff_lines", len(unexpected))
for line in unexpected:
    print(line)
if unexpected:
    raise SystemExit("TEST_ONLY copy differs outside the allow list")
