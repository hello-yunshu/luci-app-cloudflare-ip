#!/usr/bin/env node
'use strict';
const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');
const { chromium } = require('playwright');

const BASE = process.env.CFIP_UI_BASE || 'http://127.0.0.1:8082';
const PASSWORD = process.env.CFIP_LUCI_PASSWORD;
const OUT = process.env.CFIP_SPEEDTEST_OUT;
const SSH_PORT = process.env.CFIP_SSH_PORT || '2224';
const CANDIDATE = process.env.CFIP_CANDIDATE || '45.67.89.10';
if (!PASSWORD || !OUT) throw new Error('CFIP_LUCI_PASSWORD and CFIP_SPEEDTEST_OUT are required');
fs.mkdirSync(OUT, { recursive: true });
const result = { schemaVersion: 1, runId: process.env.CFIP_SPEEDTEST_RUN_ID || 'rc2-a3b-ui-speedtest', testOnly: process.env.CFIP_TEST_ONLY !== 'false', startedAt: new Date().toISOString(), steps: [], polls: [] };
const save = (status = 'partial') => { result.status = status; result.finishedAt = new Date().toISOString(); fs.writeFileSync(path.join(OUT, 'browser-speedtest.json'), JSON.stringify(result, null, 2) + '\n'); };
const sshStatus = () => JSON.parse(execFileSync('ssh', ['-o','StrictHostKeyChecking=no','-o','UserKnownHostsFile=/dev/null','-o','ConnectTimeout=8','-i','/workspace/vm/id_a3a','-p',SSH_PORT,'root@127.0.0.1','ubus call cf_ip status'], { encoding: 'utf8' }));
async function shot(page, name) {
  await page.screenshot({ path: path.join(OUT, name + '.png'), fullPage: true });
  result.steps.push({ label: name, at: new Date().toISOString(), url: page.url() });
}
async function login(page) {
  await page.goto(BASE + '/cgi-bin/luci/', { waitUntil: 'domcontentloaded', timeout: 60000 });
  const user = page.locator('input[name="luci_username"]');
  if (await user.count()) {
    await user.fill('root');
    await page.locator('input[name="luci_password"]').fill(PASSWORD);
    const password = page.locator('input[name="luci_password"]');
    const submit = page.locator('button.login-submit, button[type="submit"], input[type="submit"]').first();
    try {
      await Promise.all([page.waitForNavigation({ waitUntil: 'domcontentloaded', timeout: 30000 }), submit.click()]);
    } catch (_) {
      await Promise.all([page.waitForNavigation({ waitUntil: 'domcontentloaded', timeout: 30000 }), password.press('Enter')]).catch(() => {});
    }
  }
  if (await page.locator('input[name="luci_password"]').count()) throw new Error('LuCI login failed');
}
(async () => {
  const browser = await chromium.launch({ headless: true, executablePath: '/opt/google/chrome/chrome', args: ['--no-sandbox'] });
  const page = await browser.newPage({ viewport: { width: 1440, height: 1000 }, ignoreHTTPSErrors: false });
  try {
    const before = sshStatus();
    result.before = { runId: before.runId, phase: before.phase, last_result: before.last_result };
    await login(page);
    await page.goto(BASE + '/cgi-bin/luci/admin/services/cf_ip/overview', { waitUntil: 'domcontentloaded', timeout: 60000 });
    const button = page.getByRole('button', { name: /Run Speed Test|运行测速|开始测速/ }).first();
    await button.waitFor({ state: 'visible', timeout: 60000 });
    await shot(page, 'speedtest-desktop-before');
    await button.click();
    result.clickedAt = new Date().toISOString();
    await page.waitForTimeout(4000);
    await shot(page, 'speedtest-desktop-running');
    let final = null;
    for (let i = 0; i < 60; i++) {
      const s = sshStatus();
      result.polls.push({ at: new Date().toISOString(), runId: s.runId, phase: s.phase, last_result: s.last_result, active_run: s.active_run });
      if (s.runId && s.runId !== before.runId && s.active_run === false && !['running','unknown','scheduled'].includes(s.last_result)) { final = s; break; }
      await page.waitForTimeout(4000);
    }
    if (!final) throw new Error('timed out waiting for a new terminal speedtest run');
    result.final = final;
    const failures = [];
    if (final.runId === before.runId) failures.push('run id did not change');
    if (final.phase !== 'done') failures.push('phase is not done');
    if (final.last_result !== 'success') failures.push('last_result is not success');
    if (final.speedtestCompleted !== true) failures.push('speedtestCompleted is not true');
    if (!Array.isArray(final.best_ips) || !final.best_ips.includes(CANDIDATE)) failures.push('controlled candidate is absent from best_ips');
    if (!final.cfst_last_run || final.cfst_last_run.rc !== 0 || final.cfst_last_run.accepted !== true) failures.push('accepted CFST evidence is missing');
    if (!final.cfst_last_run || !final.cfst_last_run.executor || final.cfst_last_run.executor.kind !== 'cfst-mark') failures.push('CFST did not use cfst-mark');
    if (!final.measurementPath || final.measurementPath.mode !== 'mark' || final.measurementPath.proven !== true) failures.push('final measurement path is not proven mark');
    result.failures = failures;
    await page.goto(BASE + '/cgi-bin/luci/admin/services/cf_ip/overview', { waitUntil: 'domcontentloaded', timeout: 60000 });
    await page.waitForTimeout(1500);
    await shot(page, 'speedtest-desktop-final');
    await page.setViewportSize({ width: 375, height: 812 });
    await page.reload({ waitUntil: 'domcontentloaded', timeout: 60000 });
    await page.waitForTimeout(1000);
    await shot(page, 'speedtest-mobile-final');
    if (failures.length) throw new Error(failures.join('; '));
    save('passed');
    console.log(JSON.stringify({ status: 'passed', runId: final.runId, phase: final.phase, last_result: final.last_result, best_ips: final.best_ips, cfst: final.cfst_last_run }, null, 2));
  } catch (error) {
    result.error = String(error && error.stack || error);
    save('failed');
    console.error(error);
    process.exitCode = 1;
  } finally {
    await browser.close();
  }
})();
