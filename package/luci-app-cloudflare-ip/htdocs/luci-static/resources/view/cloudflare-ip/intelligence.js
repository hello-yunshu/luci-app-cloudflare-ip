'use strict';
'require view';
'require form';
'require uci';
'require rpc';
'require ui';
'require cloudflare-ip/utils as utils';

var callStatus = rpc.declare({ object: 'cf_ip', method: 'status', expect: { '': {} } });
var callSelfCheck = rpc.declare({ object: 'cf_ip', method: 'rill-self-check', expect: { '': {} } });
var callDiagnostics = rpc.declare({ object: 'cf_ip', method: 'rill-diagnostics', expect: { '': {} } });
var callAdaptiveStatus = rpc.declare({ object: 'cf_ip', method: 'adaptive-status', expect: { '': {} } });
var callReset = rpc.declare({ object: 'cf_ip', method: 'rill-reset', params: [ 'expectedGeneration' ], expect: { '': {} } });
var callRuntimeCheck = rpc.declare({ object: 'cf_ip', method: 'rill-runtime-check', expect: { '': {} } });
var callRuntimeCheckSave = rpc.declare({ object: 'cf_ip', method: 'rill-runtime-check-save', params: [ 'record' ], expect: { '': {} } });
var callRuntimeManagerStatus = rpc.declare({ object: 'rill-runtime-manager', method: 'status', expect: { '': {} } });
var callRuntimeManagerRefresh = rpc.declare({ object: 'rill-runtime-manager', method: 'refresh', expect: { '': {} } });
var callRuntimeManagerInstall = rpc.declare({ object: 'rill-runtime-manager', method: 'install', params: [ 'package' ], expect: { '': {} } });
var callRuntimeManagerUpdate = rpc.declare({ object: 'rill-runtime-manager', method: 'update', params: [ 'package' ], expect: { '': {} } });
var callRuntimeManagerUninstall = rpc.declare({ object: 'rill-runtime-manager', method: 'uninstall', params: [ 'package' ], expect: { '': {} } });
var callRuntimeManagerRepair = rpc.declare({ object: 'rill-runtime-manager', method: 'repair', params: [ 'package' ], expect: { '': {} } });
var callLegacySelfUpdate = rpc.declare({ object: 'cf_ip', method: 'self-update', expect: { '': {} } });

var runtimeManagementBusy = false;

/* LuCI bounds every ubus RPC by L.env.rpctimeout (seconds, default 20). An
 * opkg refresh/install that is still downloading can exceed that, and the
 * browser then reports "XHR request timed out" while the router keeps working.
 * Package actions get a longer client deadline; the server-side manager still
 * decides the real outcome. */
var RUNTIME_ACTION_RPC_TIMEOUT_SECONDS = 120;
var RUNTIME_ACTION_STATUS_INTERVAL_MS = 2000;
var RUNTIME_ACTION_STATUS_ATTEMPTS = 15;

function runtimeRequestTimedOut(error) {
	return /timed out|timeout/i.test(utils.errorText(error) || '');
}

function withRuntimeActionTimeout(action) {
	var env = (typeof L !== 'undefined' && L && L.env) ? L.env : null;
	var previous = env ? env.rpctimeout : undefined;
	if (!env || previous === RUNTIME_ACTION_RPC_TIMEOUT_SECONDS)
		return Promise.resolve().then(action);
	env.rpctimeout = RUNTIME_ACTION_RPC_TIMEOUT_SECONDS;
	return Promise.resolve().then(action).finally(function() {
		env.rpctimeout = previous;
	});
}

function callRuntimeManagerAction(method, packageName) {
	return withRuntimeActionTimeout(function() {
		if (method === 'refresh')
			return callRuntimeManagerRefresh();
		if (method === 'install')
			return callRuntimeManagerInstall(packageName);
		if (method === 'uninstall')
			return callRuntimeManagerUninstall(packageName);
		if (method === 'repair')
			return callRuntimeManagerRepair(packageName);
		return callRuntimeManagerUpdate(packageName);
	});
}

/* A client timeout does not cancel the ubus call. Before telling the operator
 * to retry, ask the manager whether it is still working; a yes means the
 * button must stay disabled so a second click cannot queue a duplicate opkg
 * transaction. */
function waitForRuntimeManagerIdle() {
	var attempts = 0;
	function poll() {
		attempts += 1;
		return callRuntimeManagerStatus().then(function(state) {
			var result = Object.assign({ helperAvailable: true }, state || {});
			if (result.busy === true)
				throw new Error(_('The package manager is still busy.'));
			return result;
		}).catch(function(error) {
			if (attempts < RUNTIME_ACTION_STATUS_ATTEMPTS) {
				return new Promise(function(resolve) {
					window.setTimeout(resolve, RUNTIME_ACTION_STATUS_INTERVAL_MS);
				}).then(poll);
			}
			throw error;
		});
	}
	return poll();
}

/* "Check for updates" reloads the page, and a reload wipes the notification,
 * so the verdict is kept on the router and rendered in a labeled facts row -
 * never as a badge riding on the button. Performance Manager's Runtime card
 * uses the same split: facts in one block, buttons in another. The record is
 * shared by every browser and survives router reboots; its original check
 * time is shown and a fresh manager status or package action retires a stale
 * verdict. */
var MANAGER_UPDATE_FLAGS = [
	'updateAvailable', 'runtimeUpdateAvailable', 'pmUpdateAvailable',
	'cfiUpdateAvailable', 'clientUpdateAvailable'
];
var runtimeCheckRecord = null;

function managerUpdatePending(result) {
	return MANAGER_UPDATE_FLAGS.some(function(flag) {
		return !!result && result[flag] === true;
	});
}

function normalizeRuntimeCheckRecord(record) {
	if (!record || typeof record !== 'object')
		return null;
	var at = Number(record.at);
	if (!isFinite(at) || at <= 0 || typeof record.hasUpdate !== 'boolean')
		return null;
	return { at: Math.floor(at), hasUpdate: record.hasUpdate };
}

function readRuntimeCheck() {
	return runtimeCheckRecord;
}

function setRuntimeCheckRecord(record) {
	runtimeCheckRecord = normalizeRuntimeCheckRecord(record);
	return runtimeCheckRecord;
}

function saveRuntimeCheckEntry(entry) {
	return callRuntimeCheckSave(entry).then(function(result) {
		if (!result || result.success !== true)
			throw new Error((result && (result.error || result.errorCode)) || 'runtime_check_save_failed');
		return setRuntimeCheckRecord(result.record || null);
	});
}

function rememberRuntimeCheck(result, at) {
	var entry = { hasUpdate: managerUpdatePending(result) };
	if (typeof at === 'number' && isFinite(at) && at > 0)
		entry.at = Math.floor(at);
	return saveRuntimeCheckEntry(entry).catch(function() {
		/* The page can still render the current manager status; failing to
		 * persist the verdict must not turn the package action into an error. */
		return runtimeCheckRecord;
	});
}

/* A package action can invalidate the earlier feed verdict. If the manager
 * cannot supply a fresh observation, forget it instead of showing an update
 * that has just been installed. */
function forgetRuntimeCheck() {
	setRuntimeCheckRecord(null);
	return saveRuntimeCheckEntry({ clear: true }).catch(function() {
		return null;
	});
}

/* The verdict is stored on the router, so a record written before a package
 * action survives the reload. The manager status read on page load is a fresh
 * observation: retire a stale "update available" record when that status says
 * no update is pending. */
function reconcileRuntimeCheck(manager, record) {
	record = setRuntimeCheckRecord(record);
	if (!record || record.hasUpdate !== true || !manager || manager.ok !== true)
		return Promise.resolve(record);
	if (manager.updateAvailable === false)
		return saveRuntimeCheckEntry({ hasUpdate: false, at: record.at }).catch(function() { return record; });
	return Promise.resolve(record);
}

function runtimeCheckClock(record) {
	var when = new Date(record.at * 1000);
	var now = new Date();
	var pad = function(value) { return (value < 10 ? '0' : '') + value; };
	var clock = pad(when.getHours()) + ':' + pad(when.getMinutes());
	if (when.getFullYear() === now.getFullYear() && when.getMonth() === now.getMonth() && when.getDate() === now.getDate())
		return clock;
	return when.getFullYear() + '-' + pad(when.getMonth() + 1) + '-' + pad(when.getDate()) + ' ' + clock;
}

function runtimeCheckVerdict(record) {
	return record.hasUpdate === true ? _('Update available') : _('Up to date');
}

/* Text form is kept for the form value and DOM-less tests; the real widget
 * renders the verdict as a themed label beside the clock. */
