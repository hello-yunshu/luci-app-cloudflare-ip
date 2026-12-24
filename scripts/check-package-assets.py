#!/usr/bin/env python3
"""Check actual SDK bytes/metadata and explicit public target selection."""
from __future__ import annotations
import argparse
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys
import tarfile
import tempfile

from package_identity import (
    ROOT, MARK_ABI, MARK_COMPAT_PATH, MARK_CFST_VERSION, MARK_NAME,
    MARK_PROVIDES, artifact_names, build_version, mark_artifact_name,
    mark_asset_name, mark_source_contract, mark_targets, source,
    targets,
)

spec = importlib.util.spec_from_file_location('package_inspector', ROOT / 'scripts/openwrt-package-metadata.py')
assert spec and spec.loader
package = importlib.util.module_from_spec(spec)
spec.loader.exec_module(package)


def _ipk_outer_members(path: Path, raw: bytes) -> dict[str, bytes]:
    if raw.startswith(b'!<arch>\n'):
        offset = 8
        members: dict[str, bytes] = {}
        while offset < len(raw):
            header = raw[offset:offset + 60]
            if len(header) != 60 or header[58:60] != b'`\n':
                raise ValueError('invalid IPK ar member header')
            name = header[:16].decode('ascii', errors='strict').strip().rstrip('/')
            size = int(header[48:58].decode('ascii').strip())
            offset += 60
            if size < 0 or name in members:
                raise ValueError('invalid/duplicate IPK archive member')
            payload = raw[offset:offset + size]
            if len(payload) != size:
                raise ValueError('truncated IPK ar member')
            members[name] = payload
            offset += size + (size & 1)
        return members
    with tarfile.open(fileobj=io.BytesIO(raw), mode='r:*') as archive:
        members = {}
        for member in archive.getmembers():
            name = Path(member.name).name
            if member.isfile():
                stream = archive.extractfile(member)
                if stream is not None:
                    members[name] = stream.read()
        return members


def _ipk_data_bytes(path: Path) -> bytes:
    members = _ipk_outer_members(path, path.read_bytes())
    data = [(name, raw) for name, raw in members.items() if name.startswith('data.tar')]
    if len(data) != 1:
        raise ValueError('Mark IPK must contain exactly one data archive')
    return data[0][1]


def _read_ipk_compat(path: Path) -> dict:
    paths = {MARK_COMPAT_PATH, 'usr/libexec/cf-ip/mark-exec-compat.json'}
    with tarfile.open(fileobj=io.BytesIO(_ipk_data_bytes(path)), mode='r:*') as archive:
        matches = {}
        for member in archive.getmembers():
            if not member.isfile():
                continue
            name = PurePosixPath(member.name.lstrip('./')).as_posix()
            if name in paths:
                if name in matches:
                    raise ValueError('duplicate Mark compatibility manifest path')
                stream = archive.extractfile(member)
                if stream is None:
                    raise ValueError('unreadable Mark compatibility manifest')
                matches[name] = json.loads(stream.read().decode('utf-8'))
        if set(matches) != paths or len({json.dumps(v, sort_keys=True) for v in matches.values()}) != 1:
            raise ValueError('Mark compatibility manifests missing or inconsistent')
        return matches[MARK_COMPAT_PATH]


def _apk_record(path: Path, apk_bin: str, expected_name: str) -> dict:
    result = subprocess.run(
        [apk_bin, '--allow-untrusted', 'adbdump', '--format', 'json', str(path)],
        check=True, capture_output=True, text=True)
    data = json.loads(result.stdout)
    found = []

    def visit(value):
        if isinstance(value, list):
            for child in value:
                visit(child)
        elif isinstance(value, dict):
            name = value.get('name', value.get('N'))
            if name == expected_name and ('version' in value or 'V' in value):
                found.append(value)
                return
            for key, child in value.items():
                if key == expected_name and isinstance(child, dict) and 'name' not in child and 'N' not in child:
                    visit(dict(child, name=expected_name))
                else:
                    visit(child)
    visit(data)
    if len(found) != 1:
        raise ValueError('APK must contain exactly one Mark/main package record')
    return found[0]


