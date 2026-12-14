'use strict';
'require view';
'require form';
'require uci';
'require cloudflare-ip/utils as utils';

var BYPASS_OPTION = 'bypass_proxy';
var IPTYPE_OPTION = 'ip_type';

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

function candidateScope(status) {
	if (!status || typeof status !== 'object')
		return { known: false, limited: false, label: null };
	var scope = Array.isArray(status.measurementScope) ? status.measurementScope : null;
	var fallback = false;
	if (!scope || !scope.length) {
		scope = Array.isArray(status.best_ips) ? status.best_ips : [];
		fallback = scope.length > 0;
	}
	var total = Number(status.measurement_input_count);
	var count = scope.length;
	var known = count > 0;
	var truncated = isFinite(total) && total > count;
	return {
		known: known,
		count: count,
		total: isFinite(total) && total >= 0 ? total : null,
		truncated: truncated,
		fallback: fallback,
		limited: fallback || truncated || (known && total === null),
		label: known ? (truncated
			? _('Status contains only the first %s of %s measured input candidates; the remainder was truncated.').format(count, total)
			: fallback
				? _('Selected best IPs only (%s); this legacy fallback is not the complete measured candidate pool.').format(count)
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

function reasonText(reason) {
	var labels = {
		direct_egress: _('Local output rules do not intercept HTTPS measurement traffic.'),
		identity_exempt: _('An existing socket-group exemption matches the measurement process.'),
		openclash_exempt_identity: _('An existing socket-group exemption matches the measurement process.'),
		candidate_scope_pending: _('The candidate scope is not known yet; the path is verified again before measuring.'),
		local_output_interception_unresolved: _('Local output rules redirect HTTPS traffic and no existing exemption matches a measurement identity.'),
		legacy_iptables_interception: _('Legacy iptables rules redirect local HTTPS traffic. CFI does not change them.'),
		socket_mark_not_enforceable: _('A packet-mark exemption was found, but the optional CFI Mark measurement executables are not installed. CFI does not claim a direct path.'),
		mark_execution_not_proven: _('A packet-mark exemption was found, but the pinned CFST/HTTPS executables could not both apply and verify that mark. CFI does not claim a direct path.'),
		socket_mark_exempt: _('The pinned CFST and HTTPS measurement executables apply the verified socket mark and match the output exemption.'),
		identity_enforcement_failed: _('The measurement identity could not be applied, so no direct path is claimed.'),
		family_unusable: _('A measured address family has no direct route.'),
		firewall_inventory_unavailable: _('The firewall inventory is unavailable, so this run does not verify the direct path.'),
		rule_inventory_unreadable: _('The firewall inventory could not be read, so this run does not verify the direct path.'),
		measurement_path_rule_intervention: _('A previous run stopped because local rules could intercept the measurement traffic. Results and Hosts were left unchanged.'),
		measurement_path_intervention: _('A previous run stopped because local rules could intercept the measurement traffic. Results and Hosts were left unchanged.'),
		measurement_path_changed: _('Firewall or proxy rules changed during a previous run, so its results were not published.'),
		bypass_disabled: _('Proxy bypass is off. Transparent proxies may affect results.')
	};
	return labels[reason] || _('The measurement path could not be classified.');
}

function mechanismText(mode) {
	switch (mode) {
	case 'native':     return _('Native');
	case 'identity':   return _('Process identity exemption');
	case 'mark':       return _('Traffic mark exemption');
	case 'combined':   return _('Combined direct mechanism');
	case 'unsupported': return _('Unsupported');
	case 'disabled':   return _('Disabled');
	default:           return _('Unknown');
	}
}

function familyText(path, family) {
	var ipType = path && path.ipType ? String(path.ipType) : 'ipv4';
	if (ipType !== 'both' && ipType !== family)
		return _('Not enabled');
	var families = path && path.families && typeof path.families === 'object' ? path.families : {};
	var entry = families[family] || families[family === 'ipv4' ? 'ip4' : 'ip6'] || null;
	var state = entry && entry.state ? String(entry.state) : '';
	if (state === 'direct')
		return _('Ready');
	if (state === 'blocked' || state === 'unusable' || state === 'unavailable')
		return _('unavailable');
	return _('unverified');
}

function proxyEnvironment(path) {
	if (!path || !path.reason)
		return _('Not identified');
	/* A ruleset can name the proxy package it belongs to (OpenClash uses its
	 * own table names). Anything else stays unconfirmed; never guess a brand
	 * from the mechanism. */
	if (String(path.reason).indexOf('openclash') === 0)
		return 'OpenClash';
	return _('Not identified');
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
	var appliedAtCheck = { bypass: applied.bypass, ipType: applied.ipType };
	var requestSequence = 0;
	var checking = false;
	var node = E('div', { 'class': 'cfi-direct-path-status', 'role': 'status' });

	function bypassOn() {
		var value = controlValue(BYPASS_OPTION);
		if (value !== null)
			return value === '1';
		return appliedAtCheck.bypass === '1';
	}

	function pending() {
		if (hasStagedPathChange(changes))
			return true;
		if (!changesKnown)
			return true;
		var bypass = controlValue(BYPASS_OPTION);
		var ipType = controlValue(IPTYPE_OPTION);
		if (bypass !== null && bypass !== appliedAtCheck.bypass)
			return true;
		if (ipType !== null && ipType !== appliedAtCheck.ipType)
			return true;
		return false;
	}

	function scopeRows() {
		var scope = candidateScope(status);
		var rows = [[ _('Checked candidate scope'), scope.label ]];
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
		if (error)
			return { title: _('Unable to read the measurement path status'), desc: _('Check again'), tone: 'is-error', icon: '?' };
		if (path && path.state === 'suspected')
			return { title: _('Measurement path blocked'), desc: reasonText(path.reason), tone: 'is-warning', icon: '!' };
		if (!path || !path.mode)
			return { title: _('Not checked yet'), desc: _('Waiting for a measurement path check'), tone: 'is-idle', icon: '?' };
		if (path.mode === 'disabled')
			return { title: _('Proxy bypass is disabled'), desc: _('Measurements may be affected by a transparent proxy'), tone: 'is-off', icon: '\u2013' };
		if (path.proven === true) {
			var scope = candidateScope(status);
			return {
				title: scope.limited ? _('Checked path ready; full candidate range pending') : _('Direct measurement conditions passed'),
				desc: scope.limited
					? _('Only the recorded scope and applied configuration were checked; future candidates need confirmation')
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
		rows.push([ _('Reason'), reasonText(path && path.reason) ]);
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
		rows.push([ _('Configuration state'), pending() ? _('Unsaved or unapplied changes are present; the path facts below are not for those drafts') : _('No staged bypass/IP-type change detected; other unsaved edits may still be present') ]);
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

	function build() {
		var state = headline();
		var children = [];
		var recheckButton = null;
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

		var details = (!checking && bypassOn() &&
			((path && (path.mode || path.state === 'suspected')) || (lastRun && lastRun.mode))) ? detailRows() : [];
		if (details.length) {
			children.push(E('details', { 'class': 'cfi-direct-path-details' }, [
				E('summary', {}, _('Measurement diagnostics')),
				E('div', { 'class': 'cfi-direct-path-details-body' }, [
					keyValue(details, 'cfi-direct-path-fact'),
					E('p', { 'class': 'cfi-direct-path-note' }, _('Direct-condition checks cover local OUTPUT rules and routing only; they do not prove an end-to-end direct connection or provide evidence for the current measurement run.'))
				])
			]));
		}

		if (bypassOn() && !checking) {
			recheckButton = E('button', {
				'type': 'button',
				'class': 'cbi-button cfi-direct-path-recheck'
			}, _('Check again'));
			recheckButton.addEventListener('click', recheck);
		}
		children.push(E('div', { 'class': 'cfi-direct-path-actions' }, recheckButton ? [ recheckButton ] : []));
		return children;
	}

	function render() {
		node.replaceChildren.apply(node, build());
		if (error)
			node.appendChild(utils.technicalDetails(error));
	}

	function recheck(ev) {
		if (checking)
			return Promise.resolve();
		checking = true;
		error = null;
		if (ev && ev.currentTarget)
			ev.currentTarget.disabled = true;
		render();
		var sequence = ++requestSequence;
		var basis = { bypass: appliedAtCheck.bypass, ipType: appliedAtCheck.ipType };
		var before = {
			bypass: controlValue(BYPASS_OPTION),
			ipType: controlValue(IPTYPE_OPTION)
		};
		var result = null;
		var stale = false;
		var changeSignature = pathChangeSignature(changes);
		return Promise.all([
			utils.callStatus(),
			typeof uci.changes === 'function' ? uci.changes().catch(function() { return null; }) : Promise.resolve(null)
		]).then(function(results) {
			if (sequence !== requestSequence)
				return;
			result = results[0];
			if (!result || typeof result !== 'object' || result.success === false)
				throw new Error(result && result.error ? result.error : 'status_unavailable');
			var after = { bypass: controlValue(BYPASS_OPTION), ipType: controlValue(IPTYPE_OPTION) };
			if (before.bypass !== after.bypass || before.ipType !== after.ipType) {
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
				changes = latestChanges && typeof latestChanges === 'object' ? latestChanges : null;
				changesKnown = !!latestChanges;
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
			if (result.measurementPathLastRun && typeof result.measurementPathLastRun === 'object')
				lastRun = result.measurementPathLastRun;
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

	render();

	return {
		node: node,
		/* Re-evaluate only the pending/applied distinction when the user edits
		 * the bypass switch or the IP type. No RPC is issued from this path. */
		refresh: function() { render(); }
	};
}

return view.extend({
	load: function() {
		return Promise.all([
			uci.load('cf_ip').catch(function() { return null; }),
			utils.callStatus().then(function(status) {
				return { status: status };
			}, function(error) {
				return { error: error };
			}),
			(typeof uci.changes === 'function'
				? uci.changes().catch(function() { return {}; })
				: Promise.resolve({}))
		]);
	},

	render: function(data) {
		utils.loadSharedCSS();
		data = data || [];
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

		s = m.section(form.TypedSection, 'service', _('Speed Test'));
		s.anonymous = true;

		o = s.option(form.DynamicList, 'validation_domains', _('Verification Domains'),
			_('Every candidate IP must reach each of these hosts over HTTPS. Use real, accessible hostnames you are authorized to test, one per entry, without https:// or a path. This is not a Hosts alias or proxy server name. Without at least one entry no candidate can be qualified and no new trusted result is published.'));
		o.placeholder = 'www.cloudflare.com';
		o.rmempty = false;
		function validateDomain(value) {
			var domain = String(value == null ? '' : value).trim().toLowerCase().replace(/\.$/, '');
			if (!domain)
				return _('Enter a valid DNS hostname.');
			if (domain.indexOf('://') !== -1 || domain.indexOf('/') !== -1)
				return _('Enter a hostname only, without a scheme or path.');
			if (!/^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$/.test(domain))
				return _('Enter a valid DNS hostname.');
			return true;
		}

		function validateDomains(values) {
			var domains = L.toArray(values);
			if (!domains.length)
				return _('Enter at least one verification domain.');
			for (var i = 0; i < domains.length; i++) {
				var result = validateDomain(domains[i]);
				if (result !== true)
					return result;
			}
			return true;
		}

		// DynamicList validates its empty add box separately from saved items.
		o.validate = function(section_id, value) {
			if (Array.isArray(value))
				return validateDomains(value);
			return value == null || value === '' ? true : validateDomain(value);
		};
		o.parse = function(section_id) {
			var result = validateDomains(this.formvalue(section_id));
			if (result !== true)
				return Promise.reject(new TypeError(result));
			return form.DynamicList.prototype.parse.call(this, section_id);
		};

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

		o = s.option(form.Flag, 'bypass_proxy', _('Bypass proxy'),
			_('Measure through a direct path. CFI reuses process exemptions already present in the router firewall and never stops the proxy or rewrites its configuration. If no trustworthy direct path can be proven, the run stops and the previous results are kept.'));
		o.default = '1';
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

		s = m.section(form.TypedSection, 'lan', _('LAN Result Publisher'),
			_('Optional read-only result endpoint for other LAN tools. CFI does not need it to update the Hosts file.'));
		s.anonymous = true;

		o = s.option(form.Flag, 'enabled', _('Enable LAN Publisher'));
		o.default = '0';
		o.rmempty = false;

		o = s.option(form.Value, 'bind_address', _('Bind IPv4'),
			_('Leave empty to use the current LAN IPv4 automatically. Public or 0.0.0.0 bindings are refused.'));
		o.placeholder = _('LAN auto-detect');

		o = s.option(form.Value, 'port', _('HTTP Port'));
		o.datatype = 'range(1024,65535)';
		o.default = '12345';

		o = s.option(form.DummyValue, '_paths', _('Published Paths'));
		o.cfgvalue = function() { return '/ip.txt · /best-ipv4.txt · /best-ipv6.txt · /result.json'; };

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
					if (name === BYPASS_OPTION || name === IPTYPE_OPTION)
						pathStatus.refresh();
				};
				rendered.addEventListener('change', refreshPath);
				rendered.addEventListener('input', refreshPath);
			}
			pathStatus.refresh();
			return utils.renderWithFooter(rendered, utils.FOOTER_OPTIONS);
		});
	}
});
