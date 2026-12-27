#!/usr/bin/env python3
"""Source authority and package metadata rules (independent of release numbers)."""
from __future__ import annotations

import argparse
import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ARTIFACT_VERSION = re.compile(r'(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-dev|\.1)?')
VERSION = re.compile(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-dev)?")
NAME = 'luci-app-cloudflare-ip'
MARK_NAME = 'cloudflare-ip-mark-exec'
MARK_ABI = 1
MARK_PROVIDES = f'cfip-mark-exec-abi-{MARK_ABI}'
MARK_CFST_VERSION = 'v2.3.5-cfi-mark'
MARK_COMPAT_PATH = 'usr/share/cf-ip/mark-exec-compat.json'
# Architectures published by the reviewed mainstream feed matrix. Every main
# package branch/format must ship a matching Mark package for each one.
MARK_SUPPORTED_ARCHES = (
    'x86_64',
    'aarch64_generic',
    'aarch64_cortex-a53',
    'aarch64_cortex-a72',
    'aarch64_cortex-a76',
    'arm_cortex-a7_neon-vfpv4',
    'mipsel_24kc',
    'arm_cortex-a15_neon-vfpv4',
    'arm_cortex-a9',
    'arm_cortex-a9_vfpv3-d16',
    'mips_24kc',
)
def _load_mark_target_matrix() -> tuple[dict, ...]:
    data = json.loads((ROOT / 'contracts/mark-targets.json').read_text(encoding='utf-8'))
    if not isinstance(data, dict) or data.get('schemaVersion') != 1 or not isinstance(data.get('targets'), list):
        raise ValueError('invalid contracts/mark-targets.json')
    return tuple(dict(target) for target in data['targets'])


MARK_TARGET_MATRIX = _load_mark_target_matrix()
MARK_CFST_SOURCE_SHA256 = '50cdb7fe8fba26b5e2564772605860a5b8843b797b7f8ab58626d5e1a493b00f'
MARK_PATCH_SHA256 = '69371f2013be9bd567df7f66c3c53e4121d646dc40ab267c8a500f8b918fab87'
VERSION_FROM_FILE = 'include $(PKG_MAKEFILE_DIR)package-version.mk'
DISTRIBUTION_TRUST = {
    'transport': 'HTTPS for release/artifact retrieval',
    'integrity': 'SHA-256 plus exact commit, workflow run ID and run attempt binding',
    'publisherSignatureVerification': 'NOT_PERFORMED_BY_THIS_CONTRACT',
    'trustedFeedAdmission': 'NOT_EVALUATED',
    'note': 'HTTPS and a SHA-256 checksum do not by themselves establish a publisher signature or admission to a trusted OpenWrt package feed.',
}


def positive_release(value: object) -> int:
    if type(value) is not int or value <= 0:
        raise ValueError('release must be a positive integer')
    return value


def source(root: Path = ROOT) -> dict:
    text = (root / 'package/luci-app-cloudflare-ip/Makefile').read_text()
    def field(name: str) -> str:
        values = re.findall(rf'^{name}:=(\S+)\s*$', text, re.M)
        if len(values) != 1:
            raise ValueError(f'expected exactly one {name}')
        return values[0]
    version = (root / 'VERSION').read_text().strip()
    release_raw = field('PKG_RELEASE')
    helper = root / 'package-version.mk'
    if VERSION_FROM_FILE not in text or 'PKG_VERSION:=' in text or not helper.is_file():
        raise ValueError('package Makefile must include the shared VERSION rule')
    if 'PKG_VERSION_FILE:=$(dir $(abspath $(lastword $(MAKEFILE_LIST))))VERSION' not in helper.read_text():
        raise ValueError('shared VERSION rule must read the adjacent VERSION authority')
    if not VERSION.fullmatch(version) or not re.fullmatch(r'[1-9][0-9]*', release_raw):
        raise ValueError('invalid source version/release')
    if field('PKG_NAME') != NAME:
        raise ValueError('unexpected source package name')
    channel = json.loads((root / 'release-channel.json').read_text())
    if not isinstance(channel, dict) or type(channel.get('schemaVersion')) is not int or channel.get('schemaVersion') != 1 or channel.get('channel') not in ('prerelease', 'stable') or not isinstance(channel.get('reason'), str) or not channel['reason'].strip():
        raise ValueError('invalid release channel')
    release = int(release_raw)
    return dict(name=NAME, version=version, release=release, channel=channel['channel'],
                tag=f'v{version}-{release}', packageVersion=f'{version}-r{release}')


