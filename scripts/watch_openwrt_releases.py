#!/usr/bin/env python3
"""Repository adapter for luci-app-cloudflare-ip OpenWrt release updates.

Same-series updates add a test-only main package target (keeping historical
migration artifacts available) and add the matching Mark package rows for that
branch on every supported architecture. Mark is a default hard dependency, so
every main branch/format cell must keep complete Mark coverage; historical
branches are never dropped from the Mark matrix.
"""
from __future__ import annotations

import json
import re
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


@dataclass
class Plan:
    versions: list[str]
    main_additions: list[dict]
    mark_additions: list[dict]
    manual: list[str]


def version_key(value: str) -> tuple[int, ...]:
    if not re.fullmatch(r"v\d+\.\d+\.\d+", value):
        raise ValueError(f"invalid OpenWrt branch: {value!r}")
    return tuple(int(part) for part in value[1:].split("."))


def series(branch: str) -> str:
    return ".".join(branch[1:].split(".")[:2])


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
    mark_additions: list[dict] = []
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
            addition.pop("sdk_branch", None)
            addition.pop("sdk_swap", None)
            additions.append(addition)
        template_mark = [row for row in mark_rows if row["branch"] == template]
        if not template_mark:
            raise ValueError(f"Mark matrix lacks template branch {template}")
        for row in template_mark:
            addition = dict(row)
            addition["branch"] = branch
            addition.pop("sdk_branch", None)
            addition.pop("sdk_swap", None)
            mark_additions.append(addition)
        known.add(branch)
    versions = sorted(
        {row["branch"][1:] for row in additions},
        key=lambda value: tuple(int(part) for part in value.split(".")),
    )
    return Plan(versions=versions, main_additions=additions,
                mark_additions=mark_additions, manual=manual)


def apply(root: Path, main: dict, mark: dict, change: Plan) -> None:
    if not change.main_additions:
        return
    main_updated = json.loads(json.dumps(main))
    main_updated["targets"].extend(change.main_additions)
    (root / "contracts/package-artifacts.json").write_text(
        json.dumps(main_updated, indent=2) + "\n", encoding="utf-8")

    mark_updated = json.loads(json.dumps(mark))
    existing_mark = {(t["branch"], t["pkgtype"], t["arch"])
                     for t in mark_updated["targets"]}
    for addition in change.mark_additions:
        key = (addition["branch"], addition["pkgtype"], addition["arch"])
        if key in existing_mark:
            raise ValueError(f"duplicate Mark target addition: {key}")
        existing_mark.add(key)
    mark_updated["targets"].extend(change.mark_additions)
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
    for target in mark_updated["targets"]:
        version = target["branch"][1:]
        current = latest.get(target["pkgtype"])
        if current is None or tuple(int(p) for p in version.split(".")) > tuple(int(p) for p in current.split(".")):
            latest[target["pkgtype"]] = version
    release = root / ".github/workflows/release.yml"
    rel_text = release.read_text(encoding="utf-8")
    rel_text2 = re.sub(
        r"OpenWrt \d+\.\d+\.\d+ IPK and \d+\.\d+\.\d+ APK",
        f"OpenWrt {latest.get('ipk', '24.10.x')} IPK and {latest.get('apk', '25.12.x')} APK",
        rel_text,
    )
    if rel_text2 == rel_text:
        raise ValueError("Mark assets baseline line not found in release.yml")
    release.write_text(rel_text2, encoding="utf-8")


def detect(root: Path = ROOT, index: dict | None = None) -> dict:
    main, mark = load_registries(root)
    change = plan(index, main, mark)
    messages = [f"  {version}: main target and matching Mark matrix rows added" for version in change.versions]
    messages.extend(f"  {version}: new release series needs manual target review"
                    for version in change.manual)
    return {
        "changed": bool(change.versions),
        "versions": list(change.versions),
        "manual": list(change.manual),
        "messages": messages,
        "state": change,
    }


def write(root: Path, detection: dict) -> list[str]:
    change = detection["state"]
    if not change.main_additions:
        return []
    main, mark = load_registries(root)
    apply(root, main, mark, change)
    return [
        "contracts/package-artifacts.json",
        "contracts/mark-targets.json",
        "package/luci-app-cloudflare-ip/Makefile",
        "package/cloudflare-ip-mark/Makefile",
        ".github/workflows/release.yml",
    ]
