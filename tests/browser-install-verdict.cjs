#!/usr/bin/env node
'use strict';
/*
 * Self-test for the real-installation acceptance verdict.
 *
 * The browser script repeatedly passed when it should have failed: it treated
 * the end of the wait as success, accepted a recheck-failed page, hard-coded
 * the hash-failure observation, reused another batch by mtime and accepted a
 * bare error code as proof that the tampered package was rejected. These
 * fixtures exercise only the decision logic; the real acceptance never injects
 * state and still has to capture it from LuCI.
 */
const assert = require('assert');
const path = require('path');
const {
  decideInstallOutcome,
  validateHashEvidence,
  validateScopeBinding,
  validateBatchManifest
} = require(path.resolve(__dirname, '../validation/phase3/rc-install/install-verdict.cjs'));

const EXPECTED = {
  package: 'cloudflare-ip-mark-exec',
  version: '3.1.0-r1',
  format: 'ipk',
  sha256: 'a'.repeat(64)
};

const BATCH = {
  schemaVersion: 1,
  candidateSha: 'c'.repeat(40),
  guest: { image: 'openwrt-24.10.8-x86-64-generic-ext4-combined.img.gz', release: '24.10.8', arch: 'x86_64' },
  trustRoot: { kind: 'TEST_ONLY', publicKeySha256: 'd'.repeat(64) },
  package: { name: 'cloudflare-ip-mark-exec', version: '3.1.0-r1', format: 'ipk', sha256: 'a'.repeat(64) },
  tampered: { digest: 'e'.repeat(64), declaredSha256: 'b'.repeat(64) },
  runs: {
    positive: { runId: 'run-good', taskId: 'task-abc' },
    negative: { runId: 'run-hash', taskId: 'task-hash' }
  }
};

const HASH_OK = {
  present: true,
  file: 'raw/runs/run-hash/browser-results.partial.json',
  runId: 'run-hash',
  taskId: 'task-hash',
  taskStart: { rpc: 'mark-install-start', success: true, accepted: true, taskId: 'task-hash' },
  taskStatus: [
    { rpc: 'mark-task-status', response: { success: true, task: { taskId: 'task-hash', phase: 'downloading', state: 'running' } } },
    { rpc: 'mark-task-status', response: { success: true, task: { taskId: 'task-hash', phase: 'failed', state: 'failed', errorCode: 'package_hash_mismatch', installed: false } } }
  ]
};

function clone(value) {
  return JSON.parse(JSON.stringify(value));
}

function successTask(overrides = {}) {
  return Object.assign({
    taskId: 'task-abc',
    phase: 'complete',
    state: 'done',
    installed: true,
    installedVersion: EXPECTED.version,
    pathProven: true,
    errorCode: null,
    confirmed: { version: EXPECTED.version, scopeId: 'scope-1' }
  }, overrides);
}

function base(overrides = {}) {
  return Object.assign({
    phase: 'success',
    expected: EXPECTED,
    taskStart: { rpc: 'mark-install-start', success: true, accepted: true, taskId: 'task-abc' },
    taskStatus: [
      { rpc: 'mark-task-status', response: { success: true, task: { taskId: 'task-abc', phase: 'downloading', state: 'running' } } },
      { rpc: 'mark-task-status', response: { success: true, task: successTask() } }
    ],
    ui: [{ pathPassed: true, recheckFailed: false, installedText: true }],
    hashEvidence: clone(HASH_OK),
    batch: clone(BATCH),
    markInfo: { scopeId: 'scope-1' },
    rpcErrors: []
  }, overrides);
}

let failures = 0;
function test(name, fn) {
  try {
    fn();
    console.log('ok', name);
  } catch (error) {
    failures += 1;
    console.log('FAIL', name, '-', error.message);
  }
}

function statusOf(evidence) {
  return decideInstallOutcome(evidence).status;
}

test('complete evidence passes', () => {
  const verdict = decideInstallOutcome(base());
  assert.strictEqual(verdict.status, 'PASS', JSON.stringify(verdict));
  assert.strictEqual(verdict.code, 'install_verified');
});

