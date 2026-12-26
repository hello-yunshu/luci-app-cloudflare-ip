'use strict';
'require view';
'require form';
'require rpc';
'require uci';
'require ui';
'require cloudflare-ip/utils as utils';
'require cloudflare-ip/validation-panel as validationPanel';
'require cloudflare-ip/onboarding as onboarding';

var BYPASS_OPTION = 'bypass_proxy';
var IPTYPE_OPTION = 'ip_type';
var MARK_PACKAGE_NAME = 'cloudflare-ip-mark-exec';
var MARK_POLL_INTERVAL_MS = 1700;
var MARK_ACTIVE_PHASES = [ 'queued', 'waiting_lock', 'downloading', 'verifying', 'installing', 'rechecking' ];

var markRpcCalls = null;

/* Declare only on demand: viewing settings never contacts package metadata,
 * and lightweight form-only test harnesses need no RPC implementation. */
function markRpc() {
	if (typeof rpc === 'undefined' || !rpc || typeof rpc.declare !== 'function')
		throw markError('mark_rpc_unavailable');
	if (!markRpcCalls) {
		markRpcCalls = {
			info: rpc.declare({ object: 'cf_ip', method: 'mark-info', expect: { '': {} } }),
			install: rpc.declare({
				object: 'cf_ip', method: 'mark-install', params: [ 'confirmed', 'confirmationToken' ], expect: { '': {} }
			}),
			task: rpc.declare({ object: 'cf_ip', method: 'mark-task-status', expect: { '': {} } }),
			cancel: rpc.declare({ object: 'cf_ip', method: 'mark-cancel', expect: { '': {} } }),
			/* Establishes the candidate scope and resolves the direct path
			 * without measuring. This is how a first installation obtains the
			 * checked scope the install gate requires. */
			pathCheck: rpc.declare({ object: 'cf_ip', method: 'mark-path-check', nobatch: true, expect: { '': {} } })
		};
	}
	return markRpcCalls;
}

function markError(code) {
	code = code || 'mark_rpc_failed';
	var error = new Error(code);
	error.code = code;
	error.errorCode = code;
	return error;
}

function markRpcWithTimeout(operation, timeoutMs, timeoutCode) {
	var timer = null;
	var setTimeoutImpl = typeof window !== 'undefined' && window && typeof window.setTimeout === 'function'
		? window.setTimeout : setTimeout;
	var clearTimeoutImpl = typeof window !== 'undefined' && window && typeof window.clearTimeout === 'function'
		? window.clearTimeout : clearTimeout;
	var timeout = new Promise(function(resolve, reject) {
		timer = setTimeoutImpl(function() {
			reject(markError(timeoutCode || 'mark_rpc_timeout'));
		}, timeoutMs);
	});
	return Promise.race([ Promise.resolve().then(operation), timeout ]).finally(function() {
		if (timer !== null)
			clearTimeoutImpl(timer);
	});
}

/* uci.changes() may contain any config and several LuCI operation shapes.
 * Emptiness, rather than the option name, is the safety property here. */
function hasChangeContent(value) {
	if (value === undefined || value === null || value === false)
		return false;
	if (typeof value === 'string')
		return value.length > 0;
	if (typeof value === 'number' || typeof value === 'boolean')
		return true;
	if (Array.isArray(value))
		return value.some(hasChangeContent);
	if (typeof value === 'object')
		return Object.keys(value).some(function(key) { return hasChangeContent(value[key]); });
	return true;
}

function uciChangeSignature(changes) {
	try {
		return JSON.stringify(changes || {});
	}
	catch (error) {
		return 'unserializable';
	}
}

function normalizeIpType(value) {
	var type = String(value == null ? '' : value).toLowerCase();
	if (type === '4' || type === 'ip4') return 'ipv4';
	if (type === '6' || type === 'ip6') return 'ipv6';
	if (type === 'all' || type === 'dual' || type === 'dualstack') return 'both';
	return type === 'ipv4' || type === 'ipv6' || type === 'both' ? type : '';
}

function formatPackageSize(bytes) {
	var size = Number(bytes);
	if (!isFinite(size) || size <= 0)
		return '';
	if (size >= 1048576) {
		var mb = size / 1048576;
		return (mb >= 10 || Math.abs(mb - Math.round(mb)) < 0.05 ? mb.toFixed(0) : mb.toFixed(1)) + ' MB';
	}
	if (size >= 1024)
		return (size / 1024).toFixed(size >= 10240 ? 0 : 1) + ' KB';
	return Math.round(size) + ' B';
}

function optionName(node) {
	if (!node)
		return '';
	/* LuCI 24.10 renders form controls without a `name` attribute; the
	 * generated row keeps a stable data-name. Older LuCI used cbid names. */
	if (typeof node.closest === 'function') {
		var row = node.closest('.cbi-value[data-name]');
		if (row)
			return row.getAttribute('data-name') || '';
	}
	var name = typeof node.name === 'string' ? node.name : '';
	if (!name)
		return '';
	var parts = name.split('.');
	return parts[parts.length - 1];
}

/* Read the live editor value for one UCI option. The widget lives inside the
 * form, so an unsaved edit is only visible in the control itself. */
function controlValue(name) {
	if (typeof document === 'undefined' || !document.querySelector)
		return null;
	var row = document.querySelector('.cbi-value[data-name="' + name + '"]');
	var node = null;
	if (row)
		node = row.querySelector('input[type=checkbox], select');
	if (!node) {
		var nodes = document.querySelectorAll('#view input, #view select');
		for (var i = 0; i < nodes.length; i++) {
			if (optionName(nodes[i]) === name && nodes[i].type !== 'hidden' && !nodes[i].disabled) {
				node = nodes[i];
				break;
			}
		}
	}
	if (!node || node.disabled)
		return null;
	if (node.type === 'checkbox')
		return node.checked ? '1' : '0';
	return String(node.value);
}

function isPathOption(name) {
	return name === BYPASS_OPTION || name === IPTYPE_OPTION ||
		String(name || '').slice(-(BYPASS_OPTION.length + 1)) === '.' + BYPASS_OPTION ||
		String(name || '').slice(-(IPTYPE_OPTION.length + 1)) === '.' + IPTYPE_OPTION;
}

/* uci.changes() returns {cf_ip: [['set', sid, option, value], ...]} on 24.10.
 * Accept the equivalent section->option object shape as well; string matching
 * alone misses every structured operation and therefore Save-without-Apply. */
function changeTouchesPath(entry) {
	if (typeof entry === 'string')
		return isPathOption(entry);
	if (Array.isArray(entry))
		/* LuCI has emitted both [op, section, option, value] and
		 * [op, config, section, option, value]. Matching the option token is
		 * stable across those forms and never requires a fixed index. */
		return entry.some(function(part) { return isPathOption(part); });
	if (entry && typeof entry === 'object')
		return isPathOption(entry.option != null ? entry.option : entry.key);
	return false;
}

function pathChangeEntries(changes) {
	var entries = changes && changes.cf_ip;
	var found = [];
	if (!entries)
		return found;
	if (Array.isArray(entries)) {
		entries.forEach(function(entry) {
			if (changeTouchesPath(entry))
				found.push(entry);
		});
	}
	else if (typeof entries === 'object') {
		Object.keys(entries).forEach(function(section) {
			var record = entries[section];
			if (!record)
				return;
			if (Array.isArray(record)) {
				record.forEach(function(entry) {
					if (changeTouchesPath(entry))
						found.push(entry);
				});
			}
			else if (typeof record === 'object') {
				[ BYPASS_OPTION, IPTYPE_OPTION ].forEach(function(option) {
					if (Object.prototype.hasOwnProperty.call(record, option))
						found.push([ 'set', section, option, record[option] ]);
				});
			}
		});
	}
	return found;
}

function hasStagedPathChange(changes) {
	return pathChangeEntries(changes).length > 0;
}

function pathChangeSignature(changes) {
	try {
		return JSON.stringify(pathChangeEntries(changes));
	}
	catch (error) {
		return 'unserializable';
	}
}

function currentMeasurementPath(status) {
	if (!status || typeof status !== 'object')
		return null;
	if (Object.prototype.hasOwnProperty.call(status, 'measurementPathCurrent')) {
		var current = status.measurementPathCurrent;
		return current && typeof current === 'object' ? current : null;
	}
	if (Object.prototype.hasOwnProperty.call(status, 'measurementPath')) {
		var legacy = status.measurementPath;
		if (legacy && typeof legacy === 'object') {
			/* Older backends could mix last-run success into this field. With
			 * no current object, retain its diagnostic mode but not a proven
			 * claim about the present. */
			var cautious = {};
			Object.keys(legacy).forEach(function(key) { cautious[key] = legacy[key]; });
			cautious.proven = false;
			cautious.legacyEvidence = true;
			return cautious;
		}
	}
	return null;
}

function candidateScope(status, markCapability) {
	if (!status || typeof status !== 'object')
		status = {};
	var scope = Array.isArray(status.measurementScope) ? status.measurementScope : null;
	var fallback = false;
	var capabilityScope = markCapability && markCapability.applicability !== 'not_needed' &&
		markCapability.checkedScope && typeof markCapability.checkedScope === 'object'
		? markCapability.checkedScope : null;
	if (!scope || !scope.length) {
		scope = capabilityScope && Array.isArray(capabilityScope.addresses) ? capabilityScope.addresses : null;
	}
	if (!scope || !scope.length) {
		scope = Array.isArray(status.best_ips) ? status.best_ips : [];
		fallback = scope.length > 0;
	}
	var total = Number(status.measurement_input_count);
	if ((!isFinite(total) || total < 0) && capabilityScope)
		total = Number(capabilityScope.totalCount);
	var count = capabilityScope && Number.isFinite(Number(capabilityScope.checkedCount))
		? Math.max(scope.length, Number(capabilityScope.checkedCount)) : scope.length;
	var known = count > 0;
	var truncated = isFinite(total) && total > count;
	var incomplete = !!(capabilityScope && capabilityScope.scopeComplete === false);
	return {
		known: known,
		count: count,
		total: isFinite(total) && total >= 0 ? total : null,
		truncated: truncated,
		fallback: fallback,
		limited: fallback || truncated || incomplete || (known && total === null),
		label: known ? (truncated
			? _('Status contains only the first %s of %s measured input candidates; the remainder was truncated.').format(count, total)
			: fallback
				? _('Selected best IPs only (%s); this legacy fallback is not the complete measured candidate pool.').format(count)
				: incomplete
					? _('Checked scope: %s address(es); the complete candidate range is not confirmed.').format(count)
					: _('Recorded input scope: %s address(es).').format(count))
			: _('No recorded candidate scope; destination-sensitive checks remain unconfirmed.')
	};
}

function formatTime(value) {
	if (value === undefined || value === null || value === '')
		return '—';
	var seconds = Number(value);
	if (!isFinite(seconds) || seconds <= 0)
		return '—';
	return new Date(seconds * 1000).toLocaleString();
}

