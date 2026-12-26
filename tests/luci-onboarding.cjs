#!/usr/bin/env node
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
String.prototype.format = String.prototype.format || function() {
  const args = arguments;
  let i = 0;
  return String(this).replace(/%s/g, () => String(args[i++]));
};
const onboardingSource = fs.readFileSync(path.join(root, 'package/luci-app-cloudflare-ip/htdocs/luci-static/resources/cloudflare-ip/onboarding.js'), 'utf8');
const overviewSource = fs.readFileSync(path.join(root, 'package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/overview.js'), 'utf8');

class Node {
  constructor(tag, attrs, children) {
    this.tag = tag; this.attrs = attrs || {}; this.children = []; this.textContent = '';
    this.disabled = false; this.listeners = {};
    for (const child of Array.isArray(children) ? children : children == null ? [] : [children]) this.appendChild(child);
  }
  appendChild(child) {
    if (Array.isArray(child)) { for (const item of child) this.appendChild(item); return child; }
    if (child == null) return child;
    if (typeof child === 'string' || typeof child === 'number') { this.textContent += String(child); return child; }
    this.children.push(child);
    if (child && typeof child === 'object') child.parentNode = this;
    return child;
  }
  addEventListener(type, fn) { (this.listeners[type] ||= []).push(fn); }
  setAttribute(name, value) { this.attrs[name] = String(value); }
  removeAttribute(name) { delete this.attrs[name]; }
  findAll(predicate) {
    const out = [];
    const walk = node => { if (!node || typeof node !== 'object') return; if (predicate(node)) out.push(node); for (const child of node.children || []) walk(child); };
    walk(this); return out;
  }
}
const E = (tag, attrs, children) => new Node(tag, attrs, children);
const text = node => typeof node === 'string' || typeof node === 'number' ? String(node) : !node ? '' : (node.textContent || '') + ' ' + (node.children || []).map(text).join(' ');
const hasClass = (node, name) => String(node && node.attrs && node.attrs.class || '').split(/\s+/).includes(name);

function makeOnboarding(options = {}) {
  const store = Object.assign({}, options.store || { seen: options.seen || '', replay: options.replay || '0' });
  let hasSection = options.hasSection !== false;
  const calls = { add: [], set: [], unset: [], save: 0, apply: [], confirm: 0 };
  const notifications = [];
  const reloads = [];
  const errors = [];
  let saveGate = options.saveGate || null;
  let confirmCode = options.confirmCode !== undefined ? options.confirmCode : 0;
  const uci = {
    load: () => Promise.resolve(),
    get: (config, section, option) => {
      if (option === undefined) return section === 'onboarding' && hasSection ? {} : undefined;
      return store[option];
    },
    add: (config, type, name) => { calls.add.push([ config, type, name ]); hasSection = true; return name; },
    set: (config, section, option, value) => { calls.set.push([ config, section, option, value ]); store[option] = value; },
    unset: (config, section, option) => { calls.unset.push([ config, section, option ]); delete store[option]; },
    save: () => {
      calls.save++;
      return saveGate ? saveGate.promise : Promise.resolve();
    }
  };
  const rpc = {
    declare: def => {
      if (def.method === 'apply') return (timeout, rollback) => {
        calls.apply.push([ timeout, rollback ]);
        if (options.applyReject) return Promise.reject(options.applyReject);
        return Promise.resolve(options.applyCode !== undefined ? options.applyCode : 0);
      };
      if (def.method === 'confirm') return () => { calls.confirm++; return Promise.resolve(confirmCode); };
      throw new Error('unexpected rpc ' + def.method);
    }
  };
  const ui = { addNotification: (type, node, level) => notifications.push({ type, node, level }) };
  const L = { hasViewPermission: () => options.canPersist !== false };
  const onboarding = new Function('uci', 'rpc', 'ui', 'baseclass', 'E', '_', 'window', 'L', onboardingSource)(
    uci, rpc, ui, { extend: value => value }, E, value => value,
    { location: { reload: () => reloads.push(true) } }, L);
  return { onboarding, store, calls, notifications, reloads, errors, setSaveGate: gate => { saveGate = gate; }, setHasSection: value => { hasSection = value; }, setConfirmCode: value => { confirmCode = value; } };
}

