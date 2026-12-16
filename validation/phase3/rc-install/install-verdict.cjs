'use strict';
/**
 * Verdict logic for the real TEST_ONLY Mark-installation browser acceptance.
 *
 * The browser script used to treat "the wait ended" as "the assertion passed":
 * a recheck-failed page and a hard-coded hash flag were enough for exit code 0.
 * The decision is kept here, dependency-free, so it can be unit-tested without
 * a browser. The real acceptance feeds it only observations captured from the
 * page and from the actual rpcd responses; it must never inject a verdict, and
 * a missing piece of evidence is NOT_RUN rather than a pass.
 *
 * Contract of the install task (package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/mark-install.sh):
 *   success terminal: phase "complete", state "done", installed true,
 *                     installedVersion equal to the confirmed version,
 *                     pathProven true.
 *   failure terminals: phase "recheck_failed" | "failed" | "canceled".
 * A hash variant run must end in phase "failed" with errorCode
 * "package_hash_mismatch" and nothing installed.
 */

const SUCCESS_PHASE = 'complete';
const SUCCESS_STATE = 'done';
const FAILURE_PHASES = ['recheck_failed', 'failed', 'canceled'];
// Calls whose failure invalidates the run: without their answers the page
// cannot have authorised or observed an installation.
const CRITICAL_RPCS = ['mark-install-info', 'mark-install-start', 'mark-task-status', 'mark-cancel'];

function text(value) {
  return typeof value === 'string' ? value : '';
}

function num(value) {
  return typeof value === 'number' && Number.isFinite(value) ? value : null;
}

function taskIdOf(entry) {
  const response = entry && entry.response ? entry.response : {};
  const task = response.task && typeof response.task === 'object' ? response.task : {};
  return text(task.taskId) || text(response.taskId);
}

function collectTaskIds(statuses) {
  const ids = new Set();
  for (const entry of statuses) {
    const id = taskIdOf(entry);
    if (id) ids.add(id);
  }
  return ids;
}

/**
 * Validate the negative hash-variant evidence recorded by the preceding real
 * run. Only a task that actually failed with the hash mismatch error and left
 * nothing installed proves that a tampered package was refused.
 */
function validateHashEvidence(evidence) {
  if (!evidence || typeof evidence !== 'object') {
    return { ok: false, code: 'hash_evidence_missing', detail: 'no hash-variant evidence was supplied' };
  }
  if (!evidence.present) {
    return { ok: false, code: 'hash_evidence_missing', detail: `evidence file ${text(evidence.file) || '(none)'} was not readable` };
  }
  if (evidence.errorCode !== 'package_hash_mismatch') {
    return {
      ok: false,
      code: 'hash_evidence_invalid',
      detail: `hash-variant task ended with errorCode ${text(evidence.errorCode) || '(none)'}, not package_hash_mismatch`
    };
  }
  if (evidence.installed === true) {
    return { ok: false, code: 'hash_evidence_invalid', detail: 'the hash-variant task reported an installed package' };
  }
  if (evidence.phase && evidence.phase !== 'failed') {
    return { ok: false, code: 'hash_evidence_invalid', detail: `the hash-variant task ended in phase ${evidence.phase}` };
  }
  return { ok: true, code: 'hash_evidence_ok' };
}

/**
 * @param {object} evidence
 * @param {string} evidence.phase            'success' | 'hash'
 * @param {object} evidence.expected         {package, version, format, sha256}
 * @param {object} evidence.taskStart        {rpc, success, accepted, taskId, errorCode}
 * @param {Array}  evidence.taskStatus       [{rpc, response:{success, task:{...}}, markCapability}]
 * @param {Array}  evidence.ui               [{pathPassed, recheckFailed, installedText, hashFailureText}]
 * @param {object} evidence.hashEvidence     validateHashEvidence() input, success phase only
 * @param {Array}  evidence.rpcErrors        [{rpc, status, error}]
 * @returns {{status:'PASS'|'FAIL'|'NOT_RUN', code:string, reasons:string[]}}
 */
