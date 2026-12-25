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
    this.disabled = false; this.value = attrs && Object.prototype.hasOwnProperty.call(attrs, 'value') ? String(attrs.value) : '';
    this.id = attrs && attrs.id;
    for (const child of Array.isArray(children) ? children : children == null ? [] : [children]) this.appendChild(child);
  }
  appendChild(child) {
    if (typeof child === 'string' || typeof child === 'number') { this.textContent += String(child); return child; }
    this.children.push(child);
    if (child && typeof child === 'object') child.parent = this;
    if (child && child.tag === 'option' && this.value === '') this.value = child.attrs.value;
    return child;
  }
  replaceChildren(...children) { this.children = []; this.textContent = ''; children.forEach(c => this.appendChild(c)); }
  replaceWith(node) {
    this.replacement = node;
    if (this.parent) {
      const index = this.parent.children.indexOf(this);
      if (index >= 0) this.parent.children[index] = node;
      node.parent = this.parent;
    }
  }
  addEventListener(type, fn) { (this.listeners ||= {})[type] = fn; }
  hasAttribute(key) { return Object.prototype.hasOwnProperty.call(this.attrs, key); }
  getAttribute(key) { return this.hasAttribute(key) ? this.attrs[key] : null; }
  setAttribute(key, value) { this.attrs[key] = value; }
  removeAttribute(key) { delete this.attrs[key]; }
  focus() { this.focused = true; }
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
const footerActions = [];
global.document = { getElementById: () => null, querySelectorAll: selector =>
  selector === '#view .cbi-page-actions button' ? footerActions : [], head: new Node('head') };
global.window = {};

let enableCalls = [];
let enableReply = null;
let enableImpl = null;
let confirmCalls = [];
let confirmAccept = true;

const utils = {
  loadSharedCSS(){},
  renderWithFooter: x => x,
  FOOTER_OPTIONS: {},
  technicalDetails: error => global.E('details', {}, String(error)),
  callHostsEnable: value => {
    enableCalls.push(value);
    return Promise.resolve(enableImpl ? enableImpl(value) : { success: true });
  },
  confirmAction: (title, message, onConfirm, label) => {
    confirmCalls.push({ title, message, label });
    if (confirmAccept) onConfirm();
  }
};
const INITIAL = ['a.cfi-gate.org=1', 'b.cfi-gate.org=2', 'c.cfi-gate.org=3'];

function normalizeDomain(value) {
  return String(value == null ? '' : value).trim().toLowerCase().replace(/\.$/, '');
}
function normalizedInput(input) {
  const seen = new Set();
  const out = [];
  for (const row of input) {
    const item = { domain: normalizeDomain(row.domain), count: String(row.count) };
    const key = item.domain + '=' + item.count;
    if (!seen.has(key)) { seen.add(key); out.push(item); }
  }
  return out;
}
function committedFromReply(reply) {
  if (!reply || reply.configReadback === false) return null;
  if (Array.isArray(reply.committedBindings)) return reply.committedBindings;
  if (reply.configReadback === true && Array.isArray(reply.bindings)) return reply.bindings;
  if (Array.isArray(reply.configReadback)) return reply.configReadback;
  const readback = reply.configReadback;
  if (readback && typeof readback === 'object' && Array.isArray(readback.bindings) &&
      (readback.ok === true || readback.confirmed === true || readback.success === true))
    return readback.bindings;
  return null;
}
function formatTime(value) {
  return value ? new Date(value * 1000).toLocaleString() : '—';
}

function rows(rootNode) {
  return rootNode.findAll(n => n.tag === 'tr' && String(n.attrs.class || '').includes('cbi-section-table-row'));
}
function inputFor(row) { return row.children[0].children[0]; }
function selectFor(row) { return row.children[1].children[0]; }
function mappedFor(row) { return row.children[2]; }
function deleteFor(row) { return row.children[3].findAll(n => n.tag === 'button')[0]; }
function syncFor(rootNode) { return rootNode.findAll(n => n.tag === 'button' && n.attrs.id === 'cfi-hosts-sync')[0]; }
function controlCard(rootNode) {
  return rootNode.findAll(n => n.tag === 'section' && String(n.attrs.class || '').split(/\s+/).includes('cfi-hosts-control-card'))[0];
}
function text(node) {
  if (node == null) return '';
  if (typeof node === 'string') return node;
  return (node.textContent || '') + (node.children || []).map(text).join(' ');
}
function setName(row, value) {
  const input = inputFor(row);
  input.value = value;
  input.listeners.input();
}
function setCount(row, value) {
  const select = selectFor(row);
  select.value = value;
  select.listeners.change();
}
function domains(rootNode) { return rows(rootNode).map(row => inputFor(row).value); }
function assertClean(rootNode, canSync = true) {
  for (const row of rows(rootNode))
    assert.doesNotMatch(text(mappedFor(row)), /Pending changes/, 'saved row must not remain pending');
  if (canSync) assert.equal(syncFor(rootNode).disabled, false, 'sync must be available after a confirmed save');
}
function assertDirty(rootNode, index = 0) {
  assert.match(text(mappedFor(rows(rootNode)[index])), /Pending changes/);
  assert.equal(syncFor(rootNode).disabled, true, 'dirty rows must block sync');
}