function makeOverview(status, options = {}) {
  const seen = options.seen || [];
  const markSeenCalls = [];
  const onboarding = {
    BASIC_GUIDE_ID: 'basic',
    readState: () => Promise.resolve({ seen, replay: options.replay === true }),
    isSeen: (seenGuides, id) => Array.isArray(seenGuides) && seenGuides.indexOf(id) >= 0,
    canPersistGuide: () => options.canPersist !== false,
    markSeen: (id, currentlySeen) => { markSeenCalls.push({ id, seen: currentlySeen }); return Promise.resolve(true); },
    validationSetup: () => ({
      domains: (options.domains || []).length,
      targets: options.targets === true,
      configured: (options.domains || []).length > 0 || options.targets === true
    }),
    createDismissButton: () => E('button', { 'data-cfi-guide-dismiss': '1' }, 'Hide guide')
  };
  const uci = {
    load: () => Promise.resolve(),
    get: (config, section, option) => {
      if (section === 'main' && option === 'validation_domains') return options.domains || [];
      if (section === 'main' && option === 'validation_targets') return options.targets ? '[{"enabled":true}]' : '';
      return undefined;
    }
  };
  const rpcCalls = [];
  const rpc = {
    declare: definition => (...args) => {
      rpcCalls.push({ method: definition.method, args });
      return Promise.resolve({ success: true });
    }
  };
  const utils = {
    loadSharedCSS() {},
    callStatus: () => Promise.resolve(status),
    formatTimestamp: value => String(value || '-'),
    technicalDetails: error => String(error),
    setBusy(button, label) { if (button) { button.disabled = true; button.busy = label; } },
    resetBusy(button) { if (button) button.disabled = false; },
    noticeError() {},
    reloadSoon() {},
    requireSuccess() {},
    waitForRunStatus: () => Promise.resolve(),
    waitForServiceReady: () => Promise.resolve(),
    callServiceRestart: () => Promise.resolve({}),
    appendFooter: value => value,
    FOOTER_OPTIONS: {}
  };
  const ui = { addNotification() {}, showModal() { return {}; }, hideModal() {} };
  const view = new Function('view', 'ui', 'rpc', 'uci', 'form', 'utils', 'onboarding', 'E', '_', 'setTimeout', 'L', overviewSource)(
    { extend: value => value }, ui, rpc, uci, {}, utils, onboarding, E, value => value, () => 0,
    { url: value => '/cgi-bin/luci/' + value });
  return {
    async render(extra = {}) {
      const loaded = await view.load();
      return view.render(Object.assign({}, loaded, extra));
    },
    markSeenCalls,
    rpcCalls
  };
}

function baseStatus(overrides = {}) {
  return Object.assign({
    running: false,
    scheduleState: 'disabled',
    enabled: false,
    configValid: true,
    last_result: '-',
    best_ips: [],
    env: { tar: true, cfst_installed: false },
    migration: { visible: false }
  }, overrides);
}

function guide(rootNode) {
  const found = rootNode.findAll(node => node.attrs && node.attrs['data-cfi-guide'] === 'overview');
  return found[0] || null;
}
function step(rootNode, number) {
  return rootNode.findAll(node => node.attrs && node.attrs['data-cfi-guide-step'] === String(number))[0] || null;
}

