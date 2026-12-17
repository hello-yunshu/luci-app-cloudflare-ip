'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const source = fs.readFileSync(path.join(__dirname,
    '../package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/settings.js'), 'utf8');
const options = [];
class DynamicList {
    parse(id) { return Promise.resolve(this.formvalue(id)); }
}
class MapStub {
    section(type, name, title) {
        return { option(widget, key) {
            const option = { title, key, value() {}, depends() {} };
            options.push(option);
            return option;
        }};
    }
    render() {}
}
const noop = () => {};
function E(tag, attrs, children) {
    return { tag, attrs, children: [], appendChild(child) { this.children.push(child); }, replaceChildren(...kids) { this.children = kids; }, addEventListener: noop };
}
const settings = new Function('view', 'form', 'uci', 'utils', '_', 'L', 'E', source)(
    { extend: v => v }, { Map: MapStub, DynamicList }, { get: noop },
    { loadSharedCSS: noop, createHandleSave: noop, createHandleSaveApply: noop, renderWithFooter: noop, callStatus: () => Promise.resolve({}) },
    v => v, { toArray: v => Array.isArray(v) ? v : v ? [v] : [] }, E);
settings.render();
assert.equal(options.some(o => o.title === 'Hosts mappings'), false, 'the Settings page must not expose the Hosts switch');
const defaults = fs.readFileSync(path.join(__dirname, '../package/luci-app-cloudflare-ip/root/etc/config/cf_ip'), 'utf8');
assert.match(defaults, /config hosts 'hosts'\s+option enabled '1'/);
const field = options.find(o => o.title === 'Speed Test');
assert.equal(field.key, 'validation_domains');
const domains = ['one.example.org', 'two.example.org'];
assert.equal(field.validate('main', ''), true);
assert.equal(field.validate('main', domains), true);
assert.match(field.validate('main', 'https://one.example.org'), /scheme/);
async function run() {
    for (const value of [null, '', [], domains, domains.slice(0, 1), [...domains, 'bad/path']]) {
        field.formvalue = () => value;
        if (!value || !value.length)
            await assert.rejects(field.parse('main'), /at least one verification domain/);
        else if (value.includes('bad/path'))
            await assert.rejects(field.parse('main'), /scheme/);
        else
            assert.deepEqual(await field.parse('main'), value);
    }
    console.log('PASS verification domain list validation and placement');
}
run().catch(error => { console.error(error); process.exitCode = 1; });