def split_version(raw: str, fmt: str) -> tuple[str, int]:
    if fmt not in ('ipk', 'apk') or not isinstance(raw, str):
        raise ValueError('invalid package format/version')
    # Preserve historical IPK -N compatibility; current SDK packages use -rN; APK requires -rN.
    match = re.fullmatch(r'(.+)-r([1-9][0-9]*)', raw)
    if match is None and fmt == 'ipk':
        match = re.fullmatch(r'(.+)-([1-9][0-9]*)', raw)
    if match is None or not ARTIFACT_VERSION.fullmatch(match[1]):
        raise ValueError('package version does not encode a valid source version/release')
    return match[1], int(match[2])


def filename(meta: dict) -> str:
    fmt, arch, raw = meta.get('format'), meta.get('architecture'), meta.get('packageVersion')
    version, release = split_version(raw, fmt)
    if meta.get('name') != NAME or meta.get('version') != version or type(meta.get('release')) is not int or meta['release'] != release:
        raise ValueError('package metadata identity mismatch')
    if arch not in (('all',) if fmt == 'ipk' else ('all', 'noarch')):
        raise ValueError('unexpected package architecture')
    return f'{NAME}_{raw}_{arch}.ipk' if fmt == 'ipk' else f'{NAME}-{raw}.apk'


def build_version(version: str, fmt: str) -> str:
    # Preserve the established SDK development mapping; never use it for promotion.
    return version[:-4] + '.1' if fmt == 'apk' and version.endswith('-dev') else version


def validate_metadata(meta: dict, actual_name: str, authority: dict | None = None) -> None:
    if actual_name != filename(meta):
        raise ValueError('asset filename does not match actual package metadata')
    if authority and (meta['version'], meta['release']) != (build_version(authority['version'], meta['format']), authority['release']):
        raise ValueError('package metadata differs from source authority')


def require_upgrade(old: str, new: str, fmt: str, executable: str) -> None:
    """Use the real manager's ordering, never a guessed lexical/semver comparison."""
    split_version(old, fmt); split_version(new, fmt)
    if fmt == 'ipk':
        result = subprocess.run([executable, 'compare-versions', new, '>>', old], check=False)
        valid = result.returncode == 0
    else:
        result = subprocess.run([executable, 'version', '-t', new, old], capture_output=True, text=True, check=True)
        valid = result.stdout.strip() == '>'
    if not valid:
        raise ValueError('candidate is not a strict package-manager upgrade')


def targets(root: Path = ROOT) -> list[dict]:
    policy = json.loads((root / 'contracts/package-artifacts.json').read_text())
    if not isinstance(policy, dict):
        raise ValueError('invalid package target registry object')
    values = policy.get('targets')
    if not isinstance(policy, dict) or type(policy.get('schemaVersion')) is not int or policy.get('schemaVersion') != 1 or not isinstance(values, list) or not values:
        raise ValueError('invalid package target registry')
    seen = set()
    optional = {'sdk_branch', 'sdk_swap'}
    for t in values:
        if (not isinstance(t, dict) or not {'branch', 'pkgtype', 'arch', 'rust_target', 'public'} <= set(t)
            or not set(t) <= {'branch', 'pkgtype', 'arch', 'rust_target', 'public'} | optional
            or t['pkgtype'] not in ('ipk', 'apk') or type(t['public']) is not bool
            or not all(isinstance(t[k], str) and re.fullmatch(r'[A-Za-z0-9_.-]+', t[k]) for k in ('branch', 'arch', 'rust_target'))
            or ('sdk_branch' in t and not (isinstance(t['sdk_branch'], str) and re.fullmatch(r'[A-Za-z0-9_.-]+', t['sdk_branch'])))
            or ('sdk_swap' in t and type(t['sdk_swap']) is not bool)):
            raise ValueError('invalid package target')
        key = (t['branch'], t['pkgtype'])
        if key in seen:
            raise ValueError('duplicate artifact target')
        seen.add(key)
    if sorted(t['pkgtype'] for t in values if t['public']) != ['apk', 'ipk']:
        raise ValueError('public policy must select exactly one IPK and APK')
    return values