test('recheck_failed cannot pass even with success text on the page', () => {
  const verdict = decideInstallOutcome(base({
    taskStatus: [
      { rpc: 'mark-task-status', response: { success: true, task: successTask({ phase: 'recheck_failed', state: 'recheck_failed', pathProven: false, errorCode: 'path_not_proven' }) } }
    ],
    ui: [{ pathPassed: true, recheckFailed: false, installedText: true }]
  }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.match(verdict.code, /^task_/);
});

test('page text alone is not success when the terminal is missing', () => {
  assert.strictEqual(statusOf(base({
    taskStatus: [{ rpc: 'mark-task-status', response: { success: true, task: { taskId: 'task-abc', phase: 'installing', state: 'running' } } }]
  })), 'NOT_RUN');
});

test('a page-only success with no captured task status is not a pass', () => {
  assert.strictEqual(statusOf(base({ taskStatus: [] })), 'NOT_RUN');
});

test('missing hash evidence is NOT_RUN, never a pass', () => {
  assert.strictEqual(statusOf(base({ hashEvidence: null })), 'NOT_RUN');
  assert.strictEqual(statusOf(base({ hashEvidence: { present: false, file: 'gone.json' } })), 'NOT_RUN');
});

test('hash evidence without the real error code fails', () => {
  const evidence = clone(HASH_OK);
  evidence.taskStatus[1].response.task.errorCode = 'download_failed';
  const verdict = decideInstallOutcome(base({ hashEvidence: evidence }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'hash_evidence_invalid');
});

test('hash evidence that installed something fails', () => {
  const evidence = clone(HASH_OK);
  evidence.taskStatus[1].response.task.installed = true;
  const verdict = decideInstallOutcome(base({ hashEvidence: evidence }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'hash_evidence_invalid');
});

test('a status for another task fails', () => {
  const verdict = decideInstallOutcome(base({
    taskStatus: [{ rpc: 'mark-task-status', response: { success: true, task: successTask({ taskId: 'task-other' }) } }]
  }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'wrong_task');
});

test('a wrong installed version fails', () => {
  const verdict = decideInstallOutcome(base({
    taskStatus: [{ rpc: 'mark-task-status', response: { success: true, task: successTask({ installedVersion: '3.0.0-r1' }) } }]
  }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'version_mismatch');
});

test('an unproven path fails', () => {
  const verdict = decideInstallOutcome(base({
    taskStatus: [{ rpc: 'mark-task-status', response: { success: true, task: successTask({ pathProven: false }) } }]
  }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'path_not_proven');
});

test('an installed flag that is missing or false fails', () => {
  const verdict = decideInstallOutcome(base({
    taskStatus: [{ rpc: 'mark-task-status', response: { success: true, task: successTask({ installed: false }) } }]
  }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'not_installed');
});

test('a critical RPC error fails regardless of the page', () => {
  const verdict = decideInstallOutcome(base({ rpcErrors: [{ rpc: 'mark-task-status', status: 403, error: 'Access denied' }] }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'critical_rpc_failed');
});

test('a conflicting checked range fails', () => {
  const verdict = decideInstallOutcome(base({
    markInfo: { scopeId: 'scope-1' },
    taskStart: { rpc: 'mark-install-start', success: true, accepted: true, taskId: 'task-abc', scopeId: 'scope-1' },
    taskStatus: [{ rpc: 'mark-task-status', response: { success: true, task: successTask({ confirmed: { scopeId: 'scope-2' } }) } }]
  }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'scope_mismatch');
});

test('a rejected start is a failure', () => {
  const verdict = decideInstallOutcome(base({
    taskStart: { rpc: 'mark-install-start', success: false, accepted: false, errorCode: 'install_already_running' }
  }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'start_rejected');
});

test('the hash variant passes only with the expected error and nothing installed', () => {
  const ok = decideInstallOutcome({
    phase: 'hash',
    expected: EXPECTED,
    taskStart: { rpc: 'mark-install-start', success: true, accepted: true, taskId: 'task-hash' },
    taskStatus: [{ rpc: 'mark-task-status', response: { success: true, task: { taskId: 'task-hash', phase: 'failed', state: 'failed', errorCode: 'package_hash_mismatch', installed: false } } }],
    ui: [{ hashFailureText: true }]
  });
  assert.strictEqual(ok.status, 'PASS', JSON.stringify(ok));
  const wrong = decideInstallOutcome({
    phase: 'hash',
    expected: EXPECTED,
    taskStart: { rpc: 'mark-install-start', success: true, accepted: true, taskId: 'task-hash' },
    taskStatus: [{ rpc: 'mark-task-status', response: { success: true, task: { taskId: 'task-hash', phase: 'failed', state: 'failed', errorCode: 'download_failed', installed: false } } }],
    ui: [{ hashFailureText: true }]
  });
  assert.strictEqual(wrong.status, 'FAIL');
  assert.strictEqual(wrong.code, 'hash_variant_not_rejected');
});

test('a hash variant that installed the package fails', () => {
  const verdict = decideInstallOutcome({
    phase: 'hash',
    expected: EXPECTED,
    taskStart: { rpc: 'mark-install-start', success: true, accepted: true, taskId: 'task-hash' },
    taskStatus: [{ rpc: 'mark-task-status', response: { success: true, task: { taskId: 'task-hash', phase: 'failed', state: 'failed', errorCode: 'package_hash_mismatch', installed: true } } }]
  });
  assert.strictEqual(verdict.status, 'FAIL');
});

// --- new coverage: the rejected-package proof must be complete ------------

test('a bare error code is not hash evidence', () => {
  const verdict = validateHashEvidence({ present: true, errorCode: 'package_hash_mismatch' });
  assert.strictEqual(verdict.ok, false);
  assert.strictEqual(verdict.missing, true);
  assert.strictEqual(statusOf(base({ hashEvidence: { present: true, errorCode: 'package_hash_mismatch' } })), 'NOT_RUN');
});

test('hash evidence without a terminal phase is NOT_RUN', () => {
  const evidence = clone(HASH_OK);
  delete evidence.taskStatus[1].response.task.phase;
  assert.strictEqual(statusOf(base({ hashEvidence: evidence })), 'NOT_RUN');
});

test('hash evidence without installed=false is NOT_RUN, not a silent false', () => {
  const evidence = clone(HASH_OK);
  delete evidence.taskStatus[1].response.task.installed;
  assert.strictEqual(statusOf(base({ hashEvidence: evidence })), 'NOT_RUN');
});

test('hash evidence with wrong field types is not accepted', () => {
  const evidence = clone(HASH_OK);
  evidence.taskStatus[1].response.task.phase = 42;
  assert.strictEqual(statusOf(base({ hashEvidence: evidence })), 'NOT_RUN');
  const typed = clone(HASH_OK);
  typed.taskStatus[1].response.task.installed = 'false';
  assert.strictEqual(statusOf(base({ hashEvidence: typed })), 'NOT_RUN');
});

test('hash evidence for another task fails', () => {
  const evidence = clone(HASH_OK);
  evidence.taskStatus[1].response.task.taskId = 'task-other';
  const verdict = decideInstallOutcome(base({ hashEvidence: evidence }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'hash_evidence_wrong_task');
});

test('hash evidence from another run fails the batch binding', () => {
  const evidence = clone(HASH_OK);
  evidence.runId = 'run-older-success';
  const verdict = decideInstallOutcome(base({ hashEvidence: evidence }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'batch_negative_run_mismatch');
});

test('hash evidence with an unbound task id fails the batch binding', () => {
  const evidence = clone(HASH_OK);
  evidence.taskId = 'task-hash-2';
  evidence.taskStatus = evidence.taskStatus.map(entry => {
    entry.response.task.taskId = 'task-hash-2';
    return entry;
  });
  const verdict = decideInstallOutcome(base({ hashEvidence: evidence }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'batch_negative_task_mismatch');
});

test('a missing batch manifest is NOT_RUN', () => {
  assert.strictEqual(statusOf(base({ batch: null })), 'NOT_RUN');
  const verdict = decideInstallOutcome(base({ batch: null }));
  assert.strictEqual(verdict.code, 'batch_manifest_missing');
});

test('an incomplete batch manifest is NOT_RUN', () => {
  const batch = clone(BATCH);
  delete batch.guest;
  const verdict = decideInstallOutcome(base({ batch }));
  assert.strictEqual(verdict.status, 'NOT_RUN');
  assert.strictEqual(verdict.code, 'batch_manifest_incomplete');
});

test('a batch manifest with wrong types is a failure', () => {
  const batch = clone(BATCH);
  batch.schemaVersion = '1';
  const verdict = decideInstallOutcome(base({ batch }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'batch_manifest_invalid');
});

test('a batch manifest for an old package version fails', () => {
  const batch = clone(BATCH);
  batch.package.version = '3.0.0-r2';
  const verdict = decideInstallOutcome(base({ batch }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'batch_package_mismatch');
});

test('a tampered index that declares the real digest fails', () => {
  const batch = clone(BATCH);
  batch.tampered.declaredSha256 = batch.package.sha256;
  const verdict = decideInstallOutcome(base({ batch }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'batch_tampered_digest_matches');
});

test('positive and negative evidence from one run fails', () => {
  const batch = clone(BATCH);
  batch.runs.negative.runId = batch.runs.positive.runId;
  const verdict = decideInstallOutcome(base({ batch }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'batch_runs_collapsed');
});

test('a batch manifest naming another positive task fails', () => {
  const batch = clone(BATCH);
  batch.runs.positive.taskId = 'task-old';
  const verdict = decideInstallOutcome(base({ batch }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'batch_positive_task_mismatch');
});

test('an approved range that cannot be proven is NOT_RUN', () => {
  assert.strictEqual(statusOf(base({ markInfo: null })), 'NOT_RUN');
  assert.strictEqual(decideInstallOutcome(base({ markInfo: null })).code, 'scope_unproven_approved');
});

test('an install-start echo alone never proves the approved range', () => {
  const verdict = decideInstallOutcome(base({
    markInfo: null,
    taskStart: { rpc: 'mark-install-start', success: true, accepted: true, taskId: 'task-abc', scopeId: 'scope-1' }
  }));
  assert.strictEqual(verdict.status, 'NOT_RUN');
  assert.strictEqual(verdict.code, 'scope_unproven_approved');
});

test('a confirmed range that cannot be proven is NOT_RUN', () => {
  const verdict = decideInstallOutcome(base({
    taskStatus: [{ rpc: 'mark-task-status', response: { success: true, task: successTask({ confirmed: {} }) } }]
  }));
  assert.strictEqual(verdict.status, 'NOT_RUN');
  assert.strictEqual(verdict.code, 'scope_unproven_confirmed');
});

test('an install start that contradicts the approved range fails', () => {
  const verdict = decideInstallOutcome(base({
    taskStart: { rpc: 'mark-install-start', success: true, accepted: true, taskId: 'task-abc', scopeId: 'scope-2' }
  }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'scope_conflict');
});

test('a confirmation-request scope must agree with mark-info', () => {
  const verdict = decideInstallOutcome(base({
    markInfo: { scopeId: 'scope-1' },
    confirmRequest: { scopeId: 'scope-9' }
  }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'scope_conflict');
});

test('scope binding accepts a confirmation-only approval', () => {
  const verdict = validateScopeBinding({ confirmRequest: { scopeId: 'scope-1' }, confirmed: { scopeId: 'scope-1' } });
  assert.strictEqual(verdict.ok, true, JSON.stringify(verdict));
});

test('the batch validator rejects a non-test trust root', () => {
  const batch = clone(BATCH);
  batch.trustRoot.kind = 'PRODUCTION';
  const verdict = validateBatchManifest(batch, EXPECTED);
  assert.strictEqual(verdict.ok, false);
  assert.strictEqual(verdict.code, 'batch_manifest_invalid');
});

if (failures) {
  console.log(`browser install verdict self-test: FAIL (${failures})`);
  process.exit(1);
}
console.log('browser install verdict self-test: PASS');
