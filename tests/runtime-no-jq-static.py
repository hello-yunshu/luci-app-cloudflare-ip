#!/usr/bin/env python3
"""Static check: runtime files must not execute, probe, or mention the legacy helper.

Scans every shell script under package/luci-app-cloudflare-ip/root, including
the cf-ip runtime helpers, /usr/bin/cf-ip-auto-v2, /usr/libexec/rpcd/cf_ip and
/etc/init.d/cf_ip, and also rejects the forbidden token in the rest of the
installed runtime tree. Shell comments are counted separately, but the runtime
tree has no remaining references; executable calls and dependency probes must
both be zero and any code reference fails the check.
"""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
RUNTIME = ROOT / "package/luci-app-cloudflare-ip/root"


def is_shell_script(path: Path) -> bool:
    if path.suffix == ".sh":
        return True
    try:
        head = path.read_bytes()[:128]
    except OSError:
        return False
    first = head.split(b"\n", 1)[0]
    return first.startswith((b"#!/bin/sh", b"#!/bin/bash", b"#!/usr/bin/env bash", b"#!/usr/bin/env sh"))


FILES = sorted(path for path in RUNTIME.rglob("*") if path.is_file() and is_shell_script(path))
ALL_FILES = sorted(path for path in RUNTIME.rglob("*") if path.is_file())

# Any non-comment reference to the legacy helper is a failure. These patterns
# label probes separately so the summary can distinguish probes from executable calls.
FORBIDDEN_TOKEN = "j" + "q"
FORBIDDEN_RE = re.compile(r"\b" + re.escape(FORBIDDEN_TOKEN) + r"\b")
PROBE_PATTERNS = (
    re.compile(r"\bcommand\s+-v\s+" + re.escape(FORBIDDEN_TOKEN) + r"\b"),
    re.compile(r"\bwhich\s+" + re.escape(FORBIDDEN_TOKEN) + r"\b"),
    re.compile(r"\btype\s+-[pP]?\s*" + re.escape(FORBIDDEN_TOKEN) + r"\b"),
    re.compile(r"\bhash\s+" + re.escape(FORBIDDEN_TOKEN) + r"\b"),
    re.compile(r"for\s+cmd_name\s+in\b[^;]*\b" + re.escape(FORBIDDEN_TOKEN) + r"\b"),
)


def strip_comment(line: str) -> str:
    """Remove a shell comment while respecting single/double quotes."""
    quote = None
    escaped = False
    for index, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if ch == "\\" and quote != "'":
            escaped = True
            continue
        if quote:
            if ch == quote:
                quote = None
            continue
        if ch in ("'", '"'):
            quote = ch
        elif ch == "#" and (index == 0 or line[index - 1] in " \t;&|("):
            return line[:index]
    return line


def main() -> int:
    failures = []
    comments = 0
    probes = 0
    for path in FILES:
        for number, raw in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
            if FORBIDDEN_RE.search(raw) is None:
                continue
            code = strip_comment(raw)
            if FORBIDDEN_RE.search(code) is None:
                comments += 1
                failures.append(f"{path.relative_to(ROOT)}:{number}: comment still mentions the legacy helper")
                continue
            if any(pattern.search(code) for pattern in PROBE_PATTERNS):
                probes += 1
                failures.append(f"{path.relative_to(ROOT)}:{number}: {raw.strip()}")
                continue
            failures.append(f"{path.relative_to(ROOT)}:{number}: {raw.strip()}")
    shell_files = set(FILES)
    for path in ALL_FILES:
        if path in shell_files:
            continue
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        for number, raw in enumerate(text.splitlines(), 1):
            if FORBIDDEN_RE.search(raw):
                failures.append(f"{path.relative_to(ROOT)}:{number}: {raw.strip()}")
    for line in failures:
        print("FORBIDDEN legacy helper reference:", line)
    executable = len(failures) - probes - comments
    print(f"runtime-no-legacy-static: files={len(FILES)} comments={comments} executable={executable} probe={probes}")
    return 1 if failures or probes or executable or comments else 0


if __name__ == "__main__":
    sys.exit(main())