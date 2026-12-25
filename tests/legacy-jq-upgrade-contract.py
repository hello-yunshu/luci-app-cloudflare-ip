#!/usr/bin/env python3
"""Contract: keep the legacy upgrade bridge while r<=4 packages can be upgraded.

Releases up to r4 call /etc/init.d/cf_ip stop from prerm-pkg, and their
cf-ip-auto helper requires the legacy JSON helper at that point.  opkg removes
auto-installed orphan dependencies (including that helper) before running the
old prerm, which made a real r4 -> r5 upgrade fail.  The current recipe must
therefore keep the transitional dependency and document why it is present,
while the installed runtime tree must remain free of the helper.
"""
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
MAIN_MAKEFILE = ROOT / "package/luci-app-cloudflare-ip/Makefile"
MARK_MAKEFILE = ROOT / "package/cloudflare-ip-mark/Makefile"
README = ROOT / "README.md"
README_EN = ROOT / "README.en.md"

main_text = MAIN_MAKEFILE.read_text(encoding="utf-8")
depends_line = next(
    (line for line in main_text.splitlines() if line.startswith("DEPENDS:=")),
    "",
)
assert "+jq" in depends_line.split(), (
    "main package must retain the transitional +jq dependency for r<=4 -> r6 upgrades: "
    + depends_line
)
mark_depends = [
    line for line in MARK_MAKEFILE.read_text(encoding="utf-8").splitlines()
    if line.startswith("DEPENDS:=")
]
assert not any("+jq" in line.split() for line in mark_depends), mark_depends

transition_block = main_text.split("DEPENDS:=+", 1)[0]
for needle in ("Transitional upgrade dependency", "r<=4", "prerm", "0.0.x", "0.1"):
    assert needle in transition_block, f"missing transitional upgrade rationale: {needle}"

# Upgrading both packages matches the documented Yun feed path and keeps the
# main package and Mark component on one release.
for text, commands in (
    (README.read_text(encoding="utf-8"), (
        "opkg update && opkg upgrade luci-app-cloudflare-ip cloudflare-ip-mark-exec",
        "apk update && apk upgrade",
        "下一个 0.1",
    )),
    (README_EN.read_text(encoding="utf-8"), (
        "opkg update && opkg upgrade luci-app-cloudflare-ip cloudflare-ip-mark-exec",
        "apk add --upgrade luci-app-cloudflare-ip cloudflare-ip-mark-exec",
        "next 0.1",
    )),
):
    for command in commands:
        assert command in text, f"missing documented upgrade command: {command}"

result = subprocess.run(
    [sys.executable, "-B", str(ROOT / "tests/runtime-no-jq-static.py")],
    cwd=ROOT,
    text=True,
    capture_output=True,
)
if result.returncode != 0:
    sys.stdout.write(result.stdout)
    sys.stderr.write(result.stderr)
    raise SystemExit(result.returncode)

print("PASS legacy r<=4 upgrade bridge and zero-jq runtime contract")