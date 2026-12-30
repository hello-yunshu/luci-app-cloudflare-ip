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
 * "package_hash_mismatch" and an explicit installed=false.
 *
 * Three pieces of evidence are never inferred:
 *   - the negative (tampered) run is bound to the positive run by an explicit
 *     same-batch manifest, not by file mtime or "the newest directory";
 *   - the hash-variant task must prove its own identity, terminal, error code
 *     and that nothing was installed;
 *   - the checked range approved by mark-info must equal the range the install
 *     task confirmed, and neither side may be filled from the other.
 */

const SUCCESS_PHASE = 'complete';
const SUCCESS_STATE = 'done';
const FAILURE_PHASES = ['recheck_failed', 'failed', 'canceled'];
// Calls whose failure invalidates the run: without their answers the page
// cannot have authorised or observed an installation.
const CRITICAL_RPCS = ['mark-info', 'mark-install', 'mark-task-status', 'mark-cancel'];
const HASH_ERROR = 'package_hash_mismatch';
const HEX40 = /^[0-9a-f]{40}$/i;
const HEX64 = /^[0-9a-f]{64}$/i;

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

// Missing evidence (a required field is absent) is NOT_RUN; contradictory
// evidence (a field says the opposite of what a pass requires) is FAIL.
function missing(code, detail) {
  return { ok: false, code, detail, missing: true };
}

function invalid(code, detail) {
  return { ok: false, code, detail, missing: false };
}

function isObject(value) {
  return Boolean(value) && typeof value === 'object' && !Array.isArray(value);
}

function fieldOf(object, key) {
  return isObject(object) ? object[key] : undefined;
}

/**
 * Validate the negative hash-variant evidence recorded by the preceding real
 * run.
 *
 * A pass requires all of: the run started a real task, the status entries
 * belong to that task, the task ended in phase "failed" with errorCode
 * "package_hash_mismatch", and the task explicitly reports installed=false
 * without an installed version or install readback. Missing fields are
 * NOT_RUN; a contradicted field is FAIL. A bare
 * {present:true, errorCode:'package_hash_mismatch'} is never enough.
 */
function validateHashEvidence(evidence) {
  if (!isObject(evidence)) {
    return missing('hash_evidence_missing', 'no hash-variant evidence was supplied');
  }
  if (evidence.present !== true) {
    return missing('hash_evidence_missing', `evidence file ${text(evidence.file) || '(none)'} was not readable`);
  }
  const start = isObject(evidence.taskStart) ? evidence.taskStart : {};
  const startId = text(evidence.taskId) || text(start.taskId) || text(start.response && start.response.taskId);
  if (!startId) {
    return missing('hash_evidence_task_missing', 'the negative run did not record the install task it started');
  }
  if (Object.prototype.hasOwnProperty.call(start, 'success') && start.success !== true) {
    return invalid('hash_evidence_invalid', `the negative install start was rejected (${text(start.errorCode) || 'no error code'})`);
  }
  const statuses = Array.isArray(evidence.taskStatus) ? evidence.taskStatus.filter(isObject) : [];
  if (!statuses.length && isObject(evidence.task)) statuses.push({ response: { task: evidence.task } });
  if (!statuses.length) {
    return missing('hash_evidence_task_status_missing', `no task status was recorded for ${startId}`);
  }
  const foreign = statuses.map(taskIdOf).filter(id => id && id !== startId);
  if (foreign.length) {
    return invalid('hash_evidence_wrong_task', `the negative evidence mixed task ${foreign[0]} with ${startId}`);
  }
  const mine = statuses.filter(entry => taskIdOf(entry) === startId);
  if (!mine.length) {
    return missing('hash_evidence_task_status_missing', `no task status carried ${startId}`);
  }
  const final = isObject(mine[mine.length - 1].response && mine[mine.length - 1].response.task)
    ? mine[mine.length - 1].response.task : {};
  const phase = text(final.phase);
  if (!phase) return missing('hash_evidence_incomplete', `task ${startId} recorded no terminal phase`);
  if (phase !== 'failed') return invalid('hash_evidence_invalid', `hash-variant task ${startId} ended in phase ${phase}, not failed`);
  if (final.errorCode !== HASH_ERROR) {
    return invalid('hash_evidence_invalid', `hash-variant task ${startId} ended with errorCode ${text(final.errorCode) || '(none)'}, not ${HASH_ERROR}`);
  }
  if (final.installed === true) {
    return invalid('hash_evidence_invalid', `hash-variant task ${startId} reported an installed package`);
  }
  if (final.installed !== false) {
    return missing('hash_evidence_incomplete', `hash-variant task ${startId} did not report installed=false`);
  }
  if (text(final.installedVersion)) {
    return invalid('hash_evidence_invalid', `hash-variant task ${startId} left installed version ${text(final.installedVersion)}`);
  }
  if (final.installReadback === true || text(final.installReadbackVersion) || text(final.installedPackage)) {
    return invalid('hash_evidence_invalid', `hash-variant task ${startId} recorded a package-manager readback after rejection`);
  }
  return { ok: true, code: 'hash_evidence_ok', taskId: startId, detail: `task ${startId} failed with ${HASH_ERROR} and installed nothing` };
}

