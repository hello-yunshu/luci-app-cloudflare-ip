'use strict';
'require uci';
'require rpc';
'require ui';
'require dom';
'require baseclass';

var FOOTER_VERSION = '@PKG_FULL_VERSION@';

var FOOTER_OPTIONS = {
	project: _('Cloudflare IP Optimization'),
	repoUrl: 'https://github.com/hello-yunshu/luci-app-cloudflare-ip'
};

var saveApplySequence = 0;

/* Bump whenever packaged CFI menu entries are removed or their route shape
 * changes. This is deliberately independent of the package release. */
var CFI_MENU_SCHEMA = 3;
var CFI_MENU_RELOAD_KEY = 'cfi.menu-reload.' + CFI_MENU_SCHEMA;
var CFI_DEPRECATED_MENU_ROUTES = [ 'openclash', 'passwall', 'passwall2', 'homeproxy' ];
var cfiMenuCheckStarted = false;
var cfiUserEditedForm = false;

var callApplyConfig = rpc.declare({ object: 'uci', method: 'apply', params: [ 'timeout', 'rollback' ], reject: true });
var callConfirmConfig = rpc.declare({ object: 'uci', method: 'confirm', reject: true });
var callReadConfig = rpc.declare({ object: 'uci', method: 'get', params: [ 'config' ], expect: { values: {} }, reject: true });

var callStatus = rpc.declare({ object: 'cf_ip', method: 'status', expect: { '': {} } });
var callCheckEnv = rpc.declare({ object: 'cf_ip', method: 'check-env', expect: { '': {} } });
var callValidateConfig = rpc.declare({ object: 'cf_ip', method: 'validate-config', params: [ 'candidate' ], expect: { '': {} } });
var callValidateTargets = rpc.declare({ object: 'cf_ip', method: 'validate-targets', params: [ 'targets', 'dnsResolver' ], expect: { '': {} } });
var callTargetAutodetect = rpc.declare({
	object: 'cf_ip', method: 'target-autodetect',
	params: { input: 'input', host: 'host', port: 'port', path: 'path', family: 'family', adapter: 'adapter', scheme: 'scheme', sni: 'sni', resolver: 'resolver', timeoutSec: 'timeoutSec' },
	expect: { '': {} }
});
var callServiceRestart = rpc.declare({ object: 'cf_ip', method: 'restart', expect: { '': {} } });
var callHostsSyncRpc = rpc.declare({ object: 'cf_ip', method: 'hosts-sync', expect: { '': {} } });
var callHostsEnableRpc = rpc.declare({ object: 'cf_ip', method: 'hosts-enable', params: [ 'enabled' ], expect: { '': {} } });

/* User-facing labels for backend state codes. Unknown values keep the raw code
 * visible instead of silently rendering English machine identifiers. */
var STATUS_LABELS = {
	mode: {
		off: _('Off'),
		shadow: _('Shadow'),
		assisted: _('Assisted'),
		guarded: _('Guarded'),
		native: _('Native')
	},
	qualification: {
		cold: _('Cold start'),
		learning: _('Learning'),
		shadow: _('Shadow'),
		'shadow-qualified': _('Qualified'),
		'guarded-assisted': _('Guarded assisted'),
		insufficient: _('Insufficient'),
		negative: _('Regression'),
		qualified: _('Qualified'),
		'reset-required': _('Reset required'),
		pending: _('Pending'),
		unknown: _('Unknown')
	},
	freshness: {
		fresh: _('Fresh'),
		stale: _('Stale'),
		expired: _('Expired'),
		none: _('No evidence'),
		unknown: _('Unknown')
	},
	evaluation: {
		healthy: _('Healthy'),
		insufficient: _('Insufficient'),
		negative: _('Regression'),
		stale: _('Stale'),
		cold: _('Cold start'),
		unknown: _('Unknown')
	},
	health: {
		healthy: _('Healthy'),
		degraded: _('Degraded'),
		unhealthy: _('Unhealthy'),
		unknown: _('Unknown'),
		unavailable: _('Unavailable'),
		error: _('Error')
	},
	confidence: {
		high: _('High'),
		medium: _('Medium'),
		low: _('Low'),
		unknown: _('Unknown'),
		unavailable: _('Unavailable')
	},
	runtime: {
		disabled: _('Disabled'),
		'not-installed': _('Not installed'),
		ready: _('Ready'),
		error: _('Error'),
		unavailable: _('Unavailable')
	},
	error: {
		none: _('None'),
		timeout: _('Timeout'),
		unavailable: _('Unavailable'),
		not_installed: _('Not installed'),
		invalid_response: _('Invalid response'),
		permission_denied: _('Permission denied'),
		error: _('Error')
	},
	reason: {
		disabled: _('Disabled'),
		manual_reset: _('Manual reset'),
		verified_replacement: _('Replacement model verified'),
		reset_required: _('Reset required'),
		no_safe_candidate: _('No candidate passed the Rill checks'),
		rill_unavailable_or_error: _('Rill ranking unavailable'),
		assisted_not_qualified: _('Not qualified'),
		runtime_resource_pressure: _('Resource pressure'),
		runtime_unhealthy: _('Runtime unhealthy'),
		runtime_health_or_generation_gate: _('Runtime checks pending'),
		insufficient_feedback: _('Insufficient feedback'),
		insufficient_samples: _('Insufficient samples'),
		qualification_missing: _('Qualification missing'),
		not_qualified: _('Not qualified'),
		runtime_unavailable: _('Runtime unavailable'),
		runtime_not_installed: _('Runtime not installed'),
		consumer_unavailable: _('Consumer unavailable'),
		consumer_not_qualified: _('Consumer not qualified'),
		context_changed: _('Context changed'),
		stale_evidence: _('Stale evidence'),
		holdout_censored: _('Holdout censored'),
		resource_pressure: _('Resource pressure'),
		timeout: _('Timeout'),
		error: _('Error')
	}
};

