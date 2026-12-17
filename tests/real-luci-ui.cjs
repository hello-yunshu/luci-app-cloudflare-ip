#!/usr/bin/env node
'use strict';

/*
 * Real LuCI UI gate.
 *
 * This is intentionally not a fake-DOM fixture: it drives a browser against a
 * real OpenWrt uhttpd/LuCI instance provisioned by
 * tests/real-luci-ui-provision.sh. It asserts interactions that cannot be
 * proven by tests/luci-*.cjs:
 *   1. refreshing sources does not reload the page and keeps a typed draft;
 *   2. log/command text stays readable and Clear Logs uses a LuCI modal whose
 *      cancel path has no side effects;
 *   3. the accessible status banner does not pulse when reduced motion is preferred;
 *   4. a rejected cf_ip RPC is shown as an error, not as an empty/not-installed
 *      state.
 */

const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');
const { chromium } = require('playwright');

function arg(name, fallback) {
	const index = process.argv.indexOf('--' + name);
	return index > -1 && process.argv[index + 1] ? process.argv[index + 1] : fallback;
}

const base = arg('base', process.env.CFIP_UI_BASE || 'http://127.0.0.1:18080');
const container = arg('container', process.env.CFIP_UI_CONTAINER || 'cfip-ui-gate');
const password = arg('password', process.env.CFIP_UI_PASSWORD);
if (!password) throw new Error('CFIP_UI_PASSWORD or --password is required for the isolated UI container');
const language = process.env.CFIP_UI_LANG || 'en';
// Browser-side failures (missing assets, thrown scripts) explain an unusable
// login form better than the DOM snapshot alone, so they are collected at
// module scope and reported with the failure.
const browserErrors = [];
// Which path established the LuCI session: the rendered form or the same form
// POST issued directly after the page failed to expose it.
let loginMode = 'form';
const copy = language === 'zh_cn' ? {
	refreshSources: '刷新来源', clearLogs: '清除日志', cancel: '取消',
	candidateCount: 'CFST 候选 IP 数量', refreshSuccess: '来源已刷新，候选池已准备。未保存的编辑已保留。',
	refreshFailure: '无法刷新来源。', registryError: '无法加载来源注册表', retry: '重试',
	hostsTitle: 'Hosts', hostsToggle: '启用 Hosts 域名优选', hostDomains: '目标域名', hostSaved: 'Hosts 配置已保存。'
} : {
	refreshSources: 'Refresh Sources', clearLogs: 'Clear Logs', cancel: 'Cancel',
	candidateCount: 'CFST Candidate IP Count', refreshSuccess: 'Sources refreshed; candidate pool prepared. Unsaved edits were kept.',
	refreshFailure: 'Unable to refresh sources.', registryError: 'Unable to load source registry', retry: 'Retry',
	hostsTitle: 'Hosts', hostsToggle: 'Enable Hosts Domain Optimization', hostDomains: 'Target domains', hostSaved: 'Hosts configuration saved.'
};
if (!['en', 'zh_cn'].includes(language)) throw new Error('Unsupported CFIP_UI_LANG: ' + language);
const sha = arg('sha', process.env.CFIP_UI_SHA || execFileSync('git', ['rev-parse', '--short', 'HEAD'], { encoding: 'utf8' }).trim());
const evidence = arg('evidence', process.env.CFIP_UI_EVIDENCE || path.join(process.cwd(), 'real-luci-ui-evidence', 'ui-gate-' + sha));

fs.mkdirSync(evidence, { recursive: true });

function dockerExec(script) {
	return execFileSync('docker', ['exec', container, 'sh', '-c', script], { encoding: 'utf8' });
}

const report = {
	schemaVersion: 1,
	sha,
	container,
	base,
	evidence,
	scenarios: []
};

function scenario(name, status, details) {
	report.scenarios.push({ name, status, details });
	console.log(`${status} ${name}${details ? ' — ' + details : ''}`);
}

async function loginFormState(page) {
	return page.evaluate(() => {
		const visible = element => {
			if (!element) return null;
			const rect = element.getBoundingClientRect();
			const style = getComputedStyle(element);
			return {
				width: Math.round(rect.width),
				height: Math.round(rect.height),
				display: style.display,
				visibility: style.visibility,
				disabled: Boolean(element.disabled),
				readOnly: Boolean(element.readOnly)
			};
		};
		return {
			url: location.href,
			title: document.title,
			readyState: document.readyState,
			user: visible(document.querySelector('input[name="luci_username"]')),
			pass: visible(document.querySelector('input[name="luci_password"]')),
			form: visible(document.querySelector('form')),
			bodyClass: document.body ? document.body.className : null,
			htmlBytes: document.documentElement.outerHTML.length
		};
	}).catch(error => ({ error: String(error) }));
}