/**
 * Validate the checked-range binding.
 *
 * The approved range has to come from the raw mark-info snapshot (or the
 * confirmation request that consumed that snapshot). The confirmed range has
 * to come from the same install task. Only then are both compared. An install
 * start response may repeat the approved range, but it can never be the only
 * evidence, and the terminal is never used to fill the approved side.
 */
function validateScopeBinding(binding) {
  const input = isObject(binding) ? binding : {};
  const approved = [];
  const add = (value, source) => {
    const id = text(value);
    if (id) approved.push({ id, source });
  };
  add(fieldOf(input.markInfo, 'scopeId'), 'mark-info');
  add(fieldOf(input.confirmRequest, 'scopeId'), 'confirmation-request');
  const confirmed = text(fieldOf(input.confirmed, 'scopeId')) || text(input.confirmedScopeId);
  if (!approved.length) {
    return missing('scope_unproven_approved', 'no approved checked range was captured from mark-info or the confirmation request');
  }
  const distinct = [...new Set(approved.map(entry => entry.id))];
  if (distinct.length > 1) {
    return invalid('scope_conflict', `approved ranges disagree: ${distinct.map(id => `${id} (${approved.filter(entry => entry.id === id).map(entry => entry.source).join(', ')})`).join(' vs ')}`);
  }
  // An install-start echo may repeat the approved range, but it can never stand
  // in for the approval and a contradiction is still a conflict.
  const echoed = text(fieldOf(input.start, 'scopeId'));
  if (echoed && echoed !== distinct[0]) {
    return invalid('scope_conflict', `mark-info approved ${distinct[0]} but the install start repeated ${echoed}`);
  }
  if (!confirmed) {
    return missing('scope_unproven_confirmed', 'the install task did not record the confirmed checked range');
  }
  if (distinct[0] !== confirmed) {
    return invalid('scope_mismatch', `approved range ${distinct[0]} but task ${text(fieldOf(input, 'taskId')) || '(unknown)'} confirmed ${confirmed}`);
  }
  return { ok: true, code: 'scope_bound', scopeId: confirmed, detail: `checked range ${confirmed} is approved and confirmed` };
}

/**
 * Validate the explicit same-batch manifest that binds the positive install run
 * and the negative tampered-package run.
 *
 * The manifest is written by the operator (or by the negative phase) and names
 * both runs, the guest, the candidate commit, the real package digest, the
 * deliberately wrong digest used by the negative index and the TEST_ONLY trust
 * root. Nothing here is discovered by directory order or file mtime, so an
 * older successful batch can never be reused for a newer candidate.
 */