var SOURCE_STATE_LABELS = {
	fresh: _('Fresh'),
	stale: _('Cached / stale'),
	missing: _('Not fetched'),
	error: _('Error')
};

var SOURCE_ERROR_LABELS = {
	fetch_failed: _('Download failed'),
	parse_failed: _('List could not be parsed'),
	timeout: _('Source request timed out'),
	http_error: _('Source returned an HTTP error'),
	invalid_url: _('Source URL is invalid or insecure'),
	unsupported_content: _('Source returned an unsupported list'),
	empty: _('Source returned no usable addresses'),
	disabled: _('Source is disabled')
};

function statusLabel(kind, value) {
	if (value === undefined || value === null || value === '')
		return _('Unknown');
	var code = String(value);
	var table = STATUS_LABELS[kind] || {};
	return table[code] || _('Unknown');
}

function statusKnown(kind, value) {
	var code = String(value == null ? '' : value);
	return !!((STATUS_LABELS[kind] || {})[code]);
}

/*
 * The v2 engine stores run timestamps as UTC ISO-8601 (`2026-11-22T23:32:12Z`)
 * while the legacy engine wrote local `YYYY-MM-DD HH:MM:SS`. Rendering the raw
 * string showed a router at UTC+8 yesterday's date after a morning run, so every
 * timestamp is normalised to the browser's local time here. Unparsable values
 * are returned untouched instead of being replaced by 'Invalid Date'.
 */
function formatTimestamp(value) {
	if (value === undefined || value === null || value === '')
		return '-';

	var text = String(value);
	var parsed = new Date(text);

	if (isNaN(parsed.getTime()))
		return text;

	var pad = function(number) { return (number < 10 ? '0' : '') + number; };

	return parsed.getFullYear() + '-' + pad(parsed.getMonth() + 1) + '-' + pad(parsed.getDate()) +
		' ' + pad(parsed.getHours()) + ':' + pad(parsed.getMinutes()) + ':' + pad(parsed.getSeconds());
}

function statusReasons(values) {
	if (!values || !values.length)
		return _('None');
	return values.map(function(value) {
		return statusLabel('reason', value);
	}).join(', ');
}

function collectUnknownStatusCodes(status) {
	status = status || {};
	var intelligence = status.intelligence || {};
	var adaptive = status.adaptiveMeasurement || {};
	var decision = status.decision || {};
	var health = status.operationalHealth || {};
	var sourcePolicy = status.sourcePolicy || {};
	var reuse = status.reusePolicy || {};
	var found = [];
	function add(kind, field, value) {
		if (value === undefined || value === null || value === '') return;
		if (!statusKnown(kind, value)) found.push(field + '=' + String(value));
	}
	add('mode', 'requestedMode', status.requestedMode || intelligence.requestedMode);
	add('mode', 'effectiveMode', status.effectiveMode || intelligence.effectiveMode);
	add('reason', 'fallbackReason', status.fallbackReason || intelligence.fallbackReason);
	add('health', 'operationalHealth.state', health.state);
	add('confidence', 'confidenceLevel', decision.confidenceLevel || intelligence.confidenceLevel);
	add('runtime', 'intelligence.state', intelligence.state);
	add('qualification', 'qualificationState', intelligence.qualificationState || adaptive.qualificationState);
	add('freshness', 'qualificationFreshness', intelligence.qualificationFreshness);
	add('evaluation', 'evaluationHealth', intelligence.evaluationHealth);
	add('mode', 'adaptive.requestedMode', adaptive.requestedMode);
	add('mode', 'adaptive.effectiveMode', adaptive.effectiveMode);
	add('reason', 'adaptive.lastFallbackReason', adaptive.lastFallbackReason);
	add('mode', 'sourcePolicy.requested', sourcePolicy.requested);
	add('mode', 'sourcePolicy.effective', sourcePolicy.effective);
	add('reason', 'reusePolicy.reason', reuse.reason);
	add('error', 'intelligence.inspect.lastError', (intelligence.inspect || {}).lastError);
	(health.reasonCodes || []).forEach(function(code, index) {
		if (code !== undefined && code !== null && code !== '' && !statusKnown('reason', code))
			found.push('health.reasonCodes[' + index + ']=' + String(code));
	});
	(decision.confidenceReasons || status.confidenceReasons || []).forEach(function(code, index) {
		if (code !== undefined && code !== null && code !== '' && !statusKnown('reason', code))
			found.push('confidenceReasons[' + index + ']=' + String(code));
	});
	return found;
}

function sourceStateLabel(entry) {
	entry = entry || {};
	if (entry._rpcError) return _('Unable to load');
	if (entry.success === true) return entry.stale ? _('Cached / stale') : _('Fresh');
	if (entry.lastError && SOURCE_ERROR_LABELS[entry.lastError]) return SOURCE_ERROR_LABELS[entry.lastError];
	return _('Error');
}

function sourceErrorNode(code) {
	if (!code) return '\u2014';
	if (SOURCE_ERROR_LABELS[code]) return SOURCE_ERROR_LABELS[code];
	return E('div', { 'class': 'cfi-source-error' }, [
		E('span', {}, _('Source error')),
		technicalDetails(String(code))
	]);
}

function errorText(error) {
	if (error === undefined || error === null || error === '') return _('Unknown');
	if (typeof error === 'string') return error;
	if (error.message) return error.message;
	try { return JSON.stringify(error); } catch (e) { return String(error); }
}

/* Backend errors are intentionally machine-readable for logs, but operators
 * should not have to read raw English sentences in the LuCI error cards.
 * Translate known backend codes and plain-text messages at presentation time,
 * while leaving JSON payloads and unknown codes intact for diagnosis. */
