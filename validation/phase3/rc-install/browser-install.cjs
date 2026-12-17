#!/usr/bin/env node
/* Real LuCI browser evidence for TEST_ONLY isolated Mark installation. No mocks. */
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { chromium } = require('playwright');
const { decideInstallOutcome } = require('./install-verdict.cjs');

// Every run keeps its own artefacts so a later run cannot overwrite the
// evidence of an earlier one, including fatal and partial results.
const RUN_ID = String(process.env.CFIP_RUN_ID || new Date().toISOString().replace(/[:.]/g, '-'))
  .replace(/[^A-Za-z0-9._-]/g, '_');
const OUT = path.resolve(__dirname, '../screenshots/rc/install', RUN_ID);
const RAW = path.resolve(__dirname, 'raw/runs', RUN_ID);
const BASE = process.env.CFIP_UI_BASE || 'http://127.0.0.1:18280';
const PASSWORD = process.env.CFIP_LUCI_PASSWORD;
if (!PASSWORD) throw new Error('CFIP_LUCI_PASSWORD is required');
fs.mkdirSync(OUT, { recursive: true });
fs.mkdirSync(RAW, { recursive: true });
const results = {
  schemaVersion: 2,
  runId: RUN_ID,
  testOnly: true,
  warning: 'TEST_ONLY temporary signed feed and VM helper trust overrides; not the production Yun source and not release approval.',
  base: BASE,
  startedAt: new Date().toISOString(),
  viewports: { desktop: [1440, 1000], mobile: [375, 812] },
  steps: [],
  screenshots: [],
  rpcTranscript: [],
  rpcResponses: [],
  rpcErrors: [],
  taskStart: null,
  markInfo: null,
  taskStatus: [],
  errors: []
};
// Request id -> rpc name, so a batch response can be attributed even though the
// reply itself does not carry the method name.
const PENDING_RPC = new Map();
const PENDING_BODIES = [];

async function flushRpc() {
  await Promise.all(PENDING_BODIES.splice(0, PENDING_BODIES.length));
}

function lastTaskStatus() {
  return results.taskStatus.length ? results.taskStatus[results.taskStatus.length - 1].response : null;
}

function expectedPackage() {
  const info = results.rpcResponses.filter(r => r.rpc === 'mark-info').map(r => r.data).filter(Boolean).pop();
  const infoPkg = info && info.package && typeof info.package === 'object' ? info.package : {};
  const startConfirmed = results.taskStart && typeof results.taskStart === 'object' && results.taskStart.confirmed
    ? results.taskStart.confirmed : {};
  const status = lastTaskStatus();
  const taskConfirmed = status && status.task && status.task.confirmed ? status.task.confirmed : {};
  const pick = key => infoPkg[key] || startConfirmed[key] || taskConfirmed[key] || '';
  return {
    package: pick('name') || pick('package') || 'cloudflare-ip-mark-exec',
    version: pick('version'),
    format: pick('format'),
    sha256: pick('sha256'),
    source: infoPkg.version ? 'mark-info' : (startConfirmed.version ? 'confirmation' : 'task-record')
  };
}

// The tampered-package run is a separate real run, bound to this one by an
// explicit same-batch manifest. Directory order and file mtime are never used:
// an older successful batch must not be reusable for a newer candidate.
const RUNS_ROOT = path.resolve(__dirname, 'raw/runs');
const BATCH_MANIFEST = process.env.CFIP_BATCH_MANIFEST
  ? path.resolve(process.env.CFIP_BATCH_MANIFEST) : null;

function readBatchManifest() {
  if (!BATCH_MANIFEST) {
    return { present: false, file: null, reason: 'CFIP_BATCH_MANIFEST is not set, so no batch can prove the negative run' };
  }
  let document = null;
  try {
    document = JSON.parse(fs.readFileSync(BATCH_MANIFEST, 'utf8'));
  } catch (error) {
    return { present: false, file: BATCH_MANIFEST, reason: `the batch manifest is not readable JSON: ${error.message}` };
  }
  return { present: true, file: BATCH_MANIFEST, manifest: document };
}