function validateBatchManifest(manifest, expected) {
  const input = manifest;
  if (!isObject(input)) return missing('batch_manifest_missing', 'no same-batch run manifest was supplied');
  if (input.schemaVersion !== 1) {
    return invalid('batch_manifest_invalid', `unsupported batch manifest schemaVersion ${JSON.stringify(input.schemaVersion)}`);
  }
  const guest = input.guest;
  const trust = input.trustRoot;
  const pkg = input.package;
  const tampered = input.tampered;
  const runs = input.runs;

  const candidateSha = text(input.candidateSha);
  if (!candidateSha) return missing('batch_manifest_incomplete', 'the batch manifest did not record the candidate commit');
  if (!HEX40.test(candidateSha)) return invalid('batch_manifest_invalid', `candidate commit ${candidateSha} is not a full git SHA`);

  if (!isObject(guest)) return missing('batch_manifest_incomplete', 'the batch manifest did not record the guest');
  for (const key of ['image', 'release', 'arch']) {
    if (!text(guest[key])) return missing('batch_manifest_incomplete', `the batch manifest did not record guest.${key}`);
  }

  if (!isObject(trust)) return missing('batch_manifest_incomplete', 'the batch manifest did not record the test trust root');
  if (text(trust.kind) !== 'TEST_ONLY') {
    return invalid('batch_manifest_invalid', `the batch trust root is ${text(trust.kind) || '(none)'}, not TEST_ONLY`);
  }
  if (!HEX64.test(text(trust.publicKeySha256))) {
    return missing('batch_manifest_incomplete', 'the batch manifest did not record a test public key digest');
  }

  if (!isObject(pkg)) return missing('batch_manifest_incomplete', 'the batch manifest did not record the package');
  for (const key of ['name', 'version', 'format']) {
    if (!text(pkg[key])) return missing('batch_manifest_incomplete', `the batch manifest did not record package.${key}`);
  }
  if (!HEX64.test(text(pkg.sha256))) return missing('batch_manifest_incomplete', 'the batch manifest did not record the real package sha256');
  const want = isObject(expected) ? expected : {};
  for (const key of ['name', 'version', 'format']) {
    if (text(want[key]) && text(pkg[key]) !== text(want[key])) {
      return invalid('batch_package_mismatch', `the batch manifest recorded ${key} ${pkg[key]} but this run resolved ${want[key]}`);
    }
  }
  if (text(want.sha256) && text(pkg.sha256) !== text(want.sha256)) {
    return invalid('batch_package_mismatch', 'the batch manifest digest does not match the digest this run resolved');
  }

  if (!isObject(tampered)) return missing('batch_manifest_incomplete', 'the batch manifest did not record the tampered index digest');
  if (!HEX64.test(text(tampered.declaredSha256))) {
    return missing('batch_manifest_incomplete', 'the batch manifest did not record the deliberately wrong digest');
  }
  if (!HEX64.test(text(tampered.digest))) {
    return missing('batch_manifest_incomplete', 'the batch manifest did not record the negative index digest');
  }
  if (text(tampered.declaredSha256).toLowerCase() === text(pkg.sha256).toLowerCase()) {
    return invalid('batch_tampered_digest_matches', 'the negative index declared the real package digest, so nothing was tampered');
  }

  if (!isObject(runs)) return missing('batch_manifest_incomplete', 'the batch manifest did not record the two runs');
  const positive = isObject(runs.positive) ? runs.positive : {};
  const negative = isObject(runs.negative) ? runs.negative : {};
  for (const [label, run] of [['positive', positive], ['negative', negative]]) {
    if (!text(run.runId)) return missing('batch_manifest_incomplete', `the batch manifest did not record the ${label} run id`);
    if (!text(run.taskId)) return missing('batch_manifest_incomplete', `the batch manifest did not record the ${label} task id`);
  }
  if (text(positive.runId) === text(negative.runId)) {
    return invalid('batch_runs_collapsed', 'the positive and negative evidence point at the same run');
  }
  return {
    ok: true,
    code: 'batch_bound',
    candidateSha,
    positive: { runId: text(positive.runId), taskId: text(positive.taskId) },
    negative: { runId: text(negative.runId), taskId: text(negative.taskId) }
  };
}

/**
 * @param {object} evidence
 * @param {string} evidence.phase            'success' | 'hash'
 * @param {object} evidence.expected         {package, version, format, sha256}
 * @param {object} evidence.taskStart        {rpc, success, accepted, taskId, errorCode}
 * @param {Array}  evidence.taskStatus       [{rpc, response:{success, task:{...}}, markCapability}]
 * @param {Array}  evidence.ui               [{pathPassed, recheckFailed, installedText, hashFailureText}]
 * @param {object} evidence.hashEvidence     validateHashEvidence() input, success phase only
 * @param {object} evidence.batch            explicit same-batch manifest, success phase only
 * @param {object} evidence.markInfo         raw mark-info snapshot that approved the range
 * @param {object} evidence.confirmRequest   confirmation request that consumed that snapshot
 * @param {Array}  evidence.rpcErrors        [{rpc, status, error}]
 * @returns {{status:'PASS'|'FAIL'|'NOT_RUN', code:string, reasons:string[]}}
 */
