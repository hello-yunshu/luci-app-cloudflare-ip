#!/usr/bin/env python3
"""Mark ABI source, matrix naming and qualification-binding regressions.

Synthetic manifest records test validation only. They are not package, device
installation or target execution evidence.
"""
from __future__ import annotations

import copy
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
sys.path.insert(0, str(ROOT / 'tests'))
import package_identity as identity
from package_contract_fixtures import manifest

SPEC = importlib.util.spec_from_file_location(
    'qualification_for_mark_contract', ROOT / 'scripts/validate-qualification-evidence.py')
assert SPEC and SPEC.loader
QUAL = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(QUAL)


class MarkContract(unittest.TestCase):
    def setUp(self):
        self.identity = identity.source()
        self.manifest = manifest()

    def validate(self, value=None):
        value = value or self.manifest
        QUAL.validate_mark_assets(value, value['commit'], value['runId'],
                                  value['runAttempt'], self.identity)

    def test_source_and_registry(self):
        contract = identity.mark_source_contract()
        self.assertEqual(contract['executorAbi'], 1)
        self.assertEqual(contract['provides'], 'cfip-mark-exec-abi-1')
        self.assertEqual(contract['cfstVersion'], 'v2.3.5-cfi-mark')
        self.assertEqual(contract['cfstSourceSha256'], identity.MARK_CFST_SOURCE_SHA256)
        self.assertEqual(contract['soMarkPatchSha256'], identity.MARK_PATCH_SHA256)
        self.assertEqual(contract['distributionTrust']['publisherSignatureVerification'],
                         'NOT_PERFORMED_BY_THIS_CONTRACT')
        targets = identity.mark_targets()
        main = identity.targets()
        supported_arches = set(identity.MARK_SUPPORTED_ARCHES)
        self.assertEqual(supported_arches, {
            'x86_64', 'aarch64_generic', 'aarch64_cortex-a53',
            'aarch64_cortex-a72', 'aarch64_cortex-a76',
            'arm_cortex-a7_neon-vfpv4', 'mipsel_24kc',
            'arm_cortex-a15_neon-vfpv4', 'arm_cortex-a9',
            'arm_cortex-a9_vfpv3-d16', 'mips_24kc'})
        expected = {(t['branch'], t['pkgtype'], arch) for t in main for arch in supported_arches}
        self.assertEqual({(t['branch'], t['pkgtype'], t['arch']) for t in targets}, expected)
        self.assertEqual(len(targets), len(main) * len(supported_arches))
        self.assertEqual({t['arch'] for t in targets}, supported_arches)
        self.assertEqual({(t['pkgtype'], t['arch']) for t in targets}, {
            (t['pkgtype'], arch) for t in main for arch in supported_arches})
        makefile = (ROOT / 'package/cloudflare-ip-mark/Makefile').read_text()
        self.assertIn('include $(TOPDIR)/package-version.mk', makefile)
        self.assertNotIn('PKG_VERSION:=3.1.0', makefile)
        self.assertIn('PROVIDES:=cfip-mark-exec-abi-1', makefile)
        self.assertIn('src/mark-exec-compat.json', makefile)
        self.assertIn('$(1)/usr/share/cf-ip/mark-exec-compat.json', makefile)
        self.assertIn('$(1)/usr/libexec/cf-ip/mark-exec-compat.json', makefile)
        self.assertFalse((ROOT / 'package/cloudflare-ip-mark/VERSION').exists())
        self.assertFalse((ROOT / 'package/cloudflare-ip-mark/package-version.mk').exists())

    def test_release_names_are_unique_across_architectures(self):
        names = [a['releaseName'] for a in self.manifest['markAssets']]
        self.assertEqual(len(names), len(set(names)))
        targets = identity.mark_targets()
        self.assertEqual(sum(n.endswith('.ipk') for n in names),
                         sum(t['pkgtype'] == 'ipk' for t in targets))
        self.assertEqual(sum(n.endswith('.apk') for n in names),
                         sum(t['pkgtype'] == 'apk' for t in targets))
        for asset in self.manifest['markAssets']:
            self.assertEqual(identity.mark_asset_name(asset['package'], asset['target']), asset['releaseName'])

    def test_valid_synthetic_binding(self):
        self.validate()

    def test_missing_duplicate_and_unknown_targets(self):
        for mutate in (
            lambda m: m.update(markAssets=[]),
            lambda m: m['markAssets'].pop(),
            lambda m: m['markAssets'].append(copy.deepcopy(m['markAssets'][0])),
            lambda m: m['markAssets'][0]['target'].update(arch='mips_24kc'),
            lambda m: m.update(markContract={}),
        ):
            value = copy.deepcopy(self.manifest)
            mutate(value)
            with self.assertRaises(ValueError):
                self.validate(value)

    def test_exact_run_sha_version_and_arch_binding(self):
        mutations = (
            lambda a: a.update(commit='0' * 40),
            lambda a: a.update(runId=a['runId'] + 1),
            lambda a: a.update(runAttempt=a['runAttempt'] + 1),
            lambda a: a.update(sha256='not-a-sha256'),
            lambda a: a['package'].update(version='9.9.9'),
            lambda a: a['package'].update(release=a['package']['release'] + 1),
            lambda a: a['package'].update(architecture='mips_24kc'),
            lambda a: a['package'].update(packageFilename='other.ipk'),
            lambda a: a.update(releaseName='other.ipk'),
        )
        for mutate in mutations:
            value = copy.deepcopy(self.manifest)
            mutate(value['markAssets'][0])
            with self.assertRaises(ValueError):
                self.validate(value)

    def test_abi_dependency_compat_and_evidence_scope(self):
        mutations = (
            lambda a: a['package'].update(provides=[]),
            lambda a: a['package'].update(dependencies=['libc']),
            lambda a: a['compatibility'].update(executorAbi=2),
            lambda a: a['compatibility'].update(cfstVersion='v2.3.6-cfi-mark'),
            lambda a: a['verification'].update(targetInstallation='PASS'),
            lambda a: a['verification'].update(targetExecution='PASS'),
        )
        for mutate in mutations:
            value = copy.deepcopy(self.manifest)
            mutate(value['markAssets'][0])
            with self.assertRaises(ValueError):
                self.validate(value)

    def test_sdk_directories_keep_targets_and_provenance_per_artifact(self):
        import hashlib
        import importlib.util
        spec = importlib.util.spec_from_file_location(
            'mark_asset_checks', ROOT / 'scripts/check-package-assets.py')
        checks = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(checks)
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            records = []
            for index, target in enumerate(identity.mark_targets()):
                artifact = identity.mark_artifact_name(target)
                folder = root / artifact
                folder.mkdir()
                raw = f'package {index}'.encode()
                package_file = folder / f'cloudflare-ip-mark-exec-fake-{index}.ipk'
                package_file.write_bytes(raw)
                version = identity.build_version(self.identity['version'], target['pkgtype'])
                package_meta = {
                    'name': identity.MARK_NAME, 'version': version,
                    'release': self.identity['release'],
                    'packageVersion': f'{version}-r{self.identity["release"]}',
                    'format': target['pkgtype'], 'architecture': target['packageArch'],
                    'packageFilename': package_file.name,
                    'provides': [identity.MARK_PROVIDES], 'dependencies': ['libcurl'],
                }
                record = {
                    'sha256': hashlib.sha256(raw).hexdigest(), 'size': len(raw),
                    'package': package_meta, 'releaseName': f'release-{index}',
                    'target': target,
                    'compatibility': {'schemaVersion': 1, 'executorAbi': 1,
                                      'cfstVersion': identity.MARK_CFST_VERSION},
                    'verification': {'packageBytes': 'PASS', 'packageMetadata': 'PASS',
                                     'targetInstallation': 'NOT_RUN',
                                     'targetExecution': 'NOT_RUN'},
                    'commit': 'a' * 40, 'runId': 42, 'runAttempt': 1,
                }
                Path(str(package_file) + '.metadata.json').write_text(json.dumps(record))
                (folder / 'SHA256SUMS').write_text(f'{record["sha256"]}  {package_file.name}\n')
                records.append(record)
            original = checks.inspect_mark
            def fake_inspect(package_file, fmt, apk_bin, target, authority, original_name=None):
                index = int(package_file.stem.rsplit('-', 1)[-1])
                record = copy.deepcopy(records[index])
                return {key: copy.deepcopy(record[key]) for key in
                        ('sha256', 'size', 'package', 'releaseName', 'target',
                         'compatibility', 'verification')}
            checks.inspect_mark = fake_inspect
            try:
                result = checks.check_mark_sdk(root)
            finally:
                checks.inspect_mark = original
            self.assertEqual(len(result), len(identity.mark_targets()))
            self.assertEqual({(r['target']['branch'], r['target']['pkgtype'], r['target']['arch']) for r in result},
                             {(t['branch'], t['pkgtype'], t['arch']) for t in identity.mark_targets()})

    def test_ci_loads_hyphenated_qualification_script_by_path(self):
        workflow = (ROOT / '.github/workflows/ci.yml').read_text(encoding='utf-8')
        self.assertNotIn('from validate_qualification_evidence import', workflow)
        self.assertIn("Path('scripts/validate-qualification-evidence.py')", workflow)
        self.assertIn('qualification.validate_mark_assets(', workflow)
        self.assertRegex(workflow, r'(?m)^\s+MARK_ASSET_FILES="\$mark_asset_files"\s*$')
        self.assertRegex(workflow, r'(?m)^\s+MARK_CONTRACT="\$mark_contract"\s*$')
        self.assertIn('export MARK_ASSET_FILES MARK_CONTRACT', workflow)

    def test_registry_rejects_duplicate_and_incomplete_matrix(self):
        original = identity.MARK_TARGET_MATRIX
        try:
            identity.MARK_TARGET_MATRIX = original[:-1]
            with self.assertRaises(ValueError):
                identity.mark_targets(ROOT)
            identity.MARK_TARGET_MATRIX = original + (copy.deepcopy(original[0]),)
            with self.assertRaises(ValueError):
                identity.mark_targets(ROOT)
            # Removing every row of one architecture must fail even though the
            # remaining targets still cover other architectures.
            identity.MARK_TARGET_MATRIX = tuple(
                t for t in original if t['arch'] != 'mipsel_24kc')
            with self.assertRaises(ValueError):
                identity.mark_targets(ROOT)
            # An asymmetric branch cell (one branch missing an architecture)
            # must not be accepted as complete coverage.
            identity.MARK_TARGET_MATRIX = tuple(
                t for t in original
                if not (t['branch'] == 'v25.12.6' and t['arch'] == 'arm_cortex-a7_neon-vfpv4'))
            with self.assertRaises(ValueError):
                identity.mark_targets(ROOT)
            swapped = copy.deepcopy(original[0])
            swapped['packageArch'] = 'mips_24kc'
            identity.MARK_TARGET_MATRIX = (swapped,) + original[1:]
            with self.assertRaises(ValueError):
                identity.mark_targets(ROOT)
        finally:
            identity.MARK_TARGET_MATRIX = original


if __name__ == '__main__':
    unittest.main(verbosity=2)