def artifact_names(root: Path = ROOT, public_only: bool = False) -> list[str]:
    return [f"{NAME}-{t['pkgtype']}-{t['branch']}" for t in targets(root) if not public_only or t['public']]


def mark_targets(root: Path = ROOT) -> list[dict]:
    # Keep the optional component matrix beside its ABI/naming contract; the
    # main package registry remains unchanged and independently owned.
    values = [dict(target) for target in MARK_TARGET_MATRIX]
    seen = set()
    optional = {'sdk_branch', 'sdk_swap'}
    for target in values:
        if (not isinstance(target, dict) or not {'branch', 'pkgtype', 'arch', 'packageArch'} <= set(target)
            or not set(target) <= {'branch', 'pkgtype', 'arch', 'packageArch'} | optional
            or target['pkgtype'] not in ('ipk', 'apk')
            or not all(isinstance(target[k], str) and re.fullmatch(r'[A-Za-z0-9_.-]+', target[k]) for k in ('branch', 'arch', 'packageArch'))
            or target['arch'] != target['packageArch']
            or ('sdk_branch' in target and not (isinstance(target['sdk_branch'], str) and re.fullmatch(r'[A-Za-z0-9_.-]+', target['sdk_branch'])))
            or ('sdk_swap' in target and type(target['sdk_swap']) is not bool)):
            raise ValueError('invalid Mark target')
        key = (target['branch'], target['pkgtype'], target['arch'])
        if key in seen:
            raise ValueError('duplicate Mark target')
        seen.add(key)
    # Mark is a default hard dependency of the main package. Every main
    # artifact target (branch/format/architecture) must have a matching Mark
    # package, and the matrix must remain symmetric across the supported CPU
    # architectures for those branches.
    main_targets = targets(root)
    supported_arches = set(MARK_SUPPORTED_ARCHES)
    expected = {(t['branch'], t['pkgtype'], arch)
                for t in main_targets for arch in supported_arches}
    actual = {(t['branch'], t['pkgtype'], t['arch']) for t in values}
    if actual != expected:
        missing = sorted(expected - actual)
        extra = sorted(actual - expected)
        raise ValueError(f'Mark matrix must cover every main target on supported architectures; missing={missing} extra={extra}')
    # Every branch/format cell must be symmetric across the architecture set.
    for t in main_targets:
        cell = {value['arch'] for value in values
                if value['branch'] == t['branch'] and value['pkgtype'] == t['pkgtype']}
        if cell != supported_arches:
            raise ValueError(f'Mark matrix for {t["branch"]}/{t["pkgtype"]} must cover all supported architectures; missing={sorted(supported_arches - cell)} extra={sorted(cell - supported_arches)}')
    return values


def mark_artifact_name(target: dict) -> str:
    return f"{MARK_NAME}-{target['pkgtype']}-{target['branch']}-{target['arch']}"


def mark_asset_name(meta: dict, target: dict | None = None) -> str:
    """Flat release names cannot collide across branches or architectures."""
    fmt, raw, arch = meta.get('format'), meta.get('packageVersion'), meta.get('architecture')
    split_version(raw, fmt)
    if fmt == 'ipk':
        expected = f'{MARK_NAME}_{raw}_{arch}.ipk'
    else:
        expected = f'{MARK_NAME}-{raw}.apk'
    if meta.get('packageFilename') != expected:
        raise ValueError('Mark package filename differs from actual package metadata')
    if target is None:
        if fmt == 'ipk':
            return expected
        return f'{MARK_NAME}-{raw}-{arch}.apk'
    branch = target.get('branch')
    if not isinstance(branch, str) or not re.fullmatch(r'[A-Za-z0-9_.-]+', branch):
        raise ValueError('Mark target branch missing or invalid')
    if target.get('arch') != arch or target.get('pkgtype') != fmt:
        raise ValueError('Mark target does not match package metadata')
    return f'{MARK_NAME}-{raw}-{branch}-{arch}.{fmt}'


