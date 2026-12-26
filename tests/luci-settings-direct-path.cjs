#!/usr/bin/env node
'use strict';

/*
 * Static contract for the Settings measurement-path widget and the Hosts
 * control card. These assertions guard the UI architecture that the functional
 * DOM tests cannot see: no duplicated Hosts entry points, no full speed test
 * from the recheck action, and no unscoped global CSS.
 */

const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');

const root = path.resolve(__dirname, '..');
const pkg = path.join(root, 'package/luci-app-cloudflare-ip');
const settings = fs.readFileSync(path.join(pkg, 'htdocs/luci-static/resources/view/cloudflare-ip/settings.js'), 'utf8');
const hosts = fs.readFileSync(path.join(pkg, 'htdocs/luci-static/resources/view/cloudflare-ip/hosts.js'), 'utf8');
const css = fs.readFileSync(path.join(pkg, 'htdocs/luci-static/resources/cloudflare-ip/cloudflare-ip.css'), 'utf8');

function hasKey(source, key) {
  return source.indexOf("_('" + key + "')") >= 0;
}
function bodyOf(source, signature, nextSignature) {
  const start = source.indexOf(signature);
  assert.ok(start >= 0, signature + ' must exist');
  const end = source.indexOf(nextSignature, start + signature.length);
  assert.ok(end > start, nextSignature + ' must follow ' + signature);
  return source.slice(start, end);
}

// Settings information architecture.
assert.match(settings, /form\.Flag,\s*'bypass_proxy'/);
assert.doesNotMatch(settings, /TypedSection,\s*'hosts'/, 'the Hosts section must move to the Hosts page');
assert.doesNotMatch(settings, /callHostsEnable|commitHostsToggle|desiredHostsEnabled|hostsEnabledInitial/,
  'settings must not reconcile the Hosts toggle after a save');
assert.doesNotMatch(settings, /handlePostConfirm/);
assert.doesNotMatch(settings, /Enable Service/);
assert.ok(hasKey(settings, 'Enable scheduled optimization'));
assert.ok(!settings.includes('Open Basic Settings'));