function runtimeCheckText() {
	var record = readRuntimeCheck();
	if (!record)
		return _('Not checked yet.');
	return runtimeCheckVerdict(record) + ' · ' + _('checked at %s').format(runtimeCheckClock(record));
}

function decorateRuntimeCheck(option) {
	var renderWidget = option.renderWidget;
	option.renderWidget = function(section_id, option_index, cfgvalue) {
		var widget = renderWidget.call(this, section_id, option_index, cfgvalue);
		var output = widget && widget.querySelector && widget.querySelector('output');
		if (!output)
			return widget;
		var record = readRuntimeCheck();
		output.textContent = '';
		if (!record) {
			output.textContent = _('Not checked yet.');
			return widget;
		}
		output.appendChild(E('span', {
			'class': 'label ' + (record.hasUpdate === true ? 'warning' : 'success')
		}, runtimeCheckVerdict(record)));
		output.appendChild(E('span', { 'class': 'cfi-check-time' },
			' · ' + _('checked at %s').format(runtimeCheckClock(record))));
		return widget;
	};
}

function runtimePackageStateText(manager) {
	manager = manager || {};
	if (manager.errorCode === 'manager-unavailable' || manager.helperAvailable === false)
		return _('Runtime management helper is not installed. Update CFI from the unified package feed to enable one-click management.');
	if (manager.channel === 'legacy-preview' || manager.errorCode === 'legacy-runtime-migration-required')
		return _('Legacy Preview Runtime is installed. Remove rill-runtime-preview, then install Stable rill-runtime.') +
			' ' + (manager.version || _('version unknown'));
	if (manager.ok === false && manager.errorCode)
		return _('Unable to query Runtime package manager.');
	if (manager.supported === false)
		return _('Runtime is not supported for this OpenWrt release or architecture.');
	if (manager.channel === 'stable')
		return _('Stable Runtime is installed.') + ' ' + (manager.version || _('version unknown')) +
			(manager.updateAvailable ? ' / ' + _('Runtime update is available.') : '');
	if (manager.installed !== true && (manager.channel === 'unknown' || manager.channel === 'none'))
		return _('Rill Runtime is not installed. Click Install below to add it, or keep using CFI Native mode.');
	if (manager.channel === 'unknown')
		return _('Runtime source or channel is unknown; CFI will not update it.');
	if (manager.installed === true) {
		if (manager.channel !== 'preview')
			return _('Runtime source or channel is unknown; CFI will not update it.');
		if (manager.compatible !== true)
			return _('The installed Preview Runtime is incompatible or its compatibility is unknown; CFI will not update it.');
		return _('Preview Runtime is installed and compatible.') + ' ' + (manager.version || _('version unknown')) +
			(manager.updateAvailable ? ' / ' + _('Runtime update is available.') : '');
	}
	return _('Runtime is not installed. CFI Native mode remains available.');
}

function decorateRuntimeManagement(node, manager) {
	if (!node || typeof node.querySelector !== 'function')
		return node;
	manager = manager || {};
	var managerInstalled = manager.helperAvailable === true;
	var helper = managerInstalled && manager.ok === true;
	var supported = manager.supported === true;
	var installed = manager.installed === true;
	var installable = helper && supported && !installed && manager.channel !== 'stable' && manager.channel !== 'legacy-preview' &&
		(manager.channel !== 'unknown' || manager.installed === false || manager.installed == null);
	var compatibleStable = installed && manager.channel === 'stable' && manager.compatible === true;
	var uninstallable = helper && installed && (manager.channel === 'stable' || manager.channel === 'legacy-preview');
	[
		[ '_package_refresh', helper ],
		[ '_runtime_install', installable ],
		[ '_runtime_repair', helper && manager.repairAvailable === true ],
		[ '_runtime_update', helper && supported && compatibleStable && manager.updateAvailable === true ],
		[ '_runtime_uninstall', uninstallable ],
		[ '_cfi_update', helper && manager.cfiUpdateAvailable === true ],
		[ '_legacy_cfi_update', !managerInstalled ]
	].forEach(function(item) {
		var row = node.querySelector('.cbi-value[id$="-' + item[0] + '"]');
		if (!row)
			return;
		row.style.display = item[1] ? '' : 'none';
		row.classList.add('cfi-runtime-management');
	});
	setRuntimeManagementBusy(false);
	return node;
}

function runRuntimeManagerAction(method, packageName, button, resultMessage, failureTitle, reloadPage) {
	if (runtimeManagementBusy)
		return Promise.resolve();

	runtimeManagementBusy = true;
	setRuntimeManagementBusy(true);
	utils.setBusy(button, method === 'refresh' ? _('Checking...') : (method === 'install' ? _('Installing...') : (method === 'uninstall' ? _('Removing...') : (method === 'repair' ? _('Repairing...') : _('Updating...')))));

	return callRuntimeManagerAction(method, packageName).then(function(result) {
		if (!result || result.ok !== true)
			throw new Error((result && (result.message || result.errorCode)) || _('Package manager rejected the request.'));
		var saved = method === 'refresh' ? rememberRuntimeCheck(result) : Promise.resolve(null);
		return saved.then(function() {
			return callRuntimeManagerStatus().then(function(state) { return Object.assign({ helperAvailable: true }, state || {}); }).catch(function() { return null; });
		});
	}).then(function(state) {
		var afterState = Promise.resolve(null);
		if (state) {
			runtimeManagementState = Object.assign({ helperAvailable: true }, state);
			/* Refresh stores its own result above; other actions must replace
			 * the "update available" verdict with the post-action status. */
			if (method !== 'refresh')
				afterState = rememberRuntimeCheck(runtimeManagementState);
		}
		else if (method !== 'refresh')
			afterState = forgetRuntimeCheck();
		return afterState.then(function() {
			ui.addNotification(null, E('p', resultMessage), 'info');
			if (reloadPage)
				window.setTimeout(function() { location.reload(); }, 1800);
		});
	}).catch(function(error) {
		if (!runtimeRequestTimedOut(error)) {
			utils.noticeError(failureTitle, _('CFI remains usable in Native mode. Check package manager status before retrying.'), error);
			return;
		}
		/* The router may still be installing the package. Do not call this a
		 * failure, and do not unlock the button, until status confirms idle. */
		utils.setBusy(button, _('Verifying...'));
		return waitForRuntimeManagerIdle().then(function(state) {
			if (state)
				runtimeManagementState = state;
			/* This status reply is the only observation we have after a
			 * timed-out action, whatever the action was. */
			return Promise.resolve(state ? rememberRuntimeCheck(state) : null).then(function() {
				ui.addNotification(null, E('p', _('The package manager request timed out, but the manager is now idle. The page will reload; check the runtime status above before retrying.')), 'warning');
				if (reloadPage)
					window.setTimeout(function() { location.reload(); }, 1800);
			});
		}).catch(function(verifyError) {
			/* Unknown state is not permission to queue another opkg job, nor
			 * to keep claiming that an update is still pending. */
			runtimeManagementState = Object.assign({ helperAvailable: true }, runtimeManagementState, { busy: true });
			return forgetRuntimeCheck().then(function() {
				utils.noticeError(_('The package manager is still busy.'), _('CFI remains usable in Native mode. Do not retry until the package manager is idle.'), verifyError);
			});
		});
	}).finally(function() {
		runtimeManagementBusy = false;
		setRuntimeManagementBusy(false);
		utils.resetBusy(button);
		/* resetBusy unconditionally re-enables the clicked button. When the
		 * post-timeout status still reports the manager as busy, that would
		 * undo the lock set above and let a second click queue another opkg
		 * transaction, which is exactly what the timeout branch forbids. */
		if (runtimeManagementState.busy === true)
			button.setAttribute('disabled', 'disabled');
	});
}

var runtimeManagementState = { ok: false, helperAvailable: false, errorCode: 'manager-unavailable' };

function setRuntimeManagementBusy(busy) {
	if (typeof document === 'undefined')
		return;
	var disabled = busy || runtimeManagementState.busy === true;
	document.querySelectorAll('.cfi-runtime-management button').forEach(function(button) {
			if (disabled)
				button.setAttribute('disabled', 'disabled');
			else if (!button.classList.contains('spinning'))
				button.removeAttribute('disabled');
	});
}

// The existing assisted policy already evaluates readiness on every run.
// Keep the saved preference separate from the last run's effective mode.
function rillPreference(section) {
	var enabled = uci.get('cf_ip', section, 'enabled');
	var mode = uci.get('cf_ip', section, 'mode');
	if (!/^(1|true|on|yes)$/.test(String(enabled)) || mode === 'off')
		return 'off';
	return mode === 'assisted' ? 'auto' : 'shadow';
}

