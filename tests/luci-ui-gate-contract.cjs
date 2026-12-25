#!/usr/bin/env node
'use strict';
/*
 * Real LuCI UI gate <-> shipped view contract.
 *
 * The browser gate (tests/real-luci-ui.cjs) runs only when a PR touches the
 * frontend, so a view redesign can silently leave its selectors behind: the
 * 3.2.0 Hosts gate kept waiting for #cfi-hosts-domains long after the page
 * became a domain-binding table. This login-free contract checks, statically,
 * that every product hook the gate drives still exists in the shipped view
 * sources and that no stale selector survives.
 */
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');

const root = path.resolve(__dirname, '..');
const views = path.join(root, 'package/luci-app-cloudflare-ip/htdocs/luci-static/resources');
const read = relative => fs.readFileSync(path.join(root, relative), 'utf8');
const gate = read('tests/real-luci-ui.cjs');
const visualGate = read('tests/real-luci-ui-visual.cjs');
const hostsView = read('package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/hosts.js');
const sourcesView = read('package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/sources.js');
const diagnosticsView = read('package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/diagnostics.js');
const overviewView = read('package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/overview.js');
const utilsSource = read('package/luci-app-cloudflare-ip/htdocs/luci-static/resources/cloudflare-ip/utils.js');

/* 1. Stale selectors from the retired single-textarea Hosts page must not come back. */
for (const [name, source] of [['real-luci-ui.cjs', gate], ['real-luci-ui-visual.cjs', visualGate], ['hosts.js', hostsView]]) {
  for (const stale of ['#cfi-hosts-domains', '#cfi-hosts-ip-count', 'cfi-hosts-domains', 'cfi-hosts-ip-count']) {
    assert(!source.includes(stale), `${name} still references retired Hosts selector ${stale}`);
  }
}

/* 2. Every product DOM hook the browser gate drives must exist in its view. */
const hostsHooks = [
  'cbi-hosts-page',
  'cfi-hosts-binding-table',
  'cbi-section-table-row',
  'cfi-hosts-toggle-input',
  'cfi-hosts-toggle-track',
  'cfi-hosts-domain',
  'cfi-hosts-count',
  'cfi-hosts-sync',
  'cbi-button-add'
];
for (const hook of hostsHooks) {
  assert(hostsView.includes(hook), `hosts.js no longer defines gate hook ${hook}`);
  assert(gate.includes(hook), `real-luci-ui.cjs no longer drives ${hook} (update both sides deliberately)`);
}
for (const text of ['Add domain', 'Disable Hosts', 'Hosts configuration saved.']) {
  assert(hostsView.includes(`'${text}'`), `hosts.js no longer renders message ${JSON.stringify(text)}`);
}
/* LuCI 26.x does not inject a page heading for view-rendered pages; every CFI
 * view must render its own h2 because the visual gate asserts it. */
assert(/E\('h2', \{ 'name': 'content' \}, _\('Hosts'\)\)/.test(hostsView), 'hosts.js lost its page heading');
assert(hostsView.includes("_('Hosts')"), 'hosts.js page heading msgid missing');
assert(/new form\.Map\('cf_ip',\s*_?\('?Candidate Sources'?\)\)/.test(sourcesView) ||
  sourcesView.includes("_('Candidate Sources')"), 'sources.js lost its page heading');
for (const text of ['Add domain', 'Disable Hosts', 'Hosts configuration saved']) {
  assert(gate.includes(text), `real-luci-ui.cjs no longer asserts ${JSON.stringify(text)}`);
}

/* 3. Other scenarios keep their real hooks. */
const hooks = [
  ['log-area', diagnosticsView],
  ['Clear Logs', diagnosticsView],
  ['Refresh Sources', sourcesView],
  ['CFST Candidate IP Count', sourcesView],
  ['Unable to load source registry', sourcesView],
  ['cfi-dashboard', overviewView]
];
for (const [needle, view] of hooks)
  assert(view.includes(needle), `${needle} missing from its shipped view`);
assert(/#log-area/.test(gate), 'gate lost the #log-area assertion');
assert(/cfi-dashboard \[role="status"\]/.test(gate), 'gate lost the reduced-motion status selector');

/* 4. Hosts view dependencies are declared and resolvable inside the package. */
const allowedRequires = new Set([
  'view', 'rpc', 'uci', 'ui', 'form', 'dom', 'baseclass',
  'cloudflare-ip/utils as utils',
  'cloudflare-ip/onboarding as onboarding'
]);
for (const [name, source] of [['hosts.js', hostsView], ['utils.js', utilsSource]]) {
  const requires = [...source.matchAll(/^'require ([^']+)';$/gm)].map(match => match[1]);
  assert(requires.length > 0, `${name} declares no LuCI module requirements`);
  for (const dependency of requires)
    assert(allowedRequires.has(dependency), `${name} requires unknown LuCI module ${dependency}`);
  if (/\butils\./.test(source))
    assert(requires.includes('cloudflare-ip/utils as utils'), `${name} uses utils.* without requiring it`);
}
assert(fs.existsSync(path.join(views, 'cloudflare-ip/utils.js')), 'shared utils.js is not shipped at the required module path');
assert(/^return baseclass\.extend\(\{$/m.test(utilsSource), 'utils.js must export a baseclass subclass');
assert(/^return view\.extend\(\{$/m.test(hostsView), 'hosts.js must export a view subclass');

/* 5. The provisioning script must only require packages the shared UI workflow
 * installs (bash, jq, curl, ucode, ubus; never the host-side jsonq helper) and
 * must substitute every shipped placeholder surface. */
const provision = read('tests/real-luci-ui-provision.sh');
assert(!/for command in[^\n]*\bjsonq\b/.test(provision),
  'real-luci-ui-provision.sh must not require container jsonq; the shared workflow only installs jq');
assert(/for command in bash[^\n]*\bucode\b/.test(provision),
  'real-luci-ui-provision.sh must verify the container commands provided by the shared workflow');
assert(provision.includes('/usr/libexec/cf-ip/support.sh'),
  'real-luci-ui-provision.sh must replace @PKG_*@ placeholders in support.sh');

console.log('PASS real LuCI UI gate selectors, messages and view module dependencies match the shipped Hosts view');
