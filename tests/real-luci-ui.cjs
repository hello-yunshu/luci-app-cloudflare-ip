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
const copy = language === 'zh_cn' ? {
	refreshSources: '刷新来源', clearLogs: '清除日志', cancel: '取消',
	candidateCount: 'CFST 候选 IP 数量', refreshSuccess: '来源已刷新，候选池已准备。未保存的编辑已保留。',
	refreshFailure: '无法刷新来源。', registryError: '无法加载来源注册表', retry: '重试',
	hostsTitle: 'Hosts', addDomain: '添加域名', hostSavedPrefix: 'Hosts 配置已保存',
	disableHosts: '确认停用'
} : {
	refreshSources: 'Refresh Sources', clearLogs: 'Clear Logs', cancel: 'Cancel',
	candidateCount: 'CFST Candidate IP Count', refreshSuccess: 'Sources refreshed; candidate pool prepared. Unsaved edits were kept.',
	refreshFailure: 'Unable to refresh sources.', registryError: 'Unable to load source registry', retry: 'Retry',
	hostsTitle: 'Hosts', addDomain: 'Add domain', hostSavedPrefix: 'Hosts configuration saved',
	disableHosts: 'Disable Hosts'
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

async function pollDocker(script, expected, attempts = 40, delay = 250) {
	let value = '';
	for (let attempt = 0; attempt < attempts; attempt++) {
		value = dockerExec(script).trim();
		if (value === expected)
			return value;
		await new Promise(resolve => setTimeout(resolve, delay));
	}
	throw new Error(`container value did not reach ${JSON.stringify(expected)}: ${JSON.stringify(value)} (${script})`);
}

/* A failed step must explain itself: which route, which view loaded, which
 * elements exist, which requests failed and what the browser logged. Without
 * this, a timeout on one selector is indistinguishable from a broken view. */
async function pageDiagnostics(page, consoleErrors, browserErrors, failedRequests) {
	const dom = await page.evaluate(() => {
		const main = document.getElementById('maincontent');
		const view = document.getElementById('view');
		const nodes = main ? Array.from(main.querySelectorAll('[id]')) : [];
		const classSet = new Set();
		(main ? main.querySelectorAll('[class]') : []).forEach(node => {
			String(node.className || '').split(/\s+/).forEach(name => { if (name) classSet.add(name); });
		});
		const table = main && main.querySelector('.cfi-hosts-binding-table');
		return {
			url: location.href,
			title: document.title,
			readyState: document.readyState,
			hasMain: !!main,
			hasView: !!view,
			hasHostsPage: !!(main && main.querySelector('.cbi-hosts-page')),
			hasBindingTable: !!table,
			bindingTableRows: table ? table.querySelectorAll('tbody tr').length : null,
			dataRows: table ? table.querySelectorAll('tbody tr.cbi-section-table-row').length : null,
			hasHostsToggle: !!(main && main.querySelector('.cfi-hosts-toggle-input')),
			hasPageActions: !!(main && main.querySelector('.cbi-page-actions')),
			ids: nodes.map(node => node.id).slice(0, 120),
			classes: Array.from(classSet).slice(0, 160),
			alerts: main ? Array.from(main.querySelectorAll('.alert-message')).map(node => (node.textContent || '').trim()).filter(Boolean).slice(0, 20) : [],
			text: main ? (main.innerText || '').trim().slice(0, 2500) : (document.body ? (document.body.innerText || '').trim().slice(0, 2500) : ''),
			html: main ? main.innerHTML.slice(0, 16000) : ''
		};
	}).catch(error => ({ error: String(error) }));
	return {
		url: dom.url || page.url(),
		consoleErrors: consoleErrors.slice(0, 30),
		browserErrors: browserErrors.slice(0, 30),
		failedRequests: failedRequests.slice(0, 30),
		dom
	};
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

	const failedRequests = [];
	page.on('response', response => {
		if (response.status() >= 400)
			failedRequests.push(`${response.status()} ${response.request().method()} ${response.url()}`);
	});

	try {
		try {
			await login(page);

			/* Hosts renders a real domain-binding table; a draft can be added, discarded
			 * by Reset and saved to UCI. The table must show the saved row, not just
			 * return HTTP 200. */
			await page.goto(base + '/cgi-bin/luci/admin/services/cf_ip/hosts', { waitUntil: 'domcontentloaded' });
			await page.locator('.cbi-hosts-page').waitFor({ timeout: 30000 });
			const bindingTable = page.locator('.cfi-hosts-binding-table');
			await bindingTable.waitFor({ timeout: 15000 });
			const tableRows = bindingTable.locator('tbody tr');
			await tableRows.first().waitFor({ timeout: 15000 });
			const dataRows = bindingTable.locator('tbody tr.cbi-section-table-row');
			const initialRowCount = await tableRows.count();
			const initialDataRows = await dataRows.count();
			if (initialRowCount < 1)
				throw new Error('Hosts binding table rendered no rows');
			const addDomainButton = page.locator('.cbi-hosts-page button.cbi-button-add');
			await addDomainButton.waitFor({ timeout: 10000 });
			await addDomainButton.click();
			const domainInput = bindingTable.locator('tbody tr.cbi-section-table-row .cfi-hosts-domain input.cbi-input-text').first();
			await domainInput.waitFor({ timeout: 10000 });
			const rowsAfterAdd = await dataRows.count();
			if (rowsAfterAdd !== initialDataRows + 1)
				throw new Error(`Add domain did not add one row: before=${initialDataRows}, after=${rowsAfterAdd}`);
			await domainInput.fill('unsaved.example.org');
			if (await domainInput.inputValue() !== 'unsaved.example.org')
				throw new Error('Hosts domain input did not accept the draft');
			const pageActions = page.locator('.cbi-page-actions');
			await pageActions.first().waitFor({ timeout: 15000 });
			await pageActions.locator('.cbi-button-reset').first().click();
			await page.waitForFunction(() => !Array.from(document.querySelectorAll('.cfi-hosts-binding-table tbody tr.cbi-section-table-row input'))
				.some(node => node.value === 'unsaved.example.org'), null, { timeout: 10000 });
			const rowsAfterReset = await dataRows.count();
			if (rowsAfterReset !== initialDataRows)
				throw new Error(`Hosts reset did not discard the unsaved draft: before=${initialDataRows}, after=${rowsAfterReset}`);
			/* Add the domain again and save it through the footer action. */
			await addDomainButton.click();
			await domainInput.waitFor({ timeout: 10000 });
			await domainInput.fill('cfi-ui-gate-codex.org');
			const countSelect = bindingTable.locator('tbody tr.cbi-section-table-row .cfi-hosts-count select').first();
			await countSelect.selectOption('1');
			await pageActions.locator('.cbi-button-save').first().click();
			await page.locator('.alert-message').filter({ hasText: copy.hostSavedPrefix }).first().waitFor({ timeout: 30000 });
			const persistedHosts = dockerExec('uci -q get cf_ip.hosts.binding || true').trim().split(/\s+/).filter(Boolean);
			if (!persistedHosts.includes('cfi-ui-gate-codex.org=1'))
				throw new Error('Hosts domain binding was not persisted to UCI: ' + JSON.stringify(persistedHosts));
			await dataRows().first().waitFor({ timeout: 10000 });
			const renderedRows = await dataRows().count();
			const renderedDomain = await dataRows().first().locator('.cfi-hosts-domain input').inputValue();
			const renderedCount = await dataRows().first().locator('.cfi-hosts-count select').inputValue();
			if (renderedRows !== 1 || renderedDomain !== 'cfi-ui-gate-codex.org' || renderedCount !== '1')
				throw new Error('Hosts table did not render the saved binding: ' + JSON.stringify({ renderedRows, renderedDomain, renderedCount }));
			const syncDisabled = await page.locator('#cfi-hosts-sync').evaluate(el => el.disabled === true);
			if (!syncDisabled)
				throw new Error('Hosts manual sync should be disabled while no compatible result is available');
			await page.screenshot({ path: path.join(evidence, sha + '-hosts-disabled.png') });
			scenario('hosts-table-row-and-save', 'PASS',
				`table rows rendered=${renderedRows} (initialRows=${initialRowCount}, initialDataRows=${initialDataRows}, afterReset=${rowsAfterReset}); UCI binding=${persistedHosts.join(' ')}; sync disabled`);

			/* The Hosts control card switch persists to UCI immediately. Disabling
			 * opens a LuCI confirmation; cancelling it has no side effects. */
			const toggleTrack = page.locator('.cbi-hosts-page .cfi-hosts-toggle-track');
			const toggleInput = page.locator('.cbi-hosts-page .cfi-hosts-toggle-input');
			await toggleTrack.waitFor({ timeout: 15000 });
			let hostsEnabled = dockerExec('uci -q get cf_ip.hosts.enabled || true').trim();
			if (!['0', '1'].includes(hostsEnabled))
				throw new Error('unexpected initial cf_ip.hosts.enabled: ' + JSON.stringify(hostsEnabled));
			if ((await toggleInput.isChecked()) !== (hostsEnabled === '1'))
				throw new Error('Hosts switch does not reflect UCI cf_ip.hosts.enabled=' + hostsEnabled);
			const disableModal = page.locator('#modal_overlay .modal[role="dialog"]');
			const confirmDisable = async () => {
				await disableModal.waitFor({ timeout: 10000 });
				await page.locator('#modal_overlay .modal button').filter({ hasText: copy.disableHosts }).first().click();
			};
			const cancelDisable = async () => {
				await disableModal.waitFor({ timeout: 10000 });
				await page.locator('#modal_overlay .modal button').filter({ hasText: copy.cancel }).first().click();
				await page.waitForTimeout(400);
			};
			const waitToggleState = async checked => {
				await page.waitForFunction(value => {
					const input = document.querySelector('.cbi-hosts-page .cfi-hosts-toggle-input');
					return input && input.checked === value && !input.disabled;
				}, checked, { timeout: 20000 });
			};
			if (hostsEnabled === '1') {
				await toggleTrack.click();
				await cancelDisable();
				if (dockerExec('uci -q get cf_ip.hosts.enabled || true').trim() !== '1' || !(await toggleInput.isChecked()))
					throw new Error('cancelling the disable confirmation changed UCI or the switch');
				await toggleTrack.click();
				await confirmDisable();
				await pollDocker('uci -q get cf_ip.hosts.enabled || true', '0');
				await waitToggleState(false);
				scenario('hosts-toggle-confirm-cancel-and-disable', 'PASS', 'cancel kept uci=1 and the switch on; confirm disabled uci=0; switch reflects readback');
				await toggleTrack.click();
				await pollDocker('uci -q get cf_ip.hosts.enabled || true', '1');
				await waitToggleState(true);
				scenario('hosts-toggle-enable', 'PASS', 'enable persisted uci=1; switch reflects readback');
			} else {
				await toggleTrack.click();
				await pollDocker('uci -q get cf_ip.hosts.enabled || true', '1');
				await waitToggleState(true);
				await toggleTrack.click();
				await cancelDisable();
				if (dockerExec('uci -q get cf_ip.hosts.enabled || true').trim() !== '1' || !(await toggleInput.isChecked()))
					throw new Error('cancelling the disable confirmation changed UCI or the switch');
				await toggleTrack.click();
				await confirmDisable();
				await pollDocker('uci -q get cf_ip.hosts.enabled || true', '0');
				await waitToggleState(false);
				scenario('hosts-toggle-enable-confirm-cancel-and-disable', 'PASS', 'enable persisted uci=1; cancel kept uci=1; confirm disabled uci=0');
			}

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
		report.failedRequests = failedRequests;
		} catch (error) {
			/* Capture raw evidence while the page is still open: URL, loaded
			 * view, real ids/classes, host-table row counts, console errors and
			 * failed requests. Written to the artifact and printed to the log. */
			report.consoleErrors = consoleErrors;
			report.browserErrors = browserErrors;
			report.failedRequests = failedRequests;
			const diagnostics = await pageDiagnostics(page, consoleErrors, browserErrors, failedRequests);
			report.diagnostics = diagnostics;
			fs.mkdirSync(evidence, { recursive: true });
			fs.writeFileSync(path.join(evidence, 'failure-diagnostics.json'), JSON.stringify(diagnostics, null, 2) + '\n');
			if (diagnostics.dom && diagnostics.dom.html)
				fs.writeFileSync(path.join(evidence, 'failure-dom.html'), diagnostics.dom.html);
			console.error('ui gate diagnostics: ' + JSON.stringify({
				url: diagnostics.url,
				consoleErrors: diagnostics.consoleErrors,
				browserErrors: diagnostics.browserErrors,
				failedRequests: diagnostics.failedRequests,
				dom: diagnostics.dom ? {
					title: diagnostics.dom.title,
					hasMain: diagnostics.dom.hasMain,
					hasView: diagnostics.dom.hasView,
					hasHostsPage: diagnostics.dom.hasHostsPage,
					hasBindingTable: diagnostics.dom.hasBindingTable,
					bindingTableRows: diagnostics.dom.bindingTableRows,
					dataRows: diagnostics.dom.dataRows,
					hasHostsToggle: diagnostics.dom.hasHostsToggle,
					hasPageActions: diagnostics.dom.hasPageActions,
					ids: diagnostics.dom.ids,
					classes: diagnostics.dom.classes,
					alerts: diagnostics.dom.alerts,
					text: diagnostics.dom.text
				} : diagnostics.dom
			}, null, 2));
			throw error;
		}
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
	const output = path.join(evidence, 'ui-gate.json');
	fs.writeFileSync(output, JSON.stringify(report, null, 2) + '\n');
	console.log('ui gate: PASS');
	console.log('evidence: ' + output);
}).catch(error => {
	report.openwrt = (() => { try { return dockerExec('. /etc/openwrt_release; printf "%s %s" "$DISTRIB_RELEASE" "$DISTRIB_ARCH"').trim(); } catch (e) { return 'unknown'; } })();
	report.luci = (() => { try { return dockerExec("opkg list-installed luci-base 2>/dev/null | awk '{print $3}'").trim(); } catch (e) { return 'unknown'; } })();
	fs.mkdirSync(evidence, { recursive: true });
	fs.writeFileSync(path.join(evidence, 'ui-gate.json'), JSON.stringify(report, null, 2) + '\n');
	if (report.consoleErrors && report.consoleErrors.length)
		console.error('console errors: ' + JSON.stringify(report.consoleErrors.slice(0, 10)));
	if (report.failedRequests && report.failedRequests.length)
		console.error('failed requests: ' + JSON.stringify(report.failedRequests.slice(0, 10)));
	console.error('ui gate: FAIL — ' + (error.stack || error.message));
	process.exit(1);
});