function rillLearningStateLabel(state) {
	return {
		learning: _('Learning'),
		assisted: _('Assisted'),
		native: _('Native'),
		recovering: _('Recovering'),
		attention: _('Needs attention'),
		observe: _('Observe only')
	}[state] || '?';
}

function rillGuidance(status, manager, preference) {
	var info = status.intelligence || {};
	var mode = (status.decision || {}).effectiveMode || status.effectiveMode;
	var reason = (status.decision || {}).fallbackReason || status.fallbackReason;
	if (manager.channel === 'legacy-preview' || manager.supported === false)
		return runtimePackageStateText(manager);
	if (manager.installed === false || info.state === 'not-installed' && manager.installed !== true)
		return _('Install the stable Rill Runtime below before turning on Auto. You can also leave Rill off.');
	if (preference === 'off')
		return _('Rill is off. Choose Auto and save to let Rill learn and assist when ready.');
	if (status._statusError)
		return _('Could not read the last result. Reload this page to check again.');
	if (status.enabled === false)
		return _('Enable Cloudflare IP in Settings to start scheduled checks.');
	if (status.configValid === false)
		return _('Check the configuration error on the Overview page before the next run.');
	if (info.resetRequired || reason === 'reset_required') {
		if (info.lastResetReason === 'invalid_or_legacy_snapshot')
			return _('Rill is checking the replacement model. CFI keeps the original ranking until its feedback is verified.');
		return _('Rill needs attention. Run the self-check in advanced diagnostics before resetting learning.');
	}
	// The status object exposes one plain-language state so the main page never
	// asks users to interpret generations, confidence or window sizes. Exact
	// reasons stay in advanced diagnostics.
	var learningSentences = {
		learning: _('Rill is learning. CFI keeps using the original ranking until the model proves itself.'),
		assisted: _('Smart selection is active. CFI verified the chosen addresses before publishing them.'),
		native: _('Using the original ranking for now. CFI will retry Rill automatically.'),
		recovering: _('Rill is recovering automatically. The original ranking stays in use until recovery is verified.'),
		attention: _('Rill needs attention. Open advanced diagnostics for details; learning data is kept.')
	};
	// The status object derives this from the last executed mode and live health;
	// the view renders it verbatim instead of re-deriving it.
	if (info.learningState && learningSentences[info.learningState])
		return learningSentences[info.learningState];
	if (reason === 'rill_unavailable_or_error')
		return _('Rill returned no usable ranking. CFI used the original results and will retry automatically.');
	if (preference === 'shadow')
		return _('Observe only keeps the original ranking. Choose Auto to let Rill assist when ready.');
	if (reason === 'no_safe_candidate')
		return _('No candidate met the extra checks for Rill. CFI kept the original ranking.');
	if (info.resourcePressure || info.healthHealthy === false || (status.operationalHealth || {}).state === 'degraded')
		return _('CFI uses the original ranking while conditions recover. It will retry automatically.');
	if (mode === 'assisted')
		return _('Rill helped rank the candidates last time. CFI checks again on every run.');
	if (mode === 'shadow')
		return _('Rill is observing. CFI will use its suggestions automatically when the checks pass.');
	return _('Auto is on. CFI will check Rill on the next full measurement.');
}

function runtimeSummary(status) {
	status = status || {};
	if (status._statusError)
		return _('Status unavailable / Native fallback');
	var intelligence = status.intelligence || {};
	var requestedMode = status.requestedMode || intelligence.requestedMode || intelligence.mode || 'off';
	var effectiveMode = status.effectiveMode || intelligence.effectiveMode || requestedMode;
	var fallbackReason = status.fallbackReason || intelligence.fallbackReason || '';

	if (requestedMode === 'assisted' && effectiveMode === 'shadow')
		return _('Assisted requested → Shadow fallback') + ' / ' + (fallbackReason ? utils.statusLabel('reason', fallbackReason) : _('consumer not qualified'));

	if (intelligence.available === true)
		return _('Available') + ' / ' + (intelligence.runtimeVersion || _('version unknown'));

	if (intelligence.state === 'disabled' || requestedMode === 'off')
		return _('Disabled / Native ranking');

	if (intelligence.state === 'not-installed')
		return _('Rill Runtime: Not installed') + ' / ' + _('Native mode remains available');

	return _('Unavailable / Native fallback') + (intelligence.state ? ' / ' + utils.statusLabel('runtime', intelligence.state) : '');
}

function addCopyButton(field, text) {
	if (!field || field.querySelector('.cfi-intel-copy'))
		return;
	var getText = (typeof text === 'function') ? text : function() { return text; };
	var button = E('button', {
		'class': 'cbi-button cfi-intel-copy',
		'type': 'button',
		'aria-label': _('Copy'),
		'click': function() {
			var self = this;
			utils.copyText(getText()).then(function() {
				self.textContent = _('Copied');
				self.setAttribute('aria-label', _('Copied'));
				window.setTimeout(function() {
					self.textContent = _('Copy');
					self.setAttribute('aria-label', _('Copy'));
				}, 1500);
			}).catch(function(error) {
				utils.noticeError(_('Unable to copy.'), _('The clipboard is unavailable and the copy fallback was rejected.'), error);
			});
		}
	}, _('Copy'));
	field.appendChild(button);
}

function decorateAvailableRuntime(option, status) {
	var intelligence = (status || {}).intelligence || {};
	if (intelligence.available !== true)
		return;

	var renderWidget = option.renderWidget;
	option.renderWidget = function(section_id, option_index, cfgvalue) {
		var widget = renderWidget.call(this, section_id, option_index, cfgvalue);
		var output = widget && widget.querySelector && widget.querySelector('output');
		if (!output)
			return widget;

		output.classList.add('cfi-runtime-summary');
		output.textContent = '';
		output.appendChild(E('span', { 'class': 'label success' }, _('Available')));
		output.appendChild(E('span', { 'class': 'cfi-runtime-version' }, intelligence.runtimeVersion || _('version unknown')));
		return widget;
	};
}

function renderRunHistoryTable(diagnostics) {
	var rows = (diagnostics || {}).recentDecisions || [];
	if (!rows.length)
		return _('No history');
	function cell(value) {
		if (value == null || value === '') return null;
		if (value === '—') return E('span', { 'class': 'cfi-empty-value' }, '—');
		return String(value);
	}
	var body = rows.slice(-20).map(function(row) {
		return E('tr', { 'class': 'tr' }, [
			E('td', { 'class': 'td', 'data-title': _('Time') }, cell(row.time || row.at)),
			E('td', { 'class': 'td', 'data-title': _('Result') }, cell(row.result)),
			E('td', { 'class': 'td', 'data-title': _('Best IPs') }, cell((row.bestIps || []).join(', ') || row.finalIp)),
			E('td', { 'class': 'td', 'data-title': _('Adaptive Measurement') }, cell(row.adaptiveMode)),
			E('td', { 'class': 'td', 'data-title': _('Candidate Intelligence') }, cell(row.candidateMode)),
			E('td', { 'class': 'td', 'data-title': _('Probes') }, cell(row.actualUniqueProbeCount)),
			E('td', { 'class': 'td', 'data-title': _('Fallback') }, cell(row.fallbackUsed)),
			E('td', { 'class': 'td', 'data-title': _('Duration') }, cell(row.measurementDurationMs == null ? null : row.measurementDurationMs + ' ms'))
		]);
	});
	return E('table', { 'class': 'table' }, [
		E('thead', {}, E('tr', {}, [
			E('th', {}, _('Time')), E('th', {}, _('Result')), E('th', {}, _('Best IPs')),
			E('th', {}, _('Adaptive Measurement')), E('th', {}, _('Candidate Intelligence')),
			E('th', {}, _('Probes')), E('th', {}, _('Fallback')), E('th', {}, _('Duration'))
		])),
		E('tbody', {}, body)
	]);
}