function decideInstallOutcome(evidence) {
  const input = isObject(evidence) ? evidence : {};
  const reasons = [];
  const fail = (code, detail) => ({ status: 'FAIL', code, reasons: reasons.concat(`${code}: ${detail}`) });
  const notRun = (code, detail) => ({ status: 'NOT_RUN', code, reasons: reasons.concat(`${code}: ${detail}`) });
  const phase = text(input.phase) || 'success';
  const expected = isObject(input.expected) ? input.expected : {};
  const statuses = Array.isArray(input.taskStatus) ? input.taskStatus : [];
  const ui = Array.isArray(input.ui) ? input.ui : [];
  const rpcErrors = Array.isArray(input.rpcErrors) ? input.rpcErrors : [];
  const start = isObject(input.taskStart) ? input.taskStart : {};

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
    if (text(final.phase) !== 'failed' || text(final.errorCode) !== HASH_ERROR) {
      return fail('hash_variant_not_rejected', `task ${startId} ended in ${text(final.phase) || 'unknown'} / ${text(final.errorCode) || 'no error'}`);
    }
    if (final.installed === true) return fail('hash_variant_installed', 'a rejected package was still reported as installed');
    if (final.installed !== false) return notRun('hash_variant_unproven', `task ${startId} did not report installed=false`);
    if (text(final.installedVersion)) return fail('hash_variant_installed', 'a rejected package left an installed version behind');
    if (final.installReadback === true || text(final.installReadbackVersion) || text(final.installedPackage)) {
      return fail('hash_variant_installed', 'the rejected package was found by a package-manager readback');
    }
    return { status: 'PASS', code: 'hash_variant_rejected', reasons: [`task ${startId} failed with ${HASH_ERROR} and installed nothing`] };
  }

  // --- success phase -------------------------------------------------------
  if (!input.taskStart) return notRun('task_start_missing', 'the install start response was not captured');
  const startResponse = isObject(start.response) ? start.response : start;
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

  // The checked range must be the one mark-info approved and the task
  // confirmed. A page label, a terminal-only value or an install-start echo
  // alone is never enough.
  const scope = validateScopeBinding({
    markInfo: input.markInfo,
    confirmRequest: input.confirmRequest,
    start: startResponse,
    confirmed: final.confirmed,
    taskId: startId
  });
  if (!scope.ok) {
    if (scope.code === 'scope_conflict' || scope.code === 'scope_mismatch') return fail(scope.code, scope.detail);
    return notRun(scope.code, scope.detail);
  }

  // A page that contradicts the contract terminal is a failure, not a pass.
  const contradicting = ui.find(view => view && view.recheckFailed === true && view.pathPassed !== true);
  if (contradicting) {
    return fail('ui_contradicts_rpc', 'the page reported direct conditions not passed while the task reported success');
  }

  // Both runs must come from one explicitly recorded batch.
  const batch = validateBatchManifest(input.batch, expected);
  if (!batch.ok) {
    if (batch.code === 'batch_package_mismatch' || batch.code === 'batch_tampered_digest_matches' || batch.code === 'batch_runs_collapsed' || batch.code === 'batch_manifest_invalid') {
      return fail(batch.code, batch.detail);
    }
    return notRun(batch.code, batch.detail);
  }
  if (batch.positive.taskId !== startId) {
    return fail('batch_positive_task_mismatch', `the batch manifest names task ${batch.positive.taskId} but this run started ${startId}`);
  }

  const hash = validateHashEvidence(input.hashEvidence);
  if (!hash.ok) {
    if (hash.missing) return notRun(hash.code, hash.detail);
    return fail(hash.code, hash.detail);
  }
  if (hash.taskId !== batch.negative.taskId) {
    return fail('batch_negative_task_mismatch', `the batch manifest names negative task ${batch.negative.taskId} but the evidence is task ${hash.taskId}`);
  }
  if (text(input.hashEvidence.runId) && text(input.hashEvidence.runId) !== batch.negative.runId) {
    return fail('batch_negative_run_mismatch', `the batch manifest names negative run ${batch.negative.runId} but the evidence came from ${input.hashEvidence.runId}`);
  }

  return {
    status: 'PASS',
    code: 'install_verified',
    reasons: [
      `task ${startId} completed with installed ${expected.version} and a proven current path`,
      `checked range ${scope.scopeId} is approved by mark-info and confirmed by the task`,
      `batch ${batch.candidateSha} bound run ${batch.positive.runId} to negative run ${batch.negative.runId}`,
      `negative task ${hash.taskId} failed with ${HASH_ERROR} and installed nothing`
    ]
  };
}

module.exports = {
  decideInstallOutcome,
  validateHashEvidence,
  validateScopeBinding,
  validateBatchManifest,
  SUCCESS_PHASE,
  SUCCESS_STATE,
  FAILURE_PHASES,
  CRITICAL_RPCS,
  HASH_ERROR
};