(async () => {
  // ===== Module: parsing, validation setup and persistence =====
  {
    const h = makeOnboarding();
    assert.deepEqual(h.onboarding.parseSeen('basic, future'), [ 'basic', 'future' ]);
    assert.deepEqual(h.onboarding.parseSeen([ ' basic ', '', 'future' ]), [ 'basic', 'future' ]);
    assert.deepEqual(h.onboarding.parseSeen({ seen: 'basic' }), [ 'basic' ]);
    assert.deepEqual(h.onboarding.parseSeen({ _loadError: new Error('x') }), []);
    assert.equal(h.onboarding.isSeen('basic,next', 'basic'), true);
    assert.equal(h.onboarding.isSeen('next', 'basic'), false);
  }
  {
    const h = makeOnboarding();
    const uci = {
      get: (config, section, option) => {
        if (option === 'validation_domains') return [ ' www.cloudflare.com ' ];
        if (option === 'validation_targets') return '';
        return undefined;
      }
    };
    const onboarding = new Function('uci', 'rpc', 'ui', 'baseclass', 'E', '_', 'window', 'L', onboardingSource)(
      uci, { declare: () => () => Promise.resolve(0) }, {}, { extend: value => value }, E, value => value, {}, { hasViewPermission: () => true });
    assert.deepEqual(onboarding.validationSetup(), { domains: 1, targets: false, configured: true });
    const targetOn = new Function('uci', 'rpc', 'ui', 'baseclass', 'E', '_', 'window', 'L', onboardingSource)(
      { get: (c, s, o) => o === 'validation_domains' ? '' : (o === 'validation_targets' ? '[{"enabled":false},{"enabled":true}]' : undefined) },
      { declare: () => () => Promise.resolve(0) }, {}, { extend: value => value }, E, value => value, {}, { hasViewPermission: () => true });
    assert.deepEqual(targetOn.validationSetup(), { domains: 0, targets: true, configured: true });
    const targetOff = new Function('uci', 'rpc', 'ui', 'baseclass', 'E', '_', 'window', 'L', onboardingSource)(
      { get: (c, s, o) => o === 'validation_domains' ? '' : (o === 'validation_targets' ? '[{"enabled":false}]' : undefined) },
      { declare: () => () => Promise.resolve(0) }, {}, { extend: value => value }, E, value => value, {}, { hasViewPermission: () => true });
    assert.deepEqual(targetOff.validationSetup(), { domains: 0, targets: false, configured: false });
    const malformed = new Function('uci', 'rpc', 'ui', 'baseclass', 'E', '_', 'window', 'L', onboardingSource)(
      { get: (c, s, o) => o === 'validation_domains' ? '' : (o === 'validation_targets' ? '{bad json' : undefined) },
      { declare: () => () => Promise.resolve(0) }, {}, { extend: value => value }, E, value => value, {}, { hasViewPermission: () => true });
    assert.deepEqual(malformed.validationSetup(), { domains: 0, targets: false, configured: false });
  }
  {
    const h = makeOnboarding({ seen: 'basic', replay: '1' });
    assert.deepEqual(await h.onboarding.readState(), { seen: [ 'basic' ], replay: true });
    const noSection = makeOnboarding({ hasSection: false });
    assert.deepEqual(await noSection.onboarding.readState(), { seen: [], replay: false });
  }
  {
    const h = makeOnboarding({ seen: '', replay: '1', hasSection: false });
    const result = await h.onboarding.markSeen('basic', []);
    assert.equal(result, true);
    assert.deepEqual(h.calls.add, [ [ 'cf_ip', 'guide', 'onboarding' ] ]);
    assert.deepEqual(h.calls.set, [ [ 'cf_ip', 'onboarding', 'seen', 'basic' ] ]);
    assert.deepEqual(h.calls.unset, [ [ 'cf_ip', 'onboarding', 'replay' ] ]);
    assert.deepEqual(h.calls.apply, [ [ 30, true ] ]);
    assert.equal(h.calls.confirm, 1);
    assert.equal(h.store.seen, 'basic');
    assert.equal(h.store.replay, undefined);
  }
  {
    const h = makeOnboarding({ seen: 'basic,future', replay: '0' });
    assert.equal(await h.onboarding.resetSeen('basic', [ 'basic', 'future' ]), true);
    assert.deepEqual(h.calls.set, [
      [ 'cf_ip', 'onboarding', 'seen', 'future' ],
      [ 'cf_ip', 'onboarding', 'replay', '1' ]
    ]);
    assert.equal(h.store.seen, 'future');
    assert.equal(h.store.replay, '1');
  }
  {
    const h = makeOnboarding({ applyCode: 5 });
    assert.equal(await h.onboarding.markSeen('basic', []), false);
    assert.equal(h.calls.confirm, 0);
  }
  {
    const h = makeOnboarding({ confirmCode: 1 });
    await assert.rejects(() => h.onboarding.markSeen('basic', []), /Unable to verify the applied configuration/);
    h.calls.confirm = 0;
    h.setConfirmCode(0);
    const retry = await h.onboarding.markSeen('basic', []);
    assert.equal(retry, true, 'a failed save must not leave pendingSave stuck');
  }
  {
    let release;
    const gate = { promise: new Promise(resolve => { release = resolve; }), resolve: () => release() };
    const h = makeOnboarding({ saveGate: gate });
    const first = h.onboarding.markSeen('basic', []);
    const second = h.onboarding.resetSeen('basic', [ 'basic' ]);
    assert.strictEqual(first, second, 'concurrent guide writes must share one pending save');
    await new Promise(resolve => setTimeout(resolve, 0));
    assert.equal(h.calls.save, 1);
    gate.resolve();
    await Promise.all([ first, second ]);
    assert.equal(h.calls.apply.length, 1);
  }
  {
    const h = makeOnboarding({ canPersist: false });
    const button = h.onboarding.createDismissButton([ 'future' ]);
    assert.equal(button.disabled, true);
    button.listeners.click[0]();
    await new Promise(resolve => setTimeout(resolve, 0));
    assert.equal(h.calls.save, 0, 'a read-only user must not attempt to save guide state');
  }
  {
    const h = makeOnboarding({ seen: 'future' });
    const button = h.onboarding.createDismissButton([ 'future' ]);
    assert.equal(button.disabled, false);
    button.listeners.click[0]();
    assert.equal(button.disabled, true);
    assert.equal(button.textContent, 'Saving...');
    await new Promise(resolve => setTimeout(resolve, 0));
    assert.equal(h.store.seen, 'future,basic');
    assert.equal(h.reloads.length, 1);
  }

  {
    const h = makeOnboarding({ seen: 'page:hosts' });
    const button = h.onboarding.createDismissButton([ 'page:hosts' ], {
      guideId: h.onboarding.SETTINGS_GUIDE_ID, preserveReplay: true, replay: false
    });
    button.listeners.click[0]();
    await new Promise(resolve => setTimeout(resolve, 0));
    assert.equal(h.store.seen, 'page:hosts,page:settings');
    assert.equal(h.store.replay, undefined);
  }
  {
    const h = makeOnboarding({ seen: 'basic,future,page:settings,page:hosts', replay: '0' });
    assert.equal(h.onboarding.hasDismissedGuide([ 'page:hosts' ]), true);
    assert.equal(h.onboarding.hasDismissedGuide([ 'future' ]), false);
    assert.equal(await h.onboarding.resetSeen('basic', [ 'basic', 'future', 'page:settings', 'page:hosts' ]), true);
    assert.deepEqual(h.calls.set, [
      [ 'cf_ip', 'onboarding', 'seen', 'future' ],
      [ 'cf_ip', 'onboarding', 'replay', '1' ]
    ]);
  }
  {
    const h = makeOnboarding({ seen: 'future', replay: '1' });
    await h.onboarding.markSeen('page:settings', [ 'future' ], { preserveReplay: true, replay: true });
    assert.deepEqual(h.calls.set, [
      [ 'cf_ip', 'onboarding', 'seen', 'future,page:settings' ],
      [ 'cf_ip', 'onboarding', 'replay', '1' ]
    ]);
  }

  // ===== Overview guide: next step, states, auto-collapse, replay =====
  {
    const h = makeOverview(baseStatus());
    const rootNode = await h.render();
    const g = guide(rootNode);
    assert.ok(g, 'new users must see the guide on Overview');
    assert.match(text(g), /Start with CFI/);
    const bannerIndex = rootNode.children.findIndex(node => hasClass(node, 'alert-message'));
    const guideIndex = rootNode.children.findIndex(node => node.attrs && node.attrs['data-cfi-guide'] === 'overview');
    assert.ok(bannerIndex >= 0 && guideIndex === bannerIndex + 1, 'the service status banner must remain above the guide');
    const bannerNode = rootNode.children[bannerIndex];
    assert.ok(bannerNode.findAll(node => node.tag === 'strong').length === 1,
      'while the guide is visible the status block must use the compact small-board form');
    assert.equal(bannerNode.findAll(node => node.tag === 'h3' || node.tag === 'p').length, 0,
      'the compact status block must not keep the full heading and description');
    assert.ok(hasClass(step(rootNode, 1), 'cfi-guide-step--action'));
    assert.match(text(step(rootNode, 1)), /The CFST component is not installed yet/);
    assert.match(text(step(rootNode, 2)), /Add one domain such as www.cloudflare.com/);
    assert.match(text(step(rootNode, 3)), /Waiting for CFST/);
    assert.ok(g.findAll(node => node.attrs && node.attrs['data-cfi-guide-download-cfst']).length === 1, 'CFST step must offer a download action');
    const firstNext = g.findAll(node => hasClass(node, 'cfi-guide-next'))[0];
    assert.match(text(firstNext), /Prepare CFST/);
    /* Keep the dashboard status banner as the only live role=status region:
     * the real UI gate uses a strict .cfi-dashboard [role="status"] locator. */
    assert.equal(firstNext.attrs.role, undefined, 'guide-next must not create a second status region');
    assert.equal(firstNext.attrs['aria-live'], undefined, 'guide-next must not create a second live region');
    assert.equal(rootNode.findAll(node => node.attrs && node.attrs.role === 'status').length, 1,
      'overview must expose exactly one role=status status banner when migration is hidden');
    assert.equal(h.markSeenCalls.length, 0);
  }
  {
    const h = makeOverview(baseStatus({ env: { tar: false, cfst_installed: false } }));
    const rootNode = await h.render();
    assert.ok(hasClass(step(rootNode, 1), 'cfi-guide-step--blocked'));
    assert.match(text(step(rootNode, 1)), /The tar package is missing/);
  }
  {
    const h = makeOverview(baseStatus({ env: { tar: true, cfst_installed: true } }));
    const rootNode = await h.render();
    assert.ok(hasClass(step(rootNode, 1), 'cfi-guide-step--done'));
    assert.ok(hasClass(step(rootNode, 2), 'cfi-guide-step--action'));
    assert.match(text(step(rootNode, 3)), /Waiting for a verification domain/);
    const next = guide(rootNode).findAll(node => hasClass(node, 'cfi-guide-next'))[0];
    assert.match(text(next), /Set a verification domain/);
    assert.ok(next.findAll(node => node.tag === 'a' && String(node.attrs.href || '').endsWith('/admin/services/cf_ip/settings')).length === 1);
  }
  {
    const h = makeOverview(baseStatus({ configValid: false }), { domains: [ 'www.cloudflare.com' ] });
    const rootNode = await h.render();
    assert.ok(hasClass(step(rootNode, 2), 'cfi-guide-step--blocked'));
    assert.match(text(rootNode), /The CFI configuration did not pass validation/);
  }
  {
    const h = makeOverview(baseStatus({ env: { tar: true, cfst_installed: true } }), { domains: [ 'www.cloudflare.com' ] });
    const rootNode = await h.render();
    assert.ok(hasClass(step(rootNode, 1), 'cfi-guide-step--done'));
    assert.ok(hasClass(step(rootNode, 2), 'cfi-guide-step--done'));
    assert.ok(hasClass(step(rootNode, 3), 'cfi-guide-step--action'));
    assert.match(text(guide(rootNode).findAll(node => hasClass(node, 'cfi-guide-next'))[0]), /Run the first speed test/);
    assert.equal(guide(rootNode).findAll(node => node.attrs && node.attrs['data-cfi-guide-run']).length, 1);
  }
  {
    const h = makeOverview(baseStatus({ last_result: 'error', env: { tar: true, cfst_installed: true } }), { domains: [ 'www.cloudflare.com' ] });
    const rootNode = await h.render();
    assert.ok(hasClass(step(rootNode, 3), 'cfi-guide-step--blocked'));
    const next = guide(rootNode).findAll(node => hasClass(node, 'cfi-guide-next'))[0];
    assert.match(text(next), /Open Logs & Records/);
    assert.ok(next.findAll(node => node.tag === 'a' && String(node.attrs.href || '').endsWith('/admin/services/cf_ip/logs')).length === 1);
  }
  {
    const h = makeOverview(baseStatus({ last_result: 'success', best_ips: [], env: { tar: true, cfst_installed: true } }), { domains: [ 'www.cloudflare.com' ] });
    const rootNode = await h.render();
    assert.ok(hasClass(step(rootNode, 3), 'cfi-guide-step--blocked'));
    assert.match(text(step(rootNode, 3)), /No optimized IPs were produced/);
  }
  {
    const h = makeOverview(baseStatus({ last_result: 'success', best_ips: [ '104.16.0.1' ], env: { tar: true, cfst_installed: true } }), { domains: [ 'www.cloudflare.com' ] });
    const rootNode = await h.render();
    assert.equal(guide(rootNode), null, 'a completed guide must auto-collapse');
    assert.deepEqual(h.markSeenCalls, [ { id: 'basic', seen: [] } ]);
    const collapsedBanner = rootNode.children.find(node => hasClass(node, 'alert-message'));
    assert.ok(collapsedBanner.findAll(node => node.tag === 'h3').length === 1 && collapsedBanner.findAll(node => node.tag === 'p').length === 1,
      'once the guide is collapsed the status block must return to the full heading and description block');
    assert.equal(collapsedBanner.findAll(node => node.tag === 'strong').length, 0);
  }
  {
    /* Migration notice sits directly under the status block and above the guide;
     * while the guide is visible the status block stays compact. */
    const h = makeOverview(baseStatus({ migration: { visible: true, reason: 'validation_domains_required', backup: '/etc/cf_ip/backups/pre-upgrade-x' } }));
    const rootNode = await h.render();
    assert.ok(guide(rootNode), 'the guide must remain visible');
    const bannerIndex = rootNode.children.findIndex(node => hasClass(node, 'alert-message') && node.findAll(child => child.tag === 'strong').length === 1);
    const migrationIndex = rootNode.children.findIndex(node => hasClass(node, 'alert-message') && text(node).includes('Upgrade migration needs confirmation'));
    const guideIndex = rootNode.children.findIndex(node => node.attrs && node.attrs['data-cfi-guide'] === 'overview');
    assert.ok(bannerIndex >= 0 && migrationIndex === bannerIndex + 1, 'the migration block must directly follow the status block');
    assert.ok(guideIndex === migrationIndex + 1, 'the guide must stay below the status and migration blocks');
  }
  {
    /* Without the guide (already dismissed) the migration block still follows
     * the full-size status block. */
    const h = makeOverview(baseStatus({ migration: { visible: true, reason: 'legacy_proxy_mode_retired', backup: '/etc/cf_ip/backups/pre-upgrade-y' } }), { seen: [ 'basic' ] });
    const rootNode = await h.render();
    assert.equal(guide(rootNode), null);
    const bannerIndex = rootNode.children.findIndex(node => hasClass(node, 'alert-message') && node.findAll(child => child.tag === 'h3').length === 1 && node.findAll(child => child.tag === 'p').length > 0);
    const migrationIndex = rootNode.children.findIndex(node => hasClass(node, 'alert-message') && text(node).includes('Upgrade migration needs confirmation'));
    assert.ok(bannerIndex >= 0 && migrationIndex === bannerIndex + 1, 'the migration block must directly follow the status block when the guide is hidden');
  }
  {
    const h = makeOverview(baseStatus({ last_result: 'success', best_ips: [ '104.16.0.1' ], env: { tar: true, cfst_installed: true } }), { domains: [ 'www.cloudflare.com' ], seen: [ 'basic' ] });
    const rootNode = await h.render();
    assert.equal(guide(rootNode), null);
    assert.equal(h.markSeenCalls.length, 0);
  }
  {
    const h = makeOverview(baseStatus({ last_result: 'success', best_ips: [ '104.16.0.1' ], env: { tar: true, cfst_installed: true } }), { domains: [ 'www.cloudflare.com' ], seen: [ 'basic' ], replay: true });
    const rootNode = await h.render();
    assert.ok(guide(rootNode), 'replay must keep showing the completed guide');
    assert.equal(h.markSeenCalls.length, 0, 'replay must not auto-mark seen');
    assert.match(text(guide(rootNode).findAll(node => hasClass(node, 'cfi-guide-next'))[0]), /You are ready to use CFI/);
    assert.ok(guide(rootNode).findAll(node => node.attrs && node.attrs['data-cfi-guide-dismiss']).length === 1);
  }
  {
    const h = makeOverview(baseStatus({ configValid: false }), { domains: [ 'www.cloudflare.com' ], replay: true, seen: [ 'basic' ] });
    const rootNode = await h.render();
    assert.ok(guide(rootNode), 'replay must show the guide even when the config is invalid');
    assert.match(text(rootNode), /The CFI configuration did not pass validation/);
  }

  console.log('PASS CFI onboarding module and overview guide states');
})().catch(error => { console.error(error); process.exit(1); });