function decideInstallOutcome(evidence) {
  const input = evidence && typeof evidence === 'object' ? evidence : {};
  const reasons = [];
  const fail = (code, detail) => ({ status: 'FAIL', code, reasons: reasons.concat(`${code}: ${detail}`) });
  const notRun = (code, detail) => ({ status: 'NOT_RUN', code, reasons: reasons.concat(`${code}: ${detail}`) });
  const phase = text(input.phase) || 'success';
  const expected = input.expected && typeof input.expected === 'object' ? input.expected : {};
  const statuses = Array.isArray(input.taskStatus) ? input.taskStatus : [];
  const ui = Array.isArray(input.ui) ? input.ui : [];
  const rpcErrors = Array.isArray(input.rpcErrors) ? input.rpcErrors : [];
  const start = input.taskStart && typeof input.taskStart === 'object' ? input.taskStart : {};

  // A denied or failed install-critical call can never be a pass, whatever the
  // page rendered afterwards.
  for (const error of rpcErrors) {
    const rpc = text(error && error.rpc);
    if (!CRITICAL_RPCS.includes(rpc)) continue;
    return fail('critical_rpc_failed', `${rpc} returned ${text(String(error.status || '')) || 'an error'}${error.error ? ` (${error.error})` : ''}`);
  }

  if (phase === 'hash') {
    const startId = text(start.taskId) || text(start.response && start.response.taskId);
    if (!startId) return notRun('task_id_missing', 'the install start response did not contain a task id');
    const mine = statuses.filter(entry => taskIdOf(entry) === startId);
    if (!mine.length) return notRun('task_status_missing', `no task status was captured for task ${startId}`);
    const final = mine[mine.length - 1].response.task;
    if (text(final.phase) !== 'failed' || text(final.errorCode) !== 'package_hash_mismatch') {
      return fail('hash_variant_not_rejected', `task ${startId} ended in ${text(final.phase) || 'unknown'} / ${text(final.errorCode) || 'no error'}`);
    }
    if (final.installed === true) return fail('hash_variant_installed', 'a rejected package was still reported as installed');
    if (text(final.installedVersion)) return fail('hash_variant_installed', 'a rejected package left an installed version behind');
    return { status: 'PASS', code: 'hash_variant_rejected', reasons: [`task ${startId} failed with package_hash_mismatch and installed nothing`] };
  }

  // --- success phase -------------------------------------------------------
  if (!input.taskStart) return notRun('task_start_missing', 'the install start response was not captured');
  const startResponse = start.response && typeof start.response === 'object' ? start.response : start;
  if (startResponse.success !== true) {
    return fail('start_rejected', `install start returned ${text(startResponse.errorCode) || 'an error'}`);
  }
  const startId = text(startResponse.taskId) || text(start.taskId);
  if (!startId) return notRun('task_id_missing', 'the install start response did not contain a task id');

  const seenIds = collectTaskIds(statuses);
  if (!seenIds.size) return notRun('task_status_missing', 'no task status was captured');
  const foreign = [...seenIds].filter(id => id !== startId);
  if (foreign.length) return fail('wrong_task', `status was observed for ${foreign.join(',')} instead of ${startId}`);
  if (statuses.some(entry => !taskIdOf(entry))) {
    return notRun('task_status_incomplete', 'a captured task status carried no task id');
  }

  const mine = statuses.filter(entry => taskIdOf(entry) === startId);
  for (const entry of mine) {
    const task = entry.response.task || {};
    if (FAILURE_PHASES.includes(text(task.phase))) {
      return fail(`task_${text(task.phase)}`, `task ${startId} ended in ${text(task.phase)}${task.errorCode ? ` (${task.errorCode})` : ''}`);
    }
  }
  const last = mine[mine.length - 1].response;
  const final = last.task || {};
  if (text(final.phase) !== SUCCESS_PHASE) {
    return notRun('terminal_missing', `no ${SUCCESS_PHASE} terminal was captured for task ${startId} (last: ${text(final.phase) || 'none'})`);
  }
  if (text(final.state) !== SUCCESS_STATE) {
    return fail('terminal_state_mismatch', `phase ${SUCCESS_PHASE} was recorded with state ${text(final.state) || 'none'}`);
  }
  if (final.installed !== true) return fail('not_installed', 'the successful task did not report an installed package');
  if (text(final.installedVersion) !== text(expected.version)) {
    return fail('version_mismatch', `installed ${text(final.installedVersion) || '(none)'} but confirmed ${text(expected.version) || '(none)'}`);
  }
  if (final.pathProven !== true) return fail('path_not_proven', 'the installed component did not prove the current direct path');
  if (text(expected.package) && text(final.package) && text(final.package) !== text(expected.package)) {
    return fail('package_mismatch', `installed ${final.package} but confirmed ${expected.package}`);
  }

  // The checked range must be the one the task was authorised against. It is
  // read from the same RPC responses, not from a page label.
  const scopeFromStart = text(start.scopeId);
  const scopeFromStatus = text(final.scopeId) ||
    text(final.confirmed && final.confirmed.scopeId) ||
    text(last.markCapability && last.markCapability.checkedScope && last.markCapability.checkedScope.scopeId);
  if (scopeFromStart && scopeFromStatus && scopeFromStart !== scopeFromStatus) {
    return fail('scope_mismatch', `confirmed range ${scopeFromStart} but task status reported ${scopeFromStatus}`);
  }
  if (!scopeFromStart && !scopeFromStatus) {
    return notRun('scope_missing', 'neither the confirmation nor the task status carried the checked range');
  }

  // A page that contradicts the contract terminal is a failure, not a pass.
  const contradicting = ui.find(view => view && view.recheckFailed === true && view.pathPassed !== true);
  if (contradicting) {
    return fail('ui_contradicts_rpc', 'the page reported direct conditions not passed while the task reported success');
  }

  const hash = validateHashEvidence(input.hashEvidence);
  if (hash.code === 'hash_evidence_missing') return notRun(hash.code, hash.detail);
  if (!hash.ok) return fail(hash.code, hash.detail);

  return {
    status: 'PASS',
    code: 'install_verified',
    reasons: [
      `task ${startId} completed with installed ${expected.version} and a proven current path`,
      `checked range ${scopeFromStatus || scopeFromStart}`,
      'the tampered package was rejected with package_hash_mismatch and nothing was installed'
    ]
  };
}

module.exports = {
  decideInstallOutcome,
  validateHashEvidence,
  SUCCESS_PHASE,
  SUCCESS_STATE,
  FAILURE_PHASES,
  CRITICAL_RPCS
};