function errorCodeMessage(code) {
	switch (String(code || '')) {
	case 'busy':
	case 'lock_busy':
	case 'gate_busy':
		return _('Another CFI task is running');
	case 'mark_path_check_failed':
		return _('Candidate range check failed');
	case 'mark_path_check_timeout':
		return _('Candidate range check timed out');
	case 'mark_rpc_timeout':
		return _('The component request timed out. Read the task status before retrying, because a timeout does not prove that the backend operation stopped.');
	case 'mark_rpc_failed':
		return _('The component operation could not be completed. Read the current task and package state before retrying.');
	case 'mark_rpc_unavailable':
		return _('The CFI backend RPC is unavailable. Reload the page and try again.');
	case 'cfi_hosts_alias':
		return _('CFI Hosts aliases cannot be used as validation targets.');
	case 'reserved_host':
		return _('Local or reserved domains cannot be used as validation targets.');
	case 'derived_config_invalid':
		return _('The detected configuration could not be validated');
	case 'timeout':
		return _('Timed out');
	case 'connection_refused':
		return _('Connection refused');
	case 'connection_failed':
	case 'connect':
		return _('Connection failed');
	case 'dns':
	case 'dns_failed':
		return _('DNS resolution failed');
	case 'flock_failed':
		return _('Unable to acquire the CFI writer lock: flock failed.');
	case 'flock_unavailable':
		return _('Unable to acquire the CFI writer lock: the flock command is missing.');
	case 'unsafe_runtime':
	case 'unsafe_gate':
	case 'invalid_lock':
		return _('The CFI writer lock metadata is unsafe or incomplete.');
	case 'runtime_unavailable':
	case 'gate_unavailable':
	case 'pid_write_failed':
	case 'cleanup_failed':
		return _('Failed to initialize the CFI writer lock metadata.');
	case 'unknown_action':
		return _('Unknown operation.');
	case 'uci_set_failed':
	case 'uci_commit_failed':
		return _('Unable to write the UCI configuration.');
	case 'invalid_request':
	case 'invalid request':
		return _('Invalid request.');
	case 'cf-ip-auto returned no valid result':
		return _('CFI returned no valid result. Check the service status and logs.');
	}
	return '';
}

function localizeErrorLine(line) {
	var value = String(line == null ? '' : line).trim();
	if (!value) return line;
	if (/another v2 instance is running/i.test(value))
		return _('Another CFI task is running');
	var flock = value.match(/writer lock unavailable:\s*flock failed \(rc=(-?\d+)\)/i);
	if (flock) {
		var label = _('Unable to acquire the CFI writer lock: flock failed (rc=%s).');
		return typeof label.format === 'function' ? label.format(flock[1]) : String(label).replace('%s', flock[1]);
	}
	if (/writer lock unavailable:\s*flock is missing/i.test(value))
		return _('Unable to acquire the CFI writer lock: the flock command is missing.');
	if (/writer lock metadata is unsafe or incomplete/i.test(value))
		return _('The CFI writer lock metadata is unsafe or incomplete.');
	if (/failed to initialize writer lock metadata/i.test(value))
		return _('Failed to initialize the CFI writer lock metadata.');
	if (/CFI Hosts aliases cannot be (?:used as )?validation targets/i.test(value))
		return _('CFI Hosts aliases cannot be used as validation targets.');
	if (/Local or reserved domains cannot be used as validation targets/i.test(value))
		return _('Local or reserved domains cannot be used as validation targets.');
	if (/The detected configuration could not be validated/i.test(value))
		return _('The detected configuration could not be validated');
	if (/^(?:timed out|timeout)$/i.test(value))
		return _('Timed out');
	if (/^connection refused$/i.test(value))
		return _('Connection refused');
	if (/^connection failed$/i.test(value))
		return _('Connection failed');
	return line;
}

function localizeErrorMessage(text) {
	var value = String(text == null ? '' : text);
	var trimmed = value.trim();
	if (!trimmed) return trimmed;
	if (trimmed.charAt(0) === '{' || trimmed.charAt(0) === '[')
		return value;
	var byCode = errorCodeMessage(trimmed);
	if (byCode) return byCode;
	if (value.indexOf('\n') >= 0)
		return value.split('\n').map(localizeErrorLine).join('\n');
	return localizeErrorLine(value);
}

/* Presentation text for errors and backend messages. `errorText()` remains
 * raw for logic checks (for example timeout detection) and diagnostics. */
function errorDisplayText(error) {
	if (error && typeof error === 'object') {
		var code = error.code || error.errorCode;
		if (code) {
			var byCode = errorCodeMessage(code);
			if (byCode) return byCode;
		}
	}
	return localizeErrorMessage(errorText(error));
}

function copyText(text) {
	if (navigator.clipboard && navigator.clipboard.writeText)
		return navigator.clipboard.writeText(text).catch(function() { return copyTextFallback(text); });
	return copyTextFallback(text);
}

function copyTextFallback(text) {
	return Promise.resolve().then(function() {
		var area = E('textarea', { 'class': 'cfi-copy-source' }, text);
		document.body.appendChild(area);
		try {
			area.select();
			if (!document.execCommand('copy'))
				throw new Error(_('Copy command was rejected'));
			return true;
		} finally {
			document.body.removeChild(area);
		}
	});
}

function copyButton(text, label, extraClass) {
	var defaultLabel = label || _('Copy technical details');
	var button = E('button', {
		'class': 'cbi-button' + (extraClass ? ' ' + extraClass : ''),
		'type': 'button',
		'aria-label': label || _('Copy technical details')
	}, defaultLabel);
	if (button && typeof button.addEventListener === 'function') button.addEventListener('click', function() {
		copyText(text).then(function() {
			button.textContent = _('Copied');
			window.setTimeout(function() { button.textContent = defaultLabel; }, 1500);
		}).catch(function(error) {
			noticeError(_('Unable to copy technical details.'), error);
		});
	});
	return button;
}

