'use strict';
// A slow package manager must not be reported as a failed Runtime update, and
// the last update-check verdict must be cached on the OpenWrt router.
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');

const source = fs.readFileSync(process.env.CFIP_INTELLIGENCE_SOURCE || path.join(__dirname, '../package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/intelligence.js'), 'utf8');

function load(handlers, notices, errors) {
	let reloads = 0;
	let cachedRecord = null;
	let checkSaves = 0;
	const L = { env: { rpctimeout: 20 } };
	handlers.L = L;
	const window = { setTimeout: fn => { fn(); return 0; } };
	const location = { reload() { reloads += 1; } };
	const rpc = { declare: info => (...args) => {
		if (info.method === 'rill-runtime-check')
			return Promise.resolve({ success: true, record: cachedRecord });
		if (info.method === 'rill-runtime-check-save') {
			checkSaves += 1;
			const entry = args[0];
			if (!entry || entry.clear === true)
				cachedRecord = null;
			else if (typeof entry.hasUpdate === 'boolean')
				cachedRecord = { at: typeof entry.at === 'number' ? entry.at : Math.floor(Date.now() / 1000), hasUpdate: entry.hasUpdate };
			return Promise.resolve({ success: true, record: cachedRecord });
		}
		const handler = handlers[info.method];
		return handler ? handler(...args) : Promise.resolve({});
	} };
	const utils = {
		errorText(error) { return error == null ? '' : (error.message || String(error)); },
		setBusy(button, label) { button.label = label; },
		resetBusy(button) { button.label = null; },
		noticeError(title, message, error) { errors.push({ title, message, error }); }
	};
	const ui = { addNotification(type, node) { notices.push(node); } };
	const E = (tag, ...args) => ({ tag, text: args.filter(a => typeof a === 'string').join(' ') });
	const body = source.replace(/^return view\.extend\(/m, 'view.extend(') +
		'\nreturn { run: runRuntimeManagerAction, reconcile: reconcileRuntimeCheck, remember: rememberRuntimeCheck, forget: forgetRuntimeCheck, read: readRuntimeCheck, clock: runtimeCheckClock, state: () => runtimeManagementState };';
	const factory = new Function('view', 'form', 'uci', 'rpc', 'ui', 'utils', 'E', '_', 'L', 'window', 'location', body);
	const api = factory({ extend: x => x }, {}, {}, rpc, ui, utils, E, x => x, L, window, location);
	return {
		api, L, reloads: () => reloads,
		record: () => cachedRecord,
		setRecord: record => { cachedRecord = record; },
		checkSaves: () => checkSaves
	};
}

function button() {
	return { label: null, setAttribute() {}, removeAttribute() {}, classList: { contains: () => false } };
}

(async () => {
	{
		const notices = [], errors = [];
		let deadlineDuringAction, statusCalls = 0;
		const handlers = {
			update() { deadlineDuringAction = handlers.L.env.rpctimeout; return Promise.reject(new Error('XHR request timed out')); },
			status() { statusCalls += 1; return Promise.resolve(statusCalls === 1 ? { busy: true, ok: true } : { busy: false, ok: true, updateAvailable: false }); }
		};
		const env = load(handlers, notices, errors);
		assert.equal(env.L.env.rpctimeout, 20);
		await env.api.run('update', 'rill-runtime', button(), 'done', 'failed', true);
		assert.equal(deadlineDuringAction, 120, 'package RPCs must raise the LuCI client deadline');
		assert.equal(statusCalls, 2, 'a timeout must wait through busy, then idle');
		assert.equal(errors.length, 0, 'an unresolved timeout must not be reported as a failure');
		assert.equal(env.L.env.rpctimeout, 20, 'the global RPC deadline must be restored');
		assert.match(notices.map(n => n.text).join(' '), /request timed out, but the manager is now idle/);
		assert.equal(env.reloads(), 1, 'the page must refresh so the real state is visible');
		assert.equal(env.record().hasUpdate, false, 'the post-timeout observation is cached on the router');
		assert.ok(env.checkSaves() >= 1, 'the verdict is written through the router RPC');
	}

	{
		const notices = [], errors = [];
		const env = load({
			update() { return Promise.reject(new Error('XHR request timed out')); },
			status() { return Promise.resolve({ busy: true, ok: true }); }
		}, notices, errors);
		env.setRecord({ at: Math.floor(Date.now() / 1000) - 60, hasUpdate: true });
		await env.api.run('update', 'rill-runtime', button(), 'done', 'failed', true);
		assert.equal(errors.length, 1);
		assert.equal(errors[0].title, 'The package manager is still busy.');
		assert.equal(env.api.state().busy, true, 'an unverified action must keep the buttons disabled');
		assert.equal(env.L.env.rpctimeout, 20);
		assert.equal(env.reloads(), 0, 'must not reload while the manager is still working');
		assert.equal(env.record(), null, 'an unverifiable action clears the router-side verdict');
	}

	{
		const notices = [], errors = [];
		let statusCalls = 0;
		const env = load({
			update() { return Promise.reject(new Error('collected: no candidates')); },
			status() { statusCalls += 1; return Promise.resolve({ busy: false }); }
		}, notices, errors);
		await env.api.run('update', 'rill-runtime', button(), 'done', 'failed', true);
		assert.equal(errors.length, 1);
		assert.equal(errors[0].title, 'failed');
		assert.equal(statusCalls, 0, 'a real failure must not enter the timeout verification path');
	}

	{
		const notices = [], errors = [];
		const env = load({
			update() { return Promise.resolve({ ok: true }); },
			status() { return Promise.resolve({ ok: true, busy: false, updateAvailable: false }); }
		}, notices, errors);
		env.setRecord({ at: Math.floor(Date.now() / 1000) - 60, hasUpdate: true });
		await env.api.run('update', 'rill-runtime', button(), 'done', 'failed', true);
		const record = env.record();
		assert.equal(record.hasUpdate, false, 'a completed update must retire the stale "update available" verdict');
		assert(record.at > Math.floor(Date.now() / 1000) - 5, 'the verdict clock must reflect the post-action observation');
	}

	{
		const notices = [], errors = [];
		const env = load({
			update() { return Promise.resolve({ ok: true }); },
			status() { return Promise.reject(new Error('status RPC failed')); }
		}, notices, errors);
		env.setRecord({ at: Math.floor(Date.now() / 1000) - 60, hasUpdate: true });
		await env.api.run('update', 'rill-runtime', button(), 'done', 'failed', true);
		assert.equal(env.record(), null, 'an unverifiable action must drop the stale verdict');
	}

	{
		const notices = [], errors = [];
		const env = load({
			refresh() { return Promise.resolve({ ok: true, updateAvailable: true }); },
			status() { return Promise.resolve({ ok: true, busy: false, updateAvailable: false }); }
		}, notices, errors);
		await env.api.run('refresh', '', button(), 'done', 'failed', true);
		assert.equal(env.record().hasUpdate, true, 'refresh must keep storing its own feed verdict');
	}

	{
		const notices = [], errors = [];
		const env = load({}, notices, errors);
		const checkedAt = Math.floor(Date.now() / 1000) - 60;
		await env.api.reconcile({ ok: true, updateAvailable: false }, { at: checkedAt, hasUpdate: true });
		const retired = env.record();
		assert.equal(retired.hasUpdate, false,
			'a stale verdict must be retired on page load once the manager reports no pending update');
		assert.equal(retired.at, checkedAt,
			'retiring a stale verdict must keep the time of the check it came from');
		const savesBefore = env.checkSaves();
		env.setRecord({ at: checkedAt, hasUpdate: true });
		await env.api.reconcile({ ok: false, helperAvailable: false }, { at: checkedAt, hasUpdate: true });
		assert.equal(env.record().hasUpdate, true,
			'an unavailable manager must not rewrite a stored verdict');
		assert.equal(env.checkSaves(), savesBefore, 'no cache write when the manager status is unavailable');
	}

	{
		const notices = [], errors = [];
		const env = load({}, notices, errors);
		await env.api.reconcile({ ok: true, updateAvailable: false }, { at: Math.floor(Date.now() / 1000) - 3600, hasUpdate: false });
		assert.equal(env.api.read().hasUpdate, false);
		assert.ok(env.api.clock(env.api.read()), 'router-side epoch seconds format as a readable clock');
	}

	console.log('PASS Runtime update timeouts verify manager state and retire stale update verdicts on the router');
})().catch(error => { console.error(error); process.exitCode = 1; });