def mark_source_contract(root: Path = ROOT) -> dict:
    makefile = (root / 'package/cloudflare-ip-mark/Makefile').read_text()
    patterns = {
        'cfstSourceSha256': r'(?m)^PKG_HASH:=([0-9a-f]{64})$',
        'cfstVersion': r'(?m)^GO_PKG_LDFLAGS_X:=main\.version=(v2\.3\.5-cfi-mark)$',
        'provides': r'(?m)^  PROVIDES:=(cfip-mark-exec-abi-1)$',
    }
    values = {}
    for key, pattern in patterns.items():
        found = re.findall(pattern, makefile)
        if len(found) != 1:
            raise ValueError(f'Mark Makefile must define exactly one {key}')
        values[key] = found[0]
    if values['cfstSourceSha256'] != MARK_CFST_SOURCE_SHA256:
        raise ValueError('CFST source hash changed without an explicit identity contract update')
    if values['cfstVersion'] != MARK_CFST_VERSION or values['provides'] != MARK_PROVIDES:
        raise ValueError('Mark ABI/version contract mismatch')
    if 'include $(TOPDIR)/package-version.mk' not in makefile or 'PKG_VERSION:=' in makefile:
        raise ValueError('Mark package must use the shared SDK VERSION/package-version contract')
    for installed_path in (MARK_COMPAT_PATH, 'usr/libexec/cf-ip/mark-exec-compat.json'):
        if f'./src/mark-exec-compat.json $(1)/{installed_path}' not in makefile:
            raise ValueError(f'Mark compatibility manifest not installed at {installed_path}')
    patch = root / 'package/cloudflare-ip-mark/src/cfst-v2.3.5-so-mark.patch'
    import hashlib
    if hashlib.sha256(patch.read_bytes()).hexdigest() != MARK_PATCH_SHA256:
        raise ValueError('CFST SO_MARK patch hash changed without an explicit contract update')
    compat = json.loads((root / 'package/cloudflare-ip-mark/src/mark-exec-compat.json').read_text())
    if compat != {'schemaVersion': 1, 'executorAbi': MARK_ABI, 'cfstVersion': MARK_CFST_VERSION}:
        raise ValueError('invalid Mark compatibility manifest source')
    return {
        'schemaVersion': 1, 'executorAbi': MARK_ABI, 'provides': MARK_PROVIDES,
        'cfstVersion': MARK_CFST_VERSION, 'cfstSourceSha256': MARK_CFST_SOURCE_SHA256,
        'soMarkPatchSha256': MARK_PATCH_SHA256, 'compatibilityPath': MARK_COMPAT_PATH,
        'productVersionBinding': 'same VERSION authority as the main package; ABI is independent of future CFI versions',
        'distributionTrust': dict(DISTRIBUTION_TRUST),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=ROOT)
    parser.add_argument('--field', choices=('name', 'version', 'release', 'channel', 'tag', 'packageVersion'))
    parser.add_argument('--build-version', action='store_true')
    parser.add_argument('--matrix', action='store_true')
    parser.add_argument('--mark-matrix', action='store_true')
    parser.add_argument('--mark-artifacts', action='store_true')
    parser.add_argument('--mark-contract', action='store_true')
    parser.add_argument('--public-artifacts', action='store_true')
    parser.add_argument('--upgrade-from')
    parser.add_argument('--format', choices=('ipk', 'apk'))
    parser.add_argument('--manager')
    args = parser.parse_args()
    try:
        if args.matrix:
            print(json.dumps({"include": targets(args.root)})); return
        if args.mark_matrix:
            print(json.dumps({"include": mark_targets(args.root)})); return
        if args.mark_artifacts:
            print("\n".join(mark_artifact_name(t) for t in mark_targets(args.root))); return
        if args.mark_contract:
            print(json.dumps(mark_source_contract(args.root), sort_keys=True)); return
        if args.public_artifacts:
            print("\n".join(artifact_names(args.root, True))); return
        identity = source(args.root)
        if args.build_version:
            if not args.format: parser.error('--build-version requires --format')
            print(build_version(identity['version'], args.format)); return
        if args.upgrade_from:
            if not args.format or not args.manager:
                parser.error('--upgrade-from requires --format and --manager')
            require_upgrade(args.upgrade_from, identity['packageVersion'], args.format, args.manager)
        print(identity[args.field] if args.field else json.dumps(identity, sort_keys=True))
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f'package identity invalid: {exc}\n')


if __name__ == '__main__':
    main()