function reasonText(reason, markCapability) {
	if (reason === 'candidate_scope_pending')
		return _('Waiting for candidate scope confirmation. The actual candidate addresses are checked before measurement.');
	if (reason === 'socket_mark_not_enforceable') {
		if (markCapability && markCapability.component === 'absent' &&
			markCapability.applicability === 'candidate_verified')
			return _('A verified packet-mark exemption needs the required Mark component (`cloudflare-ip-mark-exec`). CFI does not claim a direct path yet.');
		if (markCapability && markCapability.component && markCapability.component !== 'absent')
			return _('A packet-mark exemption was found, but the installed component did not pass its execution preflight. Reinstalling is not recommended until the actual failure is resolved.');
		return _('A packet-mark exemption may exist, but CFI has not verified that the available measurement executables can enforce it. Missing components are only one possible cause.');
	}
	var labels = {
		direct_egress: _('Local output rules do not intercept HTTPS measurement traffic.'),
		identity_exempt: _('An existing socket-group exemption matches the measurement process.'),
		openclash_exempt_identity: _('An existing socket-group exemption matches the measurement process.'),
		candidate_scope_pending: _('Waiting for candidate scope confirmation. The actual candidate addresses are checked before measurement.'),
		local_output_interception_unresolved: _('Local output rules redirect HTTPS traffic and no existing exemption matches a measurement identity.'),
		legacy_iptables_interception: _('Legacy iptables rules redirect local HTTPS traffic. CFI does not change them.'),
		mark_execution_not_proven: _('The compatibility component is present, but the pinned CFST/HTTPS executables could not both apply and verify the packet mark. This is an execution/preflight failure, not proof that the package is absent.'),
		socket_mark_exempt: _('The pinned CFST and HTTPS measurement executables apply the verified socket mark and match the output exemption.'),
		identity_enforcement_failed: _('The measurement identity could not be applied, so no direct path is claimed.'),
		family_unusable: _('A measured address family has no direct route.'),
		firewall_inventory_unavailable: _('The firewall inventory is unavailable, so this run does not verify the direct path.'),
		rule_inventory_unreadable: _('The firewall inventory could not be read, so this run does not verify the direct path.'),
		measurement_path_rule_intervention: _('A previous run stopped because local rules could intercept the measurement traffic. Results and Hosts were left unchanged.'),
		measurement_path_intervention: _('A previous run stopped because local rules could intercept the measurement traffic. Results and Hosts were left unchanged.'),
		measurement_path_changed: _('Firewall or proxy rules changed during a previous run, so its results were not published.'),
		bypass_disabled: _('Proxy bypass is off. Transparent proxies may affect results.'),
		config_changed: _('That check was taken against another applied configuration. Check the candidate range again for the current settings.'),
		scope_incomplete: _('That check did not cover the whole candidate range, so it cannot prove the current path. Check again.'),
		scope_time_unknown: _('That check has no usable time, so its freshness cannot be established. Check again.'),
		scope_time_invalid: _('That check is dated in the future, so it cannot describe the current condition. Check again.'),
		evidence_stale: _('That check is older than the freshness limit. Its result is history only; check again before relying on it.'),
		evidence_incomplete: _('That check did not record the identity, mark or fingerprint its result depends on. Check again.'),
		record_invalid: _('The stored check result is damaged or has the wrong shape, so it is not evidence. Check again.')
	};
	return labels[reason] || _('The measurement path could not be classified.');
}

function mechanismText(mode) {
	switch (mode) {
	case 'native':     return _('Native direct connection');
	case 'identity':   return _('Process identity exemption');
	case 'mark':       return _('Traffic mark exemption');
	case 'combined':   return _('Combined direct mechanism');
	case 'unsupported': return _('Unsupported');
	case 'disabled':   return _('Disabled');
	default:           return _('Unknown');
	}
}

function familyText(path, family) {
	var ipType = normalizeIpType(path && path.ipType);
	/* Older current-path objects omitted ipType. In that case the presence of
	 * a family result is the only safe indication; do not assume IPv4-only for
	 * an IPv6 check. A missing ipType therefore remains "unreported". */
	if (ipType && ipType !== 'both' && ipType !== family)
		return _('Not enabled');
	var families = path && path.families && typeof path.families === 'object' ? path.families : {};
	var entry = families[family] || families[family === 'ipv4' ? 'ip4' : 'ip6'] || null;
	if (!entry)
		return ipType ? _('Not checked') : _('Not reported');
	var state = String(entry.state || entry.route || '').toLowerCase();
	if (state === 'direct')
		return path.proven === true ? _('Ready for the checked scope') : _('Route detected; path not proven');
	if (state === 'pending' || state === 'deferred' || state === 'uncertain' || state === '')
		return _('Waiting for candidate scope');
	if (state === 'blocked' || state === 'unusable' || state === 'unavailable' || state === 'none' ||
		state === 'tunnel' || state === 'drop' || state === 'reject')
		return _('Unavailable / unproven');
	return _('Unverified');
}

function proxyEnvironment(path) {
	if (!path)
		return _('Not identified');
	/* Prefer an explicit backend observation. A role derived from the matched
	 * identity is acceptable only for OpenClash's verified generator hint. */
	var explicit = path.proxyEnvironment || path.proxyPackage || path.proxy ||
		(path.identity && (path.identity.proxyEnvironment || path.identity.package));
	if (explicit && typeof explicit === 'object')
		explicit = explicit.name || explicit.displayName || explicit.id;
	if (explicit) {
		var name = String(explicit).toLowerCase();
		if (name === 'openclash' || name.indexOf('openclash') === 0)
			return 'OpenClash';
		return _('Not identified');
	}
	var role = path.identity && path.identity.role ? String(path.identity.role).toLowerCase() : '';
	var reason = path.reason ? String(path.reason).toLowerCase() : '';
	if (role === 'openclash' || role.indexOf('openclash-direct') === 0 ||
		reason.indexOf('openclash_exempt') === 0)
		return 'OpenClash';
	return _('Not identified');
}

function markPhaseTitle(phase) {
	switch (String(phase || '')) {
	case 'queued': return _('Waiting to repair Mark component');
	case 'waiting_lock': return _('Waiting for the package and measurement lock');
	case 'downloading': return _('Downloading Mark package');
	case 'verifying': return _('Verifying installation package');
	case 'installing': return _('Installing Mark package');
	case 'rechecking': return _('Component installed, rechecking direct conditions');
	case 'done': return _('Component installed and direct path proven');
	case 'recheck_failed': return _('Component installed, direct conditions not yet passed');
	case 'failed': return _('Component installation did not complete');
	case 'canceled': return _('Component installation canceled');
	default: return _('Unknown installation task state');
	}
}

function markComponentText(value) {
	switch (String(value || 'unknown')) {
	case 'absent': return _('Not installed');
	case 'installed': return _('Installed');
	case 'incompatible': return _('Incompatible version or architecture');
	case 'preflight_failed': return _('Installed, execution preflight failed');
	case 'incomplete': return _('Installation incomplete');
	default: return _('Unknown');
	}
}

function markApplicabilityText(value) {
	switch (String(value || 'unknown')) {
	case 'not_needed': return _('Not needed for the current direct path');
	case 'pending_scope': return _('Waiting for candidate scope confirmation');
	case 'candidate_verified': return _('Candidate Mark path statically verified');
	case 'unsupported': return _('Not applicable to this unsupported path');
	default: return _('Unknown');
	}
}

function markErrorText(code) {
	var labels = {
		configuration_pending: _('Unapplied UCI changes are present. Save and apply all settings before installing; CFI did not submit the editor draft.'),
		candidate_scope_pending: _('The actual candidate scope is not confirmed yet. Wait for candidate scope confirmation before installing.'),
		path_not_candidate_verified: _('The current Mark path has not passed static candidate verification. Installation is not recommended.'),
		confirmation_expired: _('The installation confirmation expired or was already used. Get the current package information and confirm again.'),
		install_already_running: _('A component installation task is already running. Its real status has been restored below.'),
		busy: _('The package manager, measurement or writer lock is busy. Wait for it to become idle before retrying.'),
		source_unavailable: _('The verified package source is unavailable. Check connectivity and use the manual instructions if needed; no installation was started.'),
		source_signature_invalid: _('The package source signature could not be trusted. CFI will not offer an automatic installation from it.'),
		no_matching_package: _('There is no trusted matching package for this system yet. Use the manual instructions or wait for a compatible release.'),
		abi_incompatible: _('The available package does not match the router component ABI. Do not force-install it.'),
		insufficient_space: _('There is not enough free space for the package and temporary download. Free space before retrying.'),
		download_failed: _('The component download failed. No successful installation is claimed; retry when the source is reachable.'),
		package_hash_mismatch: _('The downloaded package hash did not match the verified metadata. The package was rejected.'),
		package_signature_invalid: _('The downloaded package signature is invalid. The package was rejected.'),
		package_arch_mismatch: _('The package architecture does not match this router. Installation was refused.'),
		package_version_mismatch: _('The installed or downloaded component version does not match the verified package. Check the version before retrying.'),
		package_manager_failed: _('The native package manager returned an error. Inspect its exit code and package state before retrying; CFI does not claim a rollback.'),
		installed_version_mismatch: _('The package manager finished, but the expected installed version could not be confirmed. Check the package state before retrying.'),
		path_not_proven: _('The package is installed, but the current direct path or execution preflight has not passed. This is not a green direct-connection success.'),
		trust_anchor_invalid: _('The trusted package signing key or feed configuration is invalid. Automatic installation is disabled.'),
		platform_unsupported: _('This OpenWrt platform, package format or architecture is not supported by the verified component.'),
		runtime_unsafe: _('The component runtime directory or backend environment failed its safety checks. Automatic installation is disabled.'),
		cancellation_unavailable: _('Cancellation is only available while the task is queued or waiting for a lock. Package transactions already running cannot be killed from this page.'),
		confirmation_invalid: _('The installation confirmation is no longer valid. Fetch current package information and start again.'),
		path_changed: _('The path or configuration changed before installation. The task stopped without treating old evidence as current.'),
		invalid_request: _('The backend rejected the installation request. Reload the page and try again.'),
		no_install_task: _('No installation task is available to cancel.'),
		mark_path_check_failed: _('Candidate range check failed'),
		mark_path_check_timeout: _('Candidate range check timed out'),
		mark_rpc_unavailable: _('The CFI backend RPC is unavailable. Reload the page and try again.'),
		mark_rpc_timeout: _('The component request timed out. Read the task status before retrying, because a timeout does not prove that the backend operation stopped.'),
		mark_rpc_failed: _('The component operation could not be completed. Read the current task and package state before retrying.')
	};
	return labels[code] || _('The component operation failed. Inspect the technical code and package state before retrying.');
}

function markTaskReason(task, capability, path) {
	var reasons = [];
	if (task && task.errorCode)
		reasons.push(markErrorText(task.errorCode));
	var pathReason = path && path.reason ? reasonText(path.reason, capability) : '';
	if (pathReason && reasons.indexOf(pathReason) < 0)
		reasons.push(pathReason);
	if (!reasons.length)
		reasons.push(_('Read the current path status and execution preflight before relying on this component.'));
	return reasons.join(' ');
}

/* Lightweight measurement path widget. Rechecking calls the same read-only
 * status RPC: it never starts CFST, rewrites firewall state or touches the
 * saved optimization result. */
