#!/usr/bin/env python3
"""Single qualification predicate shared by CI evidence and release promotion."""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
from package_identity import (
    MARK_ABI, MARK_CFST_VERSION, MARK_NAME, MARK_PROVIDES,
    build_version, mark_source_contract, mark_targets, source, validate_metadata,
)
from qualification_jobs import require_success
from migration_matrix import validate as validate_migration_matrices

HEX40 = re.compile(r"^[0-9a-fA-F]{40}$")
HEX64 = re.compile(r"^[0-9a-fA-F]{64}$")


def fail(message: str) -> int:
    print(f"qualification evidence invalid: {message}", file=sys.stderr)
    return 1


def require(value: object, condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def validate_mark_assets(manifest: dict, commit: str, run_id: int, run_attempt: int,
                         authority: dict, root: Path | None = None) -> None:
    def need(condition: bool, message: str) -> None:
        if not condition:
            raise ValueError(message)
    root = root or Path(__file__).resolve().parents[1]
    expected_targets = mark_targets(root)
    expected = {(t['pkgtype'], t['arch'], t['packageArch']): t for t in expected_targets}
    assets = manifest.get('markAssets')
    need(isinstance(assets, list), 'markAssets must be an array')
    need(len(assets) == len(expected_targets),
         f'release must bind exactly {len(expected_targets)} Mark targets')
    source_contract = mark_source_contract(root)
    recorded_contract = manifest.get('markContract')
    need(recorded_contract == source_contract,
         'Mark source/ABI/trust contract differs from reviewed source authority')
    seen = set()
    for asset in assets:
        need(isinstance(asset, dict), 'Mark asset must be an object')
        need(isinstance(asset.get('sha256'), str) and bool(HEX64.fullmatch(asset['sha256'])),
             'invalid Mark asset sha256')
        need(type(asset.get('size')) is int and asset['size'] > 0, 'invalid Mark asset size')
        need(asset.get('commit') == commit, 'Mark asset commit does not match qualification SHA')
        need(asset.get('runId') == run_id and type(asset['runId']) is int,
             'Mark asset run ID does not match qualification run')
        need(asset.get('runAttempt') == run_attempt and type(asset['runAttempt']) is int,
             'Mark asset run attempt does not match qualification attempt')
        target = asset.get('target')
        need(isinstance(target, dict), 'Mark target missing')
        key = (target.get('pkgtype'), target.get('arch'), target.get('packageArch'))
        need(key in expected, 'unknown Mark build target')
        need(key not in seen, 'duplicate Mark target')
        seen.add(key)
        need(target.get('branch') == expected[key]['branch'], 'Mark target OpenWrt branch mismatch')
        fmt = key[0]
        expected_artifact = f'{MARK_NAME}-{fmt}-{expected[key]["branch"]}-{key[1]}'
        path = asset.get('path')
        need(isinstance(path, str) and path and '\\' not in path, 'invalid Mark asset path')
        need(not path.startswith('/') and all(part not in ('', '.', '..') for part in path.split('/')),
             'unsafe Mark asset path')
        need(path.startswith(expected_artifact + '/'),
             'Mark evidence path does not belong to its exact target artifact')
        need(path not in {a.get('path') for a in assets if a is not asset}, 'duplicate Mark path')
        meta = asset.get('package')
        need(isinstance(meta, dict), 'Mark package metadata missing')
        expected_version = build_version(authority['version'], fmt)
        expected_raw = f'{expected_version}-r{authority["release"]}'
        need(meta.get('name') == MARK_NAME and meta.get('format') == fmt,
             'wrong Mark package name/format')
        need(meta.get('version') == expected_version and meta.get('release') == authority['release']
             and meta.get('packageVersion') == expected_raw,
             'Mark package version differs from source authority')
        need(meta.get('architecture') == key[2], 'Mark package architecture mismatch')
        expected_filename = (f'{MARK_NAME}_{expected_raw}_{key[2]}.ipk'
                             if fmt == 'ipk' else f'{MARK_NAME}-{expected_raw}.apk')
        need(meta.get('packageFilename') == expected_filename,
             'Mark original package filename mismatch')
        need(path == f'{expected_artifact}/{expected_filename}',
             'Mark evidence path must identify the unique original package')
        expected_release_name = (expected_filename if fmt == 'ipk'
                                 else f'{MARK_NAME}-{expected_raw}-{key[2]}.apk')
        need(asset.get('releaseName') == expected_release_name,
             'Mark flat release asset name mismatch')
        provides = meta.get('provides')
        need(isinstance(provides, list) and MARK_PROVIDES in provides,
             f'Mark package does not provide {MARK_PROVIDES}')
        dependencies = meta.get('dependencies')
        need(isinstance(dependencies, list) and any('libcurl' in item for item in dependencies),
             'Mark package libcurl dependency missing from evidence')
        compat = asset.get('compatibility')
        need(compat == {'schemaVersion': 1, 'executorAbi': MARK_ABI,
                        'cfstVersion': MARK_CFST_VERSION},
             'Mark compatibility manifest mismatch')
        verification = asset.get('verification')
        need(isinstance(verification, dict)
             and verification.get('packageBytes') == 'PASS'
             and verification.get('packageMetadata') == 'PASS'
             and verification.get('targetInstallation') == 'NOT_RUN'
             and verification.get('targetExecution') == 'NOT_RUN',
             'Mark verification scope must not claim target installation/execution')
    need(seen == set(expected), 'Mark target matrix incomplete')


def validate(
    manifest: dict,
    expected_commit: str | None,
    require_assets: int | None,
    require_release_eligible: bool = False,
    expected_run_id: int | None = None,
    contract_path: Path | None = None,
    expected_run_attempt: int | None = None,
) -> None:
    require(manifest, isinstance(manifest, dict), "manifest must be an object")
    if require_release_eligible:
        require(expected_commit, isinstance(expected_commit, str) and bool(HEX40.fullmatch(expected_commit)), "strict release validation requires the exact expected commit SHA")
        require(expected_run_id, isinstance(expected_run_id, int) and not isinstance(expected_run_id, bool) and expected_run_id > 0, "strict release validation requires the exact positive source workflow run ID")
    if require_release_eligible:
        require(expected_run_attempt, type(expected_run_attempt) is int and expected_run_attempt > 0, "strict release validation requires the exact positive source workflow run attempt")
        attempt = manifest.get("runAttempt")
        require(attempt, type(attempt) is int and attempt > 0, "runAttempt must be a positive integer")
        require(attempt, attempt == expected_run_attempt, "manifest runAttempt does not match the source qualification workflow attempt")
    require(manifest.get("schemaVersion"), manifest.get("schemaVersion") == 1, "schemaVersion must be 1")
    commit = manifest.get("commit")
    require(commit, isinstance(commit, str) and bool(HEX40.fullmatch(commit)), "commit must be a 40-digit SHA")
    if expected_commit is not None:
        require(commit, commit == expected_commit, "manifest commit does not match expected exact SHA")
    eligible = manifest.get("releaseEligible")
    require(eligible, isinstance(eligible, bool), "releaseEligible must be boolean")
    require(manifest.get("qualificationState"), isinstance(manifest.get("qualificationState"), str), "qualificationState missing")
    if require_release_eligible:
        require(eligible, eligible is True, "releaseEligible must be true")
        require(manifest.get("qualificationState"), manifest.get("qualificationState") == "automated-qualification", "qualificationState is not automated-qualification")
        run_id = manifest.get("runId")
        require(run_id, isinstance(run_id, int) and not isinstance(run_id, bool) and run_id > 0, "runId must be a positive integer")
        if expected_run_id is not None:
            require(run_id, run_id == expected_run_id, "manifest runId does not match the source qualification workflow run")
    if not eligible:
        require(require_release_eligible, not require_release_eligible, "releaseEligible is false")
        return
    require(manifest.get("qualificationState"), manifest["qualificationState"] == "automated-qualification", "qualificationState is not automated-qualification")
    require_success(manifest.get("jobs"))
    migration = manifest.get("packageMigration")
    require(migration, isinstance(migration, dict), "package migration evidence missing")
    require(migration.get("legacyVersion"), migration.get("legacyVersion") == "2.6.0-r2", "wrong legacy package version")
    require(migration.get("sourceTag"), migration.get("sourceTag") == "v2.6.0-2", "wrong migration source tag")
    require(migration.get("sourceSHA"), isinstance(migration.get("sourceSHA"), str) and bool(HEX40.fullmatch(migration["sourceSHA"])), "wrong migration source SHA")
    require(migration.get("currentSHA"), migration.get("currentSHA") == commit, "migration evidence does not match qualification SHA")
    for field in ("ipk", "apk"):
        require(field, migration.get(field) == "PASS", f"package migration {field} is not PASS")
    for field in ("baseOnlyUpgrade", "baseAddonToBaseUpgrade", "addonRemovalSafe", "runtimeAbsent", "runtimePresent"):
        require(field, migration.get(field) is True, f"package migration {field} is not true")
    # Current evidence names the recent-basis migration explicitly; older
    # released artifacts used r3ToR4 for the same fact.
    recent = migration.get("recentToCurrent")
    if recent is None:
        recent = migration.get("r3ToR4")
    require("recentToCurrent", recent is True, "package migration recentToCurrent is not true")
    rill = manifest.get("rill")
    require(rill, isinstance(rill, dict), "rill evidence missing")
    require(rill.get("schemaVersion"), rill.get("schemaVersion") == 4, "Rill evidence schemaVersion must be 4")
    package = rill.get("package")
    require(package, isinstance(package, dict), "package evidence missing")
    require(package.get("repository"), package.get("repository") == "hello-yunshu/rill-openwrt-packages", "wrong package repository")
    require(package.get("commit"), isinstance(package.get("commit"), str) and bool(HEX40.fullmatch(package["commit"])), "wrong package commit")
    package_run = package.get("qualificationRunId")
    require(package_run, isinstance(package_run, int) and not isinstance(package_run, bool) and package_run > 0, "qualification run id must be a positive integer")
    require(package.get("qualificationManifestSha256"), isinstance(package.get("qualificationManifestSha256"), str) and bool(HEX64.fullmatch(package["qualificationManifestSha256"])), "wrong qualification manifest digest")
    require(rill.get("stablePackageQualification"), rill.get("stablePackageQualification") == "PASS", "Stable package qualification is not PASS")
    require(rill.get("stableRuntimeIntegration"), rill.get("stableRuntimeIntegration") == "PASS", "Stable Runtime integration is not PASS")
    runtime = rill.get("runtime")
    require(runtime, isinstance(runtime, dict), "runtime evidence missing")
    require(runtime.get("version"), isinstance(runtime.get("version"), str), "runtime version missing")
    require(runtime.get("tag"), isinstance(runtime.get("tag"), str), "runtime tag missing")
    require(runtime.get("commit"), isinstance(runtime.get("commit"), str) and bool(HEX40.fullmatch(runtime["commit"])), "wrong runtime commit")
    require(runtime.get("channel"), runtime.get("channel") == "stable", "Runtime channel is not stable")
    require(runtime.get("sourceType"), runtime.get("sourceType") == "immutable-git-commit", "Runtime source is not pinned to an immutable Git commit")
    require(runtime.get("binarySha256"), isinstance(runtime.get("binarySha256"), str) and bool(HEX64.fullmatch(runtime["binarySha256"])), "wrong Runtime binary digest")
    integration = rill.get("integration")
    require(integration, isinstance(integration, dict), "integration evidence missing")
    require(integration.get("status"), integration.get("status") == "pass", "integration status is not pass")
    require(integration.get("sameRelease"), integration.get("sameRelease") is True, "sameRelease must be true")
    assets = manifest.get("assetFiles")
    require(assets, isinstance(assets, list), "assetFiles must be an array")
    if require_assets is not None:
        require(assets, len(assets) == require_assets, f"expected {require_assets} release assets")
    for asset in assets:
        require(asset, isinstance(asset, dict) and isinstance(asset.get("sha256"), str) and bool(HEX64.fullmatch(asset["sha256"])), "missing asset digest")
    if require_release_eligible:
        seen_paths: set[str] = set()
        formats: set[str] = set()
        for asset in assets:
            path = asset.get("path")
            require(path, isinstance(path, str) and path and "\\" not in path, "asset path must be a normalized relative POSIX path")
            require(path, not any(ord(ch) < 32 or ord(ch) == 127 for ch in path), "asset path contains control characters")
            parts = path.split("/")
            require(path, not path.startswith("/") and all(part not in ("", ".", "..") for part in parts), "asset path must not be absolute or contain traversal")
            require(path, path not in seen_paths, "duplicate asset path")
            seen_paths.add(path)
            name = Path(path).name
            require(name, name not in {Path(p).name for p in seen_paths if p != path}, "duplicate asset basename")
            require(name, name.startswith("luci-app-cloudflare-ip_") or name.startswith("luci-app-cloudflare-ip-"), "unknown release package")
            require(name, "-rill" not in name and not name.startswith("rill-runtime"), "addon/runtime package is not a public release asset")
            suffix = Path(name).suffix
            require(suffix, suffix in (".ipk", ".apk"), "release asset must be IPK or APK")
            fmt = suffix[1:]
            require(fmt, fmt not in formats, "expected exactly one asset per package format")
            formats.add(fmt)
            require(asset.get("size"), isinstance(asset.get("size"), int) and not isinstance(asset.get("size"), bool) and asset["size"] > 0, "asset size must be a positive integer")
            package_meta = asset.get("package")
            require(package_meta, isinstance(package_meta, dict), "asset package metadata missing")
            require(package_meta, package_meta.get("name") == "luci-app-cloudflare-ip", "wrong asset package name")
            require(package_meta, package_meta.get("format") == fmt, "asset format does not match filename")
            require(package_meta, isinstance(package_meta.get("version"), str) and bool(re.fullmatch(r"[0-9][A-Za-z0-9.+~_-]*", package_meta["version"])), "invalid package version")
            require(package_meta, isinstance(package_meta.get("release"), int) and not isinstance(package_meta.get("release"), bool) and package_meta["release"] > 0, "invalid package release")
            require(package_meta, isinstance(package_meta.get("architecture"), str) and package_meta["architecture"] in ("all", "noarch"), "invalid package architecture")
            validate_metadata(package_meta, name)
        require(formats, formats == {"ipk", "apk"}, "release assets must contain exactly one IPK and one APK")
        validate_mark_assets(manifest, commit, run_id, attempt, source(ROOT))
        validate_migration_matrices(migration.get("currentMatrices"), assets)
    if require_release_eligible:
        require(contract_path, contract_path is not None, "strict release validation requires the pinned contract")
        contract = json.loads(contract_path.read_text(encoding="utf-8"))
        migration_contract = contract.get("packageMigration", {})
        require(migration, migration.get("legacyVersion") == migration_contract.get("legacyVersion"), "legacy package version does not match contract")
        require(migration, migration.get("sourceTag") == migration_contract.get("sourceTag"), "migration source tag does not match contract")
        require(migration, migration.get("sourceSHA") == migration_contract.get("sourceSHA"), "migration source SHA does not match contract")
        require(package, package.get("commit") == contract.get("openwrtPackage", {}).get("commit"), "Rill package commit does not match contract")
        require(package_run, package_run == contract.get("qualification", {}).get("runId"), "Rill package qualification run does not match contract")
        require(package, package.get("qualificationManifestSha256") == contract.get("qualification", {}).get("manifestSha256"), "Rill package qualification manifest does not match contract")
        require(runtime, runtime.get("version") == contract.get("openwrtPackage", {}).get("packageVersion"), "Runtime version does not match contract")
        require(runtime, runtime.get("tag") == contract.get("resolved", {}).get("tag"), "Runtime tag does not match contract")
        require(runtime, runtime.get("commit") == contract.get("resolved", {}).get("upstreamCommit"), "Runtime commit does not match contract")
        require(runtime, runtime.get("sourceType") == contract.get("resolved", {}).get("sourceType"), "Runtime source type does not match contract")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("manifest", type=Path)
    parser.add_argument("--commit")
    parser.add_argument("--require-assets", type=int)
    parser.add_argument("--require-release-eligible", action="store_true", help="enforce the complete publication gate")
    parser.add_argument("--run-attempt", type=int, help="expected source qualification workflow attempt")
    parser.add_argument("--run-id", type=int, help="expected source qualification workflow run ID")
    parser.add_argument("--contract", type=Path, default=Path(__file__).resolve().parents[1] / "contracts/rill-runtime.json")
    args = parser.parse_args()
    try:
        data = json.loads(args.manifest.read_text(encoding="utf-8"))
        validate(data, args.commit, args.require_assets, args.require_release_eligible, args.run_id, args.contract, args.run_attempt)
    except (OSError, json.JSONDecodeError, ValueError) as exc:
        return fail(str(exc))
    if args.require_release_eligible:
        print(f"release qualification passed: {args.manifest}")
    elif data.get("releaseEligible") is not True:
        print(f"diagnostic only: releaseEligible={data.get('releaseEligible')!r}; this evidence is not publishable")
    else:
        print(f"qualification evidence valid: {args.manifest}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
