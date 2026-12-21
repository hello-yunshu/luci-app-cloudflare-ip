#!/usr/bin/env python3
"""Detect new OpenWrt stable releases and qualify them through a PR.

Same-series updates add a test-only main package target (keeping historical
migration artifacts available) and replace the current Mark release matrix for
that package manager so release asset counts stay stable. New series are never
guessed and are reported for manual target review.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import urllib.request
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))

DEFAULT_VERSIONS_URL = "https://downloads.openwrt.org/.versions.json"


@dataclass
class Plan:
    versions: list[str]
    main_additions: list[dict]
    mark_replacements: dict[str, str]
    manual: list[str]


def version_key(value: str) -> tuple[int, ...]:
    if not re.fullmatch(r"v\d+\.\d+\.\d+", value):
        raise ValueError(f"invalid OpenWrt branch: {value!r}")
    return tuple(int(part) for part in value[1:].split("."))


def series(branch: str) -> str:
    return ".".join(branch[1:].split(".")[:2])


def fetch_versions(url: str = DEFAULT_VERSIONS_URL) -> dict:
    with urllib.request.urlopen(url, timeout=30) as response:
        data = json.load(response)
    if not isinstance(data, dict):
        raise ValueError("versions index is not a JSON object")
    return data


def stable_versions(index: dict) -> list[str]:
    versions = []
    for key in ("stable_version", "oldstable_version"):
        value = index.get(key)
        if not isinstance(value, str) or not re.fullmatch(r"\d+\.\d+\.\d+", value):
            continue
        if value not in versions:
            versions.append(value)
    if not versions:
        raise ValueError("versions index contains no stable_version/oldstable_version")
    return versions


def load_registries(root: Path = ROOT) -> tuple[dict, dict]:
    main = json.loads((root / "contracts/package-artifacts.json").read_text(encoding="utf-8"))
    mark = json.loads((root / "contracts/mark-targets.json").read_text(encoding="utf-8"))
    return main, mark


def plan(index: dict, main: dict, mark: dict) -> Plan:
    main_rows = main.get("targets", [])
    mark_rows = mark.get("targets", [])
    known = {row["branch"] for row in main_rows} | {row["branch"] for row in mark_rows}
    additions: list[dict] = []
    replacements: dict[str, str] = {}
    manual: list[str] = []
    for version in stable_versions(index):
        branch = f"v{version}"
        if branch in known:
            continue
        same_series = sorted(
            {row["branch"] for row in main_rows if series(row["branch"]) == series(branch)},
            key=version_key,
        )
        if not same_series:
            manual.append(version)
            continue
        template = same_series[-1]
        template_rows = [row for row in main_rows if row["branch"] == template]
        for row in template_rows:
            addition = dict(row)
            addition["branch"] = branch
            addition["public"] = False
            addition["sdk_branch"] = row.get("sdk_branch", template)
            addition["sdk_swap"] = True
            additions.append(addition)
        replacements.setdefault(template, branch)
        known.add(branch)
    versions = sorted(
        {row["branch"][1:] for row in additions},
        key=lambda value: tuple(int(part) for part in value.split(".")),
    )
    return Plan(versions=versions, main_additions=additions,
                mark_replacements=replacements, manual=manual)


def apply(root: Path, main: dict, mark: dict, change: Plan) -> None:
    if not change.main_additions:
        return
    main_updated = json.loads(json.dumps(main))
    main_updated["targets"].extend(change.main_additions)
    (root / "contracts/package-artifacts.json").write_text(
        json.dumps(main_updated, indent=2) + "\n", encoding="utf-8")

    mark_updated = json.loads(json.dumps(mark))
    new_targets = []
    for target in mark_updated["targets"]:
        old = target["branch"]
        if old in change.mark_replacements:
            new = change.mark_replacements[old]
            updated = dict(target)
            updated["branch"] = new
            updated["sdk_branch"] = target.get("sdk_branch", old)
            updated["sdk_swap"] = True
            new_targets.append(updated)
        else:
            new_targets.append(target)
    mark_updated["targets"] = new_targets
    (root / "contracts/mark-targets.json").write_text(
        json.dumps(mark_updated, indent=2) + "\n", encoding="utf-8")

    for name in ("luci-app-cloudflare-ip", "cloudflare-ip-mark"):
        makefile = root / "package" / name / "Makefile"
        text = makefile.read_text(encoding="utf-8")
        match = re.search(r"^PKG_RELEASE:=([1-9][0-9]*)\s*$", text, re.M)
        if not match:
            raise ValueError(f"PKG_RELEASE not found in {name} Makefile")
        updated = text[:match.start()] + f"PKG_RELEASE:={int(match.group(1)) + 1}" + text[match.end():]
        makefile.write_text(updated, encoding="utf-8")

    latest = {}
    for target in new_targets:
        version = target["branch"][1:]
        current = latest.get(target["pkgtype"])
        if current is None or tuple(int(p) for p in version.split(".")) > tuple(int(p) for p in current.split(".")):
            latest[target["pkgtype"]] = version
    release = root / ".github/workflows/release.yml"
    rel_text = release.read_text(encoding="utf-8")
    rel_text2 = re.sub(
        r"OpenWrt 24\.10\.\d+ IPK and 25\.12\.\d+ APK",
        f"OpenWrt {latest.get('ipk', '24.10.x')} IPK and {latest.get('apk', '25.12.x')} APK",
        rel_text,
    )
    if rel_text2 == rel_text:
        raise ValueError("Mark assets baseline line not found in release.yml")
    release.write_text(rel_text2, encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--versions-file")
    parser.add_argument("--versions-url", default=DEFAULT_VERSIONS_URL)
    parser.add_argument("--write", action="store_true")
    parser.add_argument("--github-output")
    args = parser.parse_args()
    index = (json.loads(Path(args.versions_file).read_text(encoding="utf-8"))
             if args.versions_file else fetch_versions(args.versions_url))
    main_reg, mark_reg = load_registries(ROOT)
    change = plan(index, main_reg, mark_reg)
    print(f"OpenWrt series candidates: {change.versions or 'none'}")
    for version in change.versions:
        print(f"  {version}: main target added; Mark matrix advanced")
    for version in change.manual:
        print(f"  {version}: new release series needs manual target review")
    if args.write and change.main_additions:
        apply(ROOT, main_reg, mark_reg, change)
    if args.github_output:
        with open(args.github_output, "a", encoding="utf-8") as handle:
            handle.write(f"changed={'true' if change.versions else 'false'}\n")
            handle.write(f"versions={','.join(change.versions)}\n")
            handle.write(f"manual={','.join(change.manual)}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())