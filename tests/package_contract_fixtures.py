"""Synthetic byte-binding fixtures; not package or installation evidence."""
from __future__ import annotations
import copy
import hashlib
import json
from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
from package_identity import (
    ROOT, MARK_CFST_VERSION, MARK_NAME, MARK_PROVIDES, build_version,
    filename, mark_asset_name, mark_source_contract, mark_targets, source,
)
from qualification_jobs import REQUIRED_JOBS
from migration_matrix import SCENARIOS


def assets_for(identity=None):
    identity = identity or source()
    result = []
    for fmt in ('ipk', 'apk'):
        meta = {k:identity[k] for k in ('name','version','release','packageVersion')}
        meta.update(format=fmt, architecture='all' if fmt == 'ipk' else 'noarch')
        raw = f'synthetic {fmt} byte-binding payload'.encode()
        result.append(dict(path=f'build-{fmt}/{filename(meta)}', package=meta,
                           size=len(raw), sha256=hashlib.sha256(raw).hexdigest()))
    return result


def mark_assets_for(identity=None, commit='0123456789abcdef0123456789abcdef01234567',
                    run_id=42, run_attempt=1):
    identity = identity or source()
    result = []
    for target in mark_targets():
        fmt = target['pkgtype']
        version = build_version(identity['version'], fmt)
        raw = f'{version}-r{identity["release"]}'
        original = (f'{MARK_NAME}_{raw}_{target["packageArch"]}.ipk' if fmt == 'ipk'
                    else f'{MARK_NAME}-{raw}.apk')
        meta = dict(name=MARK_NAME, version=version, release=identity['release'],
                    packageVersion=raw, format=fmt, architecture=target['packageArch'],
                    packageFilename=original, provides=[MARK_PROVIDES],
                    dependencies=['libc', 'libcurl4' if fmt == 'ipk' else 'libcurl'])
        payload = f'synthetic Mark {target["arch"]} {fmt} byte-binding payload'.encode()
        artifact = f'{MARK_NAME}-{fmt}-{target["branch"]}-{target["arch"]}'
        result.append(dict(path=f'{artifact}/{original}',
                           sha256=hashlib.sha256(payload).hexdigest(), size=len(payload),
                           commit=commit, runId=run_id, runAttempt=run_attempt,
                           target=dict(target), package=meta,
                           compatibility=dict(schemaVersion=1, executorAbi=1,
                                              cfstVersion=MARK_CFST_VERSION),
                           verification=dict(packageBytes='PASS', packageMetadata='PASS',
                                             targetInstallation='NOT_RUN',
                                             targetExecution='NOT_RUN'),
                           releaseName=mark_asset_name(meta, target)))
    return result


def manifest(assets=None):
    c = json.loads((ROOT / 'contracts/rill-runtime.json').read_text())
    qualification_run = 42
    qualification_sha256 = 'c' * 64
    commit = '0123456789abcdef0123456789abcdef01234567'
    migration = dict(c['packageMigration'], currentSHA=commit, ipk='PASS', apk='PASS')
    migration.update({k:True for k in ('baseOnlyUpgrade','baseAddonToBaseUpgrade','addonRemovalSafe','recentToCurrent','runtimeAbsent','runtimePresent')})
    assets = assets if assets is not None else assets_for()
    matrices=[]
    for asset in assets:
        kind=asset['package']['format']; inputs={}
        for role in ('legacyBase','legacyAddon','currentBase','currentAddon','recentBase'):
            record=copy.deepcopy(asset);record.pop('path',None);meta=record['package']
            if role.endswith('Addon'):meta['name']='luci-app-cloudflare-ip-rill'
            if role.startswith('legacy') or role=='recentBase':
                meta.update(version='2.6.0',release=3 if role=='recentBase' else 2)
                meta['packageVersion']=f"{meta['version']}-r{meta['release']}"
            inputs[role]=record
        matrices.append(dict(schemaVersion=1,packageManager=kind,inputs=inputs,offlineLifecycle=dict(status="PASS",packagePayloadRemoved=True,dependenciesPreserved=True,userDataPreserved=True,reinstalled=True,evidenceDirectory=kind+"-uninstall-reinstall",scope="offline package manager; online hooks not evaluated"),ownershipConflict=dict(rawInitialInstallRecoveryVerified=kind=="apk",guardedAdmission=kind=="apk",admissionExitCode=65 if kind=="apk" else 0,rawManagerStateMutated=kind=="apk",id="owner-conflict",status="PASS",exitCode=1,rejected=True,foreignOwnerPreserved=True,preexistingPayloadPreserved=True,installedStatePreserved=True,userDataPreserved=True,evidenceDirectory=kind+"-negative-owner-conflict"),negativeInstalls=[dict(id=case,status="PASS",exitCode=1,rejected=True,installedStatePreserved=True,payloadPreserved=True,userDataPreserved=True,evidenceDirectory=kind+"-negative-"+case) for case in ("missing","truncated")],scenarios=[
            dict(id=k,**{'from':old,'to':new},addon=addon,status='PASS',runtimeAbsent=True,runtimePresent=True,userDataPreserved=True,evidenceDirectory=kind+'-'+k)
            for k,(old,new,addon) in SCENARIOS.items()]))
    migration['currentMatrices']=matrices
    rill_package_commit=c['openwrtPackage']['commit'] or 'a'*40
    return dict(schemaVersion=1, commit=commit, runId=42, runAttempt=1, jobs={name:dict(result="success") for name in REQUIRED_JOBS}, artifacts=[],
                assetFiles=assets, markAssets=mark_assets_for(commit=commit),
                markContract=mark_source_contract(),
                qualificationState='automated-qualification', releaseEligible=True,
                packageMigration=migration,
                rill=dict(schemaVersion=4, package=dict(repository=c['openwrtPackage']['repository'],
                    commit=rill_package_commit,qualificationRunId=qualification_run,qualificationManifestSha256=qualification_sha256),
                    stablePackageQualification='PASS',stableRuntimeIntegration='PASS',
                    runtime=dict(version=c['openwrtPackage']['packageVersion'],channel='stable',tag=c['resolved']['tag'],commit=c['resolved']['upstreamCommit'],sourceType=c['resolved']['sourceType'],binarySha256='f'*64),
                    integration=dict(status='pass',sameRelease=True)))
