#!/usr/bin/env node
'use strict';
/*
 * Self-test for the real-installation acceptance verdict.
 *
 * The browser script repeatedly passed when it should have failed: it treated
 * the end of the wait as success, accepted a recheck-failed page, and hard-coded
 * the hash-failure observation. These fixtures exercise only the decision logic;
 * the real acceptance never injects state and still has to capture it from LuCI.
 */
const assert = require('assert');
const path = require('path');
const { decideInstallOutcome } = require(path.resolve(__dirname, '../validation/phase3/rc-install/install-verdict.cjs'));

const EXPECTED = {
  package: 'cloudflare-ip-mark-exec',
  version: '3.1.0-r1',
  format: 'ipk',
  sha256: 'a'.repeat(64)
};
const HASH_OK = { present: true, file: 'browser-results.partial.json', phase: 'failed', errorCode: 'package_hash_mismatch', installed: false };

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
    hashEvidence: HASH_OK,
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
  const verdict = decideInstallOutcome(base({
    hashEvidence: { present: true, file: 'evidence.json', phase: 'failed', errorCode: 'download_failed', installed: false }
  }));
  assert.strictEqual(verdict.status, 'FAIL');
  assert.strictEqual(verdict.code, 'hash_evidence_invalid');
});

test('hash evidence that installed something fails', () => {
  const verdict = decideInstallOutcome(base({
    hashEvidence: { present: true, file: 'evidence.json', phase: 'failed', errorCode: 'package_hash_mismatch', installed: true }
  }));
  assert.strictEqual(verdict.status, 'FAIL');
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

if (failures) {
  console.log(`browser install verdict self-test: FAIL (${failures})`);
  process.exit(1);
}
console.log('browser install verdict self-test: PASS');