function loginUsable(state) {
	const usable = field => Boolean(field) && !field.disabled && !field.readOnly &&
		field.width > 0 && field.height > 0 && field.visibility !== 'hidden';
	return Boolean(state) && usable(state.user) && usable(state.pass);
}

async function login(page) {
	await page.goto(base + '/cgi-bin/luci/', { waitUntil: 'domcontentloaded' });
	const user = page.locator('input[name="luci_username"]');
	const pass = page.locator('input[name="luci_password"]');
	if (await user.count()) {
		// The provisioning step restarts uhttpd; a navigation that lands during
		// that window can render a partially initialised login page. Wait for a
		// usable form, reload once with the state recorded, and only then fail
		// with the page dump so the cause is visible instead of guessed.
		let state = await loginFormState(page);
		for (let attempt = 0; attempt < 3 && !loginUsable(state); attempt += 1) {
			if (attempt === 1) {
				scenario('login-form-retry', 'INFO', JSON.stringify(state));
				await page.reload({ waitUntil: 'domcontentloaded' }).catch(() => {});
			}
			await page.waitForTimeout(1500);
			state = await loginFormState(page);
		}
		if (!loginUsable(state)) {
			// The stock login page sometimes stays in its loader inside the test
			// container even though every static asset is served. The session it
			// would create is the only thing needed to reach the CFI views, so
			// fall back to the same form POST the page itself issues and record
			// which path was used. A failed fallback still fails the gate.
			const posted = await page.context().request.post(base + '/cgi-bin/luci/', {
				form: { luci_username: 'root', luci_password: password },
				maxRedirects: 0
			}).catch(error => null);
			const status = posted ? posted.status() : 0;
			const cookies = posted ? (posted.headersArray() || []).filter(header => header.name.toLowerCase() === 'set-cookie').map(header => header.value.split('=')[0]) : [];
			scenario('login-form-post', status === 302 ? 'INFO' : 'ERROR', `status ${status} cookies ${cookies.join(',') || '(none)'}`);
			if (status === 302) {
				await page.goto(base + '/cgi-bin/luci/', { waitUntil: 'domcontentloaded' });
				if (!(await user.count())) {
					loginMode = 'form-post';
					return;
				}
			}
			fs.writeFileSync(path.join(evidence, 'login-page.html'), await page.content().catch(() => ''));
			await page.screenshot({ path: path.join(evidence, 'login-page.png'), fullPage: true }).catch(() => {});
			throw new Error('login form is not usable: ' + JSON.stringify(state) + '; browser=' + JSON.stringify(browserErrors.slice(0, 10)));
		}
		await user.fill('root');
		await pass.fill(password);
		const submit = page.locator('button:has-text("Login"), input[type="submit"]');
		if (await submit.count()) {
			await Promise.all([
				page.waitForNavigation({ waitUntil: 'domcontentloaded' }),
				submit.first().click()
			]);
		} else {
			await Promise.all([
				page.waitForNavigation({ waitUntil: 'domcontentloaded' }),
				pass.press('Enter')
			]);
		}
	}
	const stillLogin = await page.locator('input[name="luci_password"]').count();
	if (stillLogin)
		throw new Error('LuCI login did not create a session');
}