function buildDirectPathStatus(initialStatus, initialError, initialChanges, applied, initialLastRun) {
	var status = initialStatus && typeof initialStatus === 'object' ? initialStatus : {};
	var path = currentMeasurementPath(status);
	var error = initialError || null;
	var lastRun = initialLastRun || null;
	var changes = initialChanges || {};
	var changesKnown = !!initialChanges && typeof initialChanges === 'object' && !Array.isArray(initialChanges);
	var appliedAtCheck = {
		bypass: applied.bypass === '0' ? '0' : '1',
		ipType: normalizeIpType(applied.ipType) || 'ipv4'
	};
	var requestSequence = 0;
	var checking = false;
	var capability = status.markCapability && typeof status.markCapability === 'object'
		? status.markCapability : null;
	var task = extractStatusTask(status);
	var markInfo = null;
	var infoState = 'idle';
	var scopeChecking = false;
	var scopeError = null;
	var infoError = null;
	var infoSequence = 0;
	var installSequence = 0;
	var showManualInstructions = false;
	var installUncertain = false;
	var installSubmitting = false;
	var cancelSubmitting = false;
	var taskCompleting = false;
	var pollTimer = null;
	var pollGeneration = 0;
	var polling = false;
	var pollInFlightGeneration = 0;
	var pollFailures = 0;
	var pollError = null;
	var pollNotified = false;
	var restoreStarted = false;
	var diagnosticsOpen = false;
	var destroyed = false;
	var changeQuerySequence = 0;
	var changeTimer = null;
	var node = E('div', { 'class': 'cfi-direct-path-status', 'role': 'status' });

	function extractStatusTask(value) {
		if (!value || typeof value !== 'object')
			return null;
		var candidate = value.markTask || value.markInstallTask ||
			(value.markTaskStatus && value.markTaskStatus.task) || null;
		return candidate && typeof candidate === 'object' && candidate.taskId ? candidate : null;
	}

	function taskActive(value) {
		return !!value && MARK_ACTIVE_PHASES.indexOf(String(value.phase || '').toLowerCase()) >= 0;
	}

	function bypassOn() {
		var value = controlValue(BYPASS_OPTION);
		if (value !== null)
			return value === '1';
		return appliedAtCheck.bypass === '1';
	}

	function pending() {
		/* Path evidence is invalidated only by path-relevant edits. Installation
		 * has a stricter global UCI guard in installationPending(). */
		if (hasStagedPathChange(changes))
			return true;
		if (!changesKnown)
			return true;
		var bypass = controlValue(BYPASS_OPTION);
		var ipType = normalizeIpType(controlValue(IPTYPE_OPTION));
		if (bypass !== null && bypass !== appliedAtCheck.bypass)
			return true;
		if (ipType && ipType !== appliedAtCheck.ipType)
			return true;
		return false;
	}

	function installationPending() {
		/* The backend rejects every unapplied cf_ip change, not just the two
		 * options that affect this path. Editor-only changes are also visible
		 * through the live controls for bypass/IP type; save before install. */
		if (hasChangeContent(changes))
			return true;
		if (!changesKnown)
			return true;
		return pending();
	}

	function changesMatchBefore(before) {
		var after = {
			bypass: controlValue(BYPASS_OPTION),
			ipType: controlValue(IPTYPE_OPTION)
		};
		return before.bypass === after.bypass && before.ipType === after.ipType;
	}

	function refreshChanges() {
		if (typeof uci.changes !== 'function' || destroyed)
			return Promise.resolve();
		var sequence = ++changeQuerySequence;
		return uci.changes().then(function(latest) {
			if (destroyed || sequence !== changeQuerySequence)
				return;
			changes = latest && typeof latest === 'object' ? latest : null;
			changesKnown = !!latest && typeof latest === 'object' && !Array.isArray(latest);
			render();
		}).catch(function() {
			if (!destroyed && sequence === changeQuerySequence) {
				changesKnown = false;
				render();
			}
		});
	}

	function scheduleChangesRefresh() {
		if (changeTimer !== null)
			return;
		var setTimeoutImpl = typeof window !== 'undefined' && window && window.setTimeout ? window.setTimeout : setTimeout;
		changeTimer = setTimeoutImpl(function() {
			changeTimer = null;
			refreshChanges();
		}, 120);
	}

	function scopeRows() {
		var scope = candidateScope(status, capability);
		var rows = [[ _('Checked candidate scope'), scope.label ]];
		var scopeInfo = capability && capability.checkedScope;
		var source = status && status.measurementScopeSource;
		if (source)
			rows.push([ _('Range source'), source === 'path_check'
				? _('Explicit candidate range check')
				: _('Last completed optimisation run') ]);
		if (scopeInfo && scopeInfo.checkedAt)
			rows.push([ _('Range checked at'), formatTime(scopeInfo.checkedAt) ]);
		if (scopeInfo && scopeInfo.scopeId)
			rows.push([ _('Range identifier'), String(scopeInfo.scopeId).slice(0, 16) ]);
		if (scopeInfo && scopeInfo.stale === true)
			rows.push([ _('Range freshness'), _('Expired. Check the candidate range again before repairing the Mark component.') ]);
		rows.push([ _('Current configuration'), _('UCI applied basis: bypass_proxy=%s, ip_type=%s. The status check is evidence for this basis only.')
			.format(appliedAtCheck.bypass, appliedAtCheck.ipType) ]);
		rows.push([ _('Future candidates'), _('The next run may probe a different candidate set. Recheck after Apply and before relying on whole-run readiness; this record does not prove every future candidate.') ]);
		return rows;
	}

	function headline() {
		if (checking)
			return { title: _('Checking measurement path'), desc: _('Reading the local network rules'), tone: 'is-checking', icon: '\u2026' };
		if (!bypassOn()) {
			if (pending())
				return { title: _('Settings not applied'), desc: _('Save and apply, then verify again'), tone: 'is-pending', icon: '!' };
			return { title: _('Proxy bypass is disabled'), desc: _('Measurements may be affected by a transparent proxy'), tone: 'is-off', icon: '\u2013' };
		}
		if (pending())
			return { title: _('Settings not applied'), desc: _('Save and apply, then verify again'), tone: 'is-pending', icon: '!' };
		if (task && task.phase === 'rechecking')
			return { title: _('Component installed, rechecking direct conditions'), desc: _('This is not a direct-path success yet'), tone: 'is-checking', icon: '\u2026' };
		if (taskActive(task))
			return { title: markPhaseTitle(task.phase), desc: _('Package download and installation use the verified backend task; do not close the page to assume completion.'), tone: 'is-checking', icon: '\u2026' };
		if (task && task.phase === 'recheck_failed' && !(path && path.proven === true))
			return { title: _('Component installed, direct conditions not yet passed'), desc: markTaskReason(task, capability, path), tone: 'is-warning', icon: '!' };
		if (task && task.phase === 'done' && !(path && path.proven === true))
			return { title: _('Component installed, confirming current direct path'), desc: _('No success is shown until the current path status is read back'), tone: 'is-checking', icon: '\u2026' };
		if (error && error.code === 'busy')
			return { title: _('Another CFI task is running'), desc: _('Wait for the current task to finish, then check again'), tone: 'is-pending', icon: '!' };
		if (error)
			return { title: _('Unable to read the measurement path status'), desc: _('Check again'), tone: 'is-error', icon: '?' };
		if (capability && capability.applicability === 'pending_scope' &&
			(!path || path.reason === 'candidate_scope_pending'))
			return { title: _('Waiting for candidate scope confirmation'), desc: reasonText('candidate_scope_pending', capability), tone: 'is-idle', icon: '\u2026' };
		if (path && path.state === 'suspected')
			return { title: _('Measurement path blocked'), desc: reasonText(path.reason, capability), tone: 'is-warning', icon: '!' };
		if (!path || !path.mode)
			return { title: _('Not tested yet'), desc: _('No measurement path test has been run. Testing is required before a direct path can be confirmed.'), tone: 'is-idle', icon: '?' };
		if (path.mode === 'disabled')
			return { title: _('Proxy bypass is disabled'), desc: _('Measurements may be affected by a transparent proxy'), tone: 'is-off', icon: '\u2013' };
		if (path.proven === true) {
			var scope = candidateScope(status, capability);
			/* The path view is rebuilt from the stored diagnostic, so "proven"
			 * describes the check that was actually run, not the current ruleset.
			 * Say so instead of claiming a live confirmation. */
			var checkedText = path.checkedAt ? formatTime(path.checkedAt) : _('an earlier check');
			return {
				title: scope.limited ? _('Checked path ready; full candidate range pending')
					: _('Direct conditions passed at the last check'),
				desc: scope.limited
					? _('Only the recorded scope and applied configuration were checked; future candidates need confirmation')
					: path.evidence === 'stored'
						? _('Checked %s against the stored scope. Recheck to confirm the current rules and routes.').format(checkedText)
						: _('The checked network scope can attempt a direct measurement; the next candidate set is still confirmed before running'),
				tone: scope.limited ? 'is-pending' : 'is-ready', icon: scope.limited ? '!' : '\u2713'
			};
		}
		return { title: _('No trustworthy direct path yet'), desc: _('CFI will not publish results without a trustworthy direct path'), tone: 'is-warning', icon: '!' };
	}

	function factRows() {
		/* Exactly four core facts, in the order the operator scans them. */
		return [
			[ _('Proxy environment'), proxyEnvironment(path) ],
			[ _('Direct path mechanism'), mechanismText(path.mode) ],
			[ 'IPv4', familyText(path, 'ipv4') ],
			[ 'IPv6', familyText(path, 'ipv6') ]
		];
	}

	function detailRows() {
		var rows = [];
		if (path && path.mode)
			rows.push([ _('Direct path mechanism'), String(path.mode) + (path.reason ? ' \u00b7 ' + path.reason : '') ]);
		rows.push([ _('Reason'), task && task.errorCode ? markErrorText(task.errorCode) : reasonText(path && path.reason, capability) ]);
		if (path && path.identity && typeof path.identity === 'object') {
			var identity = [];
			if (path.identity.uid !== undefined && path.identity.uid !== null)
				identity.push(String(path.identity.uid));
			if (path.identity.gid !== undefined && path.identity.gid !== null)
				identity.push(String(path.identity.gid));
			if (identity.length)
				rows.push([ _('Socket group exemption'), identity.join(':') ]);
		}
		if (path && path.socketMark && typeof path.socketMark === 'object' &&
			typeof path.socketMark.value === 'number') {
			rows.push([ _('Socket mark'), String(path.socketMark.value) +
				(path.socketMark.mask === undefined || path.socketMark.mask === null ? '' :
					'/' + String(path.socketMark.mask)) ]);
		}
		if (path && path.fingerprint)
			rows.push([ _('Path fingerprint'), String(path.fingerprint).slice(0, 16) ]);
		rows.push([ _('Checked configuration basis'), BYPASS_OPTION + '=' + appliedAtCheck.bypass + ', ' + IPTYPE_OPTION + '=' + appliedAtCheck.ipType ]);
		rows.push([ _('Configuration state'), pending() ? _('Unsaved or unapplied changes are present; the path facts below are not for those drafts and component installation is disabled') : _('No unapplied UCI changes detected; editor drafts must still be saved before installation') ]);
		if (capability) {
			rows.push([ _('Compatibility component'), markComponentText(capability.component) ]);
			rows.push([ _('Mark applicability'), markApplicabilityText(capability.applicability) ]);
			if (capability.installedVersion)
				rows.push([ _('Installed component version'), String(capability.installedVersion) ]);
			if (capability.compatibleVersion)
				rows.push([ _('Matching component version'), String(capability.compatibleVersion) ]);
			if (capability.architecture || capability.packageFormat)
				rows.push([ _('Architecture / package format'), [ capability.architecture, capability.packageFormat ].filter(Boolean).join(' / ') ]);
		}
		if (task && task.taskId) {
			rows.push([ _('Install task'), String(task.taskId) ]);
			rows.push([ _('Task phase'), markPhaseTitle(task.phase) ]);
			if (task.managerRc !== undefined && task.managerRc !== null && task.managerRc !== 0)
				rows.push([ _('Package manager exit code'), String(task.managerRc) ]);
		}
		scopeRows().forEach(function(row) { rows.push(row); });
		rows.push([ _('Measurement executor'), _('CFST, HTTPS verification, Reuse, Adaptive and Rill sampling share one measurement execution context.') ]);
		if (lastRun && lastRun.mode) {
			rows.push([ _('Last measurement run'), mechanismText(lastRun.mode) +
				(lastRun.proven === true ? ' \u00b7 ' + _('proven then') : ' \u00b7 ' + _('not proven')) +
				(lastRun.checkedAt ? ' \u00b7 ' + formatTime(lastRun.checkedAt) : '') ]);
			rows.push([ _('Last-run meaning'), _('Describes the most recent measurement run only; it is not evidence for the current conditions.') ]);
		}
		if (path && path.checkedAt)
			rows.push([ _('Last checked'), formatTime(path.checkedAt) ]);
		return rows;
	}

	function keyValue(rows, className) {
		var list = E('div', { 'class': className });
		rows.forEach(function(row) {
			list.appendChild(E('div', { 'class': className + '-key' }, row[0]));
			list.appendChild(E('div', { 'class': className + '-value' }, row[1]));
		});
		return list;
	}

	function applyCapability(next) {
		if (!next || typeof next !== 'object')
			return;
		if (next.markCapability && typeof next.markCapability === 'object')
			capability = next.markCapability;
		else
			capability = Object.assign({}, capability || {}, next);
	}

	function packageMetadata() {
		var info = markInfo || {};
		return (info.package && typeof info.package === 'object') ? info.package :
			(capability && capability.package && typeof capability.package === 'object' ? capability.package : {});
	}

	function manualMetadata() {
		var info = markInfo || {};
		return (info.manualInstructions && typeof info.manualInstructions === 'object') ? info.manualInstructions :
			(capability && capability.manualInstructions && typeof capability.manualInstructions === 'object'
				? capability.manualInstructions : {});
	}

	function isCandidate() {
		return !!capability && capability.applicability === 'candidate_verified';
	}

	function scopeStale() {
		return !!(capability && capability.checkedScope && capability.checkedScope.stale === true);
	}

	function scopeCheckedAt() {
		var at = capability && capability.checkedScope ? Number(capability.checkedScope.checkedAt) : NaN;
		return isFinite(at) && at > 0 ? at : null;
	}

	/* "Never checked" and "checked but expired" are different states: only the
	 * second one may be described as checking *again*. */
	function scopeNeverChecked() {
		return scopeCheckedAt() === null &&
			(!capability || !capability.checkedScope || !capability.checkedScope.scopeId);
	}

	/* A checked range is the only thing that authorises the required Mark
	 * component, so "no range", "range expired" and "range rejected" all keep
	 * the non-measuring check reachable. Unsupported or unneeded conditions never
	 * ask for a check. */
	function needsScopeCheck() {
		if (!capability)
			return false;
		var applicability = capability.applicability;
		if (applicability === 'not_needed' || applicability === 'unsupported')
			return false;
		/* pending_scope is authoritative on its own: a contradictory
		 * "complete" checked scope must not hide the check action. */
		if (applicability === 'pending_scope')
			return true;
		var scope = capability.checkedScope;
		if (scope && scope.scopeComplete === true && scope.stale !== true)
			return false;
		return true;
	}

	function showScopeAction() {
		return !(task && taskActive(task)) && needsScopeCheck();
	}

	function rawEligible() {
		return isCandidate() && capability.installEligible === true &&
			capability.component === 'absent' && capability.platformSupported !== false &&
			capability.packageAvailability !== 'unavailable';
	}

	function locked() {
		return checking || installSubmitting || cancelSubmitting || taskCompleting ||
			(task && taskActive(task));
	}

	function translatedFailure(error, fallbackCode) {
		var code = error && (error.code || error.errorCode || error.message);
		return markErrorText(code || fallbackCode);
	}

	function notifyFailure(title, error) {
		if (destroyed || node.isConnected === false || !pageVisible())
			return;
		if (typeof ui === 'undefined' || !ui || typeof utils.noticeError !== 'function')
			return;
		utils.noticeError(title, translatedFailure(error), error);
	}

	function actionButton(label, className, handler, disabled, busyLabel) {
		var button = E('button', {
			'type': 'button',
			'class': 'cbi-button ' + (className || ''),
			'aria-busy': busyLabel ? 'true' : 'false'
		}, busyLabel || label);
		button.disabled = !!disabled;
		button.addEventListener('click', handler);
		return button;
	}

	function manualInstructionsNode() {
		var manual = manualMetadata();
		var pkg = manual.package || MARK_PACKAGE_NAME;
		var feed = manual.feedBase || packageMetadata().sourceBase || '';
		var format = manual.format || capability.packageFormat || packageMetadata().format || '';
		var version = packageMetadata().version || capability.compatibleVersion || '';
		var rows = [
			E('p', {}, _('Repair with the router\'s native package manager: install or reinstall only the matching package from the trusted feed; do not bypass signature or architecture checks.')),
			E('div', { 'class': 'cfi-mark-manual-meta' }, [
				E('div', {}, [ E('strong', {}, _('Component') + ': '), pkg ]),
				version ? E('div', {}, [ E('strong', {}, _('Version') + ': '), String(version) ]) : '',
				format ? E('div', {}, [ E('strong', {}, _('Package format') + ': '), String(format) ]) : '',
				feed ? E('div', {}, [ E('strong', {}, _('Verified feed base') + ': '), String(feed) ]) : ''
			]),
			E('p', { 'class': 'cfi-direct-path-note' }, _('After using the native package manager, return here and choose Recheck direct conditions. Installing the package alone does not prove the direct path.'))
		];
		return E('div', { 'class': 'cfi-mark-manual' }, rows);
	}

	function buildMarkArea() {
		var active = task && taskActive(task);
		if (!bypassOn() || (error && !active) || checking)
			return null;
		/* A proven Native/Identity path means the Mark component is not
		 * needed for this scope: an older install failure or a stale package
		 * lookup must not take over the current status. */
		var pathSettled = path && path.proven === true &&
			(path.mode === 'native' || path.mode === 'identity');
		var component = capability && capability.component;
		var installedLike = [ 'installed', 'preflight_failed', 'incomplete', 'incompatible' ].indexOf(component) >= 0;
		if (pathSettled && !active && !installedLike)
			return null;
		var failedTask = task && [ 'failed', 'canceled', 'recheck_failed' ].indexOf(task.phase) >= 0;
		var showTask = !!task && (active || failedTask || task.phase === 'rechecking');
		var showInstalled = installedLike;
		var showCandidate = isCandidate() && path && path.proven !== true && !scopeStale() && !installedLike;
		/* A missing or expired checked range is its own state. Rendering it as
		 * "component needed" would be wrong, and returning early here is what
		 * previously made the "check candidate range" button unreachable on a
		 * first installation. */
		var showScope = showScopeAction() && !showCandidate && !active && !pathSettled && !installedLike;
		/* The task owns the card once it is active or has a terminal result.
		 * A package lookup captured before repair must not leave a stale
		 * "component needed" card on screen after the component is installed. */
		var showInfo = !installedLike && (infoState !== 'idle' || !!infoError) && !(path && path.proven === true);
		if (!showTask && !showCandidate && !showScope && !showInfo && !installUncertain && !showInstalled)
			return null;

		var title = '';
		var desc = '';
		var tone = 'is-mark';
		if (installSubmitting) {
			title = _('Submitting installation confirmation');
			desc = _('Only the confirmation token is sent; no UCI draft or package path is submitted.');
		}
		else if (installUncertain) {
			title = _('Installation request result unknown');
			desc = _('Reading the real task state. Do not confirm another installation until the task is known.');
			tone = 'is-warning';
		}
		else if (active) {
			title = markPhaseTitle(task.phase);
			desc = task.phase === 'rechecking'
				? _('The package is installed. CFI is checking the actual execution and current path; direct success is not shown yet.')
				: _('No percentage is shown unless the backend reports verified byte progress. You may leave this page; the backend task continues.');
		}
		else if (task && task.phase === 'recheck_failed') {
			title = _('Component installed, direct conditions not yet passed');
			desc = markTaskReason(task, capability, path);
			tone = 'is-warning';
		}
		else if (task && task.phase === 'failed') {
			title = _('Component installation did not complete');
			desc = markTaskReason(task, capability, path);
			tone = 'is-error';
		}
		else if (task && task.phase === 'canceled') {
			title = _('Component installation canceled');
			desc = _('The backend task was canceled before the package transaction completed. Check the package state before retrying.');
		}
		else if (capability && capability.component === 'installed') {
			var installedVersion = capability.installedVersion ||
				(capability.componentDetail && capability.componentDetail.installedVersion) || '';
			title = _('Mark component installed');
			desc = installedVersion
				? _('Version %s. Execution preflight passed; the component is present, but the current direct path is still checked separately.').format(installedVersion)
				: _('Execution preflight passed; the component is present, but the current direct path is still checked separately.');
		}
		else if (capability && capability.component === 'incomplete') {
			title = _('Mark component installation incomplete');
			desc = _('Package files or the compatibility manifest are missing or unreadable. Repair the package from the trusted feed before retrying.');
			tone = 'is-warning';
		}
		else if (showScope) {
			var checkedAt = scopeCheckedAt();
			var neverChecked = scopeNeverChecked();
			title = neverChecked ? _('Candidate range not checked yet')
				: (scopeStale() ? _('Last candidate range check is out of date')
					: _('Waiting for candidate scope confirmation'));
			desc = neverChecked
				? _('Establish the candidate range first: the check reads the enabled candidate sources and inspects this router\'s rules and routes only. It does not run a speed test and installs nothing.')
				: (scopeStale()
					? _('The candidate range was last checked at %s. Check it again before repairing the Mark component.')
						.format(checkedAt ? formatTime(checkedAt) : _('an unknown time'))
					: _('Checking the candidate range reads the enabled candidate sources and inspects this router\'s rules and routes only. It does not run a speed test and installs nothing.'));
			tone = (neverChecked || !scopeStale()) ? 'is-idle' : 'is-pending';
		}
		else if (infoState === 'loading') {
			title = _('Checking repair package');
			desc = _('Reading the trusted feed for a matching Mark package. No package transaction has started.');
		}
		else if (infoError) {
			title = _('Repair package unavailable');
			desc = translatedFailure(infoError);
			tone = 'is-warning';
		}
		else if (capability && capability.component === 'preflight_failed') {
			title = _('Component installed, execution preflight failed');
			desc = markTaskReason(null, capability, path);
			tone = 'is-warning';
		}
		else if (capability && capability.component === 'incompatible') {
			title = _('Mark component incompatible');
			desc = markComponentText(capability.component) + '. ' + markTaskReason(null, capability, null);
			tone = 'is-warning';
		}
		else {
			title = _('Mark component missing');
			desc = _('The current network has a candidate traffic-mark exemption. The required dependency `cloudflare-ip-mark-exec` appears missing or damaged; repair it from the trusted feed. Repairing it does not by itself prove the direct path.');
		}

		var heading = E('div', { 'class': 'cfi-mark-heading' }, [
			E('div', { 'class': 'cfi-mark-title' }, title),
			E('div', { 'class': 'cfi-mark-desc' }, desc)
		]);
		var statusLine = E('div', {
			'class': 'cfi-mark-phase',
			'role': 'status',
			'aria-live': 'polite'
		}, active ? markPhaseTitle(task.phase) : (infoState === 'loading' ? _('Checking repair package…') : ''));
		var actions = [];
		var anyPending = installationPending();
		if (anyPending)
			actions.push(E('span', { 'class': 'cfi-mark-pending' }, _('Settings not applied. Save and apply all UCI changes before installing; LuCI Save and Apply remain available.')));

		if (rawEligible() && !active && !(task && task.installed === true) &&
			!(task && [ 'recheck_failed', 'rechecking', 'done' ].indexOf(task.phase) >= 0)) {
			actions.push(actionButton(
				infoState === 'loading' ? _('Checking repair package…') : _('Repair Mark component'),
				'cbi-button-action cfi-mark-install-button',
				requestInstallInfo,
				anyPending || locked() || infoState === 'loading' || installUncertain,
				infoState === 'loading' ? _('Checking repair package…') : ''
			));
		}
		else if (capability && capability.component === 'installed') {
			var installedVersion = capability.installedVersion ||
				(capability.componentDetail && capability.componentDetail.installedVersion) || '';
			title = _('Mark component installed');
			desc = installedVersion
				? _('Version %s. Execution preflight passed; the component is present, but the current direct path is still checked separately.').format(installedVersion)
				: _('Execution preflight passed; the component is present, but the current direct path is still checked separately.');
		}
		else if (capability && capability.component === 'incomplete') {
			title = _('Mark component installation incomplete');
			desc = _('Package files or the compatibility manifest are missing or unreadable. Repair the package from the trusted feed before retrying.');
			tone = 'is-warning';
		}
		else if (showScope) {
			/* No usable checked range exists yet, so installation cannot be
			 * authorised. Offer the non-measuring check instead of asking for
			 * SSH or a full speed test. */
			actions.push(actionButton(scopeChecking ? _('Checking candidate range…')
					: (!scopeNeverChecked() && scopeStale() ? _('Check candidate range again') : _('Check candidate range')),
				'cbi-button-action cfi-mark-scope-button', checkCandidateScope,
				anyPending || locked() || scopeChecking || installUncertain,
				scopeChecking ? _('Checking candidate range…') : ''));
		}
		/* No generic "get information" action: a missing default dependency
		 * shows a concrete repair hint below, and only an eligible repair
		 * package offers the explicit repair action above. */

		var sourceErrorCode = infoError && (infoError.code || infoError.errorCode);
		var showManual = isCandidate() && [ 'absent', 'incompatible', 'incomplete', 'preflight_failed' ].indexOf(capability.component) >= 0 &&
			!active && (capability.packageAvailability === 'unavailable' ||
				(sourceErrorCode && [ 'no_matching_package', 'source_unavailable', 'source_signature_invalid',
					'abi_incompatible', 'trust_anchor_invalid', 'platform_unsupported' ].indexOf(sourceErrorCode) >= 0));
		var showMissingHint = isCandidate() && capability.component === 'absent' && !rawEligible() && !active;
		if (showManual)
			actions.push(actionButton(showManualInstructions ? _('Hide repair instructions') : _('Repair instructions'),
				'', function() { showManualInstructions = !showManualInstructions; render(); }, false));

		if (showMissingHint && !showManual)
			actions.push(E('span', { 'class': 'cfi-mark-pending' }, _('Repair with the router package manager: install or reinstall `cloudflare-ip-mark-exec` from the trusted feed, then run Recheck direct conditions.')));

		if (task && (task.phase === 'queued' || task.phase === 'waiting_lock')) {
			actions.push(actionButton(cancelSubmitting ? _('Canceling…') : _('Cancel before package transaction'),
				'cbi-button-reset', cancelInstall, cancelSubmitting || taskCompleting,
				cancelSubmitting ? _('Canceling…') : ''));
		}
		if ((task && [ 'recheck_failed', 'failed', 'canceled', 'done' ].indexOf(task.phase) >= 0) ||
			(capability && [ 'absent', 'preflight_failed', 'incompatible', 'incomplete' ].indexOf(capability.component) >= 0)) {
			actions.push(actionButton(_('Recheck direct conditions'), '', recheck, locked(),
				checking ? _('Checking…') : ''));
		}
		if (installUncertain)
			actions.push(actionButton(_('Read installation task status'), '', function() { restoreTask(true); }, polling));

		var size = formatPackageSize(packageMetadata().sizeBytes || capability.package && capability.package.sizeBytes);
		if (rawEligible() && !active)
			actions.push(E('span', { 'class': 'cfi-mark-size' }, _('Mark package size · %s').format(size || _('Size unknown'))));

		var children = [ heading, statusLine ];
		if (actions.length)
			children.push(E('div', { 'class': 'cfi-mark-actions' }, actions));
		if (scopeError) {
			children.push(E('p', { 'class': 'cfi-direct-path-note' }, scopeError === 'busy'
				? _('Another CFI task is running') + ' \u2014 ' + _('Wait for the current task to finish, then check again')
				: _('Candidate range check failed: %s').format(scopeError)));
		}
		if (showManual && showManualInstructions)
			children.push(manualInstructionsNode());
		if (infoError && sourceErrorCode && sourceErrorCode !== 'no_matching_package')
			children.push(E('p', { 'class': 'cfi-direct-path-note' }, String(sourceErrorCode)));
		return E('div', { 'class': 'cfi-mark-install cfi-mark-' + tone }, children);
	}

	function build() {
		var state = headline();
		var children = [];
		var recheckButton = null;
		/* One primary status only. When the checked scope needs the required Mark
		 * component, that card is the status; the generic "no trustworthy path"
		 * heading is not repeated above it. */
		var markPrimary = bypassOn() && !checking && !error &&
			!(path && path.proven === true) &&
			((status && status.markPath && status.markPath.state === 'needs_component') ||
				(capability && capability.applicability === 'candidate_verified') ||
				showScopeAction());
		if (!markPrimary)
			children.push(E('div', { 'class': 'cfi-direct-path-state ' + state.tone }, [
				E('span', { 'class': 'cfi-direct-path-icon', 'aria-hidden': 'true' }, state.icon),
				E('div', { 'class': 'cfi-direct-path-heading' }, [
					E('div', { 'class': 'cfi-direct-path-title' }, state.title),
					E('div', { 'class': 'cfi-direct-path-desc' }, state.desc)
				])
			]));

		var facts = (!checking && bypassOn() && path && path.mode && !error) ? factRows() : [];
		if (facts.length) {
			if (pending())
				children.push(E('p', { 'class': 'cfi-direct-path-note' }, _('Values below describe the saved configuration, not unsaved changes.')));
			children.push(keyValue(facts, 'cfi-direct-path-fact'));
		}

		/* The installation action follows the four summary facts and precedes
		 * the collapsed diagnostics. */
		var markArea = buildMarkArea();
		if (markArea)
			children.push(markArea);

		var details = (!checking && bypassOn() &&
			((path && (path.mode || path.state === 'suspected')) || (lastRun && lastRun.mode))) ? detailRows() : [];
		if (details.length) {
			var detailsNode = E('details', { 'class': 'cfi-direct-path-details cfi-error-details' }, [
				E('summary', {}, _('Measurement diagnostics')),
				E('div', { 'class': 'cfi-direct-path-details-body cfi-tech-panel cfi-tech-stack' }, [
					keyValue(details, 'cfi-direct-path-fact'),
					E('p', { 'class': 'cfi-direct-path-note' }, _('Direct-condition checks cover local OUTPUT rules and routing only; they do not prove an end-to-end direct connection or provide evidence for the current measurement run.'))
				])
			]);
			detailsNode.open = diagnosticsOpen;
			detailsNode.addEventListener('toggle', function() { diagnosticsOpen = !!detailsNode.open; });
			children.push(detailsNode);
		}

		if (bypassOn() && !checking) {
			recheckButton = E('button', {
				'type': 'button',
				'class': 'cbi-button cfi-direct-path-recheck'
			}, (!error && !(task && task.phase) && !(path && path.mode)) ? _('Start test') : _('Check again'));
			recheckButton.disabled = locked();
			recheckButton.addEventListener('click', recheck);
		}
		children.push(E('div', { 'class': 'cfi-direct-path-actions' }, recheckButton ? [ recheckButton ] : []));
		if (pollError && taskActive(task))
			children.push(E('p', { 'class': 'cfi-direct-path-note' }, translatedFailure(pollError)));
		return children;
	}

	function render() {
		if (destroyed)
			return;
		var hadFocus = typeof document !== 'undefined' && document.activeElement && node.contains &&
			node.contains(document.activeElement);
		var focusSelector = null;
		if (hadFocus && document.activeElement && document.activeElement.getAttribute) {
			var focusClass = (document.activeElement.getAttribute('class') || '').split(/\s+/)
				.filter(function(name) { return name.indexOf('cfi-mark-') === 0 || name === 'cfi-direct-path-recheck'; })[0];
			if (focusClass)
				focusSelector = '.' + focusClass;
		}
		node.replaceChildren.apply(node, build());
		if (error)
			node.appendChild(utils.technicalDetails(error));
		if (focusSelector && typeof node.querySelector === 'function') {
			var target = node.querySelector(focusSelector);
			if (target && !target.disabled && typeof target.focus === 'function')
				target.focus();
		}
	}

	function stopPolling() {
		pollGeneration += 1;
		if (pollTimer !== null) {
			var clearTimeoutImpl = typeof window !== 'undefined' && window && window.clearTimeout ? window.clearTimeout : clearTimeout;
			clearTimeoutImpl(pollTimer);
			pollTimer = null;
		}
		polling = false;
	}

	function pageVisible() {
		if (typeof document === 'undefined' || !document)
			return true;
		return document.hidden !== true && document.visibilityState !== 'hidden';
	}

	function schedulePoll(generation, delay) {
		if (destroyed || generation !== pollGeneration || !taskActive(task) || !pageVisible())
			return;
		if (pollTimer !== null)
			clearTimeoutImpl(pollTimer);
		var setTimeoutImpl = typeof window !== 'undefined' && window && window.setTimeout ? window.setTimeout : setTimeout;
		pollTimer = setTimeoutImpl(function() {
			pollTimer = null;
			pollTask(generation);
		}, typeof delay === 'number' ? delay : MARK_POLL_INTERVAL_MS);
	}

	function pollTask(generation) {
		if (destroyed || generation !== pollGeneration || !taskActive(task) || !pageVisible() || polling)
			return Promise.resolve();
		polling = true;
		pollInFlightGeneration = generation;
		pollError = null;
		return markRpcWithTimeout(function() { return markRpc().task(); }, 12000, 'mark_task_status_timeout')
			.then(function(result) {
				if (generation === pollInFlightGeneration)
					pollInFlightGeneration = 0;
				if (destroyed || generation !== pollGeneration) {
					// This response belongs to a superseded request. Never
					// clear the polling flag owned by the new generation.
					return;
				}
				if (!result || result.success === false)
					throw markError(result && (result.errorCode || result.error) || 'mark_task_status_failed');
				var nextTask = result.task;
				if (!nextTask || typeof nextTask !== 'object' || !nextTask.taskId ||
					nextTask.taskId !== task.taskId)
					throw markError('mark_task_status_invalid');
				task = nextTask;
				applyCapability(result.markCapability);
				pollFailures = 0;
				if (taskActive(task)) {
					polling = false;
					render();
					schedulePoll(generation);
					return;
				}
				polling = false;
				finishTask(generation);
			})
			.catch(function(failure) {
				if (destroyed || generation !== pollGeneration)
					return;
				polling = false;
				pollFailures += 1;
				pollError = failure;
				if (!pollNotified) {
					pollNotified = true;
					notifyFailure(_('Unable to refresh installation task'), failure);
				}
				render();
				if (taskActive(task))
					schedulePoll(generation, Math.min(10000, MARK_POLL_INTERVAL_MS * Math.min(pollFailures + 1, 4)));
			});
	}

	function finishTask(generation) {
		if (taskCompleting || destroyed || generation !== pollGeneration)
			return;
		taskCompleting = true;
		installUncertain = false;
		infoSequence += 1;
		/* A terminal task must never publish an older status response. Read a
		 * fresh path after the worker has finished; preserve all UCI drafts. */
		return refreshStatus(null, { preservePending: true, fromTask: true, allowTaskCompletion: true }).then(function() {
			if (destroyed || generation !== pollGeneration)
				return;
			taskCompleting = false;
			pollError = null;
			if (task && task.phase === 'done' && path && path.proven === true) {
				notifySuccess(_('Direct path passed for the checked scope. No speed test was started.'));
			}
			else if (task && task.phase === 'recheck_failed') {
				notifyFailure(_('Component installed, direct conditions not yet passed'), markError(task.errorCode || 'path_not_proven'));
			}
			render();
		}).catch(function() {
			if (!destroyed && generation === pollGeneration) {
				taskCompleting = false;
				render();
			}
		});
	}

	function notifySuccess(message) {
		if (typeof ui === 'undefined' || !ui || typeof ui.addNotification !== 'function')
			return;
		ui.addNotification(null, E('p', {}, message), 'info');
	}

	function restoreTask(manual) {
		if (destroyed || restoreStarted && !manual || polling && !manual)
			return Promise.resolve();
		restoreStarted = true;
		var generation = ++pollGeneration;
		polling = true;
		return markRpcWithTimeout(function() { return markRpc().task(); }, 12000, 'mark_task_status_timeout')
			.then(function(result) {
				if (destroyed || generation !== pollGeneration)
					return;
				if (!result || result.success === false)
					throw markError(result && (result.errorCode || result.error) || 'mark_task_status_failed');
				if (result.task && result.task.taskId) {
					task = result.task;
					applyCapability(result.markCapability);
					installUncertain = false;
					pollFailures = 0;
					if (taskActive(task)) {
						polling = false;
						render();
						schedulePoll(generation, 0);
					}
					else {
						polling = false;
						finishTask(generation);
					}
				}
				else {
					polling = false;
					installUncertain = false;
					restoreStarted = false;
					applyCapability(result.markCapability);
					render();
				}
			})
			.catch(function(failure) {
				if (destroyed || generation !== pollGeneration)
					return;
				polling = false;
				installUncertain = true;
				pollError = failure;
				if (manual)
					notifyFailure(_('Unable to read installation task status'), failure);
				render();
				/* A task known to be active keeps retrying. If installation
				 * acknowledgement was lost, the manual recovery entry remains. */
				if (taskActive(task))
					schedulePoll(generation, 3000);
			});
	}

	function requestInstallInfo() {
		if (infoState === 'loading' || installSubmitting || installUncertain || installationPending())
			return Promise.resolve();
		infoState = 'loading';
		infoError = null;
		var sequence = ++infoSequence;
		var before = {
			bypass: controlValue(BYPASS_OPTION),
			ipType: controlValue(IPTYPE_OPTION)
		};
		var changeSignature = null;
		render();
		return refreshChanges().then(function() {
			if (destroyed || sequence !== infoSequence)
				return;
			changeSignature = uciChangeSignature(changes);
			if (installationPending())
				throw markError('configuration_pending');
			/* Backend allows index fetch + signature verification up to its
			 * own 90 s curl limit. Keep the user in the explicit loading state
			 * rather than reporting a false failure on slower feeds. */
			return markRpcWithTimeout(function() { return markRpc().info(); }, 100000, 'mark_info_timeout');
		}).then(function(result) {
			if (destroyed || sequence !== infoSequence)
				return;
			if (!result || result.success === false) {
				applyCapability(result);
				throw markError(result && (result.errorCode || result.error) || 'mark_info_failed');
			}
			return (typeof uci.changes === 'function' ? uci.changes() : Promise.resolve(changes)).then(function(latestChanges) {
				if (destroyed || sequence !== infoSequence)
					return;
				changes = latestChanges && typeof latestChanges === 'object' ? latestChanges : changes;
				changesKnown = !!latestChanges && typeof latestChanges === 'object' && !Array.isArray(latestChanges);
				if (!changesMatchBefore(before) || uciChangeSignature(latestChanges) !== changeSignature ||
					installationPending())
					throw markError('configuration_pending');
				applyCapability(result);
				markInfo = result;
				infoState = 'ready';
				var infoPackage = result.package && typeof result.package === 'object' ? result.package : {};
				if (result.installEligible === true && result.confirmationToken &&
					infoPackage.version && (!infoPackage.name || infoPackage.name === MARK_PACKAGE_NAME) &&
					(result.architecture || infoPackage.architecture) &&
					(result.packageFormat || infoPackage.format)) {
					render();
					openInstallModal(result, sequence);
				}
				else {
					infoError = markError(result && result.errorCode || 'no_matching_package');
					render();
				}
			});
		}).catch(function(failure) {
			if (destroyed || sequence !== infoSequence)
				return;
			infoState = 'error';
			infoError = failure;
			applyCapability(failure.markCapability);
			render();
			notifyFailure(_('Unable to check repair package'), failure);
		});
	}

	function openInstallModal(info, sequence) {
		if (typeof ui === 'undefined' || !ui || typeof ui.showModal !== 'function') {
			notifyFailure(_('Unable to open installation confirmation'), markError('ui_unavailable'));
			return;
		}
		var pkg = info.package || {};
		var size = formatPackageSize(pkg.sizeBytes);
		var architecture = info.architecture || capability.architecture || '';
		var format = info.packageFormat || pkg.format || capability.packageFormat || '';
		var version = pkg.version || info.compatibleVersion || '';
		function detail(label, value) {
			return E('div', { 'class': 'cfi-mark-confirm-row' }, [
				E('span', { 'class': 'cfi-mark-confirm-key' }, label),
				E('span', { 'class': 'cfi-mark-confirm-value' }, value)
			]);
		}
		var confirmButton = E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-action cfi-mark-confirm-install'
		}, _('Confirm repair'));
		var cancelButton = E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-reset cfi-mark-confirm-cancel'
		}, _('Cancel'));
		cancelButton.addEventListener('click', function() {
			if (!installSubmitting)
				ui.hideModal();
		});
		confirmButton.addEventListener('click', function() {
			if (installSubmitting || sequence !== infoSequence || installationPending())
				return;
			if (typeof utils.clearModalNotification === 'function')
				utils.clearModalNotification();
			installSubmitting = true;
			installUncertain = false;
			installSequence += 1;
			var installGeneration = installSequence;
			confirmButton.disabled = true;
			cancelButton.disabled = true;
			confirmButton.setAttribute('aria-busy', 'true');
			confirmButton.textContent = _('Checking settings…');
			render();
			/* UCI can change while the modal is open. Refresh immediately
			 * before the privileged request instead of trusting modal-open
			 * state; the backend independently repeats this check. */
			return refreshChanges().then(function() {
				if (destroyed || installGeneration !== installSequence)
					return null;
				if (installationPending())
					throw markError('configuration_pending');
				confirmButton.textContent = _('Submitting…');
				return markRpcWithTimeout(function() {
					return markRpc().install(true, info.confirmationToken);
				}, 20000, 'mark_install_ack_timeout');
			}).then(function(result) {
				if (!result)
					return;
				if (destroyed || installGeneration !== installSequence)
					return;
				if (!result || result.success !== true || result.accepted !== true || !result.taskId)
					throw markError(result && (result.errorCode || result.error) || 'mark_install_rejected');
				installSubmitting = false;
				ui.hideModal();
				task = {
					taskId: result.taskId,
					phase: result.phase || 'queued',
					state: 'running',
					errorCode: null,
					installed: false,
					pathProven: false
				};
				installUncertain = false;
				pollFailures = 0;
				pollNotified = false;
				render();
				var generation = ++pollGeneration;
				schedulePoll(generation, 0);
			}).catch(function(failure) {
				if (destroyed || installGeneration !== installSequence)
					return;
				installSubmitting = false;
				var code = failure && (failure.code || failure.errorCode || failure.message);
				if (code === 'install_already_running') {
					ui.hideModal();
					restoreTask(true);
					return;
				}
				if (code === 'mark_install_ack_timeout' || code === 'mark_rpc_timeout') {
					installUncertain = true;
					ui.hideModal();
					render();
					restoreTask(true);
					return;
				}
				confirmButton.disabled = false;
				cancelButton.disabled = false;
				confirmButton.removeAttribute('aria-busy');
				confirmButton.textContent = _('Confirm repair');
				infoError = failure;
				render();
				notifyFailure(_('Installation was not started'), failure);
			});
		});
		ui.showModal(_('Repair Mark component?'), [
			E('p', {}, _('The current network needs the default dependency `cloudflare-ip-mark-exec` to try the verified traffic-mark exemption. The backend rechecks the path and configuration before downloading.')),
			E('div', { 'class': 'cfi-mark-confirm-details' }, [
				detail(_('Component'), MARK_PACKAGE_NAME),
				detail(_('Version'), version || _('Read from verified package metadata')),
				detail(_('System'), [ architecture, format ].filter(Boolean).join(' / ') || _('Reported by the router')),
				size ? detail(_('Download size'), size) : '',
				detail(_('Source'), _('Yun signed software source'))
			]),
			E('p', {}, _('Repair will not actively restart the proxy or router. After repair, CFI rechecks direct conditions and will not automatically start a full speed test.')),
			E('div', { 'class': 'right cfi-mark-confirm-actions' }, [ cancelButton, confirmButton ])
		]);
	}

	function cancelInstall() {
		if (!task || [ 'queued', 'waiting_lock' ].indexOf(task.phase) < 0 || cancelSubmitting)
			return Promise.resolve();
		cancelSubmitting = true;
		render();
		return markRpcWithTimeout(function() { return markRpc().cancel(); }, 12000, 'mark_cancel_timeout')
			.then(function(result) {
				if (!result || result.success === false)
					throw markError(result && (result.errorCode || result.error) || 'mark_cancel_failed');
				cancelSubmitting = false;
				if (task)
					task = Object.assign({}, task, { phase: 'canceled', state: 'canceled' });
				stopPolling();
				render();
				return refreshStatus(null, { preservePending: true });
			})
			.catch(function(failure) {
				cancelSubmitting = false;
				notifyFailure(_('Unable to cancel installation task'), failure);
				render();
				restoreTask(true);
			});
	}

	/* One authoritative check action. `mark-path-check` establishes or
	 * re-validates the candidate range and inspects the live rules and routes; it
	 * never runs a speed test. It reports success in the payload, not only by
	 * rejecting the promise. */
	/* The backend reports writer-lock contention as a plain message. Treat it
	 * as a transient busy condition instead of a path-status read failure, and
	 * keep the raw backend message for the technical details card. */
	function pathCheckFailure(result) {
		var raw = result && (result.errorCode || result.error);
		var code = typeof raw === 'string' && raw ? raw : 'mark_path_check_failed';
		if (/another v2 instance is running|cf-ip-auto-v2\.lock|writer lock/i.test(code)) {
			var busy = markError('busy');
			busy.message = code;
			return busy;
		}
		return markError(code);
	}

	function pathCheckNoticeTitle(failure) {
		return failure && failure.code === 'busy'
			? _('Another CFI task is running')
			: _('Candidate range check failed');
	}

	function runAuthoritativeCheck() {
		return markRpcWithTimeout(function() {
			return markRpc().pathCheck();
		}, 180000, 'mark_path_check_timeout').then(function(result) {
			if (!result || result.success !== true)
				throw pathCheckFailure(result);
			return result;
		});
	}

	function checkCandidateScope() {
		if (scopeChecking || checking || (task && taskActive(task)))
			return Promise.resolve();
		scopeChecking = true;
		scopeError = null;
		render();
		var checkFailure = null;
		return runAuthoritativeCheck().catch(function(err) {
			if (destroyed || node.isConnected === false)
				return;
			checkFailure = err;
			scopeError = (err && (err.code || err.errorCode)) || 'mark_path_check_failed';
		}).then(function() {
			scopeChecking = false;
			/* The check already refreshed the persisted evidence, so only the
			 * cheap status read is needed here; repeating the expensive scan
			 * immediately would double the cost of one operator action. */
			return refreshStatus(null, { keepError: !checkFailure });
		}).then(function() {
			if (checkFailure) {
				error = checkFailure;
				notifyFailure(pathCheckNoticeTitle(checkFailure), checkFailure);
				render();
			}
		});
	}

	/* Explicit recheck: authoritative, then a cheap status read. */
	function recheck(ev, options) {
		options = options || {};
		if (checking || scopeChecking || (task && taskActive(task)) ||
			(taskCompleting && !options.allowTaskCompletion))
			return Promise.resolve();
		checking = true;
		error = null;
		if (ev && ev.currentTarget)
			ev.currentTarget.disabled = true;
		render();
		var checkFailure = null;
		return runAuthoritativeCheck().catch(function(err) {
			if (destroyed || node.isConnected === false)
				return;
			checkFailure = err;
			scopeError = (err && (err.code || err.errorCode)) || 'mark_path_check_failed';
			notifyFailure(pathCheckNoticeTitle(err), err);
		}).then(function() {
			checking = false;
			return refreshStatus(null, { preservePending: options.preservePending, keepError: !checkFailure });
		}).then(function() {
			if (checkFailure) {
				error = checkFailure;
				render();
			}
		});
	}

	/* Cheap read of the current status and task snapshot. Used by polling, task
	 * completion and cancellation, all of which must not resolve the network. */
	function refreshStatus(ev, options) {
		if (destroyed || node.isConnected === false)
			return Promise.resolve();
		options = options || {};
		if (checking || (task && taskActive(task)) || (taskCompleting && !options.allowTaskCompletion))
			return Promise.resolve();
		var sequence = ++requestSequence;
		checking = true;
		if (ev && ev.currentTarget)
			ev.currentTarget.disabled = true;
		render();
		var basis = { bypass: appliedAtCheck.bypass, ipType: appliedAtCheck.ipType };
		var before = {
			bypass: controlValue(BYPASS_OPTION),
			ipType: controlValue(IPTYPE_OPTION)
		};
		var result = null;
		var stale = false;
		var changeSignature = pathChangeSignature(changes);
		var anyChangeSignature = uciChangeSignature(changes);
		return Promise.all([
			utils.callStatus(),
			typeof uci.changes === 'function' ? uci.changes().catch(function() { return null; }) : Promise.resolve(null)
		]).then(function(results) {
			if (sequence !== requestSequence)
				return;
			result = results[0];
			if (!result || typeof result !== 'object' || result.success === false)
				throw new Error(result && result.error ? result.error : 'status_unavailable');
			if (!changesMatchBefore(before)) {
				stale = true;
				return;
			}
			return (typeof uci.changes === 'function'
				? uci.changes().catch(function() { return null; })
				: Promise.resolve(results[1])).then(function(latestChanges) {
				if (sequence !== requestSequence)
					return;
				if (pathChangeSignature(latestChanges) !== changeSignature) {
					stale = true;
					error = new Error(_('Settings changed while checking. Review pending changes and check again after Apply.'));
				}
				if (options.preservePending && uciChangeSignature(latestChanges) !== anyChangeSignature)
					stale = true;
				changes = latestChanges && typeof latestChanges === 'object' ? latestChanges : null;
				changesKnown = !!latestChanges && typeof latestChanges === 'object' && !Array.isArray(latestChanges);
			});
		}).then(function() {
			if (sequence !== requestSequence || stale || !result)
				return;
			appliedAtCheck = {
				bypass: result.measurementPathCurrent && typeof result.measurementPathCurrent === 'object' &&
					typeof result.measurementPathCurrent.bypassEnabled === 'boolean'
					? (result.measurementPathCurrent.bypassEnabled ? '1' : '0') : basis.bypass,
				ipType: result.measurementPathCurrent && typeof result.measurementPathCurrent === 'object' &&
					result.measurementPathCurrent.ipType ? String(result.measurementPathCurrent.ipType) : basis.ipType
			};
			status = result;
			path = currentMeasurementPath(result);
			applyCapability(result.markCapability);
			if (result.measurementPathLastRun && typeof result.measurementPathLastRun === 'object')
				lastRun = result.measurementPathLastRun;
			if (!options.keepError)
				error = null;
		}).catch(function(failure) {
			if (sequence === requestSequence)
				error = failure;
		}).finally(function() {
			if (sequence !== requestSequence)
				return;
			checking = false;
			render();
		});
	}

	function handleVisibility() {
		if (!pageVisible()) {
			if (pollTimer !== null) {
				var clearTimeoutImpl = typeof window !== 'undefined' && window && window.clearTimeout ? window.clearTimeout : clearTimeout;
				clearTimeoutImpl(pollTimer);
				pollTimer = null;
			}
			return;
		}
		if (taskActive(task) && !polling) {
			var generation = ++pollGeneration;
			schedulePoll(generation, 0);
		}
	}

	function destroy() {
		destroyed = true;
		requestSequence++;
		stopPolling();
		if (changeTimer !== null) {
			var clearTimeoutImpl = typeof window !== 'undefined' && window && window.clearTimeout ? window.clearTimeout : clearTimeout;
			clearTimeoutImpl(changeTimer);
			changeTimer = null;
		}
		if (typeof document !== 'undefined' && document && document.removeEventListener)
			document.removeEventListener('visibilitychange', handleVisibility);
		if (typeof window !== 'undefined' && window && window.removeEventListener)
			window.removeEventListener('pagehide', destroy);
	}

	if (typeof document !== 'undefined' && document && document.addEventListener)
		document.addEventListener('visibilitychange', handleVisibility);
	if (typeof window !== 'undefined' && window && window.addEventListener)
		window.addEventListener('pagehide', destroy);

	render();
	if (taskActive(task))
		restoreTask(false);

	return {
		node: node,
		/* Form edits are local only. A debounced UCI read catches Save (without
		 * Apply) and unrelated option changes; no package RPC is issued. */
		refresh: function(checkUci) {
			render();
			if (checkUci !== false)
				scheduleChangesRefresh();
		},
		destroy: destroy,
		/* Exposed for the focused UI contract tests, not by other views. */
		_mark: {
			requestInfo: requestInstallInfo,
			restoreTask: restoreTask,
			cancel: cancelInstall,
			state: function() {
				return {
					task: task, capability: capability, infoState: infoState,
					installUncertain: installUncertain, polling: polling
				};
			}
		}
	};
}