function technicalDetails(error) {
	var raw = errorDisplayText(error);
	return E('details', { 'class': 'cfi-error-details' }, [
		E('summary', {}, _('Technical details')),
		E('div', { 'class': 'cfi-tech-panel' }, [
			E('pre', { 'class': 'cfi-log-area cfi-log-pre cfi-tech-pre' }, raw),
			copyButton(raw, _('Copy'), 'cfi-tech-copy')
		])
	]);
}

function errorNotice(title, message, error) {
	return E('div', { 'class': 'cfi-error-notice' }, [
		E('p', {}, title),
		message ? E('p', {}, errorDisplayText(message)) : '',
		technicalDetails(error)
	]);
}

function errorPanel(title, message, error) {
	return E('div', { 'class': 'alert-message error', 'role': 'alert' }, [
		E('p', {}, title),
		message ? E('p', {}, errorDisplayText(message)) : '',
		technicalDetails(error)
	]);
}

function activeModal() {
	if (typeof document === 'undefined' || !document.body ||
	    !document.body.classList || !document.body.classList.contains('modal-overlay-active') ||
	    typeof document.querySelector !== 'function')
		return null;
	return document.querySelector('#modal_overlay > .modal');
}

function clearModalNotification() {
	var modal = activeModal();
	if (!modal || typeof modal.querySelectorAll !== 'function')
		return;
	var notices = modal.querySelectorAll('.cfi-modal-notification');
	Array.prototype.forEach.call(notices, function(node) {
		if (node && node.parentNode)
			node.parentNode.removeChild(node);
	});
}

function modalHasNotification() {
	var modal = activeModal();
	return !!(modal && typeof modal.querySelector === 'function' &&
		modal.querySelector('.cfi-modal-notification'));
}

function showModalError(title, message, error) {
	var modal = activeModal();
	if (!modal)
		return null;
	clearModalNotification();
	var alert = errorPanel(title, message, error);
	alert.classList.add('cfi-modal-notification');
	var heading = typeof modal.querySelector === 'function' ? modal.querySelector('h4') : null;
	if (heading && heading.parentNode === modal)
		modal.insertBefore(alert, heading.nextSibling);
	else
		modal.insertBefore(alert, modal.firstChild);
	if (typeof alert.scrollIntoView === 'function')
		alert.scrollIntoView({ block: 'nearest' });
	return alert;
}

function noticeError(title, message, error) {
	if (arguments.length < 3) { error = message; message = ''; }
	if (showModalError(title, message, error))
		return;
	ui.addNotification(null, errorNotice(title, message, error), 'error');
}

function isUciNoData(error) {
	return error === 5 || /\bubus code 5\b/.test(error && error.message ? error.message : String(error));
}

function safeApply() {
	/* uci.apply() schedules confirmation later and resolves before that timer.
	 * A page reload can cancel it, silently rolling the saved settings back. */
	return callApplyConfig(30, true).then(function(code) {
		if (code === 5) throw code;
		if (code !== 0) throw new Error(_('Unable to verify the applied configuration. Reload and try again.'));
		return true;
	}).catch(function(error) {
		if (isUciNoData(error)) return false;
		throw error;
	});
}

function confirmAppliedConfig(transactionStarted) {
	return callConfirmConfig().then(function(code) {
		if (code === 5) throw code;
		if (code !== 0) throw new Error(_('Unable to verify the applied configuration. Reload and try again.'));
	}).catch(function(error) {
		/* No transaction is acceptable only after no-data apply AND exact readback. */
		if (!transactionStarted && isUciNoData(error)) return;
		throw new Error(error && error.message ? error.message : String(error));
	});
}

function setBusy(button, label) {
	if (!button)
		return;
	button.disabled = true;
	button.setAttribute('aria-busy', 'true');
	if (button.getAttribute('data-original-title') == null)
		button.setAttribute('data-original-title', button.textContent);
	button.textContent = label;
}

function resetBusy(button) {
	if (!button)
		return;
	button.disabled = false;
	button.removeAttribute('aria-busy');
	button.textContent = button.getAttribute('data-original-title') || button.textContent;
	button.removeAttribute('data-original-title');
}

function confirmAction(title, message, onConfirm, confirmLabel, danger) {
	var modalOpen = true;
	var busy = false;
	var cancelBtn;
	var confirmBtn;
	var label = confirmLabel || _('Confirm');

	function setConfirmBusy(state) {
		busy = state;
		if (confirmBtn) {
			confirmBtn.disabled = state;
			if (state)
				confirmBtn.setAttribute('aria-busy', 'true');
			else
				confirmBtn.removeAttribute('aria-busy');
		}
		if (cancelBtn)
			cancelBtn.disabled = state;
	}

	function fail(error) {
		if (!modalOpen)
			return;
		setConfirmBusy(false);
		if (!modalHasNotification())
			showModalError(_('Operation failed'), error ? errorDisplayText(error) : '', error);
	}

	cancelBtn = E('button', {
		'class': 'btn',
		'click': function() {
			if (busy)
				return;
			modalOpen = false;
			ui.hideModal();
		}
	}, _('Cancel'));
	confirmBtn = E('button', {
		'class': 'cbi-button ' + (danger ? 'cbi-button-negative' : 'cbi-button-reset'),
		'click': function() {
			if (busy || !modalOpen)
				return;
			clearModalNotification();
			setConfirmBusy(true);
			Promise.resolve().then(function() {
				return onConfirm();
			}).then(function() {
				if (!modalOpen)
					return;
				if (modalHasNotification()) {
					setConfirmBusy(false);
					return;
				}
				setConfirmBusy(false);
				modalOpen = false;
				ui.hideModal();
			}).catch(function(error) {
				fail(error);
			});
		}
	}, label);

	ui.showModal(title, [
		E('p', {}, message),
		E('div', { 'class': 'right' }, [ cancelBtn, confirmBtn ])
	]);
}

function reloadSoon(delay, isActive) {
	window.setTimeout(function() {
		if (isActive && !isActive()) return;
		window.location.reload();
	}, delay || 1200);
}