def _read_apk_compat(path: Path, apk_bin: str) -> dict:
    with tempfile.TemporaryDirectory(prefix='cfip-mark-apk-') as temporary:
        destination = Path(temporary)
        wrapper = Path(apk_bin).resolve() == (ROOT / 'scripts/apk-metadata.sh').resolve()
        if wrapper:
            # The read-only metadata adapter mounts only the package directory.
            # Extraction needs a second, writable scratch mount; no package is
            # installed and no repository/network access is allowed.
            file_dir = path.parent.resolve()
            command = ['docker', 'run', '--rm', '--network', 'none',
                       '--user', f'{os.getuid()}:{os.getgid()}']
            if os.environ.get('CFIP_APK_OFFLINE') == '1':
                command.append('--pull=never')
            command += ['-v', f'{file_dir}:/packages:ro', '-v', f'{destination}:/out',
                        'alpine:3.23', 'apk', '--allow-untrusted', 'extract',
                        '--no-chown', '--destination', '/out', f'/packages/{path.name}']
            subprocess.run(command, check=True, capture_output=True, text=True)
        else:
            subprocess.run([apk_bin, '--allow-untrusted', 'extract', '--no-chown',
                            '--destination', str(destination), str(path)],
                           check=True, capture_output=True, text=True)
        paths = {MARK_COMPAT_PATH, 'usr/libexec/cf-ip/mark-exec-compat.json'}
        matches = {}
        for p in destination.rglob('mark-exec-compat.json'):
            if not p.is_file() or p.is_symlink():
                continue
            name = p.relative_to(destination).as_posix()
            if name in paths:
                if name in matches:
                    raise ValueError('duplicate Mark compatibility manifest path')
                matches[name] = json.loads(p.read_text(encoding='utf-8'))
        if set(matches) != paths or len({json.dumps(v, sort_keys=True) for v in matches.values()}) != 1:
            raise ValueError('Mark APK compatibility manifests missing or inconsistent')
        return matches[MARK_COMPAT_PATH]


def _names(value: object) -> list[str]:
    if value is None:
        return []
    if isinstance(value, str):
        values = re.split(r'[\s,]+', value.strip())
    elif isinstance(value, list):
        values = []
        for item in value:
            if isinstance(item, str):
                values.extend(re.split(r'[\s,]+', item.strip()))
            elif isinstance(item, dict):
                values.append(str(item.get('name', item.get('N', ''))))
    else:
        raise ValueError('invalid APK dependency/provides field')
    result = set()
    for item in values:
        if not item:
            continue
        name = re.split(r'(?:[<>=~]|\()', item, maxsplit=1)[0].strip()
        if name:
            result.add(name)
    return sorted(result)


def _raw_dependencies_and_provides(path: Path, fmt: str, apk_bin: str,
                                   expected_name: str) -> tuple[list[str], list[str]]:
    if fmt == 'ipk':
        fields = package.ipk_control(path)
        return _names(fields.get('depends')), _names(fields.get('provides'))
    record = _apk_record(path, apk_bin, expected_name)
    depends = record.get('depends', record.get('D'))
    provides = record.get('provides', record.get('P'))
    return _names(depends), _names(provides)


def assert_main_depends_on_mark(path: Path, fmt: str, apk_bin: str) -> None:
    depends, _ = _raw_dependencies_and_provides(path, fmt, apk_bin, 'luci-app-cloudflare-ip')
    if MARK_NAME not in depends:
        raise ValueError(f'main package must depend on {MARK_NAME} (default hard dependency): {depends}')


def inspect_mark(path: Path, fmt: str, apk_bin: str, target: dict,
                 authority: dict, original_name: str | None = None) -> dict:
    if path.is_symlink() or not path.is_file():
        raise ValueError('Mark package must be a regular non-symlink file')
    original_name = original_name or path.name
    metadata = package.inspect(path, fmt, apk_bin, MARK_NAME)
    meta = metadata['package']
    expected_version = build_version(authority['version'], fmt)
    expected_raw = f'{expected_version}-r{authority["release"]}'
    if (meta['version'], meta['release'], meta['packageVersion']) != (
            expected_version, authority['release'], expected_raw):
        raise ValueError('Mark package version/release differs from source authority')
    if meta['architecture'] != target['packageArch']:
        raise ValueError(f'Mark package architecture differs from target: {target}')
    expected_filename = (f'{MARK_NAME}_{expected_raw}_{target["packageArch"]}.ipk'
                        if fmt == 'ipk' else f'{MARK_NAME}-{expected_raw}.apk')
    if original_name != expected_filename:
        raise ValueError(f'Mark package filename mismatch: {original_name} != {expected_filename}')
    depends, provides = _raw_dependencies_and_provides(path, fmt, apk_bin, MARK_NAME)
    if MARK_PROVIDES not in provides:
        raise ValueError(f'Mark package does not provide {MARK_PROVIDES}: {provides}')
    if not any('libcurl' in name for name in depends):
        raise ValueError(f'Mark package lacks the libcurl runtime dependency: {depends}')
    compat = (_read_ipk_compat(path) if fmt == 'ipk' else _read_apk_compat(path, apk_bin))
    if compat != {'schemaVersion': 1, 'executorAbi': MARK_ABI, 'cfstVersion': MARK_CFST_VERSION}:
        raise ValueError('Mark compatibility manifest does not match executor ABI/source contract')
    meta.update(packageFilename=original_name, provides=provides, dependencies=depends)
    release_name = mark_asset_name(meta, target)
    return {
        **metadata,
        'path': path.name,
        'releaseName': release_name,
        'target': {k: target[k] for k in ('branch', 'pkgtype', 'arch', 'packageArch')},
        'compatibility': compat,
        'verification': {
            'packageBytes': 'PASS',
            'packageMetadata': 'PASS',
            'targetInstallation': 'NOT_RUN',
            'targetExecution': 'NOT_RUN',
        },
    }


