#!/usr/bin/env node
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
if (!String.prototype.format) Object.defineProperty(String.prototype, 'format', { value: function () {
  let i = 0; const args = arguments; return this.replace(/%s/g, () => String(args[i++]));
}, configurable: true });
const source = fs.readFileSync(path.join(__dirname, '../package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/settings.js'), 'utf8');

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

async function harness({ status, changes = {}, control = {} }) {
  const statusCalls = [];
  let statusGate = null;
  const uciCalls = [];
  let changesValue = changes;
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
  const view = new Function('view', 'form', 'uci', 'rpc', 'ui', 'utils', 'document', 'window', 'E', '_', source)(
    { extend: value => value }, form, uci, {}, {}, utils, document, {}, (tag, attrs, children) => new Node(tag, attrs, children), value => value);
  const data = [null, { status }, changes];
  await view.render(data);
  const pathNode = field.child;
  function recheckButton() { return find(pathNode, node => node.tag === 'button' && /Check again/.test(text(node))); }
  return {
    pathNode, bypass, ipType, rendered, statusCalls, uciCalls,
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

  console.log('PASS phase3 settings current/history, structured UCI changes, scope honesty and stale response protection');
})().catch(error => { console.error(error); process.exit(1); });