function waitForServiceReady(callStatus, options) {
	options = options || {};
	var interval = options.interval || 3000;
	var timeout = options.timeout || 120000;
	var isReady = options.isReady || function(s) {
		return s && s.running === true && s.last_result !== 'running' && s.jobRunning !== true && s.active_run !== true;
	};
	return new Promise(function(resolve, reject) {
		var settled = false, pollTimer = null, activeTimer = null, deadlineTimer = null;
		function finish(error, status) {
			if (settled) return;
			settled = true;
			[pollTimer, activeTimer, deadlineTimer].forEach(function(timer) {
				if (timer !== null) window.clearTimeout(timer);
			});
			if (error) reject(error); else resolve(status);
		}
		function failure(code, message) {
			var error = new Error(message);
			error.code = code;
			finish(error);
		}
		function active() {
			if (settled) return false;
			if (options.isActive && !options.isActive()) {
				failure('ServiceReadyCancelled', _('Service readiness check was cancelled.'));
				return false;
			}
			return true;
		}
		function checkActive() {
			try {
				if (active()) activeTimer = window.setTimeout(checkActive, interval);
			} catch (error) { finish(error); }
		}
		function poll() {
			try { if (!active()) return; } catch (error) { finish(error); return; }
			Promise.resolve().then(callStatus).then(function(status) {
				if (!active()) return;
				status = status || {};
				if (status.success === false) {
					failure('ServiceStatusError', status.error || _('Error'));
					return;
				}
				if (isReady(status)) finish(null, status);
				else pollTimer = window.setTimeout(poll, interval);
			}).catch(function(error) { finish(error); });
		}
		deadlineTimer = window.setTimeout(function() {
			failure('ServiceReadyTimeout', _('Service did not become ready before the timeout. Check service status and logs.'));
		}, timeout);
		if (options.isActive) checkActive();
		poll();
	});
}

function waitForRunStatus(fetchStatus, acknowledgement, options) {
	options = options || {};
	if (!acknowledgement || acknowledgement.success !== true || acknowledgement.accepted !== true ||
		acknowledgement.acknowledged !== true || typeof acknowledgement.runId !== 'string' || !acknowledgement.runId ||
		typeof acknowledgement.requestId !== 'string' || !acknowledgement.requestId)
		return Promise.reject(new Error((acknowledgement && acknowledgement.error) || _('Task startup was not confirmed. Check status and logs before retrying.')));
	return waitForServiceReady(fetchStatus, Object.assign({}, options, {
		isReady: function(status) {
			return status.runId === acknowledgement.runId && status.requestId === acknowledgement.requestId &&
				(status.active_run === true || status.jobRunning === true ||
					(typeof status.last_result === 'string' && status.last_result !== '' && status.last_result !== '-'));
		}
	})).catch(function(error) {
		if (error.code === 'ServiceReadyTimeout') {
			error.code = 'RunStatusTimeout';
			error.message = _('The started task has not published its status. Check status and logs before retrying.');
		}
		throw error;
	});
}

function requireSuccess(result) {
	if (!result || result.success !== true)
		throw new Error(result.error || _('service action failed'));
	return result || {};
}

function buildStagedCandidate() {
	var sections = {
		main: [ 'enabled', 'ip_count', 'validation_domains', 'validation_targets', 'dns_resolver', 'ip_type', 'bypass_proxy', 'speedtest_protocol', 'speedtest_cfcolo',
			'speedtest_dn', 'speedtest_dt', 'speedtest_threads', 'speedtest_ping_count', 'speedtest_tll',
			'speedtest_tl', 'startup_delay', 'work_dir', 'cron_interval', 'cron_custom',
			'cfst_persist', 'candidate_budget', 'probe_top_count', 'probe_concurrency', 'probe_timeout',
			'measurement_timeout', 'recovery_timeout', 'probe_batch_size', 'max_probe_count',
			'early_stop_enabled', 'source_policy', 'reuse_enabled', 'max_full_optimize_interval',
			'reuse_validation_timeout', 'reuse_loss_limit', 'reuse_ttfb_limit', 'reuse_total_limit',
			'github_mirror', 'verbose' ],
			rill: [ 'enabled', 'mode', 'runtime', 'state_file', 'timeout_ms', 'safe_top_k',
				'min_feedback_samples', 'delayed_feedback_minutes', 'evaluation_max_age_seconds',
				'evaluation_stale_seconds', 'training_max_age_seconds' ],
		lan: [ 'enabled', 'bind_address', 'port' ],
		hosts: [ 'enabled', 'binding' ]
	};
	var candidate = {};
	Object.keys(sections).forEach(function(section) {
		sections[section].forEach(function(option) {
			var value = uci.get('cf_ip', section, option);
			if (value !== undefined && value !== null)
				candidate['cf_ip.' + section + '.' + option] = value;
		});
	});
	return candidate;
}

function configSnapshot(values) {
	if (!values || typeof values !== 'object' || Array.isArray(values) || !Object.keys(values).length)
		throw new Error(_('Unable to verify the applied configuration. Reload and try again.'));
	var snapshot = Object.create(null);
	Object.keys(values).sort().forEach(function(name) {
		var section = values[name], options = Object.create(null);
		if (!section || typeof section !== 'object' || typeof section['.type'] !== 'string')
			throw new Error(_('Unable to verify the applied configuration. Reload and try again.'));
		Object.keys(section).sort().forEach(function(option) {
			if (option.charAt(0) !== '.') {
				var value = section[option];
				options[option] = Array.isArray(value) ? value.map(String) : String(value);
			}
		});
		snapshot[name] = { type: section['.type'], options: options };
	});
	return snapshot;
}

