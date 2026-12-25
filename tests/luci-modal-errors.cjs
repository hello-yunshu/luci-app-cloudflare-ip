'use strict';
// Modal-scoped error feedback for CFI confirmation dialogs and the Mark repair modal.
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');

const root = path.resolve(__dirname, '..');
const utilsPath = path.join(root, 'package/luci-app-cloudflare-ip/htdocs/luci-static/resources/cloudflare-ip/utils.js');
const utilsSource = fs.readFileSync(utilsPath, 'utf8');
const settingsSource = fs.readFileSync(path.join(root, 'package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/settings.js'), 'utf8');
const hostsSource = fs.readFileSync(path.join(root, 'package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/hosts.js'), 'utf8');
const cssSource = fs.readFileSync(path.join(root, 'package/luci-app-cloudflare-ip/htdocs/luci-static/resources/cloudflare-ip/cloudflare-ip.css'), 'utf8');

function text(node) {
	if (node == null) return '';
	if (typeof node === 'string') return node;
	return (node.children || []).map(text).join(' ');
}

function makeNode(tag, attrs, children) {
	const node = {
		tag,
		attrs: Object.assign({}, attrs || {}),
		children: [],
		parentNode: null,
		disabled: false,
		get firstChild() { return this.children[0] || null; },
		get nextSibling() {
			if (!this.parentNode) return null;
			const i = this.parentNode.children.indexOf(this);
			return i >= 0 ? this.parentNode.children[i + 1] || null : null;
		},
		appendChild(child) {
			if (child && typeof child === 'object') child.parentNode = this;
			this.children.push(child);
			return child;
		},
		insertBefore(child, reference) {
			const i = reference == null ? this.children.length : this.children.indexOf(reference);
			this.children.splice(i < 0 ? this.children.length : i, 0, child);
			if (child && typeof child === 'object') child.parentNode = this;
			return child;
		},
		removeChild(child) {
			const i = this.children.indexOf(child);
			if (i >= 0) this.children.splice(i, 1);
			if (child && typeof child === 'object') child.parentNode = null;
			return child;
		},
		setAttribute(name, value) { this.attrs[name] = String(value); },
		removeAttribute(name) { delete this.attrs[name]; },
		hasAttribute(name) { return Object.prototype.hasOwnProperty.call(this.attrs, name); },
		scrollIntoView() {},
		querySelectorAll(selector) {
			const out = [];
			const walk = n => {
				if (!n || typeof n !== 'object') return;
				if (selector === 'button' && n.tag === 'button') out.push(n);
				if (selector === '.cfi-modal-notification' && n.classList && n.classList.contains('cfi-modal-notification')) out.push(n);
				for (const child of n.children || []) walk(child);
			};
			for (const child of this.children) walk(child);
			return out;
		},
		querySelector(selector) {
			if (selector === 'h4') return this.children.find(child => child && child.tag === 'h4') || null;
			if (selector === '.cfi-modal-notification') return this.querySelectorAll(selector)[0] || null;
			return null;
		}
	};
	const classes = new Set(String((attrs && attrs.class) || '').split(/\s+/).filter(Boolean));
	node.classList = {
		add(name) { classes.add(name); node.attrs.class = Array.from(classes).join(' '); },
		remove(name) { classes.delete(name); node.attrs.class = Array.from(classes).join(' '); },
		contains(name) { return classes.has(name); }
	};
	const list = Array.isArray(children) ? children : children == null ? [] : [children];
	for (const child of list) node.appendChild(child);
	return node;
}

const uiCalls = [];
const notifications = [];
const modalState = { active: false, modal: null, showCalls: 0, hideCalls: 0 };
const document = {
	body: makeNode('body'),
	querySelector(selector) {
		return selector === '#modal_overlay > .modal' && modalState.active ? modalState.modal : null;
	}
};
const ui = {
	showModal(title, children) {
		modalState.showCalls += 1;
		modalState.active = true;
		modalState.modal = makeNode('div', { class: 'modal' });
		modalState.modal.appendChild(makeNode('h4', {}, title));
		for (const child of children) modalState.modal.appendChild(child);
		document.body.classList.add('modal-overlay-active');
	},
	hideModal() {
		modalState.hideCalls += 1;
		modalState.active = false;
		modalState.modal = null;
		document.body.classList.remove('modal-overlay-active');
	},
	addNotification(type, node, level) {
		notifications.push({ type, node, level });
		uiCalls.push('addNotification');
	}
};
const utils = new Function('uci', 'rpc', 'ui', 'dom', 'baseclass', '_', 'window', 'E', 'document', 'L', utilsSource)(
	{}, { declare: () => () => Promise.resolve({}) }, ui, {}, { extend: x => x },
	x => x, { setTimeout() {} }, makeNode, document, { resource: p => p }
);
const flush = () => new Promise(resolve => setImmediate(resolve));