function settingsGuideNode(seenGuides, validation, replay) {
	var overviewUrl = L.url('admin/services/cf_ip/overview');
	var text = validation.configured
		? _('You already have a verification domain. After changing settings, click Save & Apply, then run a new speed test on Overview.')
		: _('Enter one domain such as www.cloudflare.com under Validation. Use a hostname only, without https:// or a path. After that, click Save & Apply at the bottom and run a speed test on Overview.');
	return E('div', { 'class': 'cbi-section cfi-guide', 'data-cfi-guide': 'settings' }, [
		E('div', { 'class': 'cfi-guide-head' }, [
			E('h3', {}, [ _('Settings') ]),
			onboarding.createDismissButton(seenGuides, {
				guideId: onboarding.SETTINGS_GUIDE_ID,
				preserveReplay: true,
				replay: replay
			})
		]),
		E('p', { 'class': 'cfi-guide-intro' }, [ text ]),
		E('div', { 'class': 'ys-actions' }, [
			E('a', { 'class': 'btn cbi-button', 'href': overviewUrl }, [ _('Back to overview') ])
		])
	]);
}

return view.extend({
	load: function() {
		var self = this;
		return Promise.all([
			uci.load('cf_ip').catch(function() { return null; }),
			utils.callStatus().then(function(status) {
				return { status: status };
			}, function(error) {
				return { error: error };
			}),
			(typeof uci.changes === 'function'
				? uci.changes().catch(function() { return {}; })
				: Promise.resolve({})),
			onboarding.readState().catch(function() {
				return { seen: [], replay: false };
			})
		]).then(function(results) {
			var guide = results[3] || {};
			self.__cfiGuide = {
				seen: guide.seen || [],
				replay: guide.replay === true,
				loaded: true
			};
			return results.slice(0, 3);
		});
	},

	render: function(data) {
		utils.loadSharedCSS();
		data = data || [];
		var guideState = this.__cfiGuide;
		var statusResult = data[1] || {};
		var status = statusResult.status && typeof statusResult.status === 'object' ? statusResult.status : null;
		var path = currentMeasurementPath(status);
		var lastRun = status && status.measurementPathLastRun && typeof status.measurementPathLastRun === 'object'
			? status.measurementPathLastRun : null;
		var applied = {
			bypass: path && typeof path.bypassEnabled === 'boolean'
				? (path.bypassEnabled ? '1' : '0')
				: (uci.get('cf_ip', 'main', 'bypass_proxy') || '1'),
			ipType: path && path.ipType
				? String(path.ipType)
				: (uci.get('cf_ip', 'main', 'ip_type') || 'ipv4')
		};
		var pathStatus = buildDirectPathStatus(status, statusResult.error || null, data[2], applied, lastRun);
		this.__cfiPathStatus = pathStatus;
		var m, s, o;

		m = new form.Map('cf_ip', _('Settings'));

		s = m.section(form.TypedSection, 'service', _('Service'));
		s.anonymous = true;

		o = s.option(form.Flag, 'enabled', _('Enable scheduled optimization'),
			_('Run the IP optimization automatically on the selected schedule. Manual runs remain available when this is off; Hosts mappings and LAN publishing are unaffected.'));
		o.default = '0';
		o.rmempty = false;

		o = s.option(form.ListValue, 'cron_interval', _('Run Schedule'),
			_('Select how often the speed test runs. The service computes the next run time automatically.'));
		o.value('6h', _('Every 6 hours (recommended)'));
		o.value('1h', _('Every hour'));
		o.value('30m', _('Every 30 minutes'));
		o.value('15m', _('Every 15 minutes'));
		o.value('0 3 * * *', _('Daily at 3:00 AM'));
		o.value('0 3,15 * * *', _('Daily at 3:00 AM & 3:00 PM'));
		o.value('0 */6 * * *', _('Every 6 hours at :00'));
		o.value('custom', _('Custom...'));
		o.default = '6h';
		o.rmempty = false;

		o = s.option(form.Value, 'cron_custom', _('Custom Schedule'),
			_('Cron duration (e.g. 6h, 30m) or 5-field crontab expression.'));
		o.placeholder = '6h';
		o.depends('cron_interval', 'custom');

		if (guideState && guideState.loaded && onboarding.hasDismissedGuide(guideState.seen) && onboarding.canPersistGuide()) {
			var guideReset = s.option(form.Button, '_beginner_guide', _('Beginner guide'));
			guideReset.inputtitle = _('Show guide again');
			guideReset.inputstyle = 'action';
			guideReset.description = _('Show the beginner guide again on Overview, Settings, and Hosts.');
			guideReset.write = function() { return Promise.resolve(); };
			guideReset.remove = function() { return Promise.resolve(); };
			guideReset.onclick = function(ev) {
				var button = ev && ev.currentTarget;
				if (button) {
					button.disabled = true;
					button.textContent = _('Loading...');
				}
				return onboarding.resetSeen(onboarding.BASIC_GUIDE_ID, guideState.seen).then(function() {
					window.location.href = L.url('admin/services/cf_ip/overview');
				}).catch(function(error) {
					if (button) {
						button.disabled = false;
						button.textContent = _('Show guide again');
					}
					ui.addNotification(null, E('p', {}, _('Unable to save guide state: ') + (error && error.message ? error.message : error)), 'error');
				});
			};
		}

		s = m.section(form.TypedSection, 'service', _('Validation'));
		s.anonymous = true;

		o = s.option(form.DynamicList, 'validation_domains', _('Verification Domains'),
			_('Checks whether candidate IPs can open your sites over HTTPS and verifies the certificate. Enter one hostname per line, such as www.cloudflare.com, without https:// or a path; always active, leave empty if you only use advanced validation.'));
		o.placeholder = 'www.cloudflare.com';
		o.rmempty = true;
		o.validate = function(section_id, value) {
			if (Array.isArray(value)) return validationPanel.validateDomains(value);
			return value == null || value === '' ? true : validationPanel.validateDomains([ value ]);
		};
		o.parse = function(section_id) {
			var result = validationPanel.validateDomains(this.formvalue(section_id));
			if (result !== true) return Promise.reject(new TypeError(result));
			return form.DynamicList.prototype.parse.call(this, section_id);
		};

		/* Structured validation targets are edited by the inline panel
		 * attached after the form renders. The hidden form option keeps the
		 * value in the unsaved UCI diff so Save and Save & Apply stage it
		 * without a separate page. */
		o = s.option(form.Value, 'validation_targets', _('Advanced Validation'),
			_('Adds checks for a specific protocol, port, path or expected response. Every verification domain and enabled rule must pass; leave empty to check domains only.'));
		o.placeholder = '[]';
		o.rmempty = true;
		o.cfgvalue = function(section_id) {
			return uci.get('cf_ip', section_id, 'validation_targets') || '';
		};
		o.validate = function(section_id, value) {
			if (value == null || value === '') return true;
			return validationPanel.parseTargets(value).error || true;
		};

		o = s.option(form.Value, 'dns_resolver', _('Upstream DNS'),
			_('Resolves domains needed by advanced validation and auto-detection; does not change router DNS or probing. Leave empty for WAN DNS, or enter one DNS IP such as 223.5.5.5 without a port or path.'));
		o.placeholder = _('Auto (WAN DNS)');
		o.rmempty = true;
		o.validate = function(section_id, value) {
			return validationPanel.validateResolver(value);
		};

		s = m.section(form.TypedSection, 'service', _('Speed Test'));
		s.anonymous = true;

		o = s.option(form.ListValue, 'speedtest_protocol', _('Speed Test Protocol'),
			_('HTTPing supports data center filtering; TCPing does not.'));
		o.value('tcp', 'TCPing');
		o.value('http', 'HTTPing');
		o.default = 'tcp';
		o.rmempty = false;

		o = s.option(form.Value, 'speedtest_cfcolo', _('Data Center Filter'),
			_('Filter by Cloudflare data center in HTTPing mode. Comma-separated, e.g. HKG,NRT,LAX. Only effective with HTTPing.'));
		o.placeholder = 'HKG,NRT,LAX';
		o.depends('speedtest_protocol', 'http');

		o = s.option(form.Value, 'speedtest_dn', _('Download Test Count'),
			_('Number of IPs to test download speed.'));
		o.datatype = 'range(1,100)';
		o.placeholder = '10';
		o.rmempty = false;

		o = s.option(form.Value, 'speedtest_dt', _('Download Seconds per IP'),
			_('Seconds spent on the download measurement for each shortlisted IP.'));
		o.datatype = 'range(1,60)';
		o.default = '6';
		o.rmempty = false;

		o = s.option(form.Value, 'speedtest_threads', _('Speed Test Threads'),
			_('CFST measurement concurrency. This controls load, not the candidate budget.'));
		o.datatype = 'range(1,1000)';
		o.default = '200';
		o.rmempty = false;

		s = m.section(form.TypedSection, 'service', _('Measurement & Ranking'));
		s.anonymous = true;

		o = s.option(form.Value, 'ip_count', _('IP Count'),
			_('Number of best IPs to keep. If fewer IPs qualify, the result reports degraded candidate count and never duplicates an IP.'));
		o.datatype = 'range(1,20)';
		o.placeholder = '4';
		o.rmempty = false;

		o = s.option(form.ListValue, 'ip_type', _('IP Type'),
			_('Select which IP addresses to test.'));
		o.value('ipv4', 'IPv4');
		o.value('ipv6', 'IPv6');
		o.value('both', _('Both'));
		o.default = 'ipv4';
		o.rmempty = false;

		o = s.option(form.Value, 'speedtest_ping_count', _('Ping Count'),
			_('Number of latency samples per candidate.'));
		o.datatype = 'range(1,20)';
		o.default = '3';
		o.rmempty = false;

		o = s.option(form.Value, 'speedtest_tll', _('Average Latency Floor (ms)'),
			_('Skip IPs with average latency below this value.'));
		o.datatype = 'range(0,1000)';
		o.placeholder = '40';
		o.rmempty = false;

		o = s.option(form.Value, 'speedtest_tl', _('Average Latency Ceiling (ms)'),
			_('Skip IPs with average latency above this value. Leave empty for no upper limit.'));
		o.datatype = 'range(1,9999)';
		o.placeholder = '200';
		o.rmempty = true;

		s = m.section(form.TypedSection, 'service', _('Measurement path'));
		s.anonymous = true;

		o = s.option(form.Flag, 'bypass_proxy', _('Bypass proxy'),
			_('Measure through a direct path. CFI reuses process exemptions already present in the router firewall and never stops the proxy or rewrites its configuration. If no trustworthy direct path can be proven, the run stops and the previous results are kept.'));
		o.default = '1';
		o.rmempty = false;

		s = m.section(form.TypedSection, 'service', _('File Handling'));
		s.anonymous = true;

		o = s.option(form.Flag, 'cfst_persist', _('Keep CFST Across Upgrades'),
			_('Preserve CFST binary during OpenWrt sysupgrade so it survives system upgrades.'));
		o.default = '1';
		o.rmempty = false;

		utils.createHandleSave(m, this);
		utils.createHandleSaveApply(m, this);

		return Promise.resolve(m.render()).then(function(rendered) {
			/* Both classic and 24.10 client-rendered forms expose the row by
			 * data-name or by the cbid row id; attach the widget to the native
			 * control column instead of overriding the option renderer, which
			 * the 24.10 form engine does not call. */
			var row = rendered && rendered.querySelector
				? (rendered.querySelector('.cbi-value[data-name="' + BYPASS_OPTION + '"]') ||
					rendered.querySelector('#cbi-cf_ip-main-' + BYPASS_OPTION))
				: null;
			var field = row && row.querySelector ? row.querySelector('.cbi-value-field') : null;
			if (field)
				field.appendChild(pathStatus.node);
			if (rendered && typeof rendered.addEventListener === 'function') {
				var refreshPath = function(ev) {
					var name = optionName(ev && ev.target);
					pathStatus.refresh(name === BYPASS_OPTION || name === IPTYPE_OPTION);
				};
				rendered.addEventListener('change', refreshPath);
				rendered.addEventListener('input', refreshPath);
				/* LuCI SPA replacement has no uniform destroy callback. Watch
				 * the content container for nested view replacements.
				 * pagehide covers full navigation. */
				var viewRoot = typeof document !== 'undefined' && document.querySelector
					? (document.querySelector('#maincontent') || document.querySelector('#view')) : null;
				if (viewRoot && typeof MutationObserver === 'function') {
					var mounted = viewRoot.contains(rendered);
					var viewObserver = new MutationObserver(function() {
						if (viewRoot.contains(rendered))
							mounted = true;
						else if (mounted) {
							viewObserver.disconnect();
							pathStatus.destroy();
						}
					});
					viewObserver.observe(viewRoot, { childList: true, subtree: true });
				}
			}
			pathStatus.refresh(false);
			if (validationPanel && typeof validationPanel.attach === 'function')
				validationPanel.attach(rendered, status);
			var output = rendered;
			if (guideState && guideState.loaded &&
				!onboarding.isSeen(guideState.seen, onboarding.SETTINGS_GUIDE_ID) &&
				(guideState.replay === true || !onboarding.isSeen(guideState.seen, onboarding.BASIC_GUIDE_ID))) {
				output = E('div', { 'class': 'cfi-form-map' }, [
					settingsGuideNode(guideState.seen, onboarding.validationSetup(), guideState.replay),
					rendered
				]);
			}
			return utils.renderWithFooter(output, utils.FOOTER_OPTIONS);
		});
	}
});
