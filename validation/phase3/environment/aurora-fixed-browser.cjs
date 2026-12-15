#!/usr/bin/env node
'use strict';

/* One-off real-LuCI evidence runner. No mocked DOM and no product-code edits. */
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');
const { chromium } = require('playwright');

const base = process.env.CFIP_UI_BASE || 'http://127.0.0.1:18160';
const password = process.env.CFIP_UI_PASSWORD;
if (!password) throw new Error('CFIP_UI_PASSWORD is required');
const output = process.env.CFIP_EVIDENCE_OUT || path.resolve(__dirname, '../screenshots');
const resultFile = process.env.CFIP_EVIDENCE_JSON || path.join(output, 'aurora-fixed-results.json');
const theme = process.env.CFIP_EVIDENCE_THEME || 'aurora';
const label = process.env.CFIP_EVIDENCE_LABEL || 'aurora-fixed';
const modes = (process.env.CFIP_EVIDENCE_MODES || 'light,dark').split(',').filter(Boolean);
fs.mkdirSync(output, { recursive: true });

function digest(file) {
  const data = fs.readFileSync(file);
  return {
    bytes: data.length,
    sha256: crypto.createHash('sha256').update(data).digest('hex'),
    pngWidth: data.length > 24 && data.toString('ascii', 1, 4) === 'PNG' ? data.readUInt32BE(16) : null,
    pngHeight: data.length > 24 && data.toString('ascii', 1, 4) === 'PNG' ? data.readUInt32BE(20) : null
  };
}

function collect(page) {
  const events = [];
  const onPageError = error => events.push({ kind: 'pageerror', message: error.message, stack: error.stack });
  const onConsole = message => {
    if (message.type() === 'error' || message.type() === 'warning')
      events.push({ kind: 'console-' + message.type(), text: message.text(), location: message.location() });
  };
  const onResponse = response => {
    if (response.status() >= 400)
      events.push({ kind: 'http', status: response.status(), url: response.url() });
  };
  const onRequestFailed = request => events.push({
    kind: 'requestfailed', url: request.url(), failure: request.failure()
  });
  page.on('pageerror', onPageError);
  page.on('console', onConsole);
  page.on('response', onResponse);
  page.on('requestfailed', onRequestFailed);
  return {
    events,
    detach() {
      page.off('pageerror', onPageError);
      page.off('console', onConsole);
      page.off('response', onResponse);
      page.off('requestfailed', onRequestFailed);
    }
  };
}

function interesting(events) {
  return events.filter(event => event.kind === 'pageerror' ||
    (event.kind === 'console-error' && !/Failed to load resource: the server responded with a status of 403/.test(event.text)));
}

