#!/usr/bin/env node
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');
if (!String.prototype.format) Object.defineProperty(String.prototype, 'format', { value: function () {
  let i = 0; const args = arguments; return this.replace(/%s/g, () => String(args[i++]));
}, configurable: true });

const root = path.resolve(__dirname, '..');
const source = fs.readFileSync(path.join(root, 'package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/hosts.js'), 'utf8');

class Node {
  constructor(tag, attrs, children) {
    this.tag = tag; this.attrs = attrs || {}; this.children = []; this.textContent = '';
    this.disabled = false; this.value = ''; this.id = attrs && attrs.id;
    for (const child of Array.isArray(children) ? children : children == null ? [] : [children]) this.appendChild(child);
  }
  appendChild(child) {
    if (typeof child === 'string' || typeof child === 'number') { this.textContent += String(child); return child; }
    this.children.push(child); if (child && child.tag === 'option' && this.value === '') this.value = child.attrs.value; return child;
  }
  replaceChildren(...children) { this.children = []; children.forEach(c => this.appendChild(c)); this.textContent = ''; }
  replaceWith(node) { this.replacement = node; }
  addEventListener(type, fn) { (this.listeners ||= {})[type] = fn; }
  setAttribute(key, value) { this.attrs[key] = value; }
  focus() {}
  querySelectorAll(selector) {
    const out = [];
    const walk = n => {
      if (!n || typeof n !== 'object') return;
      if (selector === 'input' && n.tag === 'input') out.push(n);
      if (selector === 'input, select, button' && ['input','select','button'].includes(n.tag)) out.push(n);
      for (const c of n.children || []) walk(c);
    };
    walk(this); return out;
  }
  findAll(predicate) { const out = []; const walk = n => { if (predicate(n)) out.push(n); for (const c of n.children || []) walk(c); }; walk(this); return out; }
}
global.E = (tag, attrs, children) => new Node(tag, attrs, children);
global._ = s => s;
global.document = { getElementById: () => null, querySelectorAll: () => [], head: new Node('head') };
global.window = {};

const staged = {
  'cf_ip.hosts.enabled': '1',
  'cf_ip.main.ip_count': '4',
  'cf_ip.hosts.binding': [
    'a.cfi-gate.org=1', 'b.cfi-gate.org=2', 'c.cfi-gate.org=3'
  ]
};
let statusReply = { success: true, state: 'synced', mappedKnown: true, canSync: false,
  bindings: staged['cf_ip.hosts.binding'].map(x => { const [domain,count]=x.split('='); return {domain,count}; }),
  mappings: [ {domain:'a.cfi-gate.org',ip:'104.16.1.1'}, {domain:'b.cfi-gate.org',ip:'104.16.1.2'}, {domain:'c.cfi-gate.org',ip:'104.16.1.3'} ],
  dnsState: 'unverified', updatedAt: 1 };
let configureReply = null;
const calls = [];
const uci = { load: async () => {}, get: (c,s,k) => staged[`${c}.${s}.${k}`] };
const rpc = { declare: def => {
  if (def.method === 'hosts-status') return () => Promise.resolve(statusReply);
  if (def.method === 'hosts-configure') return input => { calls.push({method:'configure',input}); return Promise.resolve(typeof configureReply === 'function' ? configureReply(input) : (configureReply || { ...statusReply, success:true, configurationSaved:true })); };
  if (def.method === 'hosts-sync') return () => Promise.resolve(statusReply);
  return () => Promise.resolve({});
}};
const utils = { loadSharedCSS(){}, renderWithFooter: x => x, FOOTER_OPTIONS: {} };
const view = new Function('view','rpc','uci','ui','utils','E','_','document','window',source)(
  { extend: x => x }, rpc, uci, {}, utils, global.E, global._, global.document, global.window);

function rows(rootNode) {
  return rootNode.findAll(n => n.tag === 'tr' && String(n.attrs.class || '').includes('cbi-section-table-row'));
}
function inputFor(row) { return row.children[0].children[0]; }
function selectFor(row) { return row.children[1].children[0]; }
function mappedFor(row) { return row.children[2]; }
function deleteFor(row) { return row.children[3].findAll(n => n.tag === 'button')[0]; }
function text(node) {
  if (node == null) return '';
  if (typeof node === 'string') return node;
  return (node.textContent || '') + (node.children || []).map(text).join(' ');
}

(async () => {
  const rendered = await view.load().then(data => view.render(data));
  let current = rendered;
  // status replacement does not affect the binding table root in this harness
  let body = current.findAll(n => n.tag === 'tbody')[0];
  assert.equal(rows(current).length, 3);
  // Delete the first row. The remaining b/c rows must not inherit a's identity.
  deleteFor(rows(current)[0]).listeners.click();
  assert.equal(rows(current).length, 2);
  assert.match(text(mappedFor(rows(current)[0])), /104\.16\.1\.2/);
  assert.doesNotMatch(text(mappedFor(rows(current)[0])), /Pending changes/);
  assert.doesNotMatch(text(mappedFor(rows(current)[1])), /Pending changes/);
  // Delete the middle (now c between b and a new row) and verify stable mapping.
  deleteFor(rows(current)[1]).listeners.click();
  assert.match(text(mappedFor(rows(current)[0])), /104\.16\.1\.2/);
  assert.doesNotMatch(text(mappedFor(rows(current)[0])), /Pending changes/);
  await view.__cfiHostsReset();
  assert.equal(rows(current).length, 3, 'reset restores saved rows');

  // Explicitly delete every row: [] is allowed and reaches the backend.
  while (rows(current).length) deleteFor(rows(current)[0]).listeners.click();
  assert.equal(rows(current).length, 0);
  configureReply = input => ({ success: true, state: 'waiting', mappedKnown: true, bindings: input, mappings: [], canSync: false });
  await view.__cfiHostsSaveApply();
  assert.equal(calls.at(-1).input.length, 0, 'explicit empty list must be submitted');

  // Blank remaining rows are not an explicit deletion and are blocked client-side.
  const add = current.findAll(n => n.tag === 'button' && /Add domain/.test(text(n)))[0];
  add.listeners.click();
  await view.__cfiHostsSaveApply();
  assert.equal(calls.filter(c => c.method === 'configure').length, 1, 'blank row must not become [] save');
  assert.match(text(current), /Enter a domain in every remaining row/);

  // Historical huge count is one option, not a giant 1..N expansion.
  staged['cf_ip.hosts.binding'] = ['history.cfi-gate.org=1000000000'];
  const legacyView = new Function('view','rpc','uci','ui','utils','E','_','document','window',source)(
    { extend: x => x }, rpc, uci, {}, utils, global.E, global._, global.document, global.window);
  const legacyRoot = await legacyView.load().then(data => legacyView.render(data));
  const legacySelect = selectFor(rows(legacyRoot)[0]);
  assert.equal(legacySelect.children.length <= 8, true, 'huge historical count must be bounded');
  assert.equal(legacySelect.value, '1000000000');
  assert.match(text(mappedFor(rows(legacyRoot)[0])), /historical request/);

  console.log('PASS real hosts.js stable row identity, explicit empty save, blank-row guard, reset and bounded historical count');
})().catch(err => { console.error(err); process.exit(1); });