(async () => {
	// 1. An error while a modal is open is inserted inside the modal heading, not behind the overlay.
	const probe = utils.errorPanel('Probe', '', new Error('x'));
	assert.equal(probe.attrs['role'], 'alert');

	ui.showModal('Probe modal', [ [ 'body child' ] ]);
	const before = notifications.length;
	utils.noticeError('Unable to clear logs.', 'The previous log file was preserved.', { message: 'raw failure' });
	assert.equal(notifications.length, before, 'modal-open error must not create a page-level notification');
	const inline = modalState.modal.querySelector('.cfi-modal-notification');
	assert.ok(inline, 'modal notification was not inserted');
	assert.equal(inline.parentNode, modalState.modal);
	assert.equal(modalState.modal.children[0].tag, 'h4');
	assert.equal(modalState.modal.children[1], inline, 'modal alert must follow the title');
	assert.equal(inline.attrs['role'], 'alert');
	assert.match(text(inline), /Unable to clear logs/);
	assert.match(text(inline), /The previous log file was preserved/);
	assert.match(text(inline), /raw failure/);
	utils.clearModalNotification();
	assert.equal(modalState.modal.querySelector('.cfi-modal-notification'), null, 'clearing must remove the modal alert');
	ui.hideModal();

	utils.noticeError('Page error', 'page message', { message: 'raw page' });
	assert.equal(notifications.length, before + 1, 'closed modal must fall back to the page notification');
	assert.equal(notifications[notifications.length - 1].level, 'error');

	// 2. confirmation failures that notify while the modal remains open stay visible in the modal and re-enable retry.
	let mode = 'notify';
	utils.confirmAction('Clear Logs', 'Clear log file?', function() {
		if (mode === 'notify') {
			return Promise.resolve().then(function() {
				utils.noticeError('Unable to clear logs.', 'The previous log file was preserved.', { message: 'raw failure' });
			});
		}
		return Promise.resolve();
	}, 'Clear');
	const buttons = modalState.modal.querySelectorAll('button');
	assert.equal(buttons.length, 2);
	const confirmBtn = buttons.find(button => text(button).trim() === 'Clear');
	assert.ok(confirmBtn, 'confirm button missing');
	const hideBeforeConfirm = modalState.hideCalls;
	confirmBtn.attrs.click.call(confirmBtn);
	await flush();
	assert.equal(modalState.hideCalls, hideBeforeConfirm, 'modal closed despite an inline operation error');
	assert.ok(modalState.modal, 'modal was unexpectedly removed');
	assert.ok(modalState.modal.querySelector('.cfi-modal-notification'), 'confirm failure did not render inline');
	assert.equal(confirmBtn.disabled, false, 'confirm button was not re-enabled for retry');
	assert.equal(confirmBtn.hasAttribute('aria-busy'), false);

	mode = 'success';
	const hideBeforeRetry = modalState.hideCalls;
	confirmBtn.attrs.click.call(confirmBtn);
	await flush();
	assert.equal(modalState.hideCalls, hideBeforeRetry + 1, 'successful retry must close the modal');
	assert.equal(modalState.active, false);
	assert.equal(confirmBtn.disabled, false);

	// 3. A rejected confirmation callback falls back to an inline error when the callback did not notify itself.
	utils.confirmAction('Install Rill Runtime', 'Install?', function() {
		return Promise.reject(new Error('backend down'));
	}, 'Install');
	const rejectedConfirm = modalState.modal.querySelectorAll('button').find(button => text(button).trim() === 'Install');
	rejectedConfirm.attrs.click.call(rejectedConfirm);
	await flush();
	assert.equal(modalState.active, true, 'rejected callback closed the modal');
	const fallback = modalState.modal.querySelector('.cfi-modal-notification');
	assert.ok(fallback, 'rejected callback did not show an inline alert');
	assert.match(text(fallback), /Operation failed/);
	assert.match(text(fallback), /backend down/);
	assert.equal(rejectedConfirm.disabled, false);
	ui.hideModal();

	// 4. Hosts toggle confirmation must return its async work and the Mark repair modal must clear old inline errors.
	assert.match(hostsSource, /return performToggle\(false\);/);
	assert.match(settingsSource, /utils\.clearModalNotification\(\);\s*installSubmitting = true;/);
	assert.match(cssSource, /#modal_overlay > \.modal > \.cfi-modal-notification/);

	console.log('PASS modal-scoped CFI errors stay inside active dialogs and confirmation failures remain retryable');
})().catch(error => { console.error(error); process.exitCode = 1; });