def _safe_packages(directory: Path) -> list[Path]:
    files = [p for p in directory.rglob('*') if p.suffix in ('.ipk', '.apk')]
    for p in files:
        if p.is_symlink() or not p.is_file() or any(
                a.is_symlink() for a in p.parents if a == directory or directory in a.parents):
            raise ValueError('unsafe package path')
    return files


def check_mark_sdk(directory: Path, apk_bin: str | None = None) -> list[dict]:
    authority = source()
    targets_list = mark_targets()
    expected = {mark_artifact_name(t): t for t in targets_list}
    actual = {p.name for p in directory.iterdir() if p.is_dir()}
    if actual != set(expected):
        raise ValueError(f'Mark SDK artifact target set differs from registry: {sorted(actual)}')
    results = []
    for artifact, target in expected.items():
        folder = directory / artifact
        files = _safe_packages(folder)
        if len(files) != 1 or not files[0].name.startswith(MARK_NAME):
            raise ValueError(f'{artifact}: expected exactly one Mark package and no other packages')
        p = files[0]
        result = inspect_mark(p, target['pkgtype'], apk_bin or str(ROOT / 'scripts/apk-metadata.sh'),
                              target, authority)
        sidecar = Path(str(p) + '.metadata.json')
        if sidecar.is_symlink() or not sidecar.is_file():
            raise ValueError('Mark SDK sidecar missing')
        recorded = json.loads(sidecar.read_text())
        if (not isinstance(recorded.get('commit'), str)
                or not re.fullmatch(r'[0-9a-f]{40}', recorded['commit'])
                or any(type(recorded.get(k)) is not int or recorded[k] <= 0
                       for k in ('runId', 'runAttempt'))):
            raise ValueError('Mark SDK sidecar provenance missing/invalid')
        expected_record = dict(result, commit=recorded['commit'], runId=recorded['runId'],
                                runAttempt=recorded['runAttempt'])
        if recorded != expected_record:
            raise ValueError('Mark SDK sidecar differs from actual package bytes/metadata')
        checksum_file = folder / 'SHA256SUMS'
        if checksum_file.is_symlink() or not checksum_file.is_file():
            raise ValueError('Mark SHA256SUMS missing')
        lines = checksum_file.read_text().splitlines()
        if lines != [f'{recorded["sha256"]}  {p.name}']:
            raise ValueError('Mark SHA256SUMS does not match the unique package')
        recorded['path'] = f'{artifact}/{p.name}'
        results.append(recorded)
    return results


def check_mark_release(directory: Path, apk_bin: str | None = None) -> list[dict]:
    authority = source()
    targets_list = mark_targets()
    by_key = {(t['branch'], t['pkgtype'], t['packageArch']): t for t in targets_list}
    files = [p for p in _safe_packages(directory) if p.name.startswith(MARK_NAME)]
    if any(p.parent != directory for p in files):
        raise ValueError('Mark release packages must be flat top-level assets')
    if len(files) != len(targets_list):
        raise ValueError('release Mark package count differs from supported matrix')
    results = []
    seen = set()
    for p in files:
        matched = None
        for target in targets_list:
            raw = f'{build_version(authority["version"], target["pkgtype"])}-r{authority["release"]}'
            alias = mark_asset_name({'format': target['pkgtype'], 'packageVersion': raw,
                                     'architecture': target['packageArch'],
                                     'packageFilename': (f'{MARK_NAME}_{raw}_{target["packageArch"]}.ipk'
                                                         if target['pkgtype'] == 'ipk'
                                                         else f'{MARK_NAME}-{raw}.apk')}, target)
            if p.name == alias:
                matched = target
                break
        if matched is None:
            raise ValueError(f'unknown or incorrectly named Mark release asset: {p.name}')
        key = (matched['branch'], matched['pkgtype'], matched['packageArch'])
        if key in seen:
            raise ValueError('duplicate Mark target asset')
        seen.add(key)
        original_name = (f'{MARK_NAME}_{build_version(authority["version"], matched["pkgtype"])}-r{authority["release"]}_{matched["packageArch"]}.ipk'
                         if matched['pkgtype'] == 'ipk'
                         else f'{MARK_NAME}-{build_version(authority["version"], matched["pkgtype"])}-r{authority["release"]}.apk')
        result = inspect_mark(p, matched['pkgtype'], apk_bin or str(ROOT / 'scripts/apk-metadata.sh'),
                              matched, authority, original_name=original_name)
        result['path'] = p.name
        results.append(result)
    if seen != set(by_key):
        raise ValueError('Mark release matrix incomplete')
    return results