function decorateIntelligence(node, status, diagnostics, loadDiagnostics) {
	if (!node || typeof node.querySelectorAll !== 'function')
		return node;
	diagnostics = diagnostics || {};
	function runHistoryText() {
		var rows = diagnostics.recentDecisions || [];
		function value(value) { return value == null || value === '' ? '—' : String(value); }
		return rows.slice(-20).map(function(row) {
			return [value(row.time || row.at), value(row.result), value((row.bestIps || []).join(',') || row.finalIp), value(row.adaptiveMode), value(row.candidateMode), value(row.actualUniqueProbeCount), value(row.fallbackUsed), value(row.measurementDurationMs) + ' ms'].join(' / ');
		}).join(' | ');
	}
	function setDiagnosticValue(id, value) {
		var row = node.querySelector('.cbi-value[id="' + id + '"]');
		var output = row && row.querySelector('.cbi-value-field output');
		if (!output)
			return;
		while (output.firstChild)
			output.removeChild(output.firstChild);
		if (value && typeof value !== 'string')
			output.appendChild(value);
		else
			output.textContent = value || '';
	}
	function updateDiagnosticValues() {
		setDiagnosticValue('cbi-cf_ip-main-_run_history', renderRunHistoryTable(diagnostics));
		var prefix = diagnostics.prefixIntelligence || {};
		setDiagnosticValue('cbi-cf_ip-rill-_prefix', _('tracked') + ': ' + (prefix.trackedPrefixes || 0) + ', ' + _('high quality') + ': ' + ((prefix.recentHighQuality || []).length) + ', ' + _('low quality') + ': ' + ((prefix.recentLowQuality || []).length));
		var colo = diagnostics.coloIntelligence || {};
		setDiagnosticValue('cbi-cf_ip-rill-_colo', _('observed') + ': ' + (colo.observedColoCount || 0) + ', ' + _('latest') + ': ' + (colo.latestObservedColo || _('Unknown')) + ', ' + _('Unknown') + ': ' + (colo.unknownCount || 0));
		if (!status.sourcePolicy && diagnostics.sourcePolicy) {
			var policy = diagnostics.sourcePolicy;
			setDiagnosticValue('cbi-cf_ip-main-_source_policy', _('deterministic') + ': ' + (policy.deterministic ? _('yes') : _('no')) + ', ' + _('requested') + ': ' + utils.statusLabel('mode', policy.requested || '?') + ', ' + _('effective') + ': ' + utils.statusLabel('mode', policy.effective || '?'));
		}
	}
	var diagnosticsLoaded = false;
	var diagnosticsRequest = null;
	var summaryRow = node.querySelector('.cbi-value[id$="-_state"]');
	if (summaryRow && summaryRow.classList)
		summaryRow.classList.add('cfi-intel-summary');
	var copyTargets = ['-_endpoint', '-_run_history', '-_runtime_path', '-_context_policy', '-_resource'];
	node.querySelectorAll('.cbi-value').forEach(function(row) {
		if (!copyTargets.some(function(suffix) { return row.id && row.id.endsWith(suffix); }))
			return;
		var field = row.querySelector('.cbi-value-field');
		if (field)
			addCopyButton(field, row.id.endsWith('-_run_history') ? runHistoryText : field.textContent.trim());
	});
	var runRow = node.querySelector('.cbi-value[id$="-_run_history"]');
	if (runRow && !runRow.querySelector('.cfi-link-button')) {
		if (runRow.classList)
			runRow.classList.add('cfi-run-row');
		runRow.querySelector('.cbi-value-field').appendChild(E('p', { 'class': 'cfi-inline-link' },
			E('a', { 'class': 'cbi-button cfi-link-button', 'href': L.url('admin/services/cf_ip/logs') }, _('Open Logs & Records'))));
	}
	// Keep setup and package operations accessible without loading diagnostics.
	var advancedAnchors = [
		'cbi-cf_ip-rill-_package_manager',
		'cbi-cf_ip-main-_endpoint',
		'cbi-cf_ip-rill-_confidence',
		'cbi-cf_ip-main-source_policy',
		'cbi-cf_ip-main-adaptive_measurement_enabled',
		'cbi-cf_ip-main-_adaptive_state',
		'cbi-cf_ip-main-_health_state',
		'cbi-cf_ip-rill-timeout_ms',
		'cbi-cf_ip-rill-_channel'
	];
	var technicalSections = advancedAnchors.map(function(id) {
		var row = node.querySelector('.cbi-value[id="' + id + '"]');
		return row ? row.closest('.cbi-section') : null;
	}).filter(function(section) { return section != null; });
	var liveSection = technicalSections.length ? technicalSections[technicalSections.length - 1] : null;
	if (technicalSections.length && !node.querySelector('.cfi-technical-details')) {
		var body = E('div', { 'class': 'cfi-collapse-body cfi-technical-details', 'id': 'cfi-technical-details-body' });
		var diagnosticsStatus = E('div', { 'class': 'cfi-diagnostics-status', 'role': 'status', 'aria-live': 'polite', 'hidden': 'hidden' });
		var toggle = E('button', {
			'class': 'cbi-button cfi-collapse-toggle',
			'type': 'button',
			'aria-expanded': 'false',
			'aria-controls': 'cfi-technical-details-body'
		}, _('Show advanced diagnostics'));
		var healthRow = node.querySelector('[id="cbi-cf_ip-main-_health_state"]');
		var healthSection = healthRow && healthRow.closest('.cbi-section');
		var healthRows = healthSection ? Array.from(healthSection.querySelectorAll('.cbi-value')) : [];
		var healthPlaceholder = E('div', {
			'class': 'cbi-value-description cfi-rill-diagnostics-loading',
			'role': 'status', 'aria-live': 'polite'
		}, _('Loading...'));
		if (healthRow)
			healthRow.parentNode.insertBefore(healthPlaceholder, healthRow);
		if (healthSection)
			healthSection.appendChild(diagnosticsStatus);
		function updateContent() {
			body.hidden = !open;
			healthRows.forEach(function(row) { row.hidden = !diagnosticsLoaded; });
			healthPlaceholder.hidden = diagnosticsLoaded || !diagnosticsStatus.hidden;
		}
		function apply(open) {
			updateContent();
			toggle.setAttribute('aria-expanded', open ? 'true' : 'false');
			toggle.textContent = open ? _('Hide advanced diagnostics') : _('Show advanced diagnostics');
		}
		function loadAdvancedDiagnostics() {
			if (diagnosticsLoaded || diagnosticsRequest || typeof loadDiagnostics !== 'function')
				return diagnosticsRequest;

			body.setAttribute('aria-busy', 'true');
			diagnosticsStatus.textContent = '';
			diagnosticsStatus.hidden = true;
			updateContent();
			diagnosticsRequest = loadDiagnostics().then(function(result) {
				if (!result || result.success === false)
					throw new Error((result && result.error) || 'rill-diagnostics failed');
				diagnostics = result;
				updateDiagnosticValues();
				diagnosticsLoaded = true;
				updateContent();
				body.removeAttribute('aria-busy');

			}).catch(function() {
				diagnosticsRequest = null;
				body.removeAttribute('aria-busy');

				diagnosticsStatus.hidden = false;
				updateContent();
				diagnosticsStatus.textContent = '';
				diagnosticsStatus.appendChild(E('span', {}, _('Diagnostics unavailable')));
				diagnosticsStatus.appendChild(E('button', {
					'class': 'cbi-button',
					'style': 'margin-inline-start: 0.75em;',
					'type': 'button',
					'click': loadAdvancedDiagnostics
				}, _('Retry')));
			});
			return diagnosticsRequest;
		}
		var open = false;
		try { open = window.localStorage.getItem('cfi.intelligence.liveState') === '1'; } catch (e) {}
		toggle.addEventListener('click', function() {
			open = !open;
			try { window.localStorage.setItem('cfi.intelligence.liveState', open ? '1' : '0'); } catch (e) {}
			apply(open);
		});
		var detailsCard = E('div', { 'class': 'cfi-tech-collapse' });
		detailsCard.appendChild(toggle);

		technicalSections.forEach(function(section) { body.appendChild(section); });
		detailsCard.appendChild(body);
		node.appendChild(detailsCard);
		apply(open);

		/* Restoring the disclosure does not start the request. Its placeholder
		 * must enter the viewport, including when opened during this visit. */
		if (typeof window.IntersectionObserver === 'function') {
			var diagnosticsObserver = new window.IntersectionObserver(function(entries) {
				if (open && entries.some(function(entry) { return entry.isIntersecting; })) {
					diagnosticsObserver.disconnect();
					loadAdvancedDiagnostics();
				}
			}, { threshold: 0.01 });
			diagnosticsObserver.observe(healthPlaceholder);
		} else {
			function loadWhenVisible() {
				var rect = healthPlaceholder.getBoundingClientRect();
				if (open && rect.height > 0 && rect.bottom > 0 && rect.top < window.innerHeight) {
					window.removeEventListener('scroll', loadWhenVisible);
					window.removeEventListener('resize', loadWhenVisible);
					toggle.removeEventListener('click', loadWhenVisible);
					loadAdvancedDiagnostics();
				}
			}
			window.addEventListener('scroll', loadWhenVisible, { passive: true });
			window.addEventListener('resize', loadWhenVisible);
			toggle.addEventListener('click', loadWhenVisible);
			window.setTimeout(loadWhenVisible, 0);
		}
	}
	var unknownCodes = utils.collectUnknownStatusCodes(status);
	if (unknownCodes.length) {
		var target = liveSection || node;
		var rawCodes = unknownCodes.join('\n');
		target.appendChild(E('details', { 'class': 'cfi-error-details cfi-raw-codes' }, [
			E('summary', {}, _('Unknown state codes')),
			E('div', { 'class': 'cfi-tech-panel' }, [
				E('pre', { 'class': 'cfi-log-area cfi-log-pre cfi-tech-pre' }, rawCodes),
				utils.copyButton(rawCodes, _('Copy'), 'cfi-tech-copy')
			])
		]));
	}
	return node;
}