// Measurement path widget: real backend data, pending detection, lightweight recheck.
assert.match(settings, /cfi-direct-path-status/);
assert.match(settings, /utils\.callStatus\(\)/);
assert.match(settings, /uci\.changes/);
assert.ok(hasKey(settings, 'Check again'));
assert.ok(hasKey(settings, 'Direct conditions passed at the last check'));
assert.ok(hasKey(settings, 'No trustworthy direct path yet'));
assert.ok(hasKey(settings, 'Proxy bypass is disabled'));
assert.ok(hasKey(settings, 'Settings not applied'));
assert.ok(hasKey(settings, 'Unable to read the measurement path status'));
assert.ok(hasKey(settings, 'Another CFI task is running'));
assert.ok(hasKey(settings, 'Wait for the current task to finish, then check again'));
assert.match(css, /#view \.cfi-direct-path-status > \.cfi-direct-path-details\s*\{[^}]*margin-block-start:\s*\.85rem/s);
assert.match(css, /#view \.cfi-direct-path-status > \.cfi-error-details:not\(\.cfi-direct-path-details\)\s*\{[^}]*margin-block-start:\s*\.7rem/s);
assert.ok(hasKey(settings, 'Not tested yet'));
assert.ok(hasKey(settings, 'Start test'));
assert.doesNotMatch(settings, /callRun\s*\(|--run\b|speedtest-status/,
  'rechecking must not start a full speed test');
assert.match(settings, /cbi-value-field/);

// The status summary keeps exactly the four core facts and separates the
// current condition from last-run evidence.
assert.ok(hasKey(settings, 'Proxy environment'));
assert.ok(hasKey(settings, 'Direct path mechanism'));
assert.ok(hasKey(settings, 'Not identified'));
assert.match(settings, /measurementPathLastRun/);
assert.ok(hasKey(settings, 'Last measurement run'));
assert.ok(hasKey(settings, 'Last-run meaning'));
assert.doesNotMatch(settings, /function factRows\(\) \{[^}]*identity/, 'socket identity belongs in diagnostics, not the core summary');

// Hosts page: one integrated control card with switch, stats and confirmation.
assert.match(hosts, /cfi-hosts-control-card/);
assert.match(hosts, /'role':\s*'switch'/);
assert.match(hosts, /cfi-hosts-toggle-track/);
assert.match(hosts, /cfi-hosts-toggle-thumb/);
assert.match(hosts, /utils\.callHostsEnable/);
assert.match(hosts, /utils\.confirmAction/);
assert.match(hosts, /cfi-hosts-summary-grid/);
assert.match(hosts, /cfi-hosts-summary-number/);
assert.ok(hasKey(hosts, 'Bound domains'));
assert.ok(hasKey(hosts, 'Current mapping records'));
assert.ok(hasKey(hosts, 'Mapping state'));
assert.ok(hasKey(hosts, 'Last update: %s'));
assert.ok(hasKey(hosts, 'Disable Hosts mappings?'));
assert.ok(hasKey(hosts, 'Check details'));
assert.doesNotMatch(hosts, /Enable Hosts in Basic Settings|Open Basic Settings/);
assert.doesNotMatch(hosts, /renderStatus\s*\(/, 'the legacy status section must be replaced by the control card');
assert.match(hosts, /function writeLocked\(\)/, 'toggle, save, reset and sync must share one write lock');

// A toggle or status refresh must never rebuild the editor rows.
const applyStatus = bodyOf(hosts, 'function applyStatus(next)', 'function refreshMappingCells()');
assert.doesNotMatch(applyStatus, /renderRows\s*\(/,
  'runtime refreshes must preserve unsaved domain drafts');
assert.match(applyStatus, /refreshMappingCells\(\)/);

// Statistics contract: mapping records come from the live block, never a
// fabricated zero when the block is unreadable.
assert.match(hosts, /mappedKnown === true \? String\(mappings\.length\) : '\\u2014'/);

// CSS stays scoped to the CFI views and honours reduced motion.
assert.match(css, /#view \.cbi-hosts-page \.cfi-hosts-control-card/);
assert.match(css, /#view \.cfi-direct-path-status/);
assert.match(css, /cfi-hosts-summary-grid/);
assert.match(css, /cfi-hosts-toggle-track/);
assert.match(css, /cfi-hosts-toggle-thumb/);
assert.match(css, /prefers-reduced-motion/);
const hostsCss = bodyOf(css, '#view .cbi-hosts-page {', '/* ===== Measurement path status (Settings) ===== */');
assert.match(hostsCss, /--cfi-hosts-panel:\s*var\(--surface,\s*var\(--s1,\s*var\(--background-color-high/);
assert.match(hostsCss, /--cfi-hosts-line:\s*var\(--hairline,\s*var\(--line,\s*var\(--border-color-low/);
assert.match(hostsCss, /--cfi-hosts-accent:\s*var\(--brand,\s*var\(--accent-text,\s*var\(--primary-color-medium/);
assert.match(hostsCss, /--cfi-hosts-on-accent:\s*var\(--on-brand,\s*var\(--on-primary-color,\s*var\(--s1/);
const zhPo = fs.readFileSync(path.join(pkg, 'po/zh_Hans/cloudflare-ip.po'), 'utf8');
for (const [msgid, msgstr] of [['Not confirmed', '尚未确认'], ['Not reported', '尚未报告'], ['Inactive', '未激活']])
  assert.ok(zhPo.includes(`msgid "${msgid}"\nmsgstr "${msgstr}"`), `zh_CN translation for ${msgid} must be explicit`);
assert.match(hostsCss, /\.cfi-hosts-control-card\s*\{[^}]*background-color:\s*var\(--cfi-hosts-panel\)/s,
  'the card must use the native theme panel surface instead of a heavy currentColor wash');
assert.doesNotMatch(hostsCss, /\.cfi-hosts-control-card\s*\{[^}]*background:\s*color-mix\(in srgb,\s*currentColor 4%/s);
assert.match(hostsCss, /\.cfi-hosts-control-card \.cfi-hosts-control-heading h3\s*\{[^}]*border-bottom:\s*0/s,
  'Aurora title and CFI divider must not duplicate the heading separator');
assert.match(hostsCss, /\.cfi-hosts-toggle-input:focus-visible \+ \.cfi-hosts-toggle-track\s*\{[^}]*outline:/s);
assert.match(hostsCss, /\.cfi-hosts-toggle-input\[aria-busy="true"\]/);
assert.match(hostsCss, /@media \(prefers-reduced-motion: reduce\)[\s\S]*?\.cfi-hosts-toggle-thumb\s*\{[^}]*animation:\s*none/s);
assert.doesNotMatch(hostsCss, /--brand\s*:/, 'CFI must not override global theme accent variables');
assert.doesNotMatch(css, /^\s*\.cfi-hosts-control-card/m, 'unscoped card styles would leak into other LuCI pages');
assert.doesNotMatch(css, /^\s*\.cfi-direct-path-status/m, 'unscoped path styles would leak into other LuCI pages');

console.log('PASS settings measurement-path widget and Hosts control card contracts');
