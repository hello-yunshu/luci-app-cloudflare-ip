#!/usr/bin/env node
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
if (!String.prototype.format) Object.defineProperty(String.prototype, 'format', { value: function () {
  let i = 0; const args = arguments; return this.replace(/%s/g, () => String(args[i++]));
}, configurable: true });
const source = fs.readFileSync(path.join(__dirname, '../package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/settings.js'), 'utf8');
const activeHarnesses = new Set();
function destroyAllHarnesses() { for (const destroy of Array.from(activeHarnesses)) destroy(); activeHarnesses.clear(); }

class Node {
  constructor(tag, attrs, children) {
    this.tag = tag; this.attrs = attrs || {}; this.children = []; this.textContent = '';
    this.disabled = false; this.checked = false; this.value = '';
    this.listeners = {};
    for (const child of Array.isArray(children) ? children : children == null ? [] : [children])
      this.appendChild(child);
  }
  appendChild(child) {
    if (typeof child === 'string' || typeof child === 'number') this.textContent += String(child);
    else this.children.push(child);
    return child;
  }
  replaceChildren(...children) { this.children = []; this.textContent = ''; children.forEach(c => this.appendChild(c)); }
  addEventListener(type, fn) { this.listeners[type] = fn; }
  setAttribute(name, value) { this.attrs[name] = String(value); }
  removeAttribute(name) { delete this.attrs[name]; }
  querySelector() { return null; }
  querySelectorAll() { return []; }
}
function text(node) {
  if (node == null) return '';
  if (typeof node === 'string' || typeof node === 'number') return String(node);
  return (node.textContent || '') + ' ' + (node.children || []).map(text).join(' ');
}
function find(node, predicate) {
  if (!node || typeof node !== 'object') return null;
  if (predicate(node)) return node;
  for (const child of node.children || []) {
    const found = find(child, predicate);
    if (found) return found;
  }
  return null;
}

