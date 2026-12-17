#!/usr/bin/env node
/* Real LuCI login-page smoke test; no mocked DOM. */
const fs = require('fs');
const path = require('path');
const { chromium } = require('playwright');

(async () => {
  const base = process.env.CFIP_UI_BASE || 'http://127.0.0.1:18160';
  const out = process.env.CFIP_BROWSER_OUT || '/tmp/cfi-phase3-env';
  fs.mkdirSync(out, { recursive: true });
  const browser = await chromium.launch({ headless: true });
  const page = await browser.newPage({ viewport: { width: 1024, height: 768 } });
  const response = await page.goto(base + '/cgi-bin/luci/', {
    waitUntil: 'networkidle', timeout: 45000
  });
  const result = {
    url: page.url(),
    httpStatus: response && response.status(),
    title: await page.title(),
    loginForm: await page.locator('input[name="luci_username"]').count(),
    themeLinks: await page.locator('link[href*="/luci-static/"]')
      .evaluateAll(nodes => nodes.map(node => node.href)),
    userAgent: await page.evaluate(() => navigator.userAgent)
  };
  await page.screenshot({ path: path.join(out, 'ui2410-login-1024.png'), fullPage: true });
  fs.writeFileSync(path.join(out, 'ui2410-browser.json'), JSON.stringify(result, null, 2));
  console.log(JSON.stringify(result));
  await browser.close();
  if (!result.loginForm) process.exitCode = 1;
})().catch(error => {
  console.error(error);
  process.exit(1);
});