function stagedConfigSnapshot() {
	var sections = Object.create(null);
	uci.sections('cf_ip').forEach(function(section) {
		if (typeof section['.name'] !== 'string' || !section['.name'] || sections[section['.name']])
			throw new Error(_('Unable to verify the applied configuration. Reload and try again.'));
		sections[section['.name']] = section;
	});
	return configSnapshot(sections);
}

function readAppliedConfig(expected) {
	return Promise.all([ callReadConfig('cf_ip'), uci.changes() ]).then(function(result) {
		var values = result[0], changes = result[1];
		if (!changes || typeof changes !== 'object' || Array.isArray(changes))
			throw new Error(_('Unable to verify the applied configuration. Reload and try again.'));
		if (Object.prototype.hasOwnProperty.call(changes, 'cf_ip') && !Array.isArray(changes.cf_ip))
			throw new Error(_('Unable to verify the applied configuration. Reload and try again.'));
		if (changes.cf_ip && changes.cf_ip.length)
			throw new Error(_('Configuration still has uncommitted changes. Apply it again before restarting.'));
		if (JSON.stringify(configSnapshot(values)) !== JSON.stringify(expected))
			throw new Error(_('Applied configuration does not match the saved settings. Reload and review the configuration.'));
		return values;
	});
}

function cfiMenuHasDeprecatedRoute(node, path) {
	node = node || {};
	path = path || '';
	var actionPath = node.action && typeof node.action.path === 'string' ? node.action.path : '';
	var candidates = [ path, actionPath ];
	for (var i = 0; i < candidates.length; i++) {
		var match = /(?:^|\/)cf_ip\/([^/]+)/.exec(candidates[i]);
		if (match && CFI_DEPRECATED_MENU_ROUTES.indexOf(match[1]) >= 0)
			return true;
	}
	var children = node.children || {};
	return Object.keys(children).some(function(key) {
		var childPath = path ? path + '/' + key : key;
		return cfiMenuHasDeprecatedRoute(children[key], childPath);
	});
}

function cfiFormIsDirty() {
	if (cfiUserEditedForm)
		return true;
	if (typeof document === 'undefined' || !document.querySelectorAll)
		return false;
	var dirty = false;
	document.querySelectorAll('#view input, #view select, #view textarea').forEach(function(node) {
		if (node.disabled || node.readOnly || node.type === 'button' || node.type === 'submit' || node.type === 'reset')
			return;
		if ((node.type === 'checkbox' || node.type === 'radio')) {
			if (node.checked !== node.defaultChecked) dirty = true;
		} else if (node.value !== node.defaultValue) {
			dirty = true;
		}
	});
	return dirty;
}

/* Return true when a reload was scheduled. Only CFI's own session marker is
 * touched; login data and unrelated LuCI/session storage survive. */
function cfiMenuReloadMarker(action, value) {
	// LuCI owns luci-session-store and may drop unrelated top-level keys while
	// starting a new page. Keep the one-shot marker inside the current session
	// object when the official Session API is available.
	if (ui && ui.session && typeof ui.session[action + 'LocalData'] === 'function') {
		try {
			if (action === 'get')
				return ui.session.getLocalData(CFI_MENU_RELOAD_KEY) === '1';
			ui.session.setLocalData(CFI_MENU_RELOAD_KEY, value);
			return action === 'set' ? true : null;
		} catch (e) {}
	}
	try {
		if (action === 'get')
			return window.sessionStorage.getItem(CFI_MENU_RELOAD_KEY) === '1';
		if (value == null)
			window.sessionStorage.removeItem(CFI_MENU_RELOAD_KEY);
		else
			window.sessionStorage.setItem(CFI_MENU_RELOAD_KEY, value);
		return true;
	} catch (e) {
		return action === 'get' ? false : null;
	}
}

function ensureMenuCacheCurrent(menuRoot) {
	if (cfiMenuCheckStarted)
		return false;
	cfiMenuCheckStarted = true;
	if (typeof window === 'undefined' || !window.sessionStorage || !ui || !ui.menu ||
	    typeof ui.menu.flushCache !== 'function')
		return false;
	var stale = cfiMenuHasDeprecatedRoute(menuRoot, '');
	if (!stale) {
		cfiMenuReloadMarker('set', null);
		return false;
	}
	if (cfiMenuReloadMarker('get')) {
		console.error('cloudflare-ip: stale CFI menu remains after one cache refresh; not reloading again');
		return false;
	}
	// Re-check at execution time: the menu promise may resolve after the user
	// started editing even if the initial render was clean.
	if (cfiFormIsDirty()) {
		console.warn('cloudflare-ip: stale CFI menu detected with unsaved form data; refresh manually after saving');
		return false;
	}
	try {
		if (cfiMenuReloadMarker('set', '1') !== true)
			throw new Error('session marker unavailable');
		ui.menu.flushCache();
		ui.menu.menu = null;
	} catch (e) {
		console.error('cloudflare-ip: unable to refresh LuCI menu cache', e);
		return false;
	}
	if (typeof location !== 'undefined' && typeof location.reload === 'function') {
		location.reload();
		return true;
	}
	return false;
}

function checkMenuCache() {
	if (typeof document !== 'undefined' && document.addEventListener && !document.__cfiMenuEditListener) {
		document.__cfiMenuEditListener = true;
		document.addEventListener('input', function(ev) {
			if (ev.target && ev.target.closest && ev.target.closest('#view'))
				cfiUserEditedForm = true;
		}, true);
		document.addEventListener('change', function(ev) {
			if (ev.target && ev.target.closest && ev.target.closest('#view'))
				cfiUserEditedForm = true;
		}, true);
	}
	if (cfiMenuCheckStarted || !ui || !ui.menu || typeof ui.menu.load !== 'function')
		return;
	Promise.resolve(ui.menu.load()).then(function(root) {
		ensureMenuCacheCurrent(root);
	}).catch(function(err) {
		console.warn('cloudflare-ip: menu structure check unavailable', err);
	});
}