async function setup(options = {}) {
  enableCalls = [];
  enableReply = null;
  enableImpl = null;
  confirmCalls = [];
  confirmAccept = true;
  const bindings = options.bindings || INITIAL.slice();
  const staged = options.uciState || {
    'cf_ip.hosts.enabled': Object.prototype.hasOwnProperty.call(options, 'enabled') ? options.enabled : '1',
    'cf_ip.main.ip_count': String(options.ceiling || 4),
    'cf_ip.hosts.binding': bindings.slice()
  };
  const initialBindings = staged['cf_ip.hosts.binding'] || [];
  const mappings = options.mappings || initialBindings.map((entry, index) => {
    const domain = entry.split('=')[0];
    return { domain, ip: `104.16.1.${index + 1}` };
  });
  let statusReply = {
    success: true, state: 'synced', mappedKnown: true, canSync: false,
    bindings: [], mappings, dnsState: 'unverified', updatedAt: 1,
    ...(options.status || {})
  };
  let configureReply = null;
  let statusError = null;
  let reloadFailures = options.reloadFailures || 0;
  let uciLoads = 0;
  let uciUnloads = 0;
  const calls = [];
  function commitInput(input) {
    const committed = normalizedInput(input);
    staged['cf_ip.hosts.binding'] = committed.map(row => `${row.domain}=${row.count}`);
    delete staged['cf_ip.hosts.domains'];
    delete staged['cf_ip.hosts.ip_count'];
    return committed;
  }
  const uci = {
    load: async () => {
      uciLoads++;
      if (uciLoads > 1 && reloadFailures > 0) {
        reloadFailures--;
        throw new Error('simulated UCI readback failure');
      }
    },
    unload: () => { uciUnloads++; },
    get: (c, s, k) => staged[`${c}.${s}.${k}`]
  };
  const rpc = { declare: def => {
    if (def.method === 'hosts-status') return () => {
      if (statusError) return Promise.reject(statusError);
      return Promise.resolve(typeof statusReply === 'function' ? statusReply() : statusReply);
    };
    if (def.method === 'hosts-configure') return input => {
      calls.push({ method: 'configure', input });
      return Promise.resolve().then(() => {
        if (typeof configureReply === 'function') return configureReply(input);
        return configureReply || { ...statusReply, success: true, configurationSaved: true };
      }).then(reply => {
        if (reply && reply.success === true && options.commit !== false)
          commitInput(committedFromReply(reply) || input);
        return reply;
      });
    };
    if (def.method === 'hosts-sync') return () => {
      calls.push({ method: 'sync' });
      return Promise.resolve(statusReply);
    };
    if (def.method === 'hosts-enable') return input => {
      calls.push({ method: 'enable', input });
      return Promise.resolve().then(() => enableReply ? enableReply(input) : { success: true }).then(reply => {
        if (reply && reply.success === true)
          staged['cf_ip.hosts.enabled'] = String(input);
        return reply;
      });
    };
    return () => Promise.resolve({});
  }};
  enableImpl = input => Promise.resolve()
    .then(() => typeof enableReply === 'function' ? enableReply(input) : (enableReply || { success: true }))
    .then(reply => {
      if (reply && reply.success === true)
        staged['cf_ip.hosts.enabled'] = String(input);
      return reply;
    });
  const onboarding = options.onboarding || {
    BASIC_GUIDE_ID: 'basic',
    HOSTS_GUIDE_ID: 'page:hosts',
    readState: () => Promise.resolve({ seen: [ 'basic' ], replay: false }),
    isSeen: (seen, id) => Array.isArray(seen) && seen.indexOf(id) >= 0,
    canPersistGuide: () => true,
    createDismissButton: () => new Node('button', {}, 'Hide guide')
  };
  const view = new Function('view','rpc','uci','ui','utils','onboarding','E','_','document','window','L',source)(
    { extend: x => x }, rpc, uci, {}, utils, onboarding, global.E, global._, global.document, global.window, { url: p => '/cgi-bin/luci/' + p });
  footerActions.length = 0;
  const footerButtons = [
    new Node('button', { 'class': 'cbi-button cbi-button-save' }, _('Save')),
    new Node('button', { 'class': 'cbi-button cbi-button-reset' }, _('Reset'))
  ];
  footerActions.push(...footerButtons);
  const rootNode = await view.load().then(data => view.render(data));
  return {
    root: rootNode, staged, uciState: staged, calls, footerButtons,
    save: () => view.__cfiHostsSaveApply(),
    nativeSave: ev => view.handleSave(ev),
    saveApply: ev => view.handleSaveApply(ev),
    resetApply: ev => view.handleReset(ev),
    reset: () => view.__cfiHostsReset(),
    sync: () => syncFor(rootNode).listeners.click(),
    commitInput,
    setConfigure: reply => { configureReply = reply; },
    setStatus: reply => { statusReply = reply; },
    setStatusError: error => { statusError = error; },
    toggleInput: () => rootNode.findAll(n => n.tag === 'input' && n.attrs.role === 'switch')[0],
    setEnableReply: reply => { enableReply = reply; },
    setEnableImpl: fn => { enableImpl = fn; },
    setConfirm: value => { confirmAccept = value; },
    enableCalls: () => enableCalls.slice(),
    confirmCalls: () => confirmCalls.slice(),
    failReloadNext: () => { reloadFailures++; },
    uciLoads: () => uciLoads,
    uciUnloads: () => uciUnloads
  };
}

