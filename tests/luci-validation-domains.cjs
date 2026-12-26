'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const root = path.join(__dirname, '..');
const panelSource = fs.readFileSync(path.join(root,
    'package/luci-app-cloudflare-ip/htdocs/luci-static/resources/cloudflare-ip/validation-panel.js'), 'utf8');
const L = { toArray: v => Array.isArray(v) ? v : (v === undefined || v === null || v === '' ? [] : [v]) };
const baseclass = { extend(definition) { function Panel() {}; Object.assign(Panel.prototype, definition); return Panel; } };
const PanelClass = new Function('uci', 'ui', 'utils', 'baseclass', '_', 'L', panelSource.replace(/^'require [^\n]*\n/gm, ''))(
    { get: () => '', set: () => {} }, {}, {}, baseclass, v => v, L);
const panel = new PanelClass();
assert.equal(typeof PanelClass.prototype.attach, 'function', 'validation panel must be a LuCI class module');

// Pure validation helpers.
for (const value of ['one.example.org', 'www.cloudflare.com.', 'sub.example.co.uk'])
    assert.equal(panel.validateDomains([value]), true, value);
assert.equal(panel.validateDomains([]), true);
assert.match(panel.validateDomains(['https://one.example.org']), /scheme/);
assert.match(panel.validateDomains(['bad/path']), /scheme/);

assert.equal(panel.validateResolver(''), true);
assert.equal(panel.validateResolver('auto'), true);
assert.equal(panel.validateResolver('1.1.1.1'), true);
assert.equal(panel.validateResolver('223.5.5.5'), true);
assert.equal(panel.validateResolver('2400:3200::1'), true);
assert.match(panel.validateResolver('127.0.0.1'), /non-loopback/);
assert.match(panel.validateResolver('::1'), /non-loopback/);
assert.match(panel.validateResolver('224.0.0.1'), /non-loopback/);
assert.match(panel.validateResolver('1.1.1.1:53'), /without a port/);
assert.match(panel.validateResolver('https://1.1.1.1'), /without a port/);
assert.match(panel.validateResolver('1.1.1.1,8.8.8.8'), /without a port/);

// Quick input grammar: domain/path, URL, forced protocol prefixes.
assert.deepEqual(panel.parseQuickInput('example.com'), { ok: true, host: 'example.com', port: 443, path: '/', adapter: '', scheme: null, label: 'example.com' });
assert.deepEqual(panel.parseQuickInput('example.com/ws').path, '/ws');
assert.deepEqual(panel.parseQuickInput('https://example.com:8443/a').port, 8443);
assert.deepEqual(panel.parseQuickInput('http://example.com/x'), { ok: true, host: 'example.com', port: 80, path: '/x', adapter: '', scheme: 'http', label: 'example.com/x' });
assert.equal(panel.parseQuickInput('ws://example.com/ws').adapter, 'ws');
assert.equal(panel.parseQuickInput('wss://example.com/ws').port, 443);
assert.equal(panel.parseQuickInput('grpc://example.com/svc').port, 80);
assert.equal(panel.parseQuickInput('grpcs://example.com:9443/svc').adapter, 'grpcs');
assert.equal(panel.parseQuickInput('cf-best.home.arpa/ws').ok, false);
for (const reserved of ['localhost/x', 'foo.local/x', 'foo.invalid/x', 'foo.onion/x', 'foo.arpa/x'])
    assert.equal(panel.parseQuickInput(reserved).ok, false, reserved);
assert.equal(panel.errorLabel('connect'), 'Connection failed');
assert.equal(panel.errorLabel('dns'), 'DNS resolution failed');
assert.equal(panel.errorLabel('http_or_transport'), 'Connection or HTTP transport failed');
assert.equal(panel.errorLabel('invalid_host'), 'The host is invalid');
assert.equal(panel.errorLabel('reserved_host'), 'Local or reserved domains cannot be used as validation targets.');
assert.equal(panel.errorLabel('some_unknown_code'), 'Validation failed');
assert.match(panelSource, /isUpdate \? _\('Updated: '\)/);
assert.match(panelSource, /canRedetect/);
assert.match(panelSource, /function stageTargets\(/);
assert.match(panelSource, /uci\.save\(\)/);
assert.match(panelSource, /ui\.changes\.renderChangeIndicator/);
assert.match(panelSource, /sync\(false\)/);
assert.equal(panel.parseQuickInput('bad\nhost').ok, false);
assert.equal(panel.parseQuickInput('example.com/' + 'a'.repeat(1025)).ok, false);
assert.equal(panel.parseQuickInput('user@example.com').ok, false);
assert.equal(panel.parseQuickInput('example.com:99999').ok, false);
for (const unknown of ['ftp://example.com', 'file:///etc/passwd', 'example.com/a?b=1', 'example.com/#x', 'http://'])
    assert.equal(panel.parseQuickInput(unknown).ok, false, unknown);

assert.deepEqual(panel.parseHeaders('Accept: application/json\nX-Test: a'), { Accept: 'application/json', 'X-Test': 'a' });
assert.throws(() => panel.parseHeaders('Authorization: Bearer x'), /not allowed/);
assert.throws(() => panel.parseHeaders('Bad Header: x'), /Header names/);
assert.match(panel.contractText({ adapter: 'wss', port: 443, path: '/ws', method: 'GET' }), /WSS.*\/ws.*101 Switching Protocols/);
assert.match(panel.contractText({ adapter: 'grpcs', port: 443, path: '/svc', method: 'POST' }), /HTTP\/2 200 application\/grpc/);

// Settings page keeps the legacy option and embeds the panel without a new page/menu.
const settingsSource = fs.readFileSync(path.join(root,
    'package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/settings.js'), 'utf8');
const options = [];
class DynamicList { parse() { return Promise.resolve([]); } }
class MapStub {
    section() { return { option(widget, key, title) { const o = { key, title, value() {}, depends() {} }; options.push(o); return o; } }; }
    render() { return {}; }
}
const noop = () => {};
function E(tag, attrs, children) {
    return { tag, attrs, children: [], appendChild(child) { this.children.push(child); }, replaceChildren(...kids) { this.children = kids; }, addEventListener: noop };
}
const settings = new Function('view', 'form', 'uci', 'utils', '_', 'L', 'E', 'validationPanel', settingsSource)(
    { extend: v => v }, { Map: MapStub, DynamicList }, { get: noop },
    { loadSharedCSS: noop, createHandleSave: noop, createHandleSaveApply: noop, renderWithFooter: noop, callStatus: () => Promise.resolve({}) },
    v => v, L, E, panel);
settings.render();
assert.equal(options.some(o => o.title === 'Hosts mappings'), false, 'Settings page must not expose the Hosts switch');
const domainsField = options.find(o => o.key === 'validation_domains');
assert.ok(domainsField, 'legacy verification_domains option must remain on Settings');
assert.equal(domainsField.validate('main', ''), true);
assert.deepEqual(domainsField.validate('main', ['one.example.org', 'two.example.org']), true);
assert.match(domainsField.validate('main', 'https://one.example.org'), /scheme/);
const targetsField = options.find(o => o.key === 'validation_targets');
const resolverField = options.find(o => o.key === 'dns_resolver');
assert.ok(targetsField && resolverField, 'hidden validation_targets and dns_resolver options must be staged by the form');
assert.equal(targetsField.validate('main', ''), true);
assert.equal(targetsField.validate('main', '[]'), true);
const defaults = fs.readFileSync(path.join(root, 'package/luci-app-cloudflare-ip/root/etc/config/cf_ip'), 'utf8');
assert.match(defaults, /config hosts 'hosts'\s+option enabled '1'/);
assert.match(defaults, /option validation_targets ''/);
assert.match(defaults, /option dns_resolver ''/);
assert.equal(fs.existsSync(path.join(root,
    'package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/validation-targets.js')), false,
    'must not add a dedicated validation targets page');
const menu = fs.readFileSync(path.join(root,
    'package/luci-app-cloudflare-ip/root/usr/share/luci/menu.d/luci-app-cloudflare-ip.json'), 'utf8');
assert.equal(menu.includes('validation-targets'), false, 'must not add a new menu entry');
console.log('PASS verification domains, generic targets panel and quick input validation stay on Settings');
