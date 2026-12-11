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

const utils = { loadSharedCSS(){}, renderWithFooter: x => x, FOOTER_OPTIONS: {} };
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
  const bindings = options.bindings || INITIAL.slice();
  const staged = {
    'cf_ip.hosts.enabled': Object.prototype.hasOwnProperty.call(options, 'enabled') ? options.enabled : '1',
    'cf_ip.main.ip_count': String(options.ceiling || 4),
    'cf_ip.hosts.binding': bindings.slice()
  };
  const mappings = options.mappings || bindings.map((entry, index) => {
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
        if (reply && reply.success === true && options.commit !== false) {
          const committed = committedFromReply(reply) || normalizedInput(input);
          staged['cf_ip.hosts.binding'] = committed.map(row => `${row.domain}=${row.count}`);
          delete staged['cf_ip.hosts.domains'];
          delete staged['cf_ip.hosts.ip_count'];
        }
        return reply;
      });
    };
    if (def.method === 'hosts-sync') return () => Promise.resolve(statusReply);
    return () => Promise.resolve({});
  }};
  const view = new Function('view','rpc','uci','ui','utils','E','_','document','window',source)(
    { extend: x => x }, rpc, uci, {}, utils, global.E, global._, global.document, global.window);
  const rootNode = await view.load().then(data => view.render(data));
  return {
    root: rootNode, staged, calls,
    save: () => view.__cfiHostsSaveApply(),
    reset: () => view.__cfiHostsReset(),
    setConfigure: reply => { configureReply = reply; },
    setStatus: reply => { statusReply = reply; },
    setStatusError: error => { statusError = error; },
    failReloadNext: () => { reloadFailures++; },
    uciLoads: () => uciLoads,
    uciUnloads: () => uciUnloads
  };
}

(async () => {
  // Preserve the original row-identity and explicit deletion safeguards.
  {
    const h = await setup();
    deleteFor(rows(h.root)[0]).listeners.click();
    assert.equal(rows(h.root).length, 2);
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
    assert.match(text(h.root), /configuration was saved|configuration may have been saved/);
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
    assert.match(text(h.root), /reload the page and confirm them before saving or deleting again/i);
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
    const statusText = text(h.root.children[0]);
    assert.doesNotMatch(statusText, /Sample check passed|2\/2 domains sampled/);
    assert.doesNotMatch(statusText, /1 configured domain\(s\) have no address/);
    assert.doesNotMatch(statusText, new RegExp(`Last DNS check: ${formatTime(checkedAt).replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}`));
    assert.match(statusText, /previous DNS sample belongs to a different mapping/i);
    assert.match(statusText, new RegExp(formatTime(lastSuccessAt).replace(/[.*+?^${}()|[\]\\]/g, '\\$&')));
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

  console.log('PASS real hosts.js R4 errors, R7 identity, R8 readback, R9 counts/priority/DNS freshness, long-domain/IPv6 evidence and unknown state');
})().catch(err => { console.error(err); process.exit(1); });