function loadSharedCSS() {
	checkMenuCache();
	if (!document.getElementById('cfi-shared-css')) {
		var link = E('link', {
			'id': 'cfi-shared-css',
			'rel': 'stylesheet',
			'href': L.resource('cloudflare-ip/cloudflare-ip.css') + '?v=@PKG_FULL_VERSION@&ui=cfi-guide-32'
		});
		document.head.appendChild(link);
	}

	/* The native LuCI tab strip scrolls horizontally on narrow screens. Direct
	 * links can leave the active tab outside the clipped strip, so reveal it
	 * after LuCI has applied the active route. Keep the native strip and styles. */
	function revealActiveTab() {
		var menu = document.getElementById('tabmenu');
		var active = menu && menu.querySelector('.active a, a.active, a[aria-current="page"]');

		if (!active)
			return;

		var rect = active.getBoundingClientRect();
		if (rect.left < 0 || rect.right > window.innerWidth)
			active.scrollIntoView({ block: 'nearest', inline: 'nearest' });
	}

	if (window.requestAnimationFrame)
		window.requestAnimationFrame(function() {
			window.requestAnimationFrame(revealActiveTab);
		});

}

function footerSeparator(extraClass) {
	var className = 'ys-tool-footer-separator';
	if (extraClass)
		className += ' ' + extraClass;
	return E('span', { 'class': className }, '\u00a0·\u00a0');
}

function footerIcon(name) {
	if (typeof document === 'undefined' || !document.createElementNS)
		return null;
	var svgNS = 'http://www.w3.org/2000/svg';
	var svg = document.createElementNS(svgNS, 'svg');
	var path = document.createElementNS(svgNS, 'path');
	svg.setAttribute('class', 'ys-tool-footer-link-icon ' + name);
	svg.setAttribute('viewBox', '0 0 24 24');
	svg.setAttribute('width', '14');
	svg.setAttribute('height', '14');
	svg.setAttribute('aria-hidden', 'true');
	svg.setAttribute('focusable', 'false');
	svg.setAttribute('style', 'width:1em;height:1em;max-width:1em;max-height:1em;display:inline-block;flex:0 0 auto;vertical-align:-0.125em');
	if (name === 'github') {
		path.setAttribute('fill', 'currentColor');
		path.setAttribute('d', 'M12 2C6.48 2 2 6.58 2 12.26c0 4.53 2.87 8.37 6.84 9.73.5.09.68-.22.68-.49v-1.9c-2.78.62-3.37-1.22-3.37-1.22-.45-1.19-1.11-1.5-1.11-1.5-.91-.64.07-.63.07-.63 1 .07 1.53 1.06 1.53 1.06.9 1.57 2.35 1.12 2.92.86.09-.67.35-1.12.63-1.38-2.22-.26-4.56-1.14-4.56-5.07 0-1.12.39-2.03 1.03-2.75-.1-.26-.45-1.3.1-2.71 0 0 .84-.28 2.75 1.05A9.36 9.36 0 0 1 12 6.97c.85 0 1.71.12 2.51.34 1.91-1.33 2.75-1.05 2.75-1.05.55 1.41.2 2.45.1 2.71.64.72 1.03 1.63 1.03 2.75 0 3.94-2.34 4.8-4.57 5.06.36.32.68.94.68 1.9v2.82c0 .27.18.59.69.49A10.24 10.24 0 0 0 22 12.26C22 6.58 17.52 2 12 2z');
	} else if (name === 'x') {
		path.setAttribute('fill', 'currentColor');
		path.setAttribute('d', 'M18.244 2.25h3.308l-7.227 8.26 8.502 11.24H16.17l-5.214-6.817L4.99 21.75H1.68l7.73-8.835L1.254 2.25H8.08l4.713 6.231 5.451-6.231zm-1.161 17.52h1.833L7.084 4.126H5.117L17.083 19.77z');
	} else {
		return null;
	}
	svg.appendChild(path);
	return svg;
}

function footerLink(href, label, icon) {
	var children = [];
	var iconNode = icon ? footerIcon(icon) : null;
	if (iconNode)
		children.push(iconNode);
	children.push(E('span', { 'class': 'ys-tool-footer-link-label' }, label));
	return E('a', {
		'class': 'ys-tool-footer-link' + (icon ? ' ' + icon : ''),
		'href': href,
		'target': '_blank',
		'rel': 'noopener noreferrer'
	}, children);
}

function footerVersion(version) {
	var value = version && version !== '-' ? version : FOOTER_VERSION;
	if (!value || value === '-' || value.charAt(0) === '@')
		return '';
	return /^v/i.test(value) ? value : 'v' + value;
}

function renderFooter(options) {
	options = options || {};
	var project = options.project || FOOTER_OPTIONS.project;
	var version = footerVersion(options.version);
	var repoUrl = options.repoUrl || FOOTER_OPTIONS.repoUrl;
	return E('div', { 'class': 'ys-tool-footer' }, [
		E('div', { 'class': 'ys-tool-footer-brand' }, [
			E('span', { 'class': 'ys-tool-footer-mark' }, '云云舒'),
			footerSeparator('ys-tool-footer-title-separator'),
			E('span', { 'class': 'ys-tool-footer-title' }, project),
			version ? footerSeparator('ys-tool-footer-version-separator') : '',
			version ? E('span', { 'class': 'ys-tool-footer-version' }, version) : ''
		]),
		E('div', { 'class': 'ys-tool-footer-links' }, [
			E('span', { 'class': 'ys-tool-footer-project-link' }, footerLink(repoUrl, _('Project'))),
			footerSeparator('ys-tool-footer-project-separator'),
			footerLink('https://github.com/hello-yunshu', 'GitHub', 'github'),
			footerSeparator(),
			footerLink('https://x.com/yunyunyshu', '@云云舒', 'x')
		])
	]);
}

function appendFooter(node, options) {
	loadSharedCSS();
	if (node)
		node.appendChild(renderFooter(options));
	return node;
}

