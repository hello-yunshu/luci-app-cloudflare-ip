#!/usr/bin/env python3
"""Contract: Mark is a default hard dependency with a matching release matrix."""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / 'scripts'))
import package_identity as identity
import importlib.util
spec = importlib.util.spec_from_file_location('check_package_assets', ROOT / 'scripts/check-package-assets.py')
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

main_mk = (ROOT / 'package/luci-app-cloudflare-ip/Makefile').read_text()
mark_mk = (ROOT / 'package/cloudflare-ip-mark/Makefile').read_text()
check_script = (ROOT / 'scripts/check-package-assets.py').read_text()
validate_script = (ROOT / 'scripts/validate-release-assets.py').read_text()
release_text = (ROOT / '.github/workflows/release.yml').read_text()

depends_line = next(line for line in main_mk.splitlines() if 'DEPENDS:=' in line)
assert '+cloudflare-ip-mark-exec' in depends_line, depends_line
for required in ('+ucode ', '+ucode-mod-fs '):
    assert required in depends_line, f'missing ucode dependency: {required}'
assert 'cloudflare-ip-mark-exec' in mark_mk
assert 'PROVIDES:=cfip-mark-exec-abi-1' in mark_mk
assert '(optional)' not in mark_mk.split('define Package/')[1]
assert 'assert_main_depends_on_mark(' in check_script
assert 'assert_main_depends_on_mark(' in validate_script
assert 'assert_main_not_mark_dependent' not in check_script + validate_script + release_text
assert 'must not depend on the optional Mark package' not in check_script + validate_script

# Every main branch/format cell must have Mark coverage on every supported
# architecture, and flat release names must stay unique across branches and
# architectures.
main_targets = identity.targets()
mark_targets = identity.mark_targets()
supported_arches = set(identity.MARK_SUPPORTED_ARCHES)
assert supported_arches == {
    'x86_64', 'aarch64_generic', 'aarch64_cortex-a53',
    'aarch64_cortex-a72', 'aarch64_cortex-a76',
    'arm_cortex-a7_neon-vfpv4', 'mipsel_24kc',
            'arm_cortex-a15_neon-vfpv4', 'arm_cortex-a9',
            'arm_cortex-a9_vfpv3-d16', 'mips_24kc'}
assert len(main_targets) > 0
expected_mark = {(t['branch'], t['pkgtype'], arch)
                 for t in main_targets for arch in supported_arches}
actual_mark = {(m['branch'], m['pkgtype'], m['arch']) for m in mark_targets}
assert actual_mark == expected_mark, (
    f'Mark matrix mismatch: missing={sorted(expected_mark - actual_mark)} '
    f'extra={sorted(actual_mark - expected_mark)}')
assert len(mark_targets) == len(expected_mark)
for t in main_targets:
    cell = {m['arch'] for m in mark_targets
            if m['branch'] == t['branch'] and m['pkgtype'] == t['pkgtype']}
    assert cell == supported_arches, f'{t["branch"]}/{t["pkgtype"]} Mark arches incomplete: {sorted(cell)}'
    for m in mark_targets:
        if m['branch'] == t['branch'] and m['pkgtype'] == t['pkgtype']:
            assert m['arch'] == m['packageArch'], f'Mark target arch/packageArch mismatch: {m}'
# Mark and main share the same VERSION authority and release sequence; the
# Mark package must not pin an independent version or release.
main_mk_text = main_mk
assert 'PKG_VERSION:=' not in main_mk_text
assert 'PKG_VERSION:=' not in mark_mk
assert 'include $(TOPDIR)/package-version.mk' in mark_mk
assert 'include $(PKG_MAKEFILE_DIR)package-version.mk' in main_mk_text
main_release = re.search(r'^PKG_RELEASE:=([1-9][0-9]*)$', main_mk_text, re.M)
mark_release = re.search(r'^PKG_RELEASE:=([1-9][0-9]*)$', mark_mk, re.M)
assert main_release and mark_release, 'PKG_RELEASE must be declared exactly once in both recipes'
assert main_release.group(1) == mark_release.group(1), (
    f'Mark release {mark_release.group(1)} differs from main release {main_release.group(1)}')
seen_names = set()
for t in mark_targets:
    raw = f'{identity.build_version("3.10.0", t["pkgtype"])}-r{identity.source()["release"]}'
    meta = {
        'format': t['pkgtype'], 'packageVersion': raw,
        'architecture': t['packageArch'],
        'packageFilename': (f'cloudflare-ip-mark-exec_{raw}_{t["packageArch"]}.ipk'
                            if t['pkgtype'] == 'ipk' else f'cloudflare-ip-mark-exec-{raw}.apk'),
    }
    release_name = identity.mark_asset_name(meta, t)
    assert release_name not in seen_names, f'duplicate Mark release name: {release_name}'
    seen_names.add(release_name)

assert re.search(r'mark_expected=.*--mark-artifacts', (ROOT / '.github/workflows/ci.yml').read_text())
assert '--mark-artifacts' in release_text
assert 'mark_ipk' in release_text and 'mark_apk' in release_text

# Direct assertion helper behavior: main metadata D depends on Mark; missing fails.
original = check._raw_dependencies_and_provides
try:
    check._raw_dependencies_and_provides = lambda *a, **k: (['luci-base', 'ucode', 'cloudflare-ip-mark-exec'], [])
    check.assert_main_depends_on_mark(Path('main.ipk'), 'ipk', 'apk')
    check._raw_dependencies_and_provides = lambda *a, **k: (['luci-base', 'ucode'], [])
    try:
        check.assert_main_depends_on_mark(Path('main.ipk'), 'ipk', 'apk')
    except ValueError:
        pass
    else:
        raise AssertionError('missing Mark dependency was not rejected')
finally:
    check._raw_dependencies_and_provides = original

print('PASS Mark hard-dependency and release-matrix contract')