(async () => {
  {
    const h = await setup();
    const heading = h.root.findAll(n => n.tag === 'h2' && n.attrs.name === 'content')[0];
    assert.ok(heading, 'Hosts page renders a content heading for LuCI 26.x, which no longer injects one from the menu');
    assert.equal(text(heading).trim(), 'Hosts');
    assert.equal(controlCard(h.root), h.root.children[1], 'the control card follows the page heading');
  }
  {
    const h = await setup({ mappings: [
      { domain: 'edge.example', ip: '192.0.2.1' },
      { domain: 'second.example', ip: '192.0.2.1' },
      { domain: 'edge.example', ip: '2001:db8::1' }
    ] });
    const entries = h.root.findAll(n => n.tag === 'dt');
    assert.equal(entries.length, 2);
    assert.equal(h.root.findAll(n => n.tag === 'details' && text(n).includes('edge.example')).length, 0);
    assert.match(text(entries[0].parent), /192\.0\.2\.1.*2001:db8::1/);
    assert.match(text(entries[1].parent), /192\.0\.2\.1/);
  }
  // The native Save action must remain available. Hosts configure already
  // saves and applies atomically, so Save and Save & Apply share that path.
  {
    const h = await setup();
    const mappingDetails = h.root.findAll(n => n.tag === 'section' && text(n).includes('Current CFI-managed mappings'));
    assert.equal(mappingDetails.length, 1);
    assert.equal(mappingDetails[0].parent, h.root, 'live mappings are separate from editable bindings');
    assert.match(mappingDetails[0].attrs.class, /\bcbi-section\b/);
    assert.ok(syncFor(mappingDetails[0].findAll(n => n.tag === 'details')[0]), 'only manual sync is folded');
    assert.equal(syncFor(h.root.findAll(n => n.tag === 'section')[0]), undefined);
    assert.equal(typeof h.nativeSave, 'function', 'native Save handler must not be hidden');
    deleteFor(rows(h.root)[0]).listeners.click();
    await h.nativeSave();
    const configureCalls = h.calls.filter(call => call.method === 'configure');
    assert.equal(configureCalls.length, 1);
    assert.equal(configureCalls[0].input.length, 2);
  }

  // Preserve the original row-identity and explicit deletion safeguards.
  {
    const h = await setup();
    deleteFor(rows(h.root)[0]).listeners.click();
    assert.equal(rows(h.root).length, 2);
    assert.equal(inputFor(rows(h.root)[0]).focused, true);
    assert.match(text(mappedFor(rows(h.root)[0])), /104\.16\.1\.2/);
    assert.doesNotMatch(text(mappedFor(rows(h.root)[0])), /Pending changes/);
    assert.doesNotMatch(text(mappedFor(rows(h.root)[1])), /Pending changes/);
    deleteFor(rows(h.root)[1]).listeners.click();
    assert.match(text(mappedFor(rows(h.root)[0])), /104\.16\.1\.2/);
    assert.doesNotMatch(text(mappedFor(rows(h.root)[0])), /Pending changes/);
    await h.reset();
    assert.equal(rows(h.root).length, 3, 'reset restores saved rows');

    while (rows(h.root).length) deleteFor(rows(h.root)[0]).listeners.click();
    assert.equal(rows(h.root).length, 0);
    assert.ok(h.root.findAll(n => n.tag === 'button' && text(n) === 'Add domain')[0].focused);
    h.setConfigure(input => ({ success: true, state: 'waiting', mappedKnown: true, bindings: input, mappings: [], canSync: false }));
    await h.save();
    assert.equal(h.calls.at(-1).input.length, 0, 'explicit empty list must be submitted');
    assert.equal(rows(h.root).length, 0);

    const add = h.root.findAll(n => n.tag === 'button' && /Add domain/.test(text(n)))[0];
    add.listeners.click();
    await h.save();
    assert.equal(h.calls.filter(c => c.method === 'configure').length, 1, 'blank row must not become [] save');
    assert.match(text(h.root), /Enter a domain in every remaining row/);
  }

  // R7: every successful confirmed save establishes a fresh, internally valid
  // saved/draft identity graph, including normalization and row additions.
  {
    const h = await setup({ status: { canSync: true } });
    assert.equal(syncFor(h.root).disabled, false);
    h.setConfigure(input => ({ success: true, state: 'synced', mappedKnown: true, canSync: true, bindings: input, mappings: [] }));
    await h.save();
    assert.equal(rows(h.root).length, 3);
    assertClean(h.root, true);

    // Deliberately return the old/empty historical bindings on the next save.
    // A fresh UCI read back must win over this untrusted array.
    h.setConfigure(() => ({ success: true, state: 'synced', mappedKnown: true, canSync: true, bindings: [], mappings: [] }));
    setCount(rows(h.root)[0], '2');
    assertDirty(h.root);
    await h.save();
    assert.equal(rows(h.root).length, 3, 'non-empty save must not be replaced by result.bindings=[]');
    assert.equal(selectFor(rows(h.root)[0]).value, '2');
    assertClean(h.root, true);
    assert.equal(h.uciLoads(), 3, 'unconfirmed result.bindings should force a fresh UCI readback');

    setName(rows(h.root)[0], ' A.CFI-GATE.ORG. ');
    setCount(rows(h.root)[0], '1');
    setName(rows(h.root)[1], 'a.cfi-gate.org');
    setCount(rows(h.root)[1], '1');
    await h.save();
    assert.deepEqual(domains(h.root), ['a.cfi-gate.org', 'c.cfi-gate.org'], 'normalized duplicates collapse after save');
    assertClean(h.root);

    const add = h.root.findAll(n => n.tag === 'button' && /Add domain/.test(text(n)))[0];
    add.listeners.click();
    assert.equal(rows(h.root).length, 3);
    setName(rows(h.root)[2], 'd.cfi-gate.org');
    setCount(rows(h.root)[2], '2');
    await h.save();
    assert.equal(rows(h.root).length, 3);
    assert.deepEqual(domains(h.root), ['a.cfi-gate.org', 'c.cfi-gate.org', 'd.cfi-gate.org']);
    assertClean(h.root);

    setCount(rows(h.root)[1], '1');
    assertDirty(h.root, 1);
    await h.reset();
    assert.equal(selectFor(rows(h.root)[1]).value, '3');
    assertClean(h.root);
    setName(rows(h.root)[2], 'edited.cfi-gate.org');
    assertDirty(h.root, 2);
  }

  // R7: deleting first/middle/last and saving must not orphan surviving rows.
  {
    const bindings = ['a.cfi-gate.org=1', 'b.cfi-gate.org=1', 'c.cfi-gate.org=1', 'd.cfi-gate.org=1'];
    const h = await setup({ bindings, status: { canSync: true } });
    deleteFor(rows(h.root)[0]).listeners.click();
    await h.save();
    assert.deepEqual(h.calls.at(-1).input.map(x => x.domain), ['b.cfi-gate.org', 'c.cfi-gate.org', 'd.cfi-gate.org']);
    assertClean(h.root);

    deleteFor(rows(h.root)[1]).listeners.click();
    await h.save();
    assert.deepEqual(h.calls.at(-1).input.map(x => x.domain), ['b.cfi-gate.org', 'd.cfi-gate.org']);
    assertClean(h.root);

    deleteFor(rows(h.root)[1]).listeners.click();
    await h.save();
    assert.deepEqual(h.calls.at(-1).input.map(x => x.domain), ['b.cfi-gate.org']);
    assertClean(h.root);
  }

  // R8: disabled saves and application failures never import status.bindings.
  {
    const h = await setup({ enabled: '0' });
    h.setConfigure(input => ({ success: true, state: 'disabled', mappedKnown: true, bindings: [], mappings: [], canSync: false, input }));
    await h.save();
    assert.equal(rows(h.root).length, 3);
    assert.equal(inputFor(rows(h.root)[0]).value, 'a.cfi-gate.org');
    assert.doesNotMatch(text(h.root), /could not be confirmed|could not be read back/);
  }
  {
    const h = await setup({ bindings: ['old.cfi-gate.org=2'], status: { canSync: true } });
    setName(rows(h.root)[0], 'new.cfi-gate.org');
    h.failReloadNext();
    h.setConfigure(() => ({
      success: true, state: 'failed', error: 'hosts_replace_failed', configurationSaved: true,
      configurationError: 'hosts_replace_failed', bindings: [], mappedKnown: true,
      mappings: [{ domain: 'old.cfi-gate.org', ip: '104.16.1.1' }], canSync: true
    }));
    await h.save();
    assert.equal(rows(h.root).length, 1);
    assert.equal(inputFor(rows(h.root)[0]).value, 'new.cfi-gate.org', 'uncertain readback preserves submitted input');
    assert.equal(selectFor(rows(h.root)[0]).value, '2');
    assert.match(text(h.root), /configuration was saved|saved Hosts list could not be read back/);
    assert.match(text(h.root), /read back|confirmed/);
    assert.match(text(h.root), /Hosts application failed|applying it failed/);
    assert.match(text(h.root), /104\.16\.1\.1/, 'real previous mappings remain visible');
    assert.match(text(mappedFor(rows(h.root)[0])), /Application failed/);
    assert.equal(syncFor(h.root).disabled, true, 'unconfirmed configuration must not be synchronized as known-clean');
  }
  {
    const h = await setup({ bindings: ['only.cfi-gate.org=1'] });
    deleteFor(rows(h.root)[0]).listeners.click();
    h.failReloadNext();
    h.setConfigure(() => ({
      success: true, state: 'waiting', mappedKnown: true,
      bindings: [{ domain: 'only.cfi-gate.org', count: '1' }],
      mappings: [{ domain: 'only.cfi-gate.org', ip: '104.16.1.1' }], canSync: false
    }));
    await h.save();
    assert.equal(rows(h.root).length, 0, 'uncertain empty delete must not resurrect historical rows');
    assert.match(text(h.root), /reload the page and confirm the submitted rows before saving or deleting again/i);
  }
  // T4: an acknowledged commit with failed RPC readback must use a fresh UCI
  // load, never stale status.bindings, to rebuild the saved/draft identity.
  {
    const h = await setup({
      bindings: ['old-readback.cfi-gate.org=1'],
      status: { canSync: true }
    });
    setName(rows(h.root)[0], 'fresh-uci.cfi-gate.org');
    setCount(rows(h.root)[0], '2');
    const oldMappings = [{ domain: 'old-readback.cfi-gate.org', ip: '104.16.9.9' }];
    h.setConfigure(input => {
      // This is the real UCI commit side effect. The RPC response below still
      // has no confirmed bindings and must not be treated as a readback.
      h.commitInput(input);
      return {
        success: true, configurationSaved: true,
        configReadback: 'failed', committedBindings: null,
        state: 'synced', mappedKnown: true, canSync: true,
        bindings: [{ domain: 'stale-status.cfi-gate.org', count: '9' }],
        mappings: oldMappings
      };
    });
    await h.save();
    assert.deepEqual(domains(h.root), ['fresh-uci.cfi-gate.org']);
    assert.equal(selectFor(rows(h.root)[0]).value, '2');
    assertClean(h.root, true);
    assert.equal(h.uciUnloads(), 1, 'failed RPC readback must unload UCI before retrying');
    assert.equal(h.uciLoads(), 2, 'failed RPC readback must force exactly one fresh UCI load');
    assert.doesNotMatch(text(h.root), /could not be read back/);
    assert.equal(h.footerButtons.every(button => button.disabled === false), true,
      'successful UCI recovery must restore native save/reset');
    const add = h.root.findAll(n => n.tag === 'button' && /Add domain/.test(text(n)))[0];
    assert.equal(add.disabled, false, 'successful UCI recovery must restore add');
    assert.equal(inputFor(rows(h.root)[0]).disabled, false);
    assert.equal(selectFor(rows(h.root)[0]).disabled, false);
    assert.equal(deleteFor(rows(h.root)[0]).disabled, false);
    await h.sync();
    assert.equal(h.calls.filter(call => call.method === 'sync').length, 1,
      'recovered configuration may synchronize from a clean baseline');
  }

  // T4: if both RPC and fresh UCI readback fail, direct handlers and controls
  // must all refuse operations that could overwrite the uncertain baseline.
  {
    const oldBindings = ['old-a.cfi-gate.org=1', 'old-b.cfi-gate.org=3'];
    const oldMappings = oldBindings.map((entry, index) => ({
      domain: entry.split('=')[0], ip: `104.16.20.${index + 1}`
    }));
    const h = await setup({
      bindings: oldBindings,
      status: { canSync: true, mappings: oldMappings }
    });
    setName(rows(h.root)[0], 'submitted-a.cfi-gate.org');
    setCount(rows(h.root)[0], '2');
    h.failReloadNext();
    h.setConfigure(input => {
      h.commitInput(input);
      return {
        success: true, configurationSaved: true,
        configReadback: 'failed', committedBindings: null,
        state: 'failed', error: 'hosts_replace_failed', configurationError: 'hosts_replace_failed',
        mappedKnown: true, canSync: true,
        bindings: [{ domain: 'stale-status.cfi-gate.org', count: '9' }],
        mappings: oldMappings
      };
    });
    await h.save();
    const submitted = [
      { domain: 'submitted-a.cfi-gate.org', count: '2' },
      { domain: 'old-b.cfi-gate.org', count: '3' }
    ];
    assert.deepEqual(domains(h.root), submitted.map(row => row.domain),
      'failed fresh UCI readback retains submitted rows');
    assert.deepEqual(rows(h.root).map(row => selectFor(row).value), ['2', '3']);
    assert.match(text(h.root), /could not be read back/);
    assert.match(text(h.root), /reload the page and confirm the submitted rows before saving or deleting again/i);
    assert.match(text(h.root), /104\.16\.20\.1/, 'current mapping evidence remains visible');
    assert.equal(syncFor(h.root).disabled, true);
    assert.equal(h.footerButtons.every(button => button.disabled === true), true,
      'native save and reset must be disabled while UCI is unconfirmed');
    const add = h.root.findAll(n => n.tag === 'button' && /Add domain/.test(text(n)))[0];
    assert.equal(add.disabled, true);
    for (const row of rows(h.root)) {
      assert.equal(inputFor(row).disabled, true, 'submitted text remains visible but not editable');
      assert.equal(selectFor(row).disabled, true);
      assert.equal(deleteFor(row).disabled, true);
    }

    // Invoke the actual listeners/handlers directly: disabled DOM properties
    // alone must not be the safety boundary. Extra reload failures keep a
    // buggy second save in the unconfirmed state instead of letting it recover.
    const configureCalls = h.calls.filter(call => call.method === 'configure').length;
    const syncCalls = h.calls.filter(call => call.method === 'sync').length;
    h.failReloadNext();
    await h.save();
    h.failReloadNext();
    await h.saveApply();
    await h.reset();
    await h.resetApply();
    add.listeners.click();
    deleteFor(rows(h.root)[0]).listeners.click();
    await h.sync();
    assert.equal(h.calls.filter(call => call.method === 'configure').length, configureCalls,
      'direct save/save-apply handlers must not issue another configure RPC');
    assert.equal(h.calls.filter(call => call.method === 'sync').length, syncCalls,
      'direct sync handler must not issue another sync RPC');
    assert.deepEqual(domains(h.root), submitted.map(row => row.domain),
      'blocked reset/add/delete must not replace or mutate submitted rows');
    assert.deepEqual(rows(h.root).map(row => selectFor(row).value), ['2', '3']);
    assert.equal(rows(h.root).length, 2);
    assert.equal(add.disabled, true);
    assert.equal(syncFor(h.root).disabled, true);
    assert.equal(h.footerButtons.every(button => button.disabled === true), true);
    for (const row of rows(h.root)) {
      assert.equal(inputFor(row).disabled, true);
      assert.equal(selectFor(row).disabled, true);
      assert.equal(deleteFor(row).disabled, true);
    }

    // A fresh page has no in-memory uncertainty: reload from the real UCI
    // state committed by the backend, not from the old status/payload.
    const refreshed = await setup({ uciState: h.uciState, status: { canSync: true } });
    assert.deepEqual(domains(refreshed.root), submitted.map(row => row.domain));
    assert.deepEqual(rows(refreshed.root).map(row => selectFor(row).value), ['2', '3']);
    assertClean(refreshed.root, true);
    assert.equal(refreshed.footerButtons.every(button => button.disabled === false), true);
    assert.equal(inputFor(rows(refreshed.root)[0]).disabled, false);
    assert.equal(selectFor(rows(refreshed.root)[0]).disabled, false);
    assert.equal(deleteFor(rows(refreshed.root)[0]).disabled, false);
    await refreshed.sync();
    assert.equal(refreshed.calls.filter(call => call.method === 'sync').length, 1,
      'refresh restores normal synchronization');
  }

  {
    const h = await setup();
    setName(rows(h.root)[0], 'committed.cfi-gate.org');
    h.setConfigure(() => ({
      success: true, state: 'failed', configurationSaved: true,
      committedBindings: [{ domain: 'committed.cfi-gate.org', count: '1' }],
      configReadback: 'verified', bindings: [], mappings: [], mappedKnown: true, canSync: true
    }));
    const loadsBefore = h.uciLoads();
    await h.save();
    assert.equal(domains(h.root)[0], 'committed.cfi-gate.org');
    assertClean(h.root);
    assert.equal(h.uciLoads(), loadsBefore, 'explicit committedBindings should be used without another UCI load');

    setCount(rows(h.root)[0], '2');
    h.setConfigure(() => ({
      success: true, configReadback: true,
      bindings: [{ domain: 'committed.cfi-gate.org', count: '2' }],
      mappings: [], mappedKnown: true, canSync: true
    }));
    await h.save();
    assert.equal(selectFor(rows(h.root)[0]).value, '2');
    assertClean(h.root);
    assert.equal(h.uciLoads(), loadsBefore, 'configReadback=true plus bindings is an explicit readback');
  }
  {
    const h = await setup({ bindings: ['keep.cfi-gate.org=1'] });
    setCount(rows(h.root)[0], '2');
    h.setConfigure({ success: false, error: 'config_commit_failed' });
    h.setStatusError(new Error('status RPC unavailable'));
    await h.save();
    assert.ok(h.root.findAll(n => n.tag === 'details').some(n => /status RPC unavailable/.test(text(n))),
      'raw refresh errors remain available in expandable technical details');
    assert.ok(h.root.findAll(n => n.tag === 'p').some(n => /Unable to refresh Hosts status/.test(text(n))),
      'the main refresh message gives a localized next step');
    assert.ok(!h.root.findAll(n => n.tag === 'p').some(n => /status RPC unavailable/.test(text(n))),
      'the main message does not expose the raw RPC error');
    assert.equal(selectFor(rows(h.root)[0]).value, '2', 'failed save retains user input');
    assert.match(text(mappedFor(rows(h.root)[0])), /Mappings unreadable/);
    assert.equal(syncFor(h.root).disabled, true);
  }

  // R9: compare actual addresses with the full saved request, and warn for
  // every over-ceiling historical value, not just extremely long ones.
  {
    const domain = 'ten.cfi-gate.org';
    const ips = ['104.16.1.1', '104.16.1.2', '104.16.1.3', '104.16.1.4'];
    const h = await setup({
      bindings: [`${domain}=10`],
      mappings: ips.map(ip => ({ domain, ip })),
      status: { state: 'synced', canSync: true }
    });
    const row = rows(h.root)[0];
    assert.match(text(mappedFor(row)), /4\/10 mapped/);
    assert.match(text(mappedFor(row)), /Insufficient IPs/);
    assert.match(text(mappedFor(row)), /historical request is 10/);
    assert.equal(selectFor(row).value, '10');
    assert.equal(selectFor(row).children.length <= 8, true, 'over-capacity count remains a bounded option list');
  }
  {
    const h = await setup({ bindings: ['all.cfi-gate.org=all'], status: { state: 'synced' } });
    const row = rows(h.root)[0];
    assert.equal(selectFor(row).value, 'all');
    assert.match(text(selectFor(row)), /All/);
    assert.doesNotMatch(text(mappedFor(row)), /Insufficient IPs/);
  }
  {
    const domain = 'conflict.cfi-gate.org';
    const h = await setup({
      bindings: [`${domain}=1`], mappings: [],
      status: { state: 'conflict', conflicts: [domain.toUpperCase() + '.'], mappedKnown: true }
    });
    const evidence = text(mappedFor(rows(h.root)[0]));
    assert.match(evidence, /External conflict/);
    assert.doesNotMatch(evidence, /Not mapped|Written/);
  }
  {
    const domain = 'failed.cfi-gate.org';
    const h = await setup({
      bindings: [`${domain}=1`], mappings: [],
      status: { state: 'failed', error: 'hosts_replace_failed', mappedKnown: true }
    });
    const evidence = text(mappedFor(rows(h.root)[0]));
    assert.match(evidence, /Application failed/);
    assert.doesNotMatch(evidence, /Not mapped|Written/);
  }
  {
    const domain = 'unknown.cfi-gate.org';
    const h = await setup({
      bindings: [`${domain}=1`], mappings: [],
      status: { state: 'failed', error: 'hosts_read_failed', conflicts: [domain], mappedKnown: false,
        dnsState: 'verified', dnsCheckedDomains: 2, dnsTotalDomains: 2, dnsCheckedAt: 123 }
    });
    const evidence = text(mappedFor(rows(h.root)[0]));
    assert.match(evidence, /Mappings unreadable/);
    assert.doesNotMatch(evidence, /Not mapped|Written|External conflict|Application failed/);
    assert.doesNotMatch(text(h.root), /Sample check passed|2\/2 domains sampled/);
  }
  {
    const first = 'first.cfi-gate.org', second = 'second.cfi-gate.org';
    const h = await setup({
      bindings: [`${first}=1`, `${second}=1`],
      mappings: [{ domain: second, ip: '104.16.1.2' }],
      status: { state: 'conflict', conflicts: [first], mappedKnown: true }
    });
    assert.match(text(mappedFor(rows(h.root)[0])), /External conflict/);
    assert.doesNotMatch(text(mappedFor(rows(h.root)[0])), /Written/);
    assert.match(text(mappedFor(rows(h.root)[1])), /Written/);
  }
  {
    const domain = 'dns.cfi-gate.org';
    const checkedAt = 123, lastSuccessAt = 456;
    const h = await setup({
      bindings: [`${domain}=1`],
      mappings: [{ domain, ip: '104.16.1.1' }],
      status: {
        state: 'verified', dnsState: 'verified', mappedKnown: true,
        dnsMappingFingerprint: 'old-mapping', mappingFingerprint: 'new-mapping',
        dnsCheckedDomains: 2, dnsCompletedDomains: 1, dnsTotalDomains: 2,
        dnsUnmappedDomains: 1, dnsCheckedAt: checkedAt, lastSuccessAt
      }
    });
    const statusText = text(controlCard(h.root));
    assert.doesNotMatch(statusText, /Sample check passed|2\/2 domains sampled/);
    assert.doesNotMatch(statusText, /1 configured domain\(s\) have no address/);
    assert.doesNotMatch(statusText, /Last DNS check/, "stale samples must not be shown as the current DNS check");
    assert.match(statusText, /previous DNS sample belongs to a different mapping/i);
    assert.match(statusText, new RegExp(formatTime(lastSuccessAt).replace(/[.*+?^${}()|[\]\\]/g, '\\$&')));
  }

  // DNS detail codes are localized evidence, not raw backend identifiers.
  {
    const h = await setup({ status: {
      state: 'synced', mappedKnown: true, mappings: [], enabled: true,
      dnsIntegration: 'managed', dnsJailReadback: 'unknown', dnsRuntimeState: 'missing'
    } });
    const card = controlCard(h.root);
    const details = card.findAll(n => n.tag === 'details');
    assert.ok(details.length > 0, 'diagnostic disclosure is rendered');
    const detailText = text(details[details.length - 1]);
    assert.match(detailText, /Namespace readback\s+Not confirmed/);
    assert.doesNotMatch(detailText, /\bunknown\b/, 'raw unknown must not leak into diagnostics');

    const refreshed = await setup({ enabled: '0', status: {
      state: 'disabled', mappedKnown: true, mappings: [],
      dnsIntegration: 'managed', dnsCleanupState: 'not_reported',
      dnsJailReadback: 'future_dns_state', dnsProjectionPresent: false
    } });
    const refreshedCard = controlCard(refreshed.root);
    const refreshedDetails = refreshedCard.findAll(n => n.tag === 'details');
    const refreshedText = text(refreshedDetails[refreshedDetails.length - 1]);
    assert.match(refreshedText, /Namespace readback\s+Unknown/);
    assert.match(refreshedText, /DNS cleanup\s+Not confirmed/);
    assert.doesNotMatch(refreshedText, /future_dns_state|not_reported|\bunknown\b/);
  }
  {
    const h = await setup();
    for (const [code, message] of [
      ['domain_syntax', 'unsupported syntax'],
      ['domain_length', 'too long'],
      ['reserved_domain', 'reserved domain names'],
      ['ip_literal_not_domain', 'DNS hostname instead of an IP address']
    ]) {
      h.setConfigure(() => Promise.reject({ message: code, error: code }));
      setName(rows(h.root)[0], 'invalid.cfi-gate.org');
      await h.save();
      assert.match(text(h.root), new RegExp(message), `${code} did not reach the UI`);
      assert.equal(domains(h.root)[0], 'invalid.cfi-gate.org', 'failed save must retain user input');
    }
  }
  {
    const longDomain = `${'a'.repeat(63)}.${'b'.repeat(63)}.cfi-gate.org`;
    const v6 = '2606:4700::1111';
    const h = await setup({
      bindings: [`${longDomain}=2`],
      mappings: [{ domain: longDomain, ip: '104.16.1.1' }, { domain: longDomain, ip: v6 }],
      status: { state: 'synced', canSync: true }
    });
    const evidence = text(mappedFor(rows(h.root)[0]));
    assert.match(evidence, /104\.16\.1\.1/);
    assert.match(evidence, /2606:4700::1111/);
    assert.match(evidence, /2 mapped/);
  }
  {
    const domain = 'unknown.cfi-gate.org';
    const h = await setup({
      bindings: [`${domain}=1`], mappings: [],
      status: { state: 'failed', error: 'transaction_recovery_failed', mappedKnown: false }
    });
    const evidence = text(mappedFor(rows(h.root)[0]));
    assert.match(evidence, /Application state unknown/);
    assert.match(evidence, /Mappings unreadable/);
  }

  // The top card is the single Hosts control entry: it reports saved-domain
  // and live-mapping counts and never mutates unsaved domain drafts.
  {
    const flush = () => new Promise(resolve => setTimeout(resolve, 0));
    const bindings = ['a.cfi-gate.org=1', 'b.cfi-gate.org=2'];
    const mappings = [
      { domain: 'a.cfi-gate.org', ip: '104.16.1.1' },
      { domain: 'a.cfi-gate.org', ip: '104.16.1.2' },
      { domain: 'b.cfi-gate.org', ip: '104.16.1.3' }
    ];
    const h = await setup({ bindings, mappings, status: { state: 'synced', canSync: true, updatedAt: 1 } });
    const card = controlCard(h.root);
    assert.match(card.attrs.class, /\bcfi-hosts-control-card\b/);
    assert.match(text(card), /Mapping state/);
    assert.match(text(card), /Local DNS check/);
    assert.match(text(card), /Bound domains/);
    assert.match(text(card), /Current mapping records/);
    assert.match(text(card), /Last update:/);
    assert.match(text(card), /\b2\b/, 'bound domains count saved rows only');
    assert.match(text(card), /\b3\b/, 'mapping records count live IP-domain entries');

    setName(rows(h.root)[0], 'draft.cfi-gate.org');
    h.setConfirm(false);
    const toggle = h.toggleInput();
    assert.equal(toggle.checked, true);
    toggle.checked = false;
    await toggle.listeners.change();
    await flush();
    assert.equal(h.enableCalls().length, 0, 'cancelled disable must not call the RPC');
    assert.equal(h.toggleInput().checked, true, 'cancelled disable keeps the switch on');
    assert.equal(h.confirmCalls().length, 1);
    assert.match(h.confirmCalls()[0].title, /Disable Hosts mappings\?/);
    assert.match(h.confirmCalls()[0].message, /Unsaved domain edits are not applied/);
    assert.deepEqual(domains(h.root), ['draft.cfi-gate.org', 'b.cfi-gate.org'],
      'a switch action must not apply or drop the domain draft');

    h.setConfirm(true);
    h.setStatus({ success: true, state: 'disabled', mappedKnown: true, mappings: [], canSync: false, updatedAt: 2 });
    h.toggleInput().checked = false;
    await h.toggleInput().listeners.change();
    await flush();
    assert.deepEqual(h.enableCalls(), ['0']);
    assert.equal(h.toggleInput().checked, false, 'switch follows the re-read saved configuration');
    const compact = text(controlCard(h.root));
    assert.match(compact, /Hosts mappings are disabled/);
    assert.match(compact, /Domain configuration is kept/);
    assert.doesNotMatch(compact, /Bound domains/, 'a clean disabled card collapses the statistics');
    assert.deepEqual(domains(h.root), ['draft.cfi-gate.org', 'b.cfi-gate.org']);
    assert.match(text(h.root), /Hosts mappings disabled\. CFI-managed mappings were removed/);
  }

  // Enabling uses the same RPC, re-reads UCI/status and reports a waiting
  // result without starting a speed test.
  {
    const flush = () => new Promise(resolve => setTimeout(resolve, 0));
    const h = await setup({ enabled: '0', status: { state: 'disabled', mappedKnown: true, mappings: [], canSync: false } });
    assert.equal(h.toggleInput().checked, false);
    h.setStatus({ success: true, state: 'waiting', mappedKnown: true, mappings: [], canSync: false, updatedAt: 3 });
    h.setEnableReply({ success: true, state: 'waiting' });
    h.toggleInput().checked = true;
    await h.toggleInput().listeners.change();
    await flush();
    assert.deepEqual(h.enableCalls(), ['1']);
    assert.equal(h.toggleInput().checked, true);
    assert.match(text(controlCard(h.root)), /Waiting for result/);
    assert.match(text(h.root), /Hosts mappings enabled\. The current result will be applied/);

    // A failed RPC can still have committed the configuration. The switch must
    // follow the fresh UCI readback rather than the click.
    const failure = await setup({ enabled: '0', status: { state: 'disabled', mappedKnown: true, mappings: [], canSync: false } });
    failure.setEnableReply({ success: false, error: 'busy' });
    failure.toggleInput().checked = true;
    await failure.toggleInput().listeners.change();
    await flush();
    assert.deepEqual(failure.enableCalls(), ['1']);
    assert.equal(failure.toggleInput().checked, false, 'failed enable keeps the saved configuration visible');
    assert.match(text(failure.root), /Unable to change the Hosts setting/);
  }

  // The switch is a track/thumb control, and an in-flight toggle owns the write
  // contract: domain save/reset must not race it.
  {
    const flush = () => new Promise(resolve => setTimeout(resolve, 0));
    const h = await setup();
    const track = h.root.findAll(n => n.tag === 'span' && String(n.attrs.class || '') === 'cfi-hosts-toggle-track')[0];
    const thumb = h.root.findAll(n => n.tag === 'span' && String(n.attrs.class || '') === 'cfi-hosts-toggle-thumb')[0];
    assert.ok(track && thumb, 'the Hosts switch must render a track and a thumb');
    assert.ok(track.children.indexOf(thumb) >= 0, 'the thumb lives inside the track');

    let release = null;
    h.setEnableImpl(() => new Promise(resolve => { release = resolve; }));
    const toggle = h.toggleInput();
    toggle.checked = false;
    toggle.listeners.change();
    assert.equal(toggle.disabled, true, 'the switch is locked while its request is in flight');
    assert.equal(toggle.getAttribute('aria-busy'), 'true', 'busy state is exposed to assistive technology');
    assert.match(text(controlCard(h.root)), /Disabling\.\.\./, 'busy text remains available to assistive technology');
    const before = h.calls.filter(call => call.method === 'configure').length;
    await h.save();
    assert.equal(h.calls.filter(call => call.method === 'configure').length, before,
      'a domain save must not start while the Hosts switch is in flight');
    release({ success: true, state: 'disabled' });
    await flush(); await flush();
  }

  // Phase3 D1: a zero-length array is not proof of cleanup unless UCI, the
  // live block and applicable DNS/runtime state are all known-good.
  {
    const flush = () => new Promise(resolve => setTimeout(resolve, 0));
    async function disableWith(status, options = {}) {
      const h = await setup({ enabled: '1', status: { state: 'synced', mappedKnown: true, mappings: [], canSync: false }, ...options });
      h.setStatus({ success: true, state: 'disabled', canSync: false, ...status });
      const toggle = h.toggleInput();
      toggle.checked = false;
      await toggle.listeners.change();
      await flush();
      return h;
    }
    let h = await disableWith({ mappings: [], mappedKnown: undefined });
    assert.doesNotMatch(text(h.root), /CFI-managed mappings were removed/, 'missing mappedKnown must not claim cleanup');
    assert.match(text(h.root), /could not be read|unknown|not confirmed/i);
    assert.doesNotMatch(text(controlCard(h.root)), /Hosts mappings are disabled/, 'unknown block cannot use clean compact card');

    h = await disableWith({ mappings: [], mappedKnown: true, rolledBack: true, recoveryState: 'verified', error: 'hosts_readback_failed' });
    assert.doesNotMatch(text(h.root), /CFI-managed mappings were removed/, 'rollback/restoration is not cleanup');
    assert.match(text(h.root), /restored|rollback|failed/i);

    h = await disableWith({ mappings: [], mappedKnown: true, dnsIntegration: 'managed', dnsDropinPresent: true,
      dnsProjectionPresent: false, dnsRuntimeState: 'missing' });
    assert.doesNotMatch(text(h.root), /CFI-managed mappings were removed/, 'remaining DNS drop-in/projection state blocks cleanup success');
    assert.match(text(h.root), /DNS|projection|removal/i);

    h = await disableWith({ mappings: [], mappedKnown: true, dnsIntegration: 'unmanaged',
      dnsDropinPresent: false, dnsProjectionPresent: false, dnsRuntimeState: 'unavailable' });
    assert.match(text(h.root), /CFI-managed mappings were removed from the Hosts file/, 'explicitly unmanaged DNS must not fail file cleanup');

    h = await disableWith({ mappings: [{ domain: INITIAL[0].split('=')[0], ip: '104.16.9.9' }], mappedKnown: true });
    assert.match(text(h.root), /still present/, 'actual residual mapping is reported');
  }
  {
    const flush = () => new Promise(resolve => setTimeout(resolve, 0));
    const h = await setup({ enabled: '0', status: { state: 'disabled', mappedKnown: true, mappings: [], canSync: false } });
    h.setEnableImpl(() => Promise.resolve({ success: true }));
    h.toggleInput().checked = true;
    await h.toggleInput().listeners.change();
    await flush();
    assert.equal(h.toggleInput().checked, false);
    assert.doesNotMatch(text(h.root), /Hosts mappings enabled\./, 'requested enable is not a UCI readback');
    assert.match(text(h.root), /could not be confirmed|still reports Hosts disabled|did not confirm|still disabled|read back/i);
  }

  // Beginner guide is inserted after the page heading and adapts to saved bindings and the Hosts switch.
  {
    const unseen = {
      BASIC_GUIDE_ID: 'basic',
      HOSTS_GUIDE_ID: 'page:hosts',
      readState: () => Promise.resolve({ seen: [], replay: false }),
      isSeen: (seen, id) => Array.isArray(seen) && seen.indexOf(id) >= 0,
      canPersistGuide: () => true,
      createDismissButton: () => new Node('button', { 'data-cfi-guide-dismiss': '1' }, 'Hide guide')
    };
    const guideOf = node => node.findAll(item => item.attrs && item.attrs['data-cfi-guide'] === 'hosts');

    let h = await setup({ bindings: [], enabled: '1', onboarding: unseen });
    let guides = guideOf(h.root);
    assert.equal(guides.length, 1, 'new Hosts users must see the guide');
    assert.equal(h.root.children[1], guides[0], 'the guide must be the first block after the page heading');
    assert.match(text(guides[0]), /Add your first domain/);
    assert.match(text(guides[0]), /Run a speed test on Overview/);
    const nextBlock = guides[0].findAll(item => String(item.attrs && item.attrs.class || '').split(/\s+/).includes('cfi-guide-next'))[0];
    assert.equal(nextBlock.findAll(item => item.tag === 'a').length, 0, 'the next-step block must not offer Back to overview while asking to add a domain');
    assert.match(text(guides[0]), /Do not paste subscription links or credentials here/);
    assert.ok(guides[0].findAll(item => item.attrs && item.attrs['data-cfi-guide-dismiss']).length === 1);
    assert.ok(guides[0].findAll(item => item.tag === 'a' && String(item.attrs.href || '').endsWith('/admin/services/cf_ip/overview')).length >= 1);

    h = await setup({ bindings: [ 'example.com=2' ], enabled: '0', onboarding: unseen });
    guides = guideOf(h.root);
    assert.equal(guides.length, 1);
    assert.match(text(guides[0]), /Turn on the Hosts mapping switch in the control card above/);

    h = await setup({ bindings: [ 'example.com=2' ], enabled: '1', onboarding: unseen });
    guides = guideOf(h.root);
    assert.equal(guides.length, 1);
    assert.match(text(guides[0]), /Hosts mapping is enabled/);
    assert.match(text(guides[0]), /Sync current optimized result/);

    h = await setup({ bindings: [], enabled: '1' });
    assert.equal(guideOf(h.root).length, 0, 'a completed guide must stay hidden on Hosts');

    const pageHidden = Object.assign({}, unseen, { readState: () => Promise.resolve({ seen: [ 'page:hosts' ], replay: false }) });
    h = await setup({ bindings: [], enabled: '1', onboarding: pageHidden });
    assert.equal(guideOf(h.root).length, 0, 'page-local Hosts dismissal must hide Hosts');

    const otherPageHidden = Object.assign({}, unseen, { readState: () => Promise.resolve({ seen: [ 'page:settings' ], replay: false }) });
    h = await setup({ bindings: [], enabled: '1', onboarding: otherPageHidden });
    assert.equal(guideOf(h.root).length, 1, 'Settings-only dismissal must not hide Hosts');
  }

  console.log('PASS real hosts.js R4 errors, R7 identity, R8 readback, R9 counts/priority/DNS freshness, long-domain/IPv6 evidence, unknown state and beginner guide');
})().catch(err => { console.error(err); process.exit(1); });