function targetFormat(events) {
  return events.filter(event => /%\s*s\/%s\.js%s|["']%s\/%s\.js%s["']\.format is not a function|\.format is not a function/.test(event.message || event.text || ''));
}

async function state(page, mode) {
  return page.evaluate(expectedMode => {
    const main = document.querySelector('#maincontent');
    const text = (main || document.body).innerText || '';
    return {
      url: location.href,
      title: document.title,
      readyState: document.readyState,
      hasLoginUser: !!document.querySelector('input[name="luci_username"]'),
      hasLoginPassword: !!document.querySelector('input[name="luci_password"]'),
      formatType: typeof ''.format,
      cbiScripts: Array.from(document.scripts).map(script => script.src).filter(src => /\/cbi\.js(?:\?|$)/.test(src)),
      auroraStyles: Array.from(document.querySelectorAll('link[href*="/luci-static/aurora/"]')).map(link => link.href),
      assetVersion: document.body && document.body.dataset.assetVersion,
      dark: document.documentElement.dataset.darkmode || null,
      storedAuroraTheme: (() => { try { return localStorage.getItem('aurora.theme'); } catch (_) { return null; } })(),
      expectedMode,
      mainLength: text.trim().length,
      loadingView: /Loading view|加载视图/.test(text),
      heading: (main && main.querySelector('h2')) ? main.querySelector('h2').textContent.trim() : null,
      hostsDomains: !!document.querySelector('#cfi-hosts-domains'),
      hostsIpCount: !!document.querySelector('#cfi-hosts-ip-count'),
      hostsButtons: Array.from(document.querySelectorAll('#maincontent .cbi-page-actions button')).map(button => button.textContent.trim()),
      settingsForm: !!document.querySelector('#cbi-cf_ip'),
      settingsControls: document.querySelectorAll('#cbi-cf_ip input, #cbi-cf_ip select').length,
      alerts: Array.from(document.querySelectorAll('#maincontent .alert-message')).map(node => node.innerText.trim()).filter(Boolean).slice(0, 20),
      viewport: { width: innerWidth, height: innerHeight, devicePixelRatio },
      scrollWidth: document.documentElement.scrollWidth,
      bodyScrollWidth: document.body ? document.body.scrollWidth : null,
      textExcerpt: text.trim().slice(0, 1000)
    };
  }, mode);
}

(async () => {
  const result = {
    startedAt: new Date().toISOString(),
    base,
    theme,
    label,
    viewport: { width: 1440, height: 1000 },
    locale: 'zh-CN',
    colorSchemes: modes,
    browser: {},
    modes: [],
    bootstrapComparison: null
  };
  const browser = await chromium.launch({ headless: true });
  result.browser = { version: browser.version(), playwrightVersion: require('playwright/package.json').version };

  function write() {
    result.finishedAt = new Date().toISOString();
    fs.writeFileSync(resultFile, JSON.stringify(result, null, 2));
  }

  try {
    for (const mode of modes) {
      const context = await browser.newContext({
        viewport: { width: 1440, height: 1000 },
        locale: 'zh-CN',
        colorScheme: mode === 'dark' ? 'dark' : 'light'
      });
      if (theme === 'aurora') {
        await context.addInitScript(value => {
          try { localStorage.setItem('aurora.theme', value); } catch (_) { /* about:blank */ }
        }, mode);
      }
      const page = await context.newPage();
      const modeResult = { mode, anonymous: null, login: null, pages: [] };

      {
        const collector = collect(page);
        const response = await page.goto(base + '/cgi-bin/luci/', { waitUntil: 'domcontentloaded', timeout: 45000 });
        await page.waitForTimeout(4500);
        const pageState = await state(page, mode);
        const file = path.join(output, `${label}-login-${mode}-1440.png`);
        await page.screenshot({ path: file, fullPage: true, animations: 'disabled' });
        modeResult.anonymous = {
          httpStatus: response && response.status(),
          state: pageState,
          events: collector.events,
          interestingEvents: interesting(collector.events),
          formatErrors: targetFormat(collector.events),
          screenshot: { file: path.basename(file), ...digest(file) }
        };
        collector.detach();
      }

      {
        const collector = collect(page);
        await page.locator('input[name="luci_username"]').fill('root');
        await page.locator('input[name="luci_password"]').fill(password);
        const submit = page.locator('button[type="submit"], input[type="submit"]').first();
        await Promise.all([
          page.waitForNavigation({ waitUntil: 'domcontentloaded', timeout: 45000 }).catch(() => null),
          submit.click()
        ]);
        await page.waitForTimeout(3500);
        const loginState = await state(page, mode);
        modeResult.login = {
          state: loginState,
          events: collector.events,
          interestingEvents: interesting(collector.events),
          formatErrors: targetFormat(collector.events),
          loginSucceeded: !loginState.hasLoginPassword && loginState.mainLength > 20
        };
        collector.detach();
      }

      if (modeResult.login.loginSucceeded) {
        for (const name of ['hosts', 'settings']) {
          const collector = collect(page);
          let navigationError = null;
          const url = `${base}/cgi-bin/luci/admin/services/cf_ip/${name}`;
          try {
            await page.goto(url, { waitUntil: 'domcontentloaded', timeout: 45000 });
            await page.waitForFunction(() => {
              const main = document.querySelector('#maincontent');
              return main && main.innerText.trim().length > 20 && !/Loading view|加载视图/.test(main.innerText);
            }, null, { timeout: 30000 });
            await page.waitForTimeout(2500);
            await page.locator('#maincontent details').evaluateAll(nodes => nodes.forEach(node => { node.open = true; }));
            await page.waitForTimeout(500);
          } catch (error) {
            navigationError = error.message;
          }
          const pageState = await state(page, mode);
          const file = path.join(output, `${label}-${name}-${mode}-1440.png`);
          await page.screenshot({ path: file, fullPage: true, animations: 'disabled' });
          const formatErrors = targetFormat(collector.events);
          modeResult.pages.push({
            name,
            url,
            navigationError,
            state: pageState,
            events: collector.events,
            interestingEvents: interesting(collector.events),
            formatErrors,
            rendered: name === 'hosts'
              ? pageState.hostsDomains && pageState.hostsIpCount && pageState.mainLength > 100
              : pageState.settingsForm && pageState.settingsControls > 0 && pageState.mainLength > 100,
            screenshot: { file: path.basename(file), ...digest(file) }
          });
          collector.detach();
          write();
        }
      }
      result.modes.push(modeResult);
      write();
      await context.close();
    }
    write();
    console.log(JSON.stringify({
      resultFile,
      browser: result.browser,
      modes: result.modes.map(mode => ({
        mode: mode.mode,
        anonymous: {
          httpStatus: mode.anonymous.httpStatus,
          formatType: mode.anonymous.state.formatType,
          cbi: mode.anonymous.state.cbiScripts,
          dark: mode.anonymous.state.dark,
          formatErrors: mode.anonymous.formatErrors.length,
          interestingEvents: mode.anonymous.interestingEvents.length,
          screenshot: mode.anonymous.screenshot
        },
        login: mode.login && {
          success: mode.login.loginSucceeded,
          url: mode.login.state.url,
          formatErrors: mode.login.formatErrors.length,
          interestingEvents: mode.login.interestingEvents.length
        },
        pages: mode.pages.map(page => ({
          name: page.name,
          rendered: page.rendered,
          heading: page.state.heading,
          dark: page.state.dark,
          formatType: page.state.formatType,
          formatErrors: page.formatErrors.length,
          interestingEvents: page.interestingEvents.length,
          navigationError: page.navigationError,
          alerts: page.state.alerts,
          scrollWidth: page.state.scrollWidth,
          screenshot: page.screenshot
        }))
      }))
    }, null, 2));
  } finally {
    await browser.close();
  }
})().catch(error => {
  console.error(error.stack || error);
  process.exit(1);
});