def check(directory: Path, release_dir: bool = False, apk_bin: str | None = None,
          include_mark: bool = False) -> list[dict]:
    authority = source()
    if release_dir:
        groups = [(directory, None)]
    else:
        expected = set(artifact_names())
        actual = {p.name for p in directory.iterdir() if p.is_dir()}
        if actual != expected:
            raise ValueError('SDK artifact target set differs from registry')
        groups = [(directory / name, target) for name, target in zip(artifact_names(), targets())]
    results = []
    for folder, target in groups:
        files = _safe_packages(folder)
        for p in files:
            if not p.name.startswith(('luci-app-cloudflare-ip', 'rill-runtime', MARK_NAME)):
                raise ValueError('extra unknown package')
        main = [p for p in files if p.name.startswith('luci-app-cloudflare-ip') and '-rill' not in p.name]
        mark_files = [p for p in files if p.name.startswith(MARK_NAME)]
        formats = [p.suffix[1:] for p in main]
        wanted = [target['pkgtype']] if target else ['ipk', 'apk']
        if sorted(formats) != sorted(wanted):
            raise ValueError('missing, duplicate, extra or wrong-format base package')
        if release_dir and mark_files and not include_mark:
            raise ValueError('Mark package present while only main-package checking was requested')
        if release_dir and len(files) != len(main) + (len(mark_files) if include_mark else 0):
            raise ValueError('extra package in public release')
        for p in main:
            metadata = package.inspect(p, p.suffix[1:], apk_bin or str(ROOT / 'scripts/apk-metadata.sh'), authority['name'])
            validate = __import__('package_identity').validate_metadata
            validate(metadata['package'], p.name, authority)
            if not release_dir:
                sidecar = Path(str(p) + '.metadata.json')
                if sidecar.is_symlink() or json.loads(sidecar.read_text()) != metadata:
                    raise ValueError('SDK sidecar differs from actual package bytes/metadata')
            elif include_mark:
                assert_main_depends_on_mark(p, p.suffix[1:], apk_bin or str(ROOT / 'scripts/apk-metadata.sh'))
            results.append({'path': str(p.relative_to(directory)), **metadata})
    if release_dir and include_mark:
        results.extend(check_mark_release(directory, apk_bin))
    if release_dir:
        expected = {p['path']: p['sha256'] for p in results}
        records = []
        for line in (directory / 'sha256sums.txt').read_text().splitlines():
            parts = line.split('  ')
            if len(parts) != 2 or '/' in parts[1] or '\\' in parts[1]:
                raise ValueError('invalid relative checksum record')
            records.append(tuple(parts))
        if len(records) != len(expected) or {name:digest for digest,name in records} != expected:
            raise ValueError('missing, duplicate, extra or replaced checksum')
    return results


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--release-dir', action='store_true')
    parser.add_argument('--mark-sdk', action='store_true', help='validate separate Mark SDK artifact directories')
    parser.add_argument('--include-mark', action='store_true')
    parser.add_argument('--apk-bin')
    args = parser.parse_args()
    try:
        if args.mark_sdk:
            results = check_mark_sdk(args.directory, args.apk_bin)
        else:
            if args.include_mark and not args.release_dir:
                parser.error('--include-mark requires --release-dir')
            results = check(args.directory, args.release_dir, args.apk_bin, args.include_mark)
        print(json.dumps(results, indent=2))
    except (OSError, ValueError, KeyError, json.JSONDecodeError, subprocess.CalledProcessError,
            package.tarfile.TarError) as error:
        parser.exit(1, f'package asset contract invalid: {error}\n')


if __name__ == '__main__':
    main()