function renderWithFooter(rendered, options) {
	return Promise.resolve(rendered).then(function(node) {
		return appendFooter(node, options);
	});
}

function createHandleSave(m, owner) {
	owner = owner || m;
	owner.handleSave = function(ev) {
		var tasks = [];
		document.getElementById('maincontent')
			.querySelectorAll('.cbi-map').forEach(function(map) {
				tasks.push(dom.callClassMethod(map, 'save'));
			});
		return Promise.all(tasks);
	};
}

function createHandleSaveApply(m, view) {
	view = view || m;
	var pending = null;
	var generation = (view.__cfipApplyGeneration || 0) + 1;
	view.__cfipApplyGeneration = generation;
	view.handleSaveApply = function(ev, mode) {
		if (pending) return pending;
		var candidate, expected, transactionStarted, owner = this;
		var button = ev && ev.currentTarget && ev.currentTarget.tagName === 'BUTTON' ? ev.currentTarget : null;
		var root = m.root, buttonOwner = String(++saveApplySequence);
		function isActive() {
			return view.__cfipApplyGeneration === generation && (!root || root.isConnected !== false) && (!button || button.isConnected !== false);
		}
		function requireActive() {
			if (!isActive()) { var error = new Error('SaveApplyCancelled'); error.code = 'SaveApplyCancelled'; throw error; }
		}
		if (button) button.setAttribute('data-cfi-apply-owner', buttonOwner);
		setBusy(button, _('Applying configuration...'));
		var operation = Promise.resolve().then(function() { requireActive(); return owner.handleSave(ev); }).then(function() {
			requireActive();
			candidate = buildStagedCandidate();
			expected = stagedConfigSnapshot();
			return callValidateConfig(candidate).then(requireSuccess);
		}).then(function() {
			requireActive();
			return safeApply();
		}).then(function(started) {
			requireActive();
			transactionStarted = started;
			return readAppliedConfig(expected);
		}).then(function(applied) {
			requireActive();
			return confirmAppliedConfig(transactionStarted).then(function() { return applied; });
		}).then(function(applied) {
			requireActive();
			// Optional consumer hook: runs only after the configuration has been
			// confirmed, so a page can reconcile derived state (e.g. Hosts) without
			// committing anything during the save phase. Pages without a hook are
			// unaffected.
			if (typeof owner.handlePostConfirm === 'function')
				return owner.handlePostConfirm(applied).then(function() { return applied; });
			return applied;
		}).then(function(applied) {
			requireActive();
			if (!applied.main || applied.main.enabled !== '1') {
				ui.addNotification(null, E('p', _('Configuration saved and applied.')), 'info');
				reloadSoon(600, isActive);
				return;
			}

			ui.addNotification(null, E('p', _('Configuration saved. Restarting service...')), 'info');
			return callServiceRestart().then(requireSuccess).then(function() {
				requireActive();
				return waitForServiceReady(callStatus, { isActive: isActive });
			}).then(function(status) {
				requireActive();
				ui.addNotification(null, E('p', _('Configuration applied and service is ready.')), 'info');
				reloadSoon(300, isActive);
			});
		}).catch(function(e) {
			if (!isActive() || (e && e.code === 'SaveApplyCancelled')) return;
			if (e && e.cfipPostConfirm)
				noticeError(_('Configuration applied, but Hosts was not updated.'),
					_('The configuration was saved and applied. Retry the Hosts synchronization from the Hosts page.'), e);
			else
				noticeError(_('Unable to apply configuration.'), _('The previous applied configuration was preserved.'), e);
		});
		function cleanup() {
			if (button && button.getAttribute('data-cfi-apply-owner') === buttonOwner) {
				resetBusy(button); button.removeAttribute('data-cfi-apply-owner');
			}
			pending = null;
		}
		pending = operation.then(function(value) {
			cleanup(); return value;
		}, function(error) {
			cleanup(); throw error;
		});
		return pending;
	};
}

return baseclass.extend({
	safeApply: safeApply,
	setBusy: setBusy,
	resetBusy: resetBusy,
	reloadSoon: reloadSoon,
	confirmAction: confirmAction,
	statusLabel: statusLabel,
	statusKnown: statusKnown,
	formatTimestamp: formatTimestamp,
	statusReasons: statusReasons,
	collectUnknownStatusCodes: collectUnknownStatusCodes,
	sourceStateLabel: sourceStateLabel,
	sourceErrorNode: sourceErrorNode,
	errorText: errorText,
	errorDisplayText: errorDisplayText,
	errorNotice: errorNotice,
	errorPanel: errorPanel,
	noticeError: noticeError,
	showModalError: showModalError,
	clearModalNotification: clearModalNotification,
	technicalDetails: technicalDetails,
	copyText: copyText,
	copyButton: copyButton,
	waitForServiceReady: waitForServiceReady,
	waitForRunStatus: waitForRunStatus,
	requireSuccess: requireSuccess,
	loadSharedCSS: loadSharedCSS,
	ensureMenuCacheCurrent: ensureMenuCacheCurrent,
	cfiMenuHasDeprecatedRoute: cfiMenuHasDeprecatedRoute,
	callStatus: callStatus,
	callCheckEnv: callCheckEnv,
	callHostsSync: callHostsSyncRpc,
	callHostsEnable: callHostsEnableRpc,
	callValidateConfig: callValidateConfig,
	callValidateTargets: callValidateTargets,
	callTargetAutodetect: callTargetAutodetect,
	buildStagedCandidate: buildStagedCandidate,
	callServiceRestart: callServiceRestart,
	createHandleSave: createHandleSave,
	createHandleSaveApply: createHandleSaveApply,
	FOOTER_VERSION: FOOTER_VERSION,
	FOOTER_OPTIONS: FOOTER_OPTIONS,
	renderFooter: renderFooter,
	appendFooter: appendFooter,
	renderWithFooter: renderWithFooter
});