async function run() {
	const executablePath = process.env.PLAYWRIGHT_EXECUTABLE || undefined;
	const browser = await chromium.launch({ headless: true, executablePath });
	const context = await browser.newContext({ viewport: { width: 1280, height: 900 } });
	const page = await context.newPage();
	const consoleErrors = [];
	page.on('console', message => {
		if (message.type() === 'error')
			consoleErrors.push(message.text());
	});
	page.on('pageerror', error => browserErrors.push(`pageerror: ${error.message}`));
	page.on('requestfailed', request => {
		const failure = request.failure();
		browserErrors.push(`requestfailed: ${request.url()} ${failure ? failure.errorText : ''}`.trim());
	});

	try {
		await login(page);

		/* Hosts is reachable while disabled; edits persist without writing mappings. */
		await page.goto(base + '/cgi-bin/luci/admin/services/cf_ip/hosts', { waitUntil: 'domcontentloaded' });
		await page.getByRole('heading', { name: copy.hostsTitle }).waitFor({ timeout: 30000 });
		const hostsInput = page.locator('#cfi-hosts-domains');
		await hostsInput.waitFor({ timeout: 10000 });
		const originalHosts = await hostsInput.inputValue();
		await hostsInput.fill('unsaved.example.org');
		await page.locator('.cbi-page-actions .cbi-button-reset').first().click();
		if (await hostsInput.inputValue() !== originalHosts)
			throw new Error('Hosts reset did not restore the saved draft');
		await hostsInput.fill('cfi-ui-gate-codex.org');
		await page.locator('.cbi-page-actions .cbi-button-save').first().click();
		await page.getByText(copy.hostSaved, { exact: true }).waitFor({ timeout: 30000 });
		const persistedHosts = dockerExec('uci -q get cf_ip.hosts.domains || true').trim().split(/\s+/).filter(Boolean);
		if (!persistedHosts.includes('cfi-ui-gate-codex.org'))
			throw new Error('Hosts domain list was not persisted to UCI');
		if (!(await page.getByRole('button', { name: /Sync current optimized result|同步现有优选结果/ }).isDisabled()))
			throw new Error('Hosts manual sync should be disabled while Hosts is off or no result is available');
		await page.screenshot({ path: path.join(evidence, sha + '-hosts-disabled.png') });
		scenario('hosts-disabled-page-and-save', 'PASS', 'route reachable; domain list persisted in UCI; sync disabled');

		/* The basic-settings control must enable and disable Hosts independently. */
		await page.goto(base + '/cgi-bin/luci/admin/services/cf_ip/settings', { waitUntil: 'domcontentloaded' });
		const hostsFlag = page.locator('.cbi-value').filter({ hasText: copy.hostsToggle }).locator('input[type="checkbox"]');
		await hostsFlag.waitFor({ timeout: 30000 });
		const applySettings = page.locator('.cbi-button-apply').first();
		const saveSettings = page.locator('.cbi-button-save').first();
		await hostsFlag.check();
		/* Reset must discard the draft without touching system Hosts. */
		await page.locator('.cbi-button-reset').first().click();
		await page.waitForTimeout(800);
		if (await hostsFlag.isChecked())
			throw new Error('Reset did not restore the saved Hosts toggle');
		if (dockerExec('uci -q get cf_ip.hosts.enabled || true').trim() !== '0')
			throw new Error('Reset applied the Hosts toggle');
		await hostsFlag.check();
		/* Plain Save must only stage the form; Hosts changes on confirm/apply. */
		await saveSettings.click();
		await page.waitForTimeout(1200);
		const stagedHostsEnabled = dockerExec('uci -q get cf_ip.hosts.enabled || true').trim();
		if (stagedHostsEnabled !== '0')
			throw new Error('Plain Save applied the Hosts toggle before Save & Apply');
		await applySettings.click();
		await page.waitForFunction(() => document.readyState === 'complete', { timeout: 30000 });
		let hostsEnabled = '';
		for (let attempt = 0; attempt < 40; attempt++) {
			hostsEnabled = dockerExec('uci -q get cf_ip.hosts.enabled || true').trim();
			if (hostsEnabled === '1') break;
			await page.waitForTimeout(250);
		}
		if (hostsEnabled !== '1') throw new Error('Hosts settings toggle did not enable the backend feature');
		await page.goto(base + '/cgi-bin/luci/admin/services/cf_ip/settings', { waitUntil: 'domcontentloaded' });
		await hostsFlag.uncheck();
		await applySettings.click();
		await page.waitForFunction(() => document.readyState === 'complete', { timeout: 30000 });
		for (let attempt = 0; attempt < 40; attempt++) {
			hostsEnabled = dockerExec('uci -q get cf_ip.hosts.enabled || true').trim();
			if (hostsEnabled === '0') break;
			await page.waitForTimeout(250);
		}
		if (hostsEnabled !== '0') throw new Error('Hosts settings toggle did not disable the backend feature');
		scenario('settings-hosts-enable-disable', 'PASS', 'Reset and plain Save staged without side effects; Save & Apply persisted both values; no DNS result available');

		/* Scenario 1: real RPC refresh must not discard a typed draft. */
		await page.goto(base + '/cgi-bin/luci/admin/services/cf_ip/sources', { waitUntil: 'domcontentloaded' });
		await page.locator('button').filter({ hasText: copy.refreshSources }).waitFor({ timeout: 30000 });
		const budget = page.locator('.cbi-value').filter({ hasText: copy.candidateCount }).locator('input').first();
		const original = await budget.inputValue();
		const draft = original === '256' ? '128' : '256';
		await budget.fill(draft);
		await page.evaluate(() => { window.__cfipGateSentinel = true; });
		await page.screenshot({ path: path.join(evidence, sha + '-sources-draft.png') });

		await page.locator('button').filter({ hasText: copy.refreshSources }).click();
		await page.waitForFunction(copy => {
			const messages = Array.from(document.querySelectorAll('.alert-message'));
			return messages.some(node => (node.textContent || '').includes(copy.refreshFailure) || (node.textContent || '').includes(copy.refreshSuccess));
		}, copy, { timeout: 30000 });
		const sentinel = await page.evaluate(() => window.__cfipGateSentinel === true);
		const kept = await page.locator('.cbi-value').filter({ hasText: copy.candidateCount }).locator('input').first().inputValue();
		if (!sentinel)
			throw new Error('refresh reloaded the page');
		if (kept !== draft)
			throw new Error('refresh discarded the draft: ' + kept + ' != ' + draft);
		await page.screenshot({ path: path.join(evidence, sha + '-sources-refresh.png') });
		scenario('sources-refresh-preserves-draft', 'PASS', 'draft=' + draft + ', reload=false');

		/* Scenario 2: readability and LuCI-native destructive confirmation. */
		await page.goto(base + '/cgi-bin/luci/admin/services/cf_ip/logs', { waitUntil: 'domcontentloaded' });
		await page.locator('#log-area').waitFor({ timeout: 30000 });
		await page.waitForTimeout(500);
		const logFont = await page.locator('#log-area').evaluate(el => parseFloat(getComputedStyle(el).fontSize));
		if (!(logFont >= 12))
			throw new Error('log textarea font-size below 12px: ' + logFont);
		const emptyLogRows = await page.locator('#log-area').evaluate(el => el.classList.contains('is-empty') ? el.rows : null);
		if (emptyLogRows !== null && emptyLogRows > 4)
			throw new Error('empty log textarea is not compact: ' + emptyLogRows + ' rows');
		const cmdFont = await page.evaluate(() => {
			const el = document.createElement('div');
			el.className = 'cfi-cmd-box';
			el.textContent = 'opkg install curl jq tar';
			document.querySelector('#maincontent').appendChild(el);
			const size = parseFloat(getComputedStyle(el).fontSize);
			el.remove();
			return size;
		});
		if (!(cmdFont >= 12))
			throw new Error('command box font-size below 12px: ' + cmdFont);
		let nativeDialogs = 0;
		let clearRequests = 0;
		page.on('dialog', dialog => {
			nativeDialogs++;
			dialog.dismiss().catch(() => {});
		});
		page.on('request', request => {
			if ((request.postData() || '').includes('clear-log'))
				clearRequests++;
		});
		await page.locator('button').filter({ hasText: copy.clearLogs }).click();
		const modal = page.locator('#modal_overlay .modal[role="dialog"]');
		await modal.waitFor({ timeout: 10000 });
		await page.waitForFunction(() => {
			const dialog = document.querySelector('#modal_overlay .modal[role="dialog"]');
			const overlay = document.querySelector('#modal_overlay');
			return dialog && overlay && parseFloat(getComputedStyle(dialog).opacity) >= 0.99 &&
				parseFloat(getComputedStyle(overlay).opacity) >= 0.99;
		}, null, { timeout: 10000 });
		const modalCount = await modal.count();
		await page.screenshot({ path: path.join(evidence, sha + '-logs-confirm-modal.png') });
		await page.locator('#modal_overlay button').filter({ hasText: copy.cancel }).click();
		await page.waitForTimeout(400);
		const modalClosed = (await page.locator('#modal_overlay .modal:visible').count()) === 0;
		if (!modalCount || !modalClosed || nativeDialogs || clearRequests)
			throw new Error('confirm is not a side-effect-free LuCI modal');
		scenario('luci-modal-and-readable-text', 'PASS', 'log=' + logFont + 'px, cmd=' + cmdFont + 'px');

		/* Scenario 3: the native status banner does not pulse with reduced motion. */
		const reduced = await browser.newContext({
			viewport: { width: 1280, height: 900 },
			reducedMotion: 'reduce'
		});
		const reducedPage = await reduced.newPage();
		try {
			await login(reducedPage);
			await reducedPage.goto(base + '/cgi-bin/luci/admin/services/cf_ip/overview', { waitUntil: 'domcontentloaded' });
			await reducedPage.locator('.cfi-dashboard [role="status"]').waitFor({ timeout: 30000 });
			const motion = await reducedPage.evaluate(() => {
				const banner = document.querySelector('.cfi-dashboard [role="status"]');
				return {
					preference: matchMedia('(prefers-reduced-motion: reduce)').matches,
					animation: getComputedStyle(banner).animationName
				};
			});
			if (!motion.preference || motion.animation !== 'none')
				throw new Error('status banner animates with reduced motion: ' + JSON.stringify(motion));
			scenario('reduced-motion-disables-pulse', 'PASS', 'animation=' + motion.animation);
		} finally {
			await reduced.close();
		}

		/* Scenario 4: a rejected cf_ip RPC must render an explicit error. */
		dockerExec('mv /usr/libexec/rpcd/cf_ip /tmp/cf_ip.disabled && /etc/init.d/rpcd restart >/dev/null 2>&1');
		for (let attempt = 0; attempt < 20; attempt++) {
			if (dockerExec('ubus list | grep -qx cf_ip && echo present || echo absent').trim() === 'absent')
				break;
			await page.waitForTimeout(500);
		}
		await login(page);
		await page.goto(base + '/cgi-bin/luci/admin/services/cf_ip/sources', { waitUntil: 'domcontentloaded' });
		await page.locator('text=' + copy.registryError).waitFor({ timeout: 30000 });
		const retry = page.locator('button').filter({ hasText: copy.retry });
		if (!(await retry.count()))
			throw new Error('RPC error state has no Retry control');
		if (await page.locator('.cbi-page-actions').count())
			throw new Error('RPC error state shows save/apply actions without an editable form');
		await page.screenshot({ path: path.join(evidence, sha + '-sources-rpc-error.png') });
		scenario('sources-rpc-error-visible', 'PASS', 'explicit error + Retry; no empty save/apply bar');

		report.consoleErrors = consoleErrors;
	} catch (error) {
		/* Capture why the page did not reach the asserted view: the container's
		 * LuCI can serve every asset with a 200 while the document still ends up
		 * unstyled and inert. Recording stylesheet rules and resource transfers
		 * separates "asset missing" from "asset served wrong". */
		const state = await page.evaluate(() => ({
			url: location.href,
			title: document.title,
			bodyClass: document.body ? document.body.className : null,
			innerText: document.body ? document.body.innerText.slice(0, 400) : null,
			styleSheets: Array.from(document.styleSheets).map(sheet => {
				let rules = -1;
				try { rules = sheet.cssRules.length; } catch (e) { rules = -2; }
				return { href: sheet.href, rules };
			}),
			resources: performance.getEntriesByType('resource').slice(0, 40).map(entry => ({
				name: entry.name, transferSize: entry.transferSize, duration: Math.round(entry.duration)
			}))
		})).catch(evaluateError => ({ evaluateError: evaluateError.message }));
		state.consoleErrors = consoleErrors;
		state.browserErrors = browserErrors.slice(0, 10);
		fs.writeFileSync(path.join(evidence, 'failure-state.json'), JSON.stringify(state, null, 2) + '\n');
		await page.screenshot({ path: path.join(evidence, 'failure-state.png'), fullPage: true }).catch(() => {});
		throw error;
	} finally {
		try {
			dockerExec('if [ -f /tmp/cf_ip.disabled ]; then mv /tmp/cf_ip.disabled /usr/libexec/rpcd/cf_ip; /etc/init.d/rpcd restart >/dev/null 2>&1; fi');
		} catch (error) {
			console.error('warning: could not restore rpcd fixture: ' + error.message);
		}
		await browser.close();
	}
}