async function harness({ status, changes = {}, control = {}, rpcHandlers = {}, guide = null, validationConfigured = false, loadFirst = false }) {
  const statusCalls = [];
  const rpcCalls = [];
  const modals = [];
  let statusGate = null;
  let pathGate = null;
  let changesValue = changes;
  const uciCalls = [];
  const bypass = { type: 'checkbox', checked: control.bypass !== undefined ? control.bypass : true, disabled: false };
  const ipType = { type: 'select', value: control.ipType || 'ipv4', disabled: false };
  const field = { appendChild: child => { field.child = child; return child; } };
  const bypassRow = { querySelector: selector => selector.includes('cbi-value-field') ? field : bypass };
  const ipRow = { querySelector: () => ipType };
  const rendered = new Node('div');
  rendered.querySelector = selector => selector.includes('bypass_proxy') ? bypassRow : selector.includes('ip_type') ? ipRow : null;
  const document = {
    querySelector: selector => selector.includes('bypass_proxy') ? bypassRow : selector.includes('ip_type') ? ipRow : null,
    querySelectorAll: () => []
  };
  const uci = {
    load: async () => {},
    get: (config, section, option) => option === 'bypass_proxy' ? '1' : option === 'ip_type' ? 'ipv4' : null,
    changes: () => { uciCalls.push('changes'); return Promise.resolve(typeof changesValue === 'function' ? changesValue() : changesValue); },
    set: () => { uciCalls.push('set'); throw new Error('recheck must not save drafts'); },
    save: () => { uciCalls.push('save'); throw new Error('recheck must not save drafts'); }
  };
  const utils = {
    loadSharedCSS() {}, renderWithFooter: node => node, FOOTER_OPTIONS: {},
    technicalDetails: error => new Node('details', {}, String(error && error.message || error)),
    callStatus: () => {
      statusCalls.push('status');
      return statusGate ? statusGate.promise : Promise.resolve(status);
    },
    createHandleSave() {}, createHandleSaveApply() {}
  };
  const guideButtons = [];
  const form = {
    Map: class {
      section() { return { option(type, ...args) {
        const option = { value() {}, depends() {} };
        if (type === 'button') { option.args = args; guideButtons.push(option); }
        return option;
      } }; }
      render() { return Promise.resolve(rendered); }
    },
    TypedSection: 'service', Flag: 'flag', ListValue: 'list', Value: 'value', DynamicList: 'dynamic', DummyValue: 'dummy', Button: 'button'
  };
  const guideResetCalls = [];
  const onboarding = {
    BASIC_GUIDE_ID: 'basic',
    SETTINGS_GUIDE_ID: 'page:settings',
    HOSTS_GUIDE_ID: 'page:hosts',
    readState: () => Promise.resolve(guide || { seen: [], replay: false }),
    isSeen: (seen, id) => Array.isArray(seen) && seen.indexOf(id) >= 0,
    hasDismissedGuide: seen => Array.isArray(seen) && seen.some(id => id === 'basic' || id === 'page:settings' || id === 'page:hosts'),
    canPersistGuide: () => true,
    validationSetup: () => ({ domains: validationConfigured ? 1 : 0, targets: false, configured: validationConfigured }),
    resetSeen: (id, seen) => { guideResetCalls.push({ id, seen }); return Promise.resolve(true); },
    createDismissButton: () => new Node('button', { 'data-cfi-guide-dismiss': '1' }, 'Hide guide')
  };
  const windowObj = { location: { href: '' } };
  const rpcMethods = [];
  /* The operator's explicit check is authoritative and normally succeeds; the
   * status read that follows it stays cheap. */
  const defaultHandlers = {
    'mark-path-check': () => pathGate ? pathGate.promise : { success: true, action: 'path-check' }
  };
  const handlers = Object.assign({}, defaultHandlers, rpcHandlers);
  const rpc = {
    declare: options => {
      if (options.method === 'mark-path-check')
        assert.equal(options.nobatch, true);
      rpcMethods.push(options.method);
      return (...args) => {
        rpcCalls.push({ method: options.method, args });
        if (handlers[options.method])
          return Promise.resolve(handlers[options.method](args, { uci, changesValue }));
        const error = new Error('unexpected RPC ' + options.method + ' ' + JSON.stringify(args));
        error.code = 'RPC_FIXTURE_NOT_CONFIGURED';
        return Promise.reject(error);
      };
    }
  };
  const ui = {
    showModal: (title, children) => { const modal = { title, children, hidden: false }; modals.push(modal); return modal; },
    hideModal: () => { if (modals.length) modals[modals.length - 1].hidden = true; },
    addNotification: () => {}
  };
  const notices = [];
  utils.noticeError = title => notices.push(title);
  const validationPanel = {
    validateDomains: () => true,
    parseTargets: () => ({ error: null, targets: [] }),
    validateResolver: () => true,
    attach: () => {}
  };
  const view = new Function('view', 'form', 'uci', 'rpc', 'ui', 'utils', 'validationPanel', 'onboarding', 'document', 'window', 'E', '_', 'L', source)(
    { extend: value => value }, form, uci, rpc, ui, utils, validationPanel, onboarding, document, windowObj, (tag, attrs, children) => new Node(tag, attrs, children), value => value, { url: path => '/cgi-bin/luci/' + path });
  let data = [null, { status }, changes];
  if (loadFirst) data = await view.load();
  const instance = await view.render(data);
  const pathNode = field.child;
  function recheckButton() { return find(pathNode, node => node.tag === 'button' && /Start test|Check again/.test(text(node))); }
  function button(re, root = pathNode) { return find(root, node => node.tag === 'button' && re.test(text(node)) && !node.disabled); }
  async function click(node) { assert.ok(node, 'button exists and is enabled'); await node.listeners.click({ currentTarget: node }); await new Promise(resolve => setImmediate(resolve)); }
  function destroy() {
    if (view && view.__cfiPathStatus && view.__cfiPathStatus.destroy)
      view.__cfiPathStatus.destroy();
    activeHarnesses.delete(destroy);
  }
  activeHarnesses.add(destroy);
  return {
    notices, pathNode, bypass, ipType, rendered, statusCalls, uciCalls, rpcCalls, rpcMethods, modals, button, click,
    settingsRoot: instance, guideButtons, guideResetCalls, windowObj, view,
    destroy,
    findNode: re => find(pathNode, n => re.test(text(n))),
    setChanges: value => { changesValue = value; },
    /* Hold both the authoritative check and the following cheap status read so
     * a staged change can land while they are in flight. */
    deferStatus: () => {
      statusGate = {};
      statusGate.promise = new Promise((resolve, reject) => { statusGate.resolve = resolve; statusGate.reject = reject; });
      pathGate = {};
      pathGate.promise = new Promise((resolve, reject) => { pathGate.resolve = resolve; pathGate.reject = reject; });
      return statusGate;
    },
    resolveStatus: value => {
      const gate = statusGate;
      if (pathGate)
        pathGate.resolve({ success: true, action: 'path-check' });
      gate.resolve(value);
    },
    recheck: async () => { const button = recheckButton(); assert.ok(button, 'recheck button exists'); await button.listeners.click({ currentTarget: button }); },
    text: () => text(pathNode)
  };
}

