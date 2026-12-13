'use strict';
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');

const root = path.resolve(__dirname, '..');
const file = path.join(root, 'package/luci-app-cloudflare-ip/htdocs/luci-static/resources/cloudflare-ip/utils.js');

function storage() {
    const data = new Map([['luci-session', 'keep-me']]);
    return {
        data,
        getItem(k) { return data.has(k) ? data.get(k) : null; },
        setItem(k, v) { data.set(k, String(v)); },
        removeItem(k) { data.delete(k); },
        clear() { throw new Error('clear() must never be called'); }
    };
}

function load(options = {}) {
    const sessionStorage = options.sessionStorage || storage();
    let reloads = 0, flushes = 0;
    const ui = { menu: {
        menu: {},
        load: () => Promise.resolve({}),
        flushCache() { flushes++; this.menu = null; }
    } };
    const document = {
        getElementById: () => null,
        head: { appendChild() {} },
        querySelectorAll: () => options.dirty ? [{
            disabled: false, readOnly: false, type: 'text', value: 'changed', defaultValue: 'original',
            checked: false, defaultChecked: false
        }] : [],
        addEventListener() {}
    };
    const sessionData = options.sessionData || new Map();
    ui.session = {
        getLocalData(key) { return sessionData.has(key) ? sessionData.get(key) : null; },
        setLocalData(key, value) { if (value == null) sessionData.delete(key); else sessionData.set(key, value); }
    };
    const sandbox = {
        console: { error() {}, warn() {}, log() {} },
        window: { sessionStorage, requestAnimationFrame: null },
        sessionStorage,
        document,
        location: { reload() { reloads++; } },
        Promise, Object, Array, String, Number, Boolean, JSON, Date, Math, RegExp, Error, TypeError,
        setTimeout, clearTimeout, setInterval, clearInterval,
        L: { resource: x => x, url: x => x },
        ui,
        rpc: { declare: () => () => Promise.resolve({}) },
        uci: {}, dom: {}, baseclass: { extend: x => x },
        E: () => ({ style: {}, appendChild() {}, setAttribute() {}, addEventListener() {} }),
        _: x => x,
        define: (factory) => { sandbox.exports = factory(); },
        exports: null
    };
    sandbox.window.location = sandbox.location;
    vm.createContext(sandbox);
    const source = fs.readFileSync(file, 'utf8');
    // LuCI AMD modules use a top-level return inside their factory.
    const factory = vm.runInContext('(function(module, exports, require) {\n' + source + '\n})', sandbox, { filename: file });
    const moduleStub = { exports: {} };
    sandbox.exports = factory(moduleStub, moduleStub.exports, null);
    return { utils: sandbox.exports, sessionStorage, sessionData, ui, reloads: () => reloads, flushes: () => flushes };
}

function menuWith(route) {
    const tree = { children: { admin: { children: { services: { children: { cf_ip: { children: {} } } } } } } };
    const cfi = tree.children.admin.children.services.children.cf_ip.children;
    cfi.overview = { title: 'Overview' };
    if (route) cfi[route] = { title: 'Legacy', action: { path: 'cloudflare-ip/legacy' } };
    return tree;
}

(async () => {
    let ctx = load();
    assert.equal(ctx.utils.cfiMenuHasDeprecatedRoute(menuWith('openclash'), ''), true);
    assert.equal(ctx.utils.cfiMenuHasDeprecatedRoute(menuWith('overview'), ''), false);
    assert.equal(ctx.utils.ensureMenuCacheCurrent(menuWith('openclash')), true);
    assert.equal(ctx.flushes(), 1);
    assert.equal(ctx.reloads(), 1);
    assert.equal(ctx.sessionStorage.getItem('luci-session'), 'keep-me');
    assert([...ctx.sessionStorage.data.keys()].every(k => k === 'luci-session' || k.startsWith('cfi.menu-reload.')));

    // A new page/module instance represents the single automatic reload. If the
    // stale entry survives, do not reload a second time.
    const reloaded = load({ sessionData: ctx.sessionData });
    reloaded.sessionData.set('cfi.menu-reload.3', '1');
    assert.equal(reloaded.utils.ensureMenuCacheCurrent(menuWith('openclash')), false);
    assert.equal(reloaded.flushes(), 0);
    assert.equal(reloaded.reloads(), 0);

    const clean = load();
    assert.equal(clean.utils.ensureMenuCacheCurrent(menuWith('overview')), false);
    assert.equal(clean.flushes(), 0);
    assert.equal(clean.reloads(), 0);

    const dirty = load({ dirty: true });
    assert.equal(dirty.utils.ensureMenuCacheCurrent(menuWith('openclash')), false);
    assert.equal(dirty.flushes(), 0);
    assert.equal(dirty.reloads(), 0);
    assert.equal(dirty.sessionStorage.getItem('cfi.menu-reload.3'), null);

    // Different legacy routes and the actual /admin/services/cf_ip path form.
    for (const route of ['openclash', 'passwall', 'passwall2', 'homeproxy']) {
        assert.equal(ctx.utils.cfiMenuHasDeprecatedRoute(menuWith(route), ''), true, route);
    }
    assert.equal(ctx.utils.cfiMenuHasDeprecatedRoute({ action: { path: 'admin/services/cf_ip/openclash' }, children: {} }, ''), true);

    console.log('PASS LuCI CFI menu cache: stale routes flush/reload once, no loop, dirty forms preserved, unrelated storage untouched');
})().catch(err => { console.error(err); process.exit(1); });
