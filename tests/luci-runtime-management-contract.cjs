'use strict';
// CFI owns its Runtime Manager contract: fixed allowlisted package IDs, an
// installed-compatible-Stable gate for updates, and RPC/ACL wiring that keeps
// the optional Runtime executable out of the base package.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const runtimeManagementSource = fs.readFileSync(path.join(__dirname, '../package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/intelligence.js'), 'utf8');

assert.match(runtimeManagementSource, /\[\s*'_cfi_update',\s*helper\s*&&\s*manager\.cfiUpdateAvailable\s*===\s*true\s*\]/,
	'CFI must show its app update action only for a CFI-specific update');
assert.doesNotMatch(runtimeManagementSource, /\[\s*'_cfi_update',[^\n]*clientUpdateAvailable/,
	'CFI must not use the aggregate client update alias');
assert.match(runtimeManagementSource, /\[\s*'_runtime_repair',\s*helper\s*&&\s*manager\.repairAvailable\s*===\s*true\s*\]/,
	'CFI should expose Runtime repair only when the manager confirms it is safe');
assert.match(runtimeManagementSource, /method:\s*'repair'/,
	'CFI repair must use the dedicated allowlisted RPC method');
assert.match(runtimeManagementSource, /var managerInstalled = manager\.helperAvailable === true;/,
	'CFI must distinguish an installed helper from a helper that can currently manage the feed');
assert.match(runtimeManagementSource, /\[\s*'_legacy_cfi_update',\s*!managerInstalled\s*\]/,
	'legacy self-update must only appear when the Runtime Manager package is absent');
assert.match(runtimeManagementSource, /runRuntimeManagerAction\('install',\s*'rill-runtime'/,
	'Runtime installation must use its fixed allowlisted package ID');
assert.match(runtimeManagementSource, /runRuntimeManagerAction\('repair',\s*'rill-runtime'/,
	'Runtime repair must use its fixed allowlisted package ID');
assert.match(runtimeManagementSource, /runRuntimeManagerAction\('update',\s*'rill-runtime'/,
	'Runtime updates must use their fixed allowlisted package ID');
assert.match(runtimeManagementSource, /manager\.channel === 'legacy-preview'.*legacy-runtime-migration-required/s,
	'legacy Preview installs must remain visible as a migration conflict');
assert.match(runtimeManagementSource, /var compatibleStable = installed && manager\.channel === 'stable' && manager\.compatible === true;/,
	'Runtime update visibility must require an installed compatible Stable Runtime');
assert.match(runtimeManagementSource, /'_runtime_update',[\s\S]{0,120}compatibleStable && manager\.updateAvailable === true/,
	'Runtime update visibility must use the manager stable update signal');
assert.match(runtimeManagementSource, /Legacy Preview Runtime is installed\. Remove rill-runtime-preview, then install Stable rill-runtime\./,
	'CFI must explain that legacy Preview removal is explicit');
assert.match(runtimeManagementSource, /runRuntimeManagerAction\('update',\s*'luci-app-cloudflare-ip'/,
	'CFI updates must use their fixed allowlisted package ID');

const packageMakefile = fs.readFileSync(path.join(__dirname, '../package/luci-app-cloudflare-ip/Makefile'), 'utf8');
const basePackage = packageMakefile.split('define Package/luci-app-cloudflare-ip\n')[1].split('endef')[0];
assert.doesNotMatch(basePackage, /\+rill-runtime-manager/, 'CFI core must not require the optional Runtime manager helper from the Yun feed');
assert.doesNotMatch(basePackage, /\+rill-runtime-preview/, 'CFI core must not depend on the optional Runtime executable');

const acl = JSON.parse(fs.readFileSync(path.join(__dirname, '../package/luci-app-cloudflare-ip/root/usr/share/rpcd/acl.d/luci-app-cloudflare-ip.json'), 'utf8'))['luci-app-cloudflare-ip'];
assert.deepEqual(acl.read.ubus['rill-runtime-manager'], ['status']);
assert.deepEqual(acl.write.ubus['rill-runtime-manager'], ['refresh', 'install', 'repair', 'update', 'uninstall']);

console.log('PASS CFI Runtime UI uses fixed package IDs, manager RPC/ACL, and keeps the Runtime executable optional');