(async () => {
  {
    const firstOpen = await harness({ status: {} });
    assert.match(firstOpen.text(), /Not tested yet/, 'first open must say the measurement path has not been tested');
    assert.match(firstOpen.text(), /Testing is required/, 'first open must say a test is required');
    assert.ok(firstOpen.button(/Start test/), 'first open offers a test action instead of Check again');
    assert.doesNotMatch(firstOpen.text(), /Check again/, 'first open must not claim a previous check');
    firstOpen.destroy();
  }
  for (const leave of [true, false]) {
    let rejectCheck;
    const response = new Promise((resolve, reject) => { rejectCheck = reject; });
    const page = await harness({ status: {}, rpcHandlers: { 'mark-path-check': () => response } });
    const pendingCheck = page.recheck();
    await new Promise(resolve => setImmediate(resolve));
    if (leave) page.destroy();
    rejectCheck(new Error('request interrupted'));
    await pendingCheck;
    assert.deepEqual(page.notices, leave ? [] : ['Candidate range check failed']);
    assert.equal(page.statusCalls.length, leave ? 0 : 1);
    page.destroy();
  }
  {
    const page = await harness({ status: {}, rpcHandlers: { 'mark-path-check': () => ({ success: false, error: 'another v2 instance is running' }) } });
    await page.recheck();
    await new Promise(resolve => setImmediate(resolve));
    assert.match(page.text(), /Another CFI task is running/, 'writer-lock contention must not be reported as a status read failure');
    assert.match(page.text(), /Wait for the current task to finish, then check again/);
    assert.deepEqual(page.notices, ['Another CFI task is running']);
    page.destroy();
  }
  {
    let finish;
    const response = new Promise(resolve => { finish = resolve; });
    const page = await harness({ status: {}, rpcHandlers: { 'mark-path-check': () => response } });
    const check = page.recheck();
    await new Promise(resolve => setImmediate(resolve));
    page.pathNode.isConnected = false;
    finish({ success: true });
    await check;
    assert.deepEqual(page.notices, []);
    assert.equal(page.statusCalls.length, 0, 'detached widget must not request another status');
    page.destroy();
  }
  const identified = await harness({ status: { measurementPathCurrent: {
    mode: 'identity', reason: 'openclash_exempt_identity', proven: true,
    identity: { gid: 65534, role: 'unprivileged-nogroup' }, bypassEnabled: true, ipType: 'ipv4'
  } } });
  assert.match(identified.text(), /Proxy environment\s*OpenClash/);
  identified.destroy();
  const currentUnproven = {
    measurementPathCurrent: { mode: 'unsupported', proven: false, reason: 'socket_mark_not_enforceable', bypassEnabled: true, ipType: 'ipv4' },
    measurementPath: { mode: 'identity', proven: true, reason: 'identity_exempt', bypassEnabled: true, ipType: 'ipv4' },
    measurementPathLastRun: { mode: 'identity', proven: true, checkedAt: 100 }
  };
  let h = await harness({ status: currentUnproven });
  assert.match(h.text(), /No trustworthy direct path yet/, 'current object must win over legacy proven path');
  assert.doesNotMatch(h.text(), /Direct conditions passed at the last check/);
  assert.match(h.text(), /Last measurement run/, 'historical evidence remains separately labelled');

  h = await harness({ status: { measurementPathCurrent: null, measurementPath: { mode: 'identity', proven: true }, measurementPathLastRun: { proven: true } } });
  assert.doesNotMatch(h.text(), /Direct conditions passed at the last check/, 'null new field must not fall back to legacy success');

  for (const changes of [
    { cf_ip: [['set', '@service[0]', 'bypass_proxy', '0']] },
    { cf_ip: [['remove', 'main', 'ip_type']] },
    { cf_ip: { '@service[0]': { bypass_proxy: '0' } } },
    { cf_ip: [{ operation: 'set', section: '@service[0]', option: 'ip_type', value: 'both' }] }
  ]) {
    h = await harness({ status: { measurementPathCurrent: { mode: 'native', proven: true, bypassEnabled: true, ipType: 'ipv4' } }, changes });
    assert.match(h.text(), /Settings not applied/, 'structured staged change must be pending: ' + JSON.stringify(changes));
  }
  h = await harness({ status: { measurementPathCurrent: { mode: 'native', proven: true, bypassEnabled: true, ipType: 'ipv4' } },
    changes: { cf_ip: [['set', '@service[0]', 'cron_interval', '1h']] } });
  assert.doesNotMatch(h.text(), /Settings not applied/, 'unrelated staged option must not invalidate path');

  h = await harness({ status: {
    measurementPathCurrent: { mode: 'native', proven: true, bypassEnabled: true, ipType: 'ipv4' },
    measurementScope: ['192.0.2.1', '192.0.2.2'], measurement_input_count: 300, candidate_budget: 512
  } });
  assert.match(h.text(), /first 2 of 300/i, 'truncated historical scope must be explicit');
  assert.match(h.text(), /future measurement candidates|next run/i, 'future candidate range stays unconfirmed');

  h = await harness({ status: { measurementPathCurrent: { mode: 'native', proven: true, bypassEnabled: true, ipType: 'ipv4' } } });
  const pending = h.deferStatus();
  const rechecking = h.recheck();
  await Promise.resolve();
  h.setChanges({ cf_ip: [['set', '@service[0]', 'bypass_proxy', '0']] });
  h.resolveStatus({ measurementPathCurrent: { mode: 'unsupported', proven: false, reason: 'socket_mark_not_enforceable', bypassEnabled: true, ipType: 'ipv4' } });
  await rechecking;
  await pending;
  assert.match(h.text(), /Settings not applied/, 'fresh staged state must be merged after recheck');
  assert.doesNotMatch(h.text(), /No trustworthy direct path yet/, 'stale response must not replace the pre-change native basis');
  assert.match(h.text(), /bypass_proxy=1/, 'pre-change applied UCI basis remains visible under the pending warning');
  assert.doesNotMatch(h.text(), /Only a packet-mark exemption was found/, 'stale unsupported reason must not replace the current basis');
  assert.equal(h.uciCalls.some(call => call === 'set' || call === 'save'), false, 'recheck never saves the draft');
  assert.equal(h.statusCalls.length, 1, 'render fixture supplies initial data; recheck makes exactly one read-only status call');

  const eligibleCapability = {
    applicability: 'candidate_verified', component: 'absent', packageAvailability: 'available',
    installEligible: true, platformSupported: true, packageFormat: 'ipk', architecture: 'x86_64',
    compatibleVersion: '3.1.0-r1', package: { name: 'cloudflare-ip-mark-exec', version: '3.1.0-r1', sizeBytes: 3145728, source: 'yun-signed-feed' },
    checkedScope: { checkedCount: 2, totalCount: 2, scopeComplete: true }
  };
  const markPath = { mode: 'unsupported', proven: false, reason: 'socket_mark_not_enforceable', ipType: 'ipv4', bypassEnabled: true };
  h = await harness({ status: { measurementPathCurrent: markPath, markCapability: eligibleCapability } });
  assert.match(h.text(), /Mark component missing/);
  assert.ok(h.button(/Repair Mark component/), 'eligible missing component offers install');
  assert.equal(h.rpcCalls.some(call => call.method === 'mark-info'), false, 'page load must not query package source');

  /* A first installation has no checked range: the non-measuring check must be
   * reachable from the rendered page, not only implemented in the backend. */
  const pendingScopeCapability = { ...eligibleCapability, applicability: 'pending_scope', installEligible: false, packageAvailability: 'unknown' };
  h = await harness({ status: { measurementPathCurrent: { ...markPath, reason: 'candidate_scope_pending' },
    markCapability: pendingScopeCapability } });
  assert.doesNotMatch(h.text(), /Repair Mark component|Get installation information/);
  assert.match(h.text(), /Waiting for candidate scope confirmation/);
  assert.ok(h.button(/Check candidate range/), 'pending scope must expose the candidate range check button');
  assert.doesNotMatch(h.text(), /Direct-path compatibility component needed/, 'pending scope is not "component needed"');
  await h.click(h.button(/Check candidate range/));
  assert.ok(h.rpcCalls.some(call => call.method === 'mark-path-check'), 'the check uses the authoritative path-check RPC');
  assert.equal(h.rpcCalls.some(call => call.method === 'mark-info'), false, 'the check never queries the package source');
  h.destroy();

  /* No component is needed: no scope or install action may appear. */
  h = await harness({ status: { measurementPathCurrent: { mode: 'native', proven: true, ipType: 'ipv4', bypassEnabled: true },
    markCapability: { ...eligibleCapability, applicability: 'not_needed', installEligible: false, packageAvailability: 'unknown' } } });
  assert.equal(h.button(/Check candidate range|Repair Mark component|Get installation information/), null,
    'a native path must not ask for a scope check or a component');
  h.destroy();

  /* Unknown/unsupported rules: diagnose, never offer an install. */
  h = await harness({ status: { measurementPathCurrent: { ...markPath, reason: 'local_output_interception_unresolved' },
    markCapability: { ...eligibleCapability, applicability: 'unsupported', installEligible: false, packageAvailability: 'unavailable' } } });
  assert.doesNotMatch(h.text(), /Repair Mark component|Check candidate range/);
  assert.match(h.text(), /No trustworthy direct path yet/);
  h.destroy();

  /* An expired checked range asks for a fresh check, not for an install. */
  h = await harness({ status: { measurementPathCurrent: markPath,
    markCapability: { ...eligibleCapability, installEligible: false,
      checkedScope: { checkedCount: 2, totalCount: 2, scopeComplete: true, stale: true, checkedAt: 1700000000, scopeId: 'scope-old' } } } });
  assert.match(h.text(), /Last candidate range check is out of date/);
  assert.ok(h.button(/Check candidate range again/), 'expired range offers a fresh check');
  assert.equal(h.button(/Repair Mark component/), null, 'expired range cannot authorise installation');
  h.destroy();

  h = await harness({ changes: { cf_ip: [['set', 'main', 'cron_interval', '1h']] },
    status: { measurementPathCurrent: markPath, markCapability: eligibleCapability } });
  const blockedInstall = h.button(/Repair Mark component/);
  assert.equal(blockedInstall, null, 'any unapplied UCI change disables installation');
  assert.match(h.text(), /Settings not applied/);

  let installArgs = null;
  h = await harness({
    status: { measurementPathCurrent: markPath, markCapability: eligibleCapability },
    rpcHandlers: {
      'mark-info': () => ({ success: true, ...eligibleCapability, confirmationToken: 'a'.repeat(48) }),
      'mark-install': args => { installArgs = args; return { success: true, accepted: true, taskId: 'task-1', phase: 'queued' }; },
      'mark-task-status': () => ({ success: true, task: { taskId: 'task-1', phase: 'downloading', state: 'running' }, markCapability: null })
    }
  });
  await h.click(h.button(/Repair Mark component/));
  assert.equal(h.modals.length, 1, 'trusted info opens native confirmation modal');
  assert.match(text(h.modals[0]), /cloudflare-ip-mark-exec/);
  assert.match(text(h.modals[0]), /3\.1\.0-r1/);
  assert.match(text(h.modals[0]), /x86_64/);
  const confirm = find(h.modals[0], n => n.tag === 'button' && /Confirm repair/.test(text(n)));
  await h.click(confirm);
  assert.deepEqual(installArgs, [true, 'a'.repeat(48)], 'LuCI declare params map to confirmed/token in fixed order');
  assert.equal(h.uciCalls.some(call => call === 'set' || call === 'save'), false, 'install never submits UCI drafts');
  await new Promise(resolve => setTimeout(resolve, 30));
  assert.ok(h.rpcCalls.some(call => call.method === 'mark-task-status'), 'accepted task starts real status polling');
  h.destroy();

  h = await harness({ status: { measurementPathCurrent: markPath,
    markCapability: { ...eligibleCapability, packageAvailability: 'unavailable', installEligible: false } } });
  assert.doesNotMatch(h.text(), /Install compatible component/);

  /* The install card must not outlive the installation it described: after the
   * worker completes and the recheck proves the path, the package lookup that
   * opened the card is stale and the card has to disappear. */
  const installedCapability = {
    ...eligibleCapability, component: 'installed', installEligible: false,
    packageAvailability: 'unknown', reasonCode: 'path_proven_after_install'
  };
  h = await harness({
    status: { measurementPathCurrent: markPath, markCapability: eligibleCapability },
    rpcHandlers: {
      'mark-info': () => ({ success: true, ...eligibleCapability, confirmationToken: 'b'.repeat(48) }),
      'mark-install': () => ({ success: true, accepted: true, taskId: 'task-2', phase: 'queued' }),
      'mark-task-status': () => ({
        success: true,
        task: { taskId: 'task-2', phase: 'complete', state: 'done', installed: true, pathProven: true },
        markCapability: installedCapability
      })
    }
  });
  const postInstallGate = h.deferStatus();
  await h.click(h.button(/Repair Mark component/));
  const confirmGood = find(h.modals[0], n => n.tag === 'button' && /Confirm repair/.test(text(n)));
  await h.click(confirmGood);
  await new Promise(resolve => setTimeout(resolve, 50));
  postInstallGate.resolve({
    measurementPathCurrent: { mode: 'mark', proven: true, reason: 'path_proven_after_install', ipType: 'ipv4', bypassEnabled: true, socketMark: { value: 100, mask: 4294967295 } },
    markPath: { state: 'ready', proven: true, reasonCode: 'path_proven_after_install' },
    markCapability: installedCapability
  });
  await new Promise(resolve => setTimeout(resolve, 50));
  assert.doesNotMatch(h.text(), /Direct-path compatibility component needed/,
    'a finished installation must clear the stale component-needed card');
  assert.equal(h.button(/Repair Mark component|Get installation information/), null,
    'an installed component offers no further install affordance');
  h.destroy();

  /* A normally installed default dependency is reported with its version and
   * preflight state, without presenting it as an optional/on-demand component. */
  h = await harness({ status: {
    measurementPathCurrent: { mode: 'mark', proven: true, reason: 'mark_execution_verified', ipType: 'ipv4', bypassEnabled: true },
    markCapability: { ...installedCapability, applicability: 'candidate_verified',
      componentDetail: { state: 'installed', installedVersion: '3.1.0-r1', executorAbi: 1, cfstVersion: 'v2.3.5-cfi-mark' } }
  } });
  assert.match(h.text(), /Mark component installed/);
  assert.match(h.text(), /Version 3\.1\.0-r1/);
  assert.equal(h.button(/Repair Mark component|Get installation information|Install compatible component/), null,
    'installed default dependency has no optional/install button');
  assert.doesNotMatch(h.text(), /optional component|On-demand installation|optional direct-path/i);
  h.destroy();

  /* Beginner guide: visible before seen, wrapped above the native form, and
   * the replay entry appears only after the guide has been dismissed. */
  {
    let h = await harness({ status: {}, guide: { seen: [], replay: false }, validationConfigured: false, loadFirst: true });
    assert.equal(h.settingsRoot.attrs.class, 'cfi-form-map', 'the guide and native form must be wrapped together');
    let guideNode = find(h.settingsRoot, n => n.attrs && n.attrs['data-cfi-guide'] === 'settings');
    assert.ok(guideNode, 'new users must see the Settings guide');
    assert.match(text(guideNode), /Enter one domain such as www\.cloudflare\.com under Validation/);
    assert.ok(find(guideNode, n => n.attrs && n.attrs['data-cfi-guide-dismiss']), 'the Settings guide must offer dismissal');
    assert.equal(h.guideButtons.some(option => option.args[0] === '_beginner_guide'), false, 'no replay entry before the guide is dismissed');
    h.destroy();

    h = await harness({ status: {}, guide: { seen: [], replay: false }, validationConfigured: true, loadFirst: true });
    guideNode = find(h.settingsRoot, n => n.attrs && n.attrs['data-cfi-guide'] === 'settings');
    assert.match(text(guideNode), /You already have a verification domain/);
    h.destroy();

    h = await harness({ status: {}, guide: { seen: [ 'page:settings' ], replay: false }, validationConfigured: true, loadFirst: true });
    assert.equal(find(h.settingsRoot, n => n.attrs && n.attrs['data-cfi-guide'] === 'settings'), null, 'page-local Settings dismissal must hide only Settings');
    assert.ok(h.guideButtons.some(option => option.args[0] === '_beginner_guide'), 'local dismissal still offers Show guide again');
    h.destroy();

    h = await harness({ status: {}, guide: { seen: [ 'page:hosts' ], replay: false }, validationConfigured: true, loadFirst: true });
    assert.ok(find(h.settingsRoot, n => n.attrs && n.attrs['data-cfi-guide'] === 'settings'), 'hosts-only dismissal must not hide Settings');
    assert.ok(h.guideButtons.some(option => option.args[0] === '_beginner_guide'), 'other-page dismissal still offers Show guide again');
    h.destroy();

    h = await harness({ status: {}, guide: { seen: [ 'basic' ], replay: false }, validationConfigured: true, loadFirst: true });
    assert.equal(find(h.settingsRoot, n => n.attrs && n.attrs['data-cfi-guide'] === 'settings'), null, 'dismissed guide must stay hidden');
    const reset = h.guideButtons.find(option => option.args[0] === '_beginner_guide');
    assert.ok(reset, 'the Service block must offer Show guide again after dismissal');
    assert.equal(reset.inputtitle, 'Show guide again');
    const resetButton = { disabled: false, textContent: 'Show guide again' };
    await reset.onclick({ currentTarget: resetButton });
    await new Promise(resolve => setTimeout(resolve, 0));
    assert.deepEqual(h.guideResetCalls, [ { id: 'basic', seen: [ 'basic' ] } ]);
    assert.equal(h.windowObj.location.href, '/cgi-bin/luci/admin/services/cf_ip/overview');
    h.destroy();

    h = await harness({ status: {}, guide: { seen: [ 'basic' ], replay: true }, validationConfigured: true, loadFirst: true });
    assert.ok(find(h.settingsRoot, n => n.attrs && n.attrs['data-cfi-guide'] === 'settings'), 'replay must show the Settings guide');
    assert.ok(h.guideButtons.some(option => option.args[0] === '_beginner_guide'), 'replay keeps the replay entry available');
    h.destroy();
  }

  console.log('PASS phase3 settings current/history, scope honesty, stale responses, Mark install gating and beginner guide');
  destroyAllHarnesses();
})().catch(error => { console.error(error); destroyAllHarnesses(); process.exit(1); });