return view.extend({
	title: _('Rill Intelligence'),

	load: function() {
		return Promise.all([
			uci.load('cf_ip'),
			callStatus().catch(function() { return { _statusError: true }; }),
			{},
			callAdaptiveStatus().catch(function() { return {}; }),
			callRuntimeManagerStatus().then(function(result) { return Object.assign({ helperAvailable: true }, result || {}); }).catch(function() { return { ok: false, helperAvailable: false, errorCode: 'manager-unavailable' }; }),
			callRuntimeCheck().catch(function() { return { success: false }; })
		]).then(function(results) {
			var manager = results[4] || { ok: false, helperAvailable: false, errorCode: 'manager-unavailable' };
			var cached = results[5] && results[5].success === true ? results[5].record : null;
			return reconcileRuntimeCheck(manager, cached).then(function() { return results; });
		});
	},

	render: function(data) {
		utils.loadSharedCSS();
		data = data || [];
		var status = data[1] || {};
		var diagnostics = data[2] || {};
		var adaptiveResponse = data[3] || {};
		var runtimeManager = data[4] || { ok: false, helperAvailable: false, errorCode: 'manager-unavailable' };
		runtimeManagementState = runtimeManager;
		var adaptive = adaptiveResponse.adaptiveMeasurement || status.adaptiveMeasurement || {};
		var adaptiveAggregate = adaptive.aggregate || {};
		function adaptiveNumber(value, digits) {
			return value == null || !isFinite(Number(value)) ? _('unavailable') : Number(value).toFixed(digits || 2);
		}
		var m = new form.Map('cf_ip', _('Rill Intelligence'),
			_('Auto learns from scheduled measurements. CFI checks every suggested IP and keeps the original ranking if Rill is not ready.'));
		var s, o;

		s = m.section(form.TypedSection, 'rill', _('Rill at a glance'));
		s.anonymous = true;
		o = s.option(form.ListValue, '_rill_policy', _('How should Rill help?'));
		o.value('auto', _('Auto (recommended)'));
		o.value('shadow', _('Observe only'));
		o.value('off', _('Off'));
		o.default = 'off';
		o.rmempty = false;
		o.cfgvalue = rillPreference;
		o.write = function(section, value) {
			if (['auto', 'shadow', 'off'].indexOf(value) < 0)
				throw new Error(_('Invalid mode'));
			uci.set('cf_ip', section, 'enabled', value === 'off' ? '0' : '1');
			uci.set('cf_ip', section, 'mode', value === 'auto' ? 'assisted' : value);
		};
		o.description = _('Choose Auto once, then Save & Apply. No manual switching or tuning is needed.');

		o = s.option(form.DummyValue, '_authority', _('Current status'));
		o.cfgvalue = function(section) { return rillGuidance(status, runtimeManager, rillPreference(section)); };

		s = m.section(form.TypedSection, 'rill', _('Runtime details'));
		s.anonymous = true;
		o = s.option(form.DummyValue, '_state', _('Runtime'));
		o.cfgvalue = function() { return runtimeSummary(status); };
		decorateAvailableRuntime(o, status);

		o = s.option(form.DummyValue, '_package_manager', _('Runtime Package Status'));
		o.cfgvalue = function() { return runtimePackageStateText(runtimeManager); };
		if (runtimeManager && (runtimeManager.message || runtimeManager.errorCode)) {
			var packageDetails = [runtimeManager.message, runtimeManager.errorCode].filter(Boolean).join('\n');
			o.description = utils.technicalDetails(packageDetails);
		}

		/* Package feed check and the mutating operations all live here. The
		 * verdict of the last check is a fact row; the refresh action follows
		 * it as its own titled row. One row per object, each titled by what it
		 * acts on and described by what it does and will not touch. */
		s = m.section(form.TypedSection, 'rill', _('Rill Runtime'));
		s.anonymous = true;
		o = s.option(form.DummyValue, '_package_check', _('Last update check'));
		o.cfgvalue = function() { return runtimeCheckText(); };
		decorateRuntimeCheck(o);

		/* The row title names the object the button touches, never the button
		 * label itself. "Runtime Package Management" over a "Check for updates"
		 * button left the operator guessing whether it refreshes the feed index
		 * or upgrades something. */
		o = s.option(form.Button, '_package_refresh', _('Package index'));
		o.inputtitle = _('Check for updates');
		o.inputstyle = 'reload';
		o.rmempty = true;
		o.cfgvalue = function() { return ''; };
		o.write = function() {};
		o.onclick = function(ev) {
			var button = ev && ev.currentTarget && ev.currentTarget.tagName === 'BUTTON' ? ev.currentTarget :
				(ev && ev.target && ev.target.tagName === 'BUTTON' ? ev.target : null);
			if (!button && this && this.node) button = this.node.querySelector('button');
			if (!runtimeManager.helperAvailable)
				return Promise.reject(new Error(_('Runtime management helper is not installed.')));
			return runRuntimeManagerAction('refresh', '', button, _('Runtime package index refreshed.'), _('Unable to refresh package index.'), true);
		};
		o.description = _('Refreshes the trusted unified feed package index. Runtime is optional; CFI Native mode remains available without it.');

		o = s.option(form.DummyValue, '_package_target', _('Runtime Package Target'));
		o.cfgvalue = function() {
			return [ runtimeManager.release || _('Unknown release'), runtimeManager.architecture || _('Unknown architecture'), runtimeManager.pkgtype || _('Unknown package format') ].join(' / ');
		};

		o = s.option(form.Button, '_runtime_install', _('Runtime package'));
		o.inputtitle = _('Install Rill Runtime');
		o.inputstyle = 'apply';
		o.rmempty = true;
		o.cfgvalue = function() { return ''; };
		o.write = function() {};
		o.onclick = function(ev) {
			var button = ev && ev.currentTarget && ev.currentTarget.tagName === 'BUTTON' ? ev.currentTarget :
				(ev && ev.target && ev.target.tagName === 'BUTTON' ? ev.target : null);
			if (!button && this && this.node) button = this.node.querySelector('button');
			return utils.confirmAction(_('Install Rill Runtime'), _('Install the optional Stable Rill Runtime? CFI Native mode will remain available.'), function() {
				return runRuntimeManagerAction('install', 'rill-runtime', button, _('Runtime package action completed. Reloading status.'), _('Unable to install Rill Runtime.'), true);
			}, _('Install'));
		};
		o.description = _('Installs the package-managed Stable Runtime for this router release and architecture. A legacy Preview Runtime must be removed explicitly first.');

		o = s.option(form.Button, '_runtime_repair', _('Runtime package'));
		o.inputtitle = _('Repair Rill Runtime');
		o.inputstyle = 'apply';
		o.rmempty = true;
		o.cfgvalue = function() { return ''; };
		o.write = function() {};
		o.onclick = function(ev) {
			var button = ev && ev.currentTarget && ev.currentTarget.tagName === 'BUTTON' ? ev.currentTarget :
				(ev && ev.target && ev.target.tagName === 'BUTTON' ? ev.target : null);
			if (!button && this && this.node) button = this.node.querySelector('button');
			return utils.confirmAction(_('Repair Rill Runtime'), _('Reinstall the same trusted Stable Runtime package to restore its missing executable? This will not upgrade the Runtime.'), function() {
				return runRuntimeManagerAction('repair', 'rill-runtime', button, _('Runtime repair completed. Reloading status.'), _('Unable to repair Rill Runtime.'), true);
			}, _('Repair'));
		};
		o.description = _('Reinstalls the same trusted Stable package only when its executable is missing. It does not change Runtime versions.');

		o = s.option(form.Button, '_runtime_update', _('Runtime package'));
		o.inputtitle = _('Update Rill Runtime');
		o.inputstyle = 'apply';
		o.rmempty = true;
		o.cfgvalue = function() { return ''; };
		o.write = function() {};
		o.onclick = function(ev) {
			var button = ev && ev.currentTarget && ev.currentTarget.tagName === 'BUTTON' ? ev.currentTarget :
				(ev && ev.target && ev.target.tagName === 'BUTTON' ? ev.target : null);
			if (!button && this && this.node) button = this.node.querySelector('button');
			return utils.confirmAction(_('Update Rill Runtime'), _('Update the shared Stable Rill Runtime? Other installed consumers will be checked before changes.'), function() {
				return runRuntimeManagerAction('update', 'rill-runtime', button, _('Runtime package action completed. Reloading status.'), _('Unable to update Rill Runtime.'), true);
			}, _('Update'));
		};
		o.description = _('Updates only the compatible Stable Runtime. Unknown-source, legacy Preview, and incompatible installations are not replaced.');

		o = s.option(form.Button, '_runtime_uninstall', _('Runtime package'));
		o.inputtitle = _('Uninstall Rill Runtime');
		o.inputstyle = 'remove';
		o.rmempty = true;
		o.cfgvalue = function() { return ''; };
		o.write = function() {};
		o.onclick = function(ev) {
			var button = ev && ev.currentTarget && ev.currentTarget.tagName === 'BUTTON' ? ev.currentTarget :
				(ev && ev.target && ev.target.tagName === 'BUTTON' ? ev.target : null);
			if (!button && this && this.node) button = this.node.querySelector('button');
			return utils.confirmAction(_('Uninstall Rill Runtime'), _('Remove the Rill Runtime package? CFI will fall back to Native mode. You can reinstall it at any time.'), function() {
				return runRuntimeManagerAction('uninstall', 'rill-runtime', button, _('Rill Runtime removed. CFI will use Native mode.'), _('Unable to remove Rill Runtime.'), true);
			}, _('Uninstall'), true);
		};
		o.description = _('Removes only the shared Stable Runtime package. CFI Native mode remains fully functional without it.');

		o = s.option(form.Button, '_cfi_update', _('CFI package'));
		o.inputtitle = _('Update CFI');
		o.inputstyle = 'apply';
		o.rmempty = true;
		o.cfgvalue = function() { return ''; };
		o.write = function() {};
		o.onclick = function(ev) {
			var button = ev && ev.currentTarget && ev.currentTarget.tagName === 'BUTTON' ? ev.currentTarget :
				(ev && ev.target && ev.target.tagName === 'BUTTON' ? ev.target : null);
			if (!button && this && this.node) button = this.node.querySelector('button');
			return utils.confirmAction(_('Update CFI'), _('Update CFI from the unified feed? The page will reload after the package update.'), function() {
				return runRuntimeManagerAction('update', 'luci-app-cloudflare-ip', button, _('CFI package update completed. Reloading.'), _('Unable to update CFI from the unified feed.'), true);
			}, _('Update'));
		};
		o.description = _('Uses the trusted unified package feed.');

		o = s.option(form.Button, '_legacy_cfi_update', _('Legacy CFI Update'));
		o.inputtitle = _('Update CFI via legacy GitHub release');
		o.inputstyle = 'reload';
		o.rmempty = true;
		o.cfgvalue = function() { return ''; };
		o.write = function() {};
		o.onclick = function(ev) {
			var button = ev && ev.currentTarget && ev.currentTarget.tagName === 'BUTTON' ? ev.currentTarget :
				(ev && ev.target && ev.target.tagName === 'BUTTON' ? ev.target : null);
			if (!button && this && this.node) button = this.node.querySelector('button');
			utils.setBusy(button, _('Updating CFI...'));
			return callLegacySelfUpdate().then(function(result) {
				if (!result || result.success !== true)
					throw new Error((result && result.error) || _('Legacy updater rejected the request.'));
				ui.addNotification(null, E('p', _('Legacy CFI update started. Follow the package installer output on the router.')), 'info');
			}).catch(function(error) {
				utils.noticeError(_('Unable to update CFI.'), _('The legacy GitHub updater is used only because the unified package helper is missing.'), error);
			}).finally(function() { utils.resetBusy(button); });
		};
		o.description = _('Legacy GitHub updater is available because the unified package helper is missing.');

		/* What Rill is deciding for the operator, before any tuning threshold. */
		s = m.section(form.NamedSection, 'main', 'service', _('Product Intelligence Summary'));
		s.anonymous = true;
		o = s.option(form.DummyValue, '_endpoint', _('Current Endpoint'));
		o.cfgvalue = function() { return (status.best_ips || []).join(', ') || _('Unavailable'); };
		o = s.option(form.DummyValue, '_health_summary', _('System Health'));
		o.cfgvalue = function() { var h = status.operationalHealth || {}; return utils.statusLabel('health', h.state); };
		o = s.option(form.DummyValue, '_adaptive_summary', _('Adaptive Measurement'));
		o.cfgvalue = function() { return utils.statusLabel('mode', adaptive.requestedMode || 'off') + ' → ' + utils.statusLabel('mode', adaptive.effectiveMode || 'off') + ' / ' + utils.statusLabel('qualification', adaptive.qualificationState || 'insufficient'); };
		o = s.option(form.DummyValue, '_candidate_summary', _('Candidate Intelligence'));
		o.cfgvalue = function() { var d = status.decision || {}; return (d.effectiveMode === 'assisted' ? _('Candidate Assisted') : (d.effectiveMode === 'shadow' ? _('Candidate Shadow') : _('Native only'))) + ' / ' + utils.statusLabel('confidence', d.confidenceLevel || 'unavailable'); };
		o = s.option(form.DummyValue, '_next_audit_summary', _('Next Full Audit / Optimize'));
		o.cfgvalue = function() { var reason = (status.reusePolicy || {}).reason; return (adaptive.nextAuditInRuns == null ? _('unavailable') : adaptive.nextAuditInRuns + ' ' + _('runs')) + ' / ' + (reason ? utils.statusLabel('reason', reason) : _('policy current')); };

		s = m.section(form.TypedSection, 'rill', _('Rill decisions'));
		s.anonymous = true;
		o = s.option(form.DummyValue, '_confidence', _('Decision Confidence'));
		o.cfgvalue = function() {
			var d = status.decision || {}, i = status.intelligence || {};
			return utils.statusLabel('confidence', d.confidenceLevel || i.confidenceLevel || 'unavailable');
		};
		o = s.option(form.DummyValue, '_selection', _('Decision Selection'));
		o.cfgvalue = function() {
			var d = status.decision || {}, native = (d.nativeOrder || [])[0] || '?', rill = (d.rillOrder || [])[0] || '?', final = d.authorityActionId || d.selectedActionId || '?';
			return _('Native top1') + ': ' + native + ', ' + _('Rill top1') + ': ' + rill + ', ' + _('final') + ': ' + final + ', ' + _('agreement') + ': ' + (d.nativeRillTop1Agreement ? _('yes') : _('no'));
		};
		o = s.option(form.DummyValue, '_learning', _('Learning'));
		o.cfgvalue = function() {
			var i = status.intelligence || {};
			return _('Automatic state') + ': ' + rillLearningStateLabel(i.learningState) + ', ' + _('Valid feedback') + ': ' + (i.validFeedback || 0) + ', ' + _('accepted') + ': ' + (i.feedbackAccepted || 0) + ', ' + _('rejected') + ': ' + (i.feedbackRejected || 0) + ', ' + _('censored') + ': ' + ((i.feedbackCensored || 0) + (i.feedbackAttributionFailed || 0)) + ', ' + _('delayed pending') + ': ' + (i.pendingDelayedFeedback || 0) + ', ' + _('completed') + ': ' + (i.delayedCompleted || 0) + ', Δ ' + (i.rewardDelta == null ? '?' : i.rewardDelta.toFixed(3));
		};
		o = s.option(form.DummyValue, '_qualification', _('Qualification'));
		o.cfgvalue = function() { return utils.statusLabel('qualification', (status.intelligence || {}).qualificationState); };
		o = s.option(form.Button, '_self_check', _('Shadow Self-check'));
		o.inputtitle = _('Run self-check');
		o.inputstyle = 'apply';
		o.onclick = function(ev) {
			var button = ev && ev.currentTarget && ev.currentTarget.tagName === 'BUTTON' ? ev.currentTarget :
				(ev && ev.target && ev.target.tagName === 'BUTTON' ? ev.target : null);
			if (!button && this && this.node) button = this.node.querySelector('button');
			utils.setBusy(button, _('Checking...'));
			return callSelfCheck().then(function(result) {
				if (result && result.success)
					ui.addNotification(null, E('p', _('Rill self-check passed.')));
				else
					ui.addNotification(null, utils.errorNotice(
						_('Rill self-check fell back to Native.'),
						_('Native ranking remains authoritative; inspect the technical details before enabling Assisted mode.'),
						result && result.error
					), 'warning');
			}).catch(function(error) {
				utils.noticeError(_('Unable to complete self-check.'), _('Native ranking remains available.'), error);
			}).finally(function() { utils.resetBusy(button); });
		};

		/* Everything below is tuning thresholds or raw telemetry. It stays in
		 * the DOM (nothing is discarded, L-5) but opens behind one disclosure. */
		s = m.section(form.NamedSection, 'main', 'service', _('Measurement Policy'));
		s.anonymous = true;
		o = s.option(form.ListValue, 'source_policy', _('Source Strategy'));
		o.value('balanced', _('Balanced'));
		o.value('official-heavy', _('Official-heavy'));
		o.value('history-heavy', _('History-heavy'));
		o.value('diversity-heavy', _('Diversity-heavy'));
		o.value('community-heavy', _('Community-heavy'));
		o.default = 'balanced';
		o = s.option(form.Value, 'probe_batch_size', _('Probe Batch Size'));
		o.datatype = 'range(1,16)';
		o.default = '4';
		o = s.option(form.Value, 'max_probe_count', _('Maximum Probes'));
		o.datatype = 'range(1,32)';
		o.default = '8';
		o = s.option(form.Flag, 'early_stop_enabled', _('Deterministic Early Stop'));
		o.default = '1';

		s = m.section(form.NamedSection, 'main', 'service', _('Adaptive Measurement'));
		s.anonymous = true;
		o = s.option(form.Flag, 'adaptive_measurement_enabled', _('Enable Adaptive Measurement'));
		o.default = '1';
		o = s.option(form.ListValue, 'adaptive_measurement_mode', _('Mode'));
		o.value('off', _('Off'));
		o.value('shadow', _('Shadow'));
		o.value('guarded', _('Guarded (qualified only)'));
		o.default = 'shadow';
		o.description = _('Independent of Rill. Shadow records counterfactual evidence without changing production probe order; its savings estimate is not measured speedup. Guarded changes probing only after fresh, complete audit evidence qualifies.');

		s = m.section(form.NamedSection, 'main', 'service', _('Adaptive Readouts'));
		s.anonymous = true;
		o = s.option(form.DummyValue, '_adaptive_state', _('Current State'));
		o.cfgvalue = function() { return utils.statusLabel('qualification', adaptive.qualificationState || 'insufficient') + ' / ' + utils.statusLabel('mode', adaptive.effectiveMode || 'shadow'); };
		o = s.option(form.DummyValue, '_adaptive_modes', _('Requested / Effective Mode'));
		o.cfgvalue = function() { return utils.statusLabel('mode', adaptive.requestedMode || 'unavailable') + ' / ' + utils.statusLabel('mode', adaptive.effectiveMode || 'unavailable'); };
		o = s.option(form.DummyValue, '_adaptive_evidence', _('Audit Evidence'));
		o.cfgvalue = function() { return (adaptive.evidenceCount || 0) + ' / ' + _('fresh at') + ': ' + (adaptive.freshAt || _('never')); };
		o = s.option(form.DummyValue, '_adaptive_recall', _('Winner / Top-N Recall'));
		o.cfgvalue = function() { return adaptiveNumber(adaptiveAggregate.winnerRecall, 3) + ' / ' + adaptiveNumber(adaptiveAggregate.topNRecall, 3); };
		o = s.option(form.DummyValue, '_adaptive_eligibility', _('Eligible Insufficiency Rate'));
		o.cfgvalue = function() { return adaptiveNumber(adaptiveAggregate.eligibleInsufficiencyRate, 3); };
		o = s.option(form.DummyValue, '_adaptive_savings', _('Replay Probe Savings'));
		o.cfgvalue = function() { return adaptiveAggregate.estimatedProbeSavings == null ? _('unavailable') : adaptiveNumber(adaptiveAggregate.estimatedProbeSavings * 100, 1) + '% / replay'; };
		o = s.option(form.DummyValue, '_adaptive_audit', _('Full Audit'));
		o.cfgvalue = function() { var last = adaptive.lastFullAudit || {}; return (last.at || _('never')) + ' / ' + _('next in runs') + ': ' + (adaptive.nextAuditInRuns == null ? _('unavailable') : adaptive.nextAuditInRuns); };
		o = s.option(form.DummyValue, '_adaptive_scheduler', _('Scheduler Contract'));
		o.cfgvalue = function() { return 'v' + (adaptive.schedulerVersion || '?') + ' / ' + _('feature contract') + ' v' + (adaptive.featureContractVersion || '?'); };
		o = s.option(form.DummyValue, '_adaptive_selection', _('Selection'));
		o.cfgvalue = function() { return _('K') + ': ' + (adaptive.selectedK || 0) + ', ' + _('expansions') + ': ' + (adaptive.lastExpansionCount || 0) + ', ' + _('last fallback') + ': ' + (adaptive.lastFallbackReason ? utils.statusLabel('reason', adaptive.lastFallbackReason) : _('none')); };

		s = m.section(form.NamedSection, 'main', 'service', _('Operational Health'));
		s.anonymous = true;
		o = s.option(form.DummyValue, '_health_state', _('State'));
		o.cfgvalue = function() { var h = status.operationalHealth || {}; return utils.statusLabel('health', h.state); };
		o = s.option(form.DummyValue, '_health_reasons', _('Reason Codes'));
		o.cfgvalue = function() { var h = status.operationalHealth || {}; return utils.statusReasons(h.reasonCodes || []); };
		o = s.option(form.DummyValue, '_why_run', _('Why This Run'));
		o.cfgvalue = function() { return status.whyThisRun || _('Native measurement'); };
		o = s.option(form.DummyValue, '_context_policy', _('Current Context Policy'));
		o.cfgvalue = function() { var p = adaptive.contextPolicy || {}; return (p.policyId || _('conservative-default')) + (p.supported ? '' : ' / ' + _('conservative default')); };
		o = s.option(form.DummyValue, '_run_history', _('Recent Runs'));
		o.cfgvalue = function() { return renderRunHistoryTable(diagnostics); };

		s = m.section(form.TypedSection, 'rill', _('Runtime tuning'));
		s.anonymous = true;
		o = s.option(form.Value, 'timeout_ms', _('Runtime Timeout (ms)'));
		o.datatype = 'range(100,10000)';
		o.default = '2000';
		o = s.option(form.DummyValue, '_runtime_path', _('Runtime Path'));
		o.cfgvalue = function() { return '/usr/bin/rill-runtime'; };
		o.description = _('Fixed package-managed Preview Runtime path; custom executable paths are rejected.');
		o = s.option(form.Value, 'state_file', _('State File'));
		o.default = '/etc/cf_ip/rill-state.json';
		o.description = _('Must stay under /etc/cf_ip. Paths outside the package state directory are rejected.');
		o = s.option(form.Value, 'safe_top_k', _('Safe Envelope Size'));
		o.datatype = 'range(1,8)';
		o.default = '3';
		o.description = _('How many leading Native candidates Assisted mode may reorder. Larger values widen the search space and the possible regret.');
		o = s.option(form.Value, 'min_feedback_samples', _('Minimum Feedback Samples'));
		o.datatype = 'range(5,200)';
		o.default = '30';
		o.description = _('Attributed feedback required before Assisted mode may take over. At one run every six hours, 30 samples is roughly ten days; lowering it shortens the wait and weakens the evidence.');
		o = s.option(form.Value, 'evaluation_max_age_seconds', _('Evaluation Freshness (seconds)'));
		o.datatype = 'range(3600,604800)';
		o.default = '86400';
		o.description = _('Age at which the last comparable evaluation stops counting as full-confidence evidence.');
		o = s.option(form.Value, 'evaluation_stale_seconds', _('Evidence Expiry (seconds)'));
		o.datatype = 'range(3600,2592000)';
		o.default = '604800';
		o.description = _('Age at which stale evidence expires and the run falls back to Native selection. Must be at least the freshness window.');
		o = s.option(form.Button, '_reset', _('Reset Learning State'));
		o.inputtitle = _('Reset learning state');
		o.inputstyle = 'negative';
		o.onclick = function(ev) {
			var button = ev && ev.currentTarget && ev.currentTarget.tagName === 'BUTTON' ? ev.currentTarget :
				(ev && ev.target && ev.target.tagName === 'BUTTON' ? ev.target : null);
			if (!button && this && this.node) button = this.node.querySelector('button');
			var generation = (status.intelligence || {}).stateGeneration || 0;
			return utils.confirmAction(_('Reset Learning State'), _('Reset Rill learning state? Native configuration will not be changed.'), function() {
				utils.setBusy(button, _('Resetting...'));
				return callReset(generation).then(function(result) {
					if (!result || result.success !== true)
						throw new Error((result && result.error) || _('Reset rejected'));
					ui.addNotification(null, E('p', _('Rill learning state was reset. Reloading status.')), 'info');
					setTimeout(function() { location.reload(); }, 500);
				}).catch(function(error) {
					utils.noticeError(_('Unable to reset learning state.'), _('The previous learning state was preserved.'), error);
				}).finally(function() { utils.resetBusy(button); });
			}, _('Reset'), true);
		};

		s = m.section(form.TypedSection, 'rill', _('Live State'));
		s.anonymous = true;
		o = s.option(form.DummyValue, '_channel', _('Runtime Channel'));
		o.cfgvalue = function() {
			var i = status.intelligence || {};
			/*
			 * packageChannel is the installed Runtime package (stable /
			 * legacy-preview / unknown) and is the value that gates Rill. Payloads
			 * written before the split only carried the protocol channel, so keep a
			 * fallback instead of showing Unknown for older status files.
			 */
			return i.packageChannel || i.channel || _('Unknown');
		};
		o.description = _('Installed Runtime package channel. Only Stable is accepted.');
		o = s.option(form.DummyValue, '_protocol', _('Runtime Protocol'));
		o.cfgvalue = function() { return (status.intelligence || {}).protocolChannel || _('Not running'); };
		o.description = _('Protocol surface reported by the Runtime process; the Stable package still speaks the legacy "preview" protocol.');
		o = s.option(form.DummyValue, '_api', _('Runtime API'));
		o.cfgvalue = function() { return (status.intelligence || {}).runtimeApiVersion || _('Unknown'); };
		o = s.option(form.DummyValue, '_schema', _('Feature Schema'));
		o.cfgvalue = function() {
			var i = status.intelligence || {};
			return (i.featureSchemaVersion || '?') + (i.featureSchemaHash ? ' / ' + i.featureSchemaHash : '');
		};
		o = s.option(form.DummyValue, '_generation', _('State / Model Generation'));
		o.cfgvalue = function() {
			var i = status.intelligence || {};
			return (i.stateGeneration || 0) + ' / ' + (i.modelGeneration || 0);
		};
		o = s.option(form.DummyValue, '_health', _('Runtime Health'));
		o.cfgvalue = function() { var i = status.intelligence || {}; return utils.statusLabel('health', i.health) + (i.resourcePressure ? ' / ' + _('Resource pressure') : ''); };
		o = s.option(form.DummyValue, '_resource', _('Resource Guard'));
		o.cfgvalue = function() {
			var i = status.intelligence || {}, x = i.inspect || {}, u = x.resourceUtilization || {}, p = x.resourceProfile || {};
			return _('pressure') + ': ' + (i.resourcePressure ? _('yes') : _('no')) + ', ' + _('state bytes') + ': ' + (u.stateBytes || 0) + ' / ' + (p.maxModelStateBytes || '?') + ', ' + _('pending') + ': ' + (u.pendingDecisions || 0) + ' / ' + (p.maxPendingDecisions || '?');
		};
		o = s.option(form.DummyValue, '_inspect', _('Runtime Inspect'));
		o.cfgvalue = function() { var i = status.intelligence || {}, x = i.inspect || {}; return _('pending') + ': ' + (x.pendingDecisions || i.pendingDelayedFeedback || 0) + ', ' + _('completed') + ': ' + (x.completedDecisions || i.delayedCompleted || 0) + ', ' + _('last error') + ': ' + utils.statusLabel('error', x.lastError || 'none'); };
		o = s.option(form.DummyValue, '_evidence_freshness', _('Evidence Freshness'));
		o.cfgvalue = function() {
			var i = status.intelligence || {};
			var freshness = utils.statusLabel('freshness', i.qualificationFreshness || 'none');
			var health = utils.statusLabel('evaluation', i.evaluationHealth || 'insufficient');
			return freshness + ' / ' + health;
		};
		o.description = _('Fresh evidence keeps full confidence, stale evidence lowers it, expired evidence falls back to Native selection.');
		o = s.option(form.DummyValue, '_context', _('Learning Context'));
		o.cfgvalue = function() {
			var i = status.intelligence || {};
			var c = status.learningContext || i.learningContext || {};
			var changed = status.contextChanged !== undefined ? status.contextChanged : i.contextChanged;
			var changedAt = status.contextChangedAt || i.contextChangedAt || null;
			return (c.contextFingerprint || _('Unknown')) + (changed ? ' / ' + _('changed') : '') + (changedAt ? ' / ' + _('last changed') + ': ' + changedAt : '');
		};
		o = s.option(form.DummyValue, '_confidence_reasons', _('Confidence Reasons'));
		o.cfgvalue = function() {
			var d = status.decision || {}, reasons = d.confidenceReasons || status.confidenceReasons || [];
			return reasons.length ? utils.statusReasons(reasons) : _('Unavailable / Native fallback');
		};
		o = s.option(form.DummyValue, '_evidence', _('Decision Evidence'));
		o.cfgvalue = function() {
			var e = status.evidenceAggregate || (status.intelligence || {}).evidenceAggregate || {};
			return _('comparable') + ': ' + (e.comparableDecisions || 0) + ', ' + _('wins') + ': ' + (e.wins || 0) + ', ' + _('ties') + ': ' + (e.ties || 0) + ', ' + _('losses') + ': ' + (e.losses || 0) + ', Δ ' + (e.meanRewardDelta == null ? '?' : Number(e.meanRewardDelta).toFixed(3));
		};
		o = s.option(form.DummyValue, '_holdout', _('Native Holdout'));
		o.cfgvalue = function() {
			var e = status.evidenceAggregate || (status.intelligence || {}).evidenceAggregate || {};
			return _('performed') + ': ' + (e.holdoutCount || 0) + ', ' + _('failures') + ': ' + (e.holdoutFailures || 0) + ' / ' + _('non-blocking');
		};
		o = s.option(form.DummyValue, '_fallback', _('Fallback Reason'));
		o.cfgvalue = function() { var reason = status.fallbackReason || (status.intelligence || {}).lastResetReason; return reason ? utils.statusLabel('reason', reason) : _('None'); };
		o = s.option(form.DummyValue, '_source_policy', _('Source Strategy Loop'));
		o.cfgvalue = function() {
			var p = status.sourcePolicy || diagnostics.sourcePolicy || {};
			return _('deterministic') + ': ' + (p.deterministic ? _('yes') : _('no')) + ', ' + _('requested') + ': ' + utils.statusLabel('mode', p.requested || '?') + ', ' + _('effective') + ': ' + utils.statusLabel('mode', p.effective || '?');
		};
		o = s.option(form.DummyValue, '_reuse_policy', _('Reuse / Full Optimize'));
		o.cfgvalue = function() {
			var r = status.reusePolicy || {};
			return _('Native hard gate') + ': ' + (r.actualPolicy || _('Unknown')) + ', ' + _('reason') + ': ' + (r.reason || _('none'));
		};
		o = s.option(form.DummyValue, '_efficiency', _('Probe Efficiency'));
		o.cfgvalue = function() { var e = status.efficiency || status.probeMetrics || {}; return _('probed') + ': ' + (e.candidatesProbed || 0) + ' / ' + (e.candidatesConsidered || 0) + ', ' + _('avoided') + ': ' + (e.avoidedProbes || 0) + ', ' + _('early stop') + ': ' + (e.earlyStopHit ? _('yes') : _('no')); };
		o = s.option(form.DummyValue, '_comparison', _('Native vs Rill'));
		o.cfgvalue = function() { var i = status.intelligence || {}; return _('native') + ': ' + (i.nativeReward == null ? '?' : i.nativeReward.toFixed(3)) + ', ' + _('Rill') + ': ' + (i.rillReward == null ? '?' : i.rillReward.toFixed(3)) + ', ' + _('regret') + ': ' + (i.shadowRegret == null ? 0 : i.shadowRegret.toFixed(3)); };
		o = s.option(form.DummyValue, '_prefix', _('Prefix Intelligence'));
		o.cfgvalue = function() { var p = diagnostics.prefixIntelligence || {}; return _('tracked') + ': ' + (p.trackedPrefixes || 0) + ', ' + _('high quality') + ': ' + ((p.recentHighQuality || []).length) + ', ' + _('low quality') + ': ' + ((p.recentLowQuality || []).length); };
		o = s.option(form.DummyValue, '_colo', _('Colo Intelligence'));
		o.cfgvalue = function() { var c = diagnostics.coloIntelligence || {}; return _('observed') + ': ' + (c.observedColoCount || 0) + ', ' + _('latest') + ': ' + (c.latestObservedColo || _('Unknown')) + ', ' + _('Unknown') + ': ' + (c.unknownCount || 0); };

	utils.createHandleSave(m, this);
	utils.createHandleSaveApply(m, this);
	var renderContents = m.renderContents.bind(m);
	m.renderContents = function() { return renderContents().then(function(node) { decorateIntelligence(node, status, diagnostics, callDiagnostics); return decorateRuntimeManagement(node, runtimeManager); }); };
	return utils.renderWithFooter(m.render(), utils.FOOTER_OPTIONS);
	}
});