run().then(() => {
	report.openwrt = dockerExec('. /etc/openwrt_release; printf "%s %s" "$DISTRIB_RELEASE" "$DISTRIB_ARCH"').trim();
	report.luci = dockerExec("opkg list-installed luci-base 2>/dev/null | awk '{print $3}'").trim();
	report.loginMode = loginMode;
	const output = path.join(evidence, 'ui-gate.json');
	fs.writeFileSync(output, JSON.stringify(report, null, 2) + '\n');
	console.log('ui gate: PASS');
	console.log('evidence: ' + output);
}).catch(error => {
	report.openwrt = (() => { try { return dockerExec('. /etc/openwrt_release; printf "%s %s" "$DISTRIB_RELEASE" "$DISTRIB_ARCH"').trim(); } catch (e) { return 'unknown'; } })();
	report.luci = (() => { try { return dockerExec("opkg list-installed luci-base 2>/dev/null | awk '{print $3}'").trim(); } catch (e) { return 'unknown'; } })();
	report.loginMode = loginMode;
	fs.mkdirSync(evidence, { recursive: true });
	fs.writeFileSync(path.join(evidence, 'ui-gate.json'), JSON.stringify(report, null, 2) + '\n');
	console.error('ui gate: FAIL — ' + (error.stack || error.message));
	process.exit(1);
});
