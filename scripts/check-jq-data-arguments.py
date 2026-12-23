#!/usr/bin/env python3
"""Reject jq-regex-only calls and common unbounded jq argument patterns.

OpenWrt's jq is built without ONIGURUMA, so jq's regex functions fail at
runtime. sub/gsub are valid awk functions and are left to the runtime wrapper
in tests/jq-portable-runtime.sh; the remaining jq-only names are checked here.
"""

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1] / "package"
JQ_REGEX_ONLY = re.compile(r"\b(?:test|capture|scan|splits)\s*\(")
ARG = re.compile(
    r'--arg(?:json)?\s+(\w+)\s+"\$(?:'
    r'\((cat|tail)\s|'
    r'(\w+)(?="))'
)
GROWING = {
    "_log", "content", "history", "prefix_history", "colo_history",
    "evidence", "persisted", "runs", "status", "inspect", "probed",
}
# Existing call sites that still need individual review. Counts prevent adding
# new calls with the same file/argument pair without making that choice visible.
LEGACY_FILE_ARGUMENTS = {
    ("cf-ip-auto-v2", "sources"): 1,
    ("hosts.sh", "domains"): 3,
    ("candidate-rill.sh", "outcome"): 1,
    ("candidate-rill.sh", "original"): 1,
    ("openclash-readback.sh", "row"): 2,
    ("transaction.sh", "sections"): 1,
    ("adaptive-measurement.sh", "audit"): 1,
}

def main():
    remaining = LEGACY_FILE_ARGUMENTS.copy()
    failed = False
    for path in sorted(ROOT.glob("*/root/**/*")):
        if not path.is_file():
            continue
        data = path.read_bytes()
        if not data.startswith(b"#!") or b"sh" not in data.splitlines()[0]:
            continue
        for number, line in enumerate(data.decode().splitlines(), 1):
            if line.lstrip().startswith("#"):
                continue
            match = JQ_REGEX_ONLY.search(line)
            if match:
                print(f"{path.relative_to(ROOT.parent)}:{number}: {match.group().strip()} requires ONIGURUMA, unavailable in OpenWrt jq")
                failed = True
            for name, reader, variable in ARG.findall(line):
                key = path.name, name
                if reader and remaining.get(key, 0) > 0:
                    remaining[key] -= 1
                elif reader or variable in GROWING:
                    print(f"{path.relative_to(ROOT.parent)}:{number}: pass {name} to jq via stdin or a file")
                    failed = True
    return int(failed)

if __name__ == "__main__":
    raise SystemExit(main())
