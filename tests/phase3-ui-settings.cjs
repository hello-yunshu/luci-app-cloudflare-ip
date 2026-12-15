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

async function harness({ status, changes = {}, control = {}, rpcHandlers = {} }) {
  const statusCalls = [];
  const rpcCalls = [];
  const modals = [];
  let statusGate = null;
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
      return statusGate ? new Promise((resolve, reject) => { statusGate.resolve = resolve; statusGate.reject = reject; }) : Promise.resolve(status);
    },
    createHandleSave() {}, createHandleSaveApply() {}
  };
  const form = {
    Map: class {
      section() { return { option() { return { value() {}, depends() {} }; } }; }
      render() { return Promise.resolve(rendered); }
    },
    TypedSection: 'service', Flag: 'flag', ListValue: 'list', Value: 'value', DynamicList: 'dynamic', DummyValue: 'dummy'
  };
  const rpcMethods = [];
  const rpc = {
    declare: options => {
      rpcMethods.push(options.method);
      return (...args) => {
        rpcCalls.push({ method: options.method, args });
        if (rpcHandlers[options.method])
          return Promise.resolve(rpcHandlers[options.method](args, { uci, changesValue }));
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
  utils.noticeError = () => {};
  const view = new Function('view', 'form', 'uci', 'rpc', 'ui', 'utils', 'document', 'window', 'E', '_', source)(
    { extend: value => value }, form, uci, rpc, ui, utils, document, {}, (tag, attrs, children) => new Node(tag, attrs, children), value => value);
  const data = [null, { status }, changes];
  const instance = await view.render(data);
  const pathNode = field.child;
  function recheckButton() { return find(pathNode, node => node.tag === 'button' && /Check again/.test(text(node))); }
  function button(re, root = pathNode) { return find(root, node => node.tag === 'button' && re.test(text(node)) && !node.disabled); }
  async function click(node) { assert.ok(node, 'button exists and is enabled'); await node.listeners.click({ currentTarget: node }); await new Promise(resolve => setImmediate(resolve)); }
  function destroy() {
    if (view && view.__cfiPathStatus && view.__cfiPathStatus.destroy)
      view.__cfiPathStatus.destroy();
    activeHarnesses.delete(destroy);
  }
  activeHarnesses.add(destroy);
  return {
    pathNode, bypass, ipType, rendered, statusCalls, uciCalls, rpcCalls, rpcMethods, modals, button, click,
    destroy,
    findNode: re => find(pathNode, n => re.test(text(n))),
    setChanges: value => { changesValue = value; },
    deferStatus: () => { statusGate = {}; return statusGate; },
    resolveStatus: value => { const gate = statusGate; statusGate = null; gate.resolve(value); },
    recheck: async () => { const button = recheckButton(); assert.ok(button, 'recheck button exists'); await button.listeners.click({ currentTarget: button }); },
    text: () => text(pathNode)
  };
}

(async () => {
  const currentUnproven = {
    measurementPathCurrent: { mode: 'unsupported', proven: false, reason: 'socket_mark_not_enforceable', bypassEnabled: true, ipType: 'ipv4' },
    measurementPath: { mode: 'identity', proven: true, reason: 'identity_exempt', bypassEnabled: true, ipType: 'ipv4' },
    measurementPathLastRun: { mode: 'identity', proven: true, checkedAt: 100 }
  };
  let h = await harness({ status: currentUnproven });
  assert.match(h.text(), /No trustworthy direct path yet/, 'current object must win over legacy proven path');
  assert.doesNotMatch(h.text(), /Direct measurement conditions passed/);
  assert.match(h.text(), /Last measurement run/, 'historical evidence remains separately labelled');

  h = await harness({ status: { measurementPathCurrent: null, measurementPath: { mode: 'identity', proven: true }, measurementPathLastRun: { proven: true } } });
  assert.doesNotMatch(h.text(), /Direct measurement conditions passed/, 'null new field must not fall back to legacy success');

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
  assert.match(h.text(), /Direct-path compatibility component needed/);
  assert.ok(h.button(/Install compatible component/), 'eligible missing component offers install');
  assert.equal(h.rpcCalls.some(call => call.method === 'mark-info'), false, 'page load must not query package source');

  h = await harness({ status: { measurementPathCurrent: { ...markPath, reason: 'candidate_scope_pending' },
    markCapability: { ...eligibleCapability, applicability: 'pending_scope', installEligible: false, packageAvailability: 'unknown' } } });
  assert.doesNotMatch(h.text(), /Install compatible component|Get installation information/);
  assert.match(h.text(), /Waiting for candidate scope confirmation/);

  h = await harness({ changes: { cf_ip: [['set', 'main', 'cron_interval', '1h']] },
    status: { measurementPathCurrent: markPath, markCapability: eligibleCapability } });
  const blockedInstall = h.button(/Install compatible component/);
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
  await h.click(h.button(/Install compatible component/));
  assert.equal(h.modals.length, 1, 'trusted info opens native confirmation modal');
  assert.match(text(h.modals[0]), /cloudflare-ip-mark-exec/);
  assert.match(text(h.modals[0]), /3\.1\.0-r1/);
  assert.match(text(h.modals[0]), /x86_64/);
  const confirm = find(h.modals[0], n => n.tag === 'button' && /Confirm installation/.test(text(n)));
  await h.click(confirm);
  assert.deepEqual(installArgs, [true, 'a'.repeat(48)], 'LuCI declare params map to confirmed/token in fixed order');
  assert.equal(h.uciCalls.some(call => call === 'set' || call === 'save'), false, 'install never submits UCI drafts');
  await new Promise(resolve => setTimeout(resolve, 30));
  assert.ok(h.rpcCalls.some(call => call.method === 'mark-task-status'), 'accepted task starts real status polling');
  h.destroy();

  h = await harness({ status: { measurementPathCurrent: markPath,
    markCapability: { ...eligibleCapability, packageAvailability: 'unavailable', installEligible: false } } });
  assert.doesNotMatch(h.text(), /Install compatible component/);

  console.log('PASS phase3 settings current/history, scope honesty, stale responses and Mark install gating');
  destroyAllHarnesses();
})().catch(error => { console.error(error); destroyAllHarnesses(); process.exit(1); });
