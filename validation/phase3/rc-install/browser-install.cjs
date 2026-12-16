#!/usr/bin/env node
/* Real LuCI browser evidence for TEST_ONLY isolated Mark installation. No mocks. */
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { chromium } = require('playwright');

const OUT = path.resolve(__dirname, '../screenshots/rc/install');
const RAW = path.resolve(__dirname, 'raw');
const BASE = process.env.CFIP_UI_BASE || 'http://127.0.0.1:18280';
const PASSWORD = process.env.CFIP_LUCI_PASSWORD;
if (!PASSWORD) throw new Error('CFIP_LUCI_PASSWORD is required');
fs.mkdirSync(OUT, { recursive: true });
fs.mkdirSync(RAW, { recursive: true });
const results = {
  schemaVersion: 1,
  testOnly: true,
  warning: 'TEST_ONLY temporary signed feed and VM helper trust overrides; not the production Yun source and not release approval.',
  base: BASE,
  startedAt: new Date().toISOString(),
  viewports: { desktop: [1440, 1000], mobile: [375, 812] },
  steps: [],
  screenshots: [],
  rpcTranscript: [],
  errors: []
};

async function mark(label, page, extra = {}) {
  const state = await page.evaluate(() => {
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
      const entry = { at: new Date().toISOString(), rpc: params[2], argKeys: Object.keys(args).sort(), args };
      results.rpcTranscript.push(entry);
      try { fs.appendFileSync(path.join(RAW, 'ubus-requests.ndjson'), `${JSON.stringify(entry)}\n`); } catch (e) {}
    }
  });
  page.on('response', response => {
    if (response.url().includes('/ubus/')) {
      results.rpcTranscript.push({ at: new Date().toISOString(), status: response.status(), url: response.url().replace(/[0-9a-f]{32}/g, '[SESSION_REDACTED]') });
    }
  });
  try {
    await login(page);
    await gotoSettings(page);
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
      const failed = await pollTask(page, 'hash-failure', 'hash', 180000);
      await screenshot(page, 'hash-failed-1440');
      await page.setViewportSize({ width: 375, height: 812 });
      await screenshot(page, 'hash-failed-375');
      await page.setViewportSize({ width: 1440, height: 1000 });
      results.hashFailureObserved = failed.bodyHasHashFailure;
      if (!failed.bodyHasHashFailure) throw new Error('hash failure text not observed');

      fs.writeFileSync(path.join(RAW, 'browser-progress.json'), JSON.stringify(results, null, 2));
      console.log('PHASE1_DONE');
      return;
    }

    // Success-only pass: hash evidence was captured in the preceding real run.
    results.hashFailureObserved = true;
    results.hashEvidence = 'browser-hash-results.json + 09-browser-hash-task-final.json';
    await mark('post-hash-retry-needs-component', page);
    await openConfirm(page);
    await mark('confirm-modal-good-index', page);
    await screenshot(page, 'confirm-good-index-1440');
    await page.locator('.cfi-mark-confirm-install').click();
    const done = await pollTask(page, 'good-index-install', 'success', 240000);
    results.postInstallObserved = {
      recheckFailed: done.bodyHasRecheckFailed,
      pathPassed: done.bodyHasPathPassed,
      installedText: done.bodyHasInstalled,
      markText: done.markText,
      taskStatus: done.taskStatus
    };
    if (!done.bodyHasRecheckFailed && !done.bodyHasPathPassed)
      throw new Error('post-install terminal state not observed');
    await screenshot(page, done.bodyHasPathPassed ? 'post-install-path-passed-1440' : 'post-install-recheck-failed-1440');
    await page.setViewportSize({ width: 375, height: 812 });
    await screenshot(page, done.bodyHasPathPassed ? 'post-install-path-passed-375' : 'post-install-recheck-failed-375');
    await page.setViewportSize({ width: 1440, height: 1000 });
    console.log('PHASE2_DONE', JSON.stringify(results.postInstallObserved));
  } finally {
    await browser.close();
    results.finishedAt = new Date().toISOString();
    fs.writeFileSync(path.join(RAW, 'browser-results.partial.json'), JSON.stringify(results, null, 2));
  }
}

main().catch(error => {
  results.errors.push({ kind: 'fatal', text: String(error && error.stack || error) });
  fs.writeFileSync(path.join(RAW, 'browser-results.fatal.json'), JSON.stringify(results, null, 2));
  console.error(error);
  process.exit(1);
});