// Read exactly the run named by the manifest. A missing file is NOT_RUN for
// that run, never a reason to fall back to another directory.
function readHashEvidence(batch) {
  const manifest = batch && batch.present ? batch.manifest : null;
  const negative = manifest && manifest.runs && manifest.runs.negative;
  const runId = negative && typeof negative.runId === 'string' ? negative.runId.replace(/[^A-Za-z0-9._-]/g, '_') : '';
  if (!runId) {
    return { present: false, file: batch ? batch.file : null, reason: 'the batch manifest did not name a negative run' };
  }
  const file = path.join(RUNS_ROOT, runId, 'browser-results.partial.json');
  let document = null;
  try {
    document = JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch (error) {
    return { present: false, file, runId, reason: `the negative run ${runId} left no readable result: ${error.message}` };
  }
  if (String(document.runId || '') !== runId) {
    return { present: false, file, runId, reason: `the negative run file belongs to ${document.runId || '(none)'}, not ${runId}` };
  }
  if (document.phase !== 'hash') {
    return { present: false, file, runId, reason: `run ${runId} is a ${document.phase || '(none)'} run, not a hash-variant run` };
  }
  const start = document.taskStart && typeof document.taskStart === 'object' ? document.taskStart : {};
  const startId = String(start.taskId || (start.response && start.response.taskId) || '');
  const statuses = Array.isArray(document.taskStatus) ? document.taskStatus : [];
  return {
    present: true,
    file,
    runId,
    taskId: startId,
    taskStart: start,
    taskStatus: statuses.filter(entry => entry && entry.response && entry.response.task && String(entry.response.task.taskId || '') === startId)
  };
}

// Phase 1 records the identity of the run that produced the rejected package.
// Phase 2 must be pointed at this file through CFIP_BATCH_MANIFEST; it never
// searches for a "latest" run.
function writeBatchEntry(taskId) {
  const pkg = expectedPackage();
  const entry = {
    schemaVersion: 1,
    createdBy: 'validation/phase3/rc-install/browser-install.cjs',
    createdAt: new Date().toISOString(),
    candidateSha: process.env.CFIP_CANDIDATE_SHA || '',
    guest: {
      image: process.env.CFIP_GUEST_IMAGE || '',
      release: process.env.CFIP_GUEST_RELEASE || '',
      arch: process.env.CFIP_GUEST_ARCH || 'x86_64'
    },
    trustRoot: { kind: 'TEST_ONLY', publicKeySha256: process.env.CFIP_TEST_TRUST_SHA256 || '' },
    package: { name: pkg.package, version: pkg.version, format: pkg.format, sha256: pkg.sha256 },
    tampered: {
      digest: process.env.CFIP_TAMPERED_INDEX_DIGEST || '',
      declaredSha256: process.env.CFIP_TAMPERED_SHA256 || ''
    },
    runs: { negative: { runId: RUN_ID, taskId: String(taskId || '') } }
  };
  fs.writeFileSync(path.join(RAW, 'batch-entry.json'), `${JSON.stringify(entry, null, 2)}\n`);
  return entry;
}

async function mark(label, page, extra = {}) {  const state = await page.evaluate(() => {
    const clean = s => (s || '').replace(/[0-9a-f]{48}/gi, '[TOKEN_REDACTED]').trim();
    const modal = document.querySelector('#modal_overlay, .modal');
    return {
      url: location.href,
      title: document.title,
      markText: clean(document.querySelector('.cfi-mark-install')?.innerText),
      modalText: clean(modal && modal.offsetParent !== null ? modal.innerText : ''),
      alertText: clean([...document.querySelectorAll('.alert-message, .cbi-notice, .notice')]
        .filter(n => n.offsetParent !== null).map(n => n.innerText).join('\n')),
      bodyHasNeedsComponent: /Direct-path compatibility component needed|需要直连兼容组件/.test(document.body.innerText),
      bodyHasHashFailure: /hash did not match|哈希与已验证元数据不匹配/.test(document.body.innerText),
      bodyHasInstalled: /Component installed|组件已安装/.test(document.body.innerText),
      bodyHasRecheckFailed: /direct conditions not yet passed|直连条件尚未通过/.test(document.body.innerText),
      bodyHasPathPassed: /Direct conditions passed|直连条件已通过/.test(document.body.innerText),
      installButtons: [...document.querySelectorAll('button')].filter(b => b.offsetParent !== null && /compatible component|installation information/i.test(b.innerText)).map(b => ({ text: b.innerText, disabled: b.disabled })),
      confirmButtons: [...document.querySelectorAll('.cfi-mark-confirm-install')].map(b => ({ text: b.innerText, disabled: b.disabled })),
      taskStatus: document.querySelector('.cfi-mark-phase')?.textContent?.trim() || null
    };
  });
  const item = { label, at: new Date().toISOString(), ...state, ...extra };
  results.steps.push(item);
  console.log(label, JSON.stringify({ markText: state.markText, modalText: state.modalText, taskStatus: state.taskStatus }));
  return item;
}

async function screenshot(page, name, fullPage = true) {
  await page.evaluate(() => {
    if (document.getElementById('cfi-test-only-evidence')) return;
    const bar = document.createElement('div');
    bar.id = 'cfi-test-only-evidence';
    bar.textContent = 'TEST_ONLY — isolated VM / temporary signed feed / NOT production Yun / NOT release approval';
    bar.style.cssText = 'position:fixed;z-index:2147483647;left:0;right:0;bottom:0;background:#7a271a;color:#fff;font:600 12px/1.4 monospace;padding:6px 10px;text-align:center;letter-spacing:.2px;pointer-events:none';
    document.body.appendChild(bar);
  });
  const file = path.join(OUT, `${name}.png`);
  await page.screenshot({ path: file, fullPage });
  const bytes = fs.readFileSync(file);
  const png = {
    name,
    path: path.relative(path.resolve(__dirname, '../../..'), file),
    bytes: bytes.length,
    sha256: crypto.createHash('sha256').update(bytes).digest('hex'),
    width: await page.evaluate(() => document.documentElement.clientWidth),
    height: await page.evaluate(() => document.documentElement.clientHeight),
    viewport: page.viewportSize(),
    testOnlyBanner: true,
    at: new Date().toISOString()
  };
  results.screenshots.push(png);
  console.log('SCREENSHOT', name, png.sha256.slice(0, 12), png.width);
}

async function login(page) {
  await page.goto(BASE + '/cgi-bin/luci/', { waitUntil: 'domcontentloaded', timeout: 60000 });
  const user = page.locator('input[name="luci_username"]');
  if (await user.count()) {
    await user.fill('root');
    const password = page.locator('input[name="luci_password"]');
    await password.fill(PASSWORD);
    const submit = page.locator('button.login-submit, button[type="submit"], input[type="submit"]').first();
    try {
      await Promise.all([
        page.waitForNavigation({ waitUntil: 'domcontentloaded', timeout: 30000 }),
        submit.click()
      ]);
    } catch (error) {
      // Some themes hide the submit button and only post the form on Enter.
      await Promise.all([
        page.waitForNavigation({ waitUntil: 'domcontentloaded', timeout: 30000 }),
        password.press('Enter')
      ]).catch(() => {});
    }
  }
  if (await page.locator('input[name="luci_password"]').count()) throw new Error('login failed');
}

async function gotoSettings(page) {
  await page.goto(BASE + '/cgi-bin/luci/admin/services/cf_ip/settings', { waitUntil: 'domcontentloaded', timeout: 60000 });
  await page.locator('.cfi-direct-path-state, .cfi-mark-install').first().waitFor({ timeout: 45000 });
  await page.waitForFunction(() => !document.querySelector('.cfi-direct-path-state')?.innerText.includes('Checking'), { timeout: 45000 }).catch(() => {});
}

async function ensureScope(page) {
  // A guest without any stored scope first offers the non-measuring "Check
  // candidate range" action. It must be driven from the real page, not seeded
  // from a CLI helper, so the recorded flow starts at the operator's first step.
  const check = page.getByText(/Check candidate range|检查候选范围/).first();
  if (await check.count() && await check.isVisible().catch(() => false)) {
    await check.click();
    // The post-check render reads the configuration again; when that read is
    // delayed the card can stay on the in-progress label. The check itself is
    // already persisted, so a reload re-reads the stored evidence instead of
    // waiting on a spinner forever. The reload is recorded, not hidden.
    await page.waitForTimeout(8000);
    const settled = await page.evaluate(() => {
      const state = document.querySelector('.cfi-direct-path-state');
      const text = state ? state.innerText : '';
      return !/not checked yet|尚未检查|Checking|正在检查/i.test(text);
    }).catch(() => false);
    if (!settled) {
      results.errors.push({ kind: 'ui', text: 'candidate-range card did not settle after the real check; reloading to re-read stored evidence' });
      await page.reload({ waitUntil: 'domcontentloaded', timeout: 60000 });
      await page.locator('.cfi-direct-path-state, .cfi-mark-install').first().waitFor({ timeout: 60000 });
      await page.waitForTimeout(3000);
    }
  }
}

async function openConfirm(page) {
  // A verified-but-unproven scope first offers the non-measuring
  // "Get installation information" affordance (no class), which resolves
  // package availability and then exposes the install button.
  const info = page.getByText(/Get installation information|获取安装信息/).first();
  const confirm = page.locator('#modal_overlay .cfi-mark-confirm-install');
  if (await info.count() && await info.isVisible().catch(() => false)) {
    await info.click();
    // The trusted lookup is asynchronous: it either opens the confirmation
    // modal by itself or exposes the install button, so wait for either.
    await Promise.race([
      confirm.first().waitFor({ state: 'visible', timeout: 120000 }).catch(() => {}),
      page.locator('.cfi-mark-install-button').first().waitFor({ state: 'visible', timeout: 120000 }).catch(() => {})
    ]);
  }
  // The affordance lives inside the information modal once the fetch succeeded,
  // so prefer the modal instance: a page-level match is covered by the overlay
  // and can never be clicked.
  // A successful verified lookup opens the confirmation modal by itself; the
  // page-level install button is only needed when it did not.
  if ((await confirm.count()) === 0 || !(await confirm.first().isVisible().catch(() => false))) {
    const scoped = page.locator('#modal_overlay .cfi-mark-install-button');
    const install = (await scoped.count()) > 0 ? scoped.first() : page.locator('.cfi-mark-install-button').first();
    await install.waitFor({ state: 'visible', timeout: 120000 });
    await install.click();
  }
  await confirm.first().waitFor({ state: 'visible', timeout: 60000 });
}

async function pollTask(page, label, expected, timeoutMs = 180000) {
  const deadline = Date.now() + timeoutMs;
  let last = '';
  let transientShot = false;
  while (Date.now() < deadline) {
    const s = await mark(label, page);
    const key = JSON.stringify([s.taskStatus, s.markText, s.modalText]);
    if (key !== last) console.log('TASK', label, s.taskStatus, s.markText?.slice(0, 220));
    last = key;
    if (!transientShot && /正在下载|正在校验|正在安装|Downloading|Verifying|Installing/i.test(s.markText || '')) {
      await screenshot(page, expected === 'hash' ? 'downloading-hash-variant-1440' : 'installing-good-1440');
      transientShot = true;
    }
    if (expected === 'hash' && s.bodyHasHashFailure) return s;
    if (expected === 'success' && (s.bodyHasRecheckFailed || s.bodyHasPathPassed)) return s;
    await page.waitForTimeout(1000);
  }
  throw new Error(`task timeout: ${label}`);
}

async function main() {
  const browser = await chromium.launch({
    headless: true,
    // Allows an authorised host browser (for example the cloud image Chrome)
    // when Playwright's bundled build is not installed on this machine.
    executablePath: process.env.CFIP_CHROME || undefined
  });
  const context = await browser.newContext({ viewport: { width: 1440, height: 1000 }, ignoreHTTPSErrors: false });
  const page = await context.newPage();
  page.setDefaultTimeout(90000);
  results.phase = process.env.CFIP_PHASE || 'hash';
  page.on('console', msg => { if (msg.type() === 'error') results.errors.push({ kind: 'console', text: msg.text().replace(/[0-9a-f]{48}/gi, '[TOKEN_REDACTED]') }); });
  page.on('pageerror', error => results.errors.push({ kind: 'pageerror', text: String(error && error.stack || error).replace(/[0-9a-f]{48}/gi, '[TOKEN_REDACTED]') }));
  page.on('request', request => {
    // LuCI batches ubus calls, so the install payload is one element of an
    // array body. Record only cf_ip calls, streaming to disk so an interrupted
    // run still leaves the exact rejected payload behind.
    if (!request.url().includes('/ubus') || request.method() !== 'POST') return;
    let frames = [];
    try {
      const parsed = JSON.parse(request.postData() || 'null');
      frames = Array.isArray(parsed) ? parsed : [parsed];
    } catch (e) { return; }
    for (const frame of frames) {
      const params = frame && Array.isArray(frame.params) ? frame.params : null;
      if (!params || params[1] !== 'cf_ip') continue;
      const args = (params[3] && typeof params[3] === 'object') ? Object.assign({}, params[3]) : {};
      for (const key of Object.keys(args)) {
        const value = args[key];
        args[key] = typeof value === 'string' && /^[0-9a-f]{20,}$/i.test(value)
          ? `[hex len=${value.length}]` : value;
      }
      const entry = { at: new Date().toISOString(), id: frame.id, rpc: params[2], argKeys: Object.keys(args).sort(), args };
      PENDING_RPC.set(String(frame.id), params[2]);
      results.rpcTranscript.push(entry);
      try { fs.appendFileSync(path.join(RAW, 'ubus-requests.ndjson'), `${JSON.stringify(entry)}\n`); } catch (e) {}
    }
  });
  page.on('response', response => {
    if (!response.url().includes('/ubus/')) return;
    results.rpcTranscript.push({ at: new Date().toISOString(), status: response.status(), url: response.url().replace(/[0-9a-f]{32}/g, '[SESSION_REDACTED]') });
    // LuCI replies to a batch with one result per request id. The body is the
    // only proof that the page observed a real terminal state, so it is read
    // for every cf_ip call instead of trusting the rendered card.
    PENDING_BODIES.push((async () => {
      let payload = null;
      try { payload = await response.json(); } catch (e) { return; }
      const frames = Array.isArray(payload) ? payload : [payload];
      for (const frame of frames) {
        const rpc = PENDING_RPC.get(String(frame && frame.id));
        if (!rpc) continue;
        if (frame.error) {
          results.rpcErrors.push({ at: new Date().toISOString(), rpc, status: response.status(), error: frame.error && (frame.error.message || frame.error.code || frame.error) });
          continue;
        }
        const result = Array.isArray(frame.result) ? frame.result : null;
        if (!result) continue;
        const code = typeof result[0] === 'number' ? result[0] : -1;
        const data = result[1] === undefined ? null : result[1];
        if (code !== 0) {
          results.rpcErrors.push({ at: new Date().toISOString(), rpc, status: response.status(), error: `ubus code ${code}` });
          continue;
        }
        const record = { at: new Date().toISOString(), rpc, status: response.status(), data };
        results.rpcResponses.push(record);
        if (rpc === 'mark-info') results.markInfo = data;
        if (rpc === 'mark-install') results.taskStart = data;
        if (rpc === 'mark-task-status') results.taskStatus.push({ rpc, response: data });
        try { fs.appendFileSync(path.join(RAW, 'ubus-responses.ndjson'), `${JSON.stringify(record)}\n`); } catch (e) {}
      }
    })().catch(() => {}));
  });
  try {
    await login(page);
    await gotoSettings(page);
    await ensureScope(page);
    if (process.env.CFIP_PHASE !== 'success') {
      await mark('needs-component', page);
      await screenshot(page, 'needs-component-1440');

      await openConfirm(page);
      await mark('confirm-modal-hash-variant', page);
      await screenshot(page, 'confirm-modal-1440');
      await page.setViewportSize({ width: 375, height: 812 });
      await screenshot(page, 'confirm-modal-375');
      await page.setViewportSize({ width: 1440, height: 1000 });

      await page.locator('.cfi-mark-confirm-install').click();
      await pollTask(page, 'hash-failure', 'hash', 180000);
      await flushRpc();
      await screenshot(page, 'hash-failed-1440');
      await page.setViewportSize({ width: 375, height: 812 });
      await screenshot(page, 'hash-failed-375');
      await page.setViewportSize({ width: 1440, height: 1000 });
      // The tampered package must be refused by the real task, with the real
      // error code, and must install nothing. A page label alone is not proof.
      results.verdict = decideInstallOutcome({
        phase: 'hash',
        expected: expectedPackage(),
        taskStart: results.taskStart,
        taskStatus: results.taskStatus,
        ui: results.steps,
        rpcErrors: results.rpcErrors
      });
      fs.writeFileSync(path.join(RAW, 'browser-progress.json'), JSON.stringify(results, null, 2));
      console.log('HASH_VERDICT', JSON.stringify(results.verdict));
      if (results.verdict.status !== 'PASS') {
        throw new Error(`hash variant verdict ${results.verdict.status}: ${results.verdict.reasons.join('; ')}`);
      }
      results.batchEntry = writeBatchEntry(results.taskStart && results.taskStart.taskId);
      console.log('BATCH_ENTRY', JSON.stringify({ file: path.join(RAW, 'batch-entry.json'), taskId: results.batchEntry.runs.negative.taskId }));
      console.log('PHASE1_DONE');
      return;
    }

    // Success-only pass: the tampered-package run is a real, separate run bound
    // by an explicit manifest. It is never discovered by mtime or assumed.
    const batchDocument = readBatchManifest();
    results.batchManifest = {
      file: batchDocument.file,
      present: batchDocument.present,
      error: batchDocument.present ? null : batchDocument.reason
    };
    results.hashEvidence = readHashEvidence(batchDocument);
    console.log('HASH_EVIDENCE', JSON.stringify({ present: results.hashEvidence.present, runId: results.hashEvidence.runId, taskId: results.hashEvidence.taskId }));
    results.verdict = { status: 'NOT_RUN', code: 'install_not_reached', reasons: ['installation was not attempted'] };
    await mark('post-hash-retry-needs-component', page);
    await openConfirm(page);
    await mark('confirm-modal-good-index', page);
    await screenshot(page, 'confirm-good-index-1440');
    await page.locator('.cfi-mark-confirm-install').click();
    const done = await pollTask(page, 'good-index-install', 'success', 240000);
    await flushRpc();
    results.postInstallObserved = {
      recheckFailed: done.bodyHasRecheckFailed,
      pathPassed: done.bodyHasPathPassed,
      installedText: done.bodyHasInstalled,
      markText: done.markText,
      taskStatus: done.taskStatus
    };
    await screenshot(page, done.bodyHasPathPassed ? 'post-install-path-passed-1440' : 'post-install-recheck-failed-1440');
    await page.setViewportSize({ width: 375, height: 812 });
    await screenshot(page, done.bodyHasPathPassed ? 'post-install-path-passed-375' : 'post-install-recheck-failed-375');
    await page.setViewportSize({ width: 1440, height: 1000 });
    // The page text is one input, never the verdict: the task identity, the real
    // contract terminal, the installed version, pathProven, the checked range and
    // the package-manager readback all have to agree.
    // The positive run completes the manifest with its own task identity; the
    // manifest itself carries the guest, candidate, digest and trust root.
    const positiveTaskId = String((results.taskStart && results.taskStart.taskId) || '');
    results.batch = batchDocument.present
      ? Object.assign({}, batchDocument.manifest, {
        runs: Object.assign({}, batchDocument.manifest.runs, {
          positive: { runId: RUN_ID, taskId: positiveTaskId }
        })
      })
      : null;
    results.verdict = decideInstallOutcome({
      phase: 'success',
      expected: expectedPackage(),
      taskStart: results.taskStart,
      taskStatus: results.taskStatus,
      ui: results.steps,
      hashEvidence: results.hashEvidence,
      batch: results.batch,
      markInfo: results.markInfo,
      rpcErrors: results.rpcErrors
    });
    console.log('INSTALL_VERDICT', JSON.stringify(results.verdict));
    if (results.verdict.status !== 'PASS') {
      throw new Error(`install verdict ${results.verdict.status}: ${results.verdict.reasons.join('; ')}`);
    }
    console.log('PHASE2_DONE', JSON.stringify(results.postInstallObserved));
  } finally {
    await browser.close();
    results.finishedAt = new Date().toISOString();
    fs.writeFileSync(path.join(RAW, 'browser-results.partial.json'), JSON.stringify(results, null, 2));
  }
}

if (require.main === module) {
  main().catch(error => {
    results.errors.push({ kind: 'fatal', text: String(error && error.stack || error) });
    fs.writeFileSync(path.join(RAW, 'browser-results.fatal.json'), JSON.stringify(results, null, 2));
    console.error(error);
    process.exit(1);
  });
}

module.exports = { results, expectedPackage, readHashEvidence };
