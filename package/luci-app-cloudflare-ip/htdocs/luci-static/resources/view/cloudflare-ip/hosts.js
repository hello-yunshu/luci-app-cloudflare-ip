'use strict';
'require view';
'require rpc';
'require uci';
'require ui';
'require cloudflare-ip/utils as utils';
'require cloudflare-ip/onboarding as onboarding';

var callHostsStatus = rpc.declare({ object: 'cf_ip', method: 'hosts-status', expect: { '': {} } });
var callHostsConfigure = rpc.declare({ object: 'cf_ip', method: 'hosts-configure', params: [ 'domains' ], expect: { '': {} } });
var callHostsSync = rpc.declare({ object: 'cf_ip', method: 'hosts-sync', expect: { '': {} } });
var legacyFallback = false;

/* The saved domain -> count list is the only active source; it is stored as the
 * `cf_ip.hosts.binding` list where each entry is `domain=count`. During the
 * read-only migration window the old shared domain list is still shown rather
 * than presenting a deceptive empty list that could be saved as a deletion. */
function savedBindings() {
	var raw = uci.get('cf_ip', 'hosts', 'binding');
	var out = [];
	legacyFallback = false;
	if (raw == null || raw === '' || (Array.isArray(raw) && raw.length === 0)) {
		raw = uci.get('cf_ip', 'hosts', 'domains');
		if (raw != null && raw !== '' && (!Array.isArray(raw) || raw.length)) {
			legacyFallback = true;
			var legacyCount = String(uci.get('cf_ip', 'hosts', 'ip_count') || '1');
			if (!/^[1-9][0-9]{0,9}$/.test(legacyCount) && legacyCount !== 'all')
				legacyCount = '';
			if (!Array.isArray(raw))
				raw = String(raw).split(/\s+/);
			raw.forEach(function(domain) {
				if (String(domain).trim())
					out.push({ domain: String(domain), count: legacyCount, legacy: true });
			});
			return out;
		}
	}
	if (!Array.isArray(raw))
		raw = (raw != null && raw !== '') ? [ String(raw) ] : [];
	raw.forEach(function(entry) {
		var text = String(entry), at = text.indexOf('=');
		if (at <= 0 || at === text.length - 1) {
			out.push({ domain: text, count: '', invalid: true });
			return;
		}
		out.push({ domain: text.slice(0, at), count: text.slice(at + 1) });
	});
	return out;
}

/* The retained result size bounds how many addresses one domain may request.
 * A value already stored beyond that bound is offered as-is so a legacy `all`
 * or a larger historical count is never rewritten behind the user's back. */
function countCeiling() {
	var retained = Number(uci.get('cf_ip', 'main', 'ip_count') || '4');
	if (!Number.isInteger(retained) || retained < 1)
		retained = 4;
	return Math.min(retained, 20);
}

function normalized(name) {
	return String(name == null ? '' : name).trim().toLowerCase().replace(/\.$/, '');
}

function confirmedBindings(result) {
	function valid(rows) {
		if (!Array.isArray(rows))
			return null;
		for (var i = 0; i < rows.length; i++) {
			var row = rows[i];
			if (!row || typeof row.domain !== 'string' || !row.domain.trim() ||
					(typeof row.count !== 'string' && typeof row.count !== 'number') ||
					String(row.count) === '')
				return null;
		}
		return rows;
	}
	var explicit = valid(result.committedBindings);
	if (explicit)
		return explicit;
	var readback = result.configReadback;
	if (Array.isArray(readback))
		return valid(readback);
	if (readback && typeof readback === 'object') {
		if (readback.ok === true || readback.confirmed === true || readback.success === true)
			return valid(readback.bindings);
	}
	else if (readback === true || readback === 'confirmed' || readback === 'verified' || readback === 'ok') {
		return valid(result.bindings);
	}
	return null;
}

function label(text, tone) {
	return E('span', { 'class': 'label' + (tone ? ' ' + tone : '') }, text);
}

function formatTime(value) {
	return value ? new Date(value * 1000).toLocaleString() : '—';
}

function errorLabel(code) {
	var labels = {
		no_current_result: _('Waiting for a compatible current result.'),
		invalid_domains: _('One or more domain names are invalid.'),
		duplicate_domain: _('The same domain is listed twice with different IP counts. Keep one entry per domain.'),
		domain_count: _('The domain list exceeds the supported limit.'),
		domain_input_size: _('The domain list is too large.'),
		domain_length: _('A domain name is too long.'),
		domain_syntax: _('A domain name uses unsupported syntax.'),
		reserved_domain: _('Local or reserved domain names cannot be used.'),
		ip_literal_not_domain: _('Enter a DNS hostname instead of an IP address.'),
		invalid_ip_count: _('The IP count is invalid.'),
		domain_read_failed: _('The Hosts domain list could not be read; existing mappings were left unchanged.'),
		domain_config_invalid: _('The saved Hosts binding list contains an invalid entry. Correct or remove that entry before saving; existing mappings were left unchanged.'),
		legacy_count_invalid: _('The legacy Hosts IP count is invalid. Correct it in the domain list; the original configuration and mappings were kept.'),
		empty_binding_list: _('The domain rows are empty. Enter a domain, or delete every row explicitly to remove the managed mappings.'),
		hosts_file_unsafe: _('The system Hosts file is a link, special file, mounted file, or unavailable; CFI left it unchanged.'),
		hosts_read_failed: _('CFI could not read the Hosts file.'),
		hosts_metadata_unavailable: _('CFI could not read the Hosts file permissions or ownership; the file was left unchanged.'),
		hosts_metadata_failed: _('CFI could not preserve the Hosts file permissions; no update was applied.'),
		hosts_fingerprint_failed: _('The Hosts file could not be verified; CFI left it unchanged.'),
		hosts_changed_concurrently: _('The Hosts file changed while CFI was preparing the update; CFI left the external edit untouched.'),
		hosts_stage_failed: _('CFI could not stage the Hosts update; the file was left unchanged.'),
		hosts_replace_failed: _('CFI could not replace the Hosts file; the file was left unchanged.'),
		backup_unavailable: _('CFI could not stage a safe backup; the Hosts file was not changed.'),
		managed_block_malformed: _('The CFI markers are damaged or duplicated; CFI left the file unchanged.'),
		managed_block_unowned: _('A Hosts block exists without CFI ownership data; CFI left it unchanged.'),
		managed_block_edited: _('The managed Hosts block was changed outside CFI; CFI left it unchanged.'),
		managed_block_missing: _('The previously managed block was removed outside CFI; CFI left the file unchanged.'),
		ownership_state_failed: _('CFI could not record Hosts ownership; the update was rolled back.'),
		transaction_conflict: _('The Hosts file changed after an interrupted update; CFI left it unchanged.'),
		transaction_recovery_failed: _('An interrupted Hosts update could not be verified; CFI left the file unchanged.'),
		conflict_scan_failed: _('CFI could not check for conflicting Hosts entries.'),
		render_failed: _('CFI could not prepare the Hosts block.'),
		temp_unavailable: _('CFI could not create a temporary working file.'),
		config_write_failed: _('The Hosts configuration could not be written.'),
		config_commit_failed: _('The Hosts configuration could not be committed.'),
		dns_refresh_failed: _('DNS data refresh failed. CFI attempted to restore the previous Hosts file contents.'),
		refresh_state_failed: _('The pending DNS refresh could not be recorded safely. The Hosts file was left for recovery on the next run.'),
		rollback_failed: _('Hosts update failed and automatic rollback could not be verified.'),
		rollback_conflict: _('The Hosts file changed during rollback, so CFI left the external edit untouched.'),
		hosts_readback_failed: _('The Hosts file did not match the staged update; CFI attempted to restore its previous contents.'),
		result_invalid: _('The saved optimization result could not be validated.')
	};
	return labels[code] || _('The Hosts operation failed.');
}

function writeState(state) {
	switch (state) {
	case 'failed':   return [ _('Update failed'), 'important' ];
	case 'disabled': return [ _('Not enabled'), '' ];
	case 'waiting':  return [ _('Waiting for result'), 'warning' ];
	case 'verified': return [ _('Written'), 'success' ];
	case 'synced':   return [ _('Written'), 'success' ];
	case 'applied':  return [ _('Written'), 'success' ];
	case 'partial':  return [ _('Partial: some domains not applied'), 'warning' ];
	case 'conflict': return [ _('Not applied: external conflicts'), 'warning' ];
	case 'cleaned':  return [ _('Managed mappings removed'), 'success' ];
	case 'no_targets': return [ _('No mappings applied'), 'warning' ];
	case 'dns_mismatch': return [ _('Written; DNS differs'), 'warning' ];
	default:         return [ _('Unknown'), '' ];
	}
}

function dnsState(state) {
	switch (state) {
	case 'verified':   return [ _('Sample check passed'), 'success' ];
	case 'mismatch':   return [ _('DNS mismatch'), 'warning' ];
	case 'unverified': return [ _('Not verified'), '' ];
	case 'unchecked':  return [ _('Not checked'), '' ];
	default:           return [ _('Not checked'), '' ];
	}
}

function statusItem(name, children) {
	return E('div', { 'class': 'cfi-hosts-status-item' }, [
		E('div', { 'class': 'cfi-hosts-status-key' }, name),
		E('div', { 'class': 'cfi-hosts-status-value' }, children)
	]);
}

function disclosure(title, children, extraClass) {
	return E('details', { 'class': 'cfi-hosts-details' + (extraClass ? ' ' + extraClass : '') }, [
		E('summary', {}, title),
		E('div', { 'class': 'cfi-hosts-details-body' }, children)
	]);
}

function dnsDetail(value) {
	switch (value) {
	case 'managed': return _('Managed by CFI');
	case 'unmanaged': return _('Not managed by CFI');
	case 'unavailable': return _('Integration unavailable');
	case 'confdir_missing': return _('Configuration directory missing');
	case 'multiple_instances': return _('Multiple dnsmasq instances');
	case 'unsafe_confdir': return _('Unsafe configuration directory');
	case 'current': return _('Current mapping loaded');
	case 'stale': return _('Previous mapping still loaded');
	case 'present': return _('present');
	case 'missing': return _('missing');
	case 'inactive': return _('Inactive');
	case 'not_reported': return _('Not reported');
	case 'unknown': return _('Not confirmed');
	default: return _('Unknown');
	}
}

function summaryItem(name, value) {
	return E('div', { 'class': 'cfi-hosts-summary-item' }, [
		E('div', { 'class': 'cfi-hosts-summary-label' }, name),
		E('div', { 'class': 'cfi-hosts-summary-value' }, value)
	]);
}

function savedBindingCount(rows) {
	return rows.filter(function(row) {
		return row.domain && !row.invalid && String(row.count) !== '';
	}).length;
}

/* mappedKnown and the actual row array must agree. Newer backends also send
 * managedMappingCount; a mismatch is inconsistent evidence, not a zero count. */
function mappingSnapshot(status) {
	var state = status && typeof status === 'object' ? status : {};
	var hasRows = Object.prototype.hasOwnProperty.call(state, 'mappings');
	var known = state.mappedKnown === true && (!hasRows || Array.isArray(state.mappings));
	var rows = known && Array.isArray(state.mappings) ? state.mappings : [];
	var count = known ? rows.length : null;
	if (known && state.managedMappingCount !== undefined && state.managedMappingCount !== null) {
		var reported = Number(state.managedMappingCount);
		if (!Number.isInteger(reported) || reported < 0 || reported !== count) {
			known = false;
			count = null;
		}
	}
	return { known: known, rows: known ? rows : [], count: count };
}

function cleanupProblem(status) {
	var state = status || {};
	var cleanup = state.dnsCleanupState;
	if (!cleanup) {
		if (state.dnsDropinPresent === true || state.dnsProjectionPresent === true ||
				state.dnsJailReadback === 'stale' || state.dnsRuntimeState === 'missing' ||
				state.dnsRuntimeState === 'stale')
			cleanup = 'residual';
		else if (state.dnsIntegration === 'unmanaged')
			cleanup = 'not_applicable';
		else if (state.dnsIntegration && state.dnsIntegration !== 'managed')
			cleanup = 'unknown';
		else if (!state.dnsIntegration && state.dnsDropinPresent === undefined &&
				state.dnsProjectionPresent === undefined && state.dnsRuntimeState === undefined)
			cleanup = 'legacy_unreported';
		else
			cleanup = 'unknown';
	}
	return cleanup;
}

function operationHasError(status) {
	var state = status || {};
	return state.state === 'failed' || state.success === false || !!state.error ||
		!!state.configurationError || state.rolledBack === true || state.rollbackFailed === true ||
		state.recoveryState === 'failed' || state.recoveryState === 'unknown';
}

/* Top control card: one entry point for the Hosts feature. The switch uses the
 * existing hosts-enable RPC; the domain bindings keep their own save path. */
function renderControlCard(status, ctx) {
	var state = status || {};
	var enabled = ctx.enabled();
	var savedCount = ctx.savedCount();
	var mapping = mappingSnapshot(state);
	var mappings = mapping.rows;
	var mappingsKnown = mapping.known;
	if (state.mappedKnown === true && !mappingsKnown)
		state = Object.assign({}, state, { mappedKnown: false });
	var section = E('section', { 'class': 'cbi-section cfi-hosts-control-card' });

	var toggleText = E('span', { 'class': 'cfi-hosts-toggle-text' });
	var toggleInput = E('input', {
		'type': 'checkbox',
		'class': 'cfi-hosts-toggle-input',
		'role': 'switch',
		'aria-label': _('Enable Hosts mappings')
	});
	toggleInput.checked = enabled;
	toggleInput.disabled = ctx.locked();
	if (ctx.busy())
		toggleInput.setAttribute('aria-busy', 'true');
	/* The visible state is the track/thumb shape; the text is for assistive
	 * technology and for busy feedback only, never a redundant label. */
	toggleText.textContent = ctx.busy()
		? (ctx.target() ? _('Enabling...') : _('Disabling...'))
		: (enabled ? _('Enabled') : _('Disabled'));
	toggleInput.addEventListener('change', function() { ctx.onToggle(toggleInput.checked); });
	ctx.register(toggleInput, toggleText);

	section.appendChild(E('div', { 'class': 'cfi-hosts-control-header' }, [
		E('div', { 'class': 'cfi-hosts-control-heading' }, [
			E('h3', {}, _('Hosts mappings')),
			E('p', { 'class': 'cbi-section-descr' }, _('Apply optimized IPs to the configured domains automatically.'))
		]),
		E('label', { 'class': 'cfi-hosts-toggle' }, [
			toggleInput,
			E('span', { 'class': 'cfi-hosts-toggle-track', 'aria-hidden': 'true' }, [
				E('span', { 'class': 'cfi-hosts-toggle-thumb' })
			]),
			toggleText
		])
	]));

	if (state._rpcError) {
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('Unable to read the Hosts status from the router. Reload this page; if the problem continues, check whether the CFI service is running.')));
		return section;
	}

	section.appendChild(E('div', { 'class': 'cfi-hosts-control-divider', 'aria-hidden': 'true' }));

	/* A disabled feature with no remaining managed mappings is a normal state,
	 * not an error. Any leftover managed mapping is reported instead of hidden. */
	var cleanup = cleanupProblem(state);
	var disabledClean = !enabled && mappingsKnown && !mappings.length &&
		!operationHasError(state) && (cleanup === 'clean' || cleanup === 'not_applicable' || cleanup === 'legacy_unreported');
	var disabledCompact = disabledClean;
	if (disabledCompact) {
		section.appendChild(E('div', { 'class': 'cfi-hosts-control-disabled' }, [
			E('p', { 'class': 'cfi-hosts-control-disabled-title' }, _('Hosts mappings are disabled')),
			E('p', { 'class': 'cbi-value-description' }, _('Domain configuration is kept. CFI optimization and LAN publishing are unaffected.'))
		]));
	}
	else {
		var written = writeState(state.applyState || state.state);
		var dns = dnsState(state.dnsState);
		var dnsValue = [ label(dns[0], dns[1]) ];

		/* 2/3 is the sampled coverage, not "one of three failed". Only a backend
		 * sample count may produce this text. */
		var dnsCurrent = Object.prototype.hasOwnProperty.call(state, 'dnsCurrent')
			? state.dnsCurrent === true
			: state.mappedKnown === true &&
				(!state.dnsMappingFingerprint || state.dnsMappingFingerprint === state.mappingFingerprint);
		if (!dnsCurrent) {
			dns = dnsState('unchecked');
			dnsValue = [ label(dns[0], dns[1]) ];
		}
		else if (Number(state.dnsCheckedDomains) > 0 && Number(state.dnsTotalDomains) > 0)
			dnsValue.push(E('span', {}, _('%s/%s domains sampled').format(state.dnsCheckedDomains, state.dnsTotalDomains)));

		if (!mappingsKnown)
			written = [ _('Mapping state unknown'), 'warning' ];
		else if (!enabled && mappings.length)
			written = [ _('Cleanup incomplete: mappings remain'), 'warning' ];
		else if (!enabled && cleanup === 'residual')
			written = [ _('Hosts file clear; DNS projection remains'), 'warning' ];
		else if (!enabled && (cleanup === 'unknown' || cleanup === 'not_reported'))
			written = [ _('Hosts file clear; DNS cleanup unknown'), 'warning' ];
		else if (state.state === 'waiting' && state.mappingStale)
			written = [ _('Previous mappings retained'), 'warning' ];
		else if (!savedCount && !mappings.length && state.state !== 'conflict' && state.state !== 'dns_mismatch')
			written = [ _('Waiting for configuration'), '' ];

		var records = state.mappedKnown === true ? String(mappings.length) : '\u2014';
		var recordsNode = state.mappedKnown === true
			? E('span', { 'class': 'cfi-hosts-summary-number' }, records)
			: E('span', { 'class': 'cfi-hosts-summary-number', 'aria-label': _('Unknown') }, records);

		section.appendChild(E('div', { 'class': 'cfi-hosts-summary-grid', 'role': 'status' }, [
			summaryItem(_('Mapping state'), [ label(written[0], written[1]) ]),
			summaryItem(_('Local DNS check'), dnsValue),
			summaryItem(_('Bound domains'), E('span', { 'class': 'cfi-hosts-summary-number' }, String(savedCount))),
			summaryItem(_('Current mapping records'), recordsNode)
		]));

		section.appendChild(E('p', { 'class': 'cfi-hosts-control-foot' },
			state.updatedAt ? _('Last update: %s').format(formatTime(state.updatedAt)) : _('No operation recorded yet')));

		if (!savedCount && !mappings.length && state.state !== 'failed')
			section.appendChild(E('p', { 'class': 'cbi-value-description' }, _('Add a domain to apply optimized results.')));
	}

	if (!enabled && mappingsKnown && mappings.length)
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('Hosts mappings are disabled, but CFI-managed mappings are still present. The removal did not complete; review the error and retry, or inspect the Hosts file.')));
	if (!enabled && mappingsKnown && !mappings.length && cleanup === 'residual')
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('The Hosts file has no CFI mappings, but a CFI DNS drop-in or runtime projection remains. DNS cleanup is not confirmed; inspect the dnsmasq integration before assuming removal completed.')));
	else if (!enabled && mappingsKnown && !mappings.length && (cleanup === 'unknown' || cleanup === 'not_reported'))
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('The Hosts file has no CFI mappings, but DNS integration or projection cleanup could not be confirmed. This is not reported as a complete DNS cleanup.')));
	if (!mappingsKnown)
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('The live managed block could not be read. CFI is not showing an empty mapping list and will not remove or rebuild it from unknown state. Check the Hosts file, its permissions and CFI service access before retrying.')));
	else if (state.state === 'waiting' && state.mappingStale)
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('The last verified mappings remain in the Hosts file until a new compatible optimization result is available. This operation did not expand them.')));
	else if (enabled && state.state === 'waiting' && savedCount)
		section.appendChild(E('p', {}, _('No current compatible result is available. Saving keeps the configuration and waits for the next optimization; Hosts synchronization does not start a speed test.')));
	if (state.error)
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('Details: %s').format(errorLabel(state.error))));
	if (state.conflicts && state.conflicts.length)
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('These names already exist outside the CFI block and were left unchanged: %s').format(state.conflicts.join(', '))));
	if (state.rolledBack)
		section.appendChild(E('p', { 'class': 'alert-message important' }, _('The update failed and the previous Hosts file contents were restored.')));
	else if (state.state === 'failed' && state.rollbackFailed)
		section.appendChild(E('p', { 'class': 'alert-message important' }, _('The update failed and rollback could not be verified. Do not assume the file is unchanged; inspect it and the retained recovery journal before retrying.')));
	if (state.state === 'failed')
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('The Hosts application failed. The verified optimization result and saved domain list were kept; this is not a candidate-quality failure. Inspect the error before retrying.')));
	if (enabled && state.dnsDropinPresent === true && state.dnsRuntimeState === 'missing')
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('The CFI dnsmasq runtime projection is missing, usually after /tmp was cleared or the router rebooted. Run Sync current optimized result; boot recovery recreates it automatically when dnsmasq is ready. The /etc/hosts copy alone cannot update this DNS path.')));
	else if (enabled && state.dnsJailReadback === 'stale')
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('The dnsmasq/ujail namespace still exposes an older projection generation. Retry synchronization and inspect the CFI drop-in, addn-hosts path and daemon namespace readback. Do not restart OpenClash or replace firewall/DNS forwarding rules.')));
	else if (enabled && dnsCurrent && state.dnsState === 'mismatch')
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('The local DNS response does not match the CFI-managed mappings. The Hosts entries were kept; check whether the active DNS service reads /etc/hosts.')));
	else if (enabled && dnsCurrent && state.dnsState === 'unverified' && state.state !== 'disabled')
		section.appendChild(E('p', {}, _('The file update does not confirm that clients use this Hosts data. DNS may be served by another resolver, cached, or rewritten by a local DNS chain.')));

	/* Scope disclaimers are reference material, so they fold away. Risk
	 * statements above stay visible. */
	var details = [];
	if (state.dnsCheckedAt && dnsCurrent)
		details.push(statusItem(_('Last DNS check'), [ formatTime(state.dnsCheckedAt) ]));
	else if (state.dnsCheckedAt)
		details.push(E('p', {}, _('The previous DNS sample belongs to a different mapping and is not current for the addresses shown now.')));
	if (state.lastSuccessAt)
		details.push(statusItem(_('Last successful write'), [ formatTime(state.lastSuccessAt) ]));
	if (state.dnsIntegration) {
		details.push(statusItem(_('dnsmasq integration'), [ dnsDetail(state.dnsIntegration) ]));
		details.push(statusItem(_('Runtime projection'), [ state.dnsProjectionPresent ? _('present') : _('missing') ]));
		details.push(statusItem(_('Namespace readback'), [ dnsDetail(state.dnsJailReadback) ]));
		if (!enabled && cleanup && cleanup !== 'not_requested')
			details.push(statusItem(_('DNS cleanup'), [ cleanup === 'clean' || cleanup === 'not_applicable'
				? _('confirmed or not applicable') : cleanup === 'residual' ? _('residual state remains') : _('Not confirmed') ]));
	}
	if (dnsCurrent && Number(state.dnsUnmappedDomains) > 0)
		details.push(E('p', {}, _('%s configured domain(s) have no address in the managed block yet and were not counted as DNS-checked.').format(state.dnsUnmappedDomains)));
	if (dnsCurrent && Number(state.dnsCheckedDomains) > Number(state.dnsCompletedDomains))
		details.push(E('p', {}, _('%s sampled domain(s) did not complete every expected A/AAAA comparison, so this is not a verified pass.').format(Number(state.dnsCheckedDomains) - Number(state.dnsCompletedDomains))));
	if (state.ips && state.ips.length) {
		var hasV4 = false, hasV6 = false;
		state.ips.forEach(function(ip) {
			if (String(ip).indexOf(':') >= 0) hasV6 = true; else hasV4 = true;
		});
		details.push(statusItem(_('Selected IP addresses'), state.ips.map(function(ip) { return E('span', { 'class': 'cfi-hosts-address' }, ip); })));
		if (hasV4 !== hasV6)
			details.push(E('p', {}, hasV4
				? _('Only IPv4 mappings are present; the IPv6 (AAAA) path is not verified.')
				: _('Only IPv6 mappings are present; the IPv4 (A) path is not verified.')));
	}
	details.push(E('p', {}, _('Only the sampled domains and the selected address families were checked. This does not guarantee that every client or application uses these mappings.')));
	if (details.length)
		section.appendChild(disclosure(_('Check details'), details));
	return section;
}
function hostsGuideNode(seenGuides, bindingCount, enabled, replay) {
	var overviewUrl = L.url('admin/services/cf_ip/overview');
	var head = E('div', { 'class': 'cfi-guide-head' }, [
		E('h3', {}, [ _('Set up Hosts') ]),
		onboarding.createDismissButton(seenGuides, {
			guideId: onboarding.HOSTS_GUIDE_ID,
			preserveReplay: true,
			replay: replay
		})
	]);
	var actions = E('div', { 'class': 'ys-actions' }, [
		E('a', { 'class': 'btn cbi-button', 'href': overviewUrl }, [ _('Back to overview') ])
	]);
	var privacyNote = E('p', { 'class': 'cfi-guide-intro' }, [ _('Use hostnames only. Do not paste subscription links or credentials here.') ]);

	if (bindingCount === 0) {
		return E('div', { 'class': 'cbi-section cfi-guide', 'data-cfi-guide': 'hosts' }, [
			head,
			E('p', { 'class': 'cfi-guide-intro' }, [ _('Follow these steps to publish validated Cloudflare IPs for a domain.') ]),
			E('div', { 'class': 'cfi-guide-next cfi-guide-next--action' }, [
				E('div', { 'class': 'cfi-guide-next-kicker' }, [ _('Next step') ]),
				E('h3', {}, [ _('Add your first domain') ]),
				E('p', {}, [ _('In Domain bindings below, enter a hostname, choose how many IPs to use, click Add, then click Save & Apply.') ])
			]),
			E('ol', { 'class': 'cfi-guide-steps' }, [
				E('li', { 'class': 'cfi-guide-step' }, [
					E('div', { 'class': 'cfi-guide-step-head' }, [
						E('span', { 'class': 'cfi-guide-step-number', 'aria-hidden': 'true' }, [ '1' ]),
						E('strong', {}, [ _('Run a speed test on Overview') ])
					]),
					E('p', { 'class': 'cfi-guide-step-text' }, [ _('Wait until validated Cloudflare IPs are ready.') ])
				]),
				E('li', { 'class': 'cfi-guide-step' }, [
					E('div', { 'class': 'cfi-guide-step-head' }, [
						E('span', { 'class': 'cfi-guide-step-number', 'aria-hidden': 'true' }, [ '2' ]),
						E('strong', {}, [ _('Add a domain and choose IP count') ])
					]),
					E('p', { 'class': 'cfi-guide-step-text' }, [ _('Enter a hostname such as router.example.com and choose how many leading IPs it should use.') ])
				]),
				E('li', { 'class': 'cfi-guide-step' }, [
					E('div', { 'class': 'cfi-guide-step-head' }, [
						E('span', { 'class': 'cfi-guide-step-number', 'aria-hidden': 'true' }, [ '3' ]),
						E('strong', {}, [ _('Save and enable Hosts mapping') ])
					]),
					E('p', { 'class': 'cfi-guide-step-text' }, [ _('Click Save & Apply, then turn on the Hosts mapping switch so the selected domains resolve to those IPs.') ])
				])
			]),
			privacyNote,
			actions
		]);
	}

	if (!enabled) {
		return E('div', { 'class': 'cbi-section cfi-guide', 'data-cfi-guide': 'hosts' }, [
			head,
			E('p', { 'class': 'cfi-guide-intro' }, [ _('Your domain bindings are saved. Turn on the Hosts mapping switch in the control card above, then save to apply them.') ]),
			privacyNote,
			actions
		]);
	}

	return E('div', { 'class': 'cbi-section cfi-guide', 'data-cfi-guide': 'hosts' }, [
		head,
		E('p', { 'class': 'cfi-guide-intro' }, [ _('Hosts mapping is enabled. Edit a domain below and click Save & Apply when you change it. After a new speed test, use Sync current optimized result if the mappings need refreshing.') ]),
		privacyNote,
		actions
	]);
}

return view.extend({
	/* The configure RPC saves and applies atomically, so Save and Save &
	 * Apply share the same idempotent action plus Reset in the native footer. */
	handleSave: function(ev) {
		return this.__cfiHostsSaveApply ? this.__cfiHostsSaveApply(ev) : Promise.resolve();
	},
	handleReset: function(ev) {
		return this.__cfiHostsReset ? this.__cfiHostsReset(ev) : Promise.resolve();
	},
	handleSaveApply: function(ev) {
		return this.__cfiHostsSaveApply ? this.__cfiHostsSaveApply(ev) : Promise.resolve();
	},

	load: function() {
		var self = this;
		return Promise.all([
			uci.load('cf_ip'),
			callHostsStatus().catch(function(error) { return { _rpcError: true, error: error }; }),
			onboarding.readState().catch(function() {
				return { seen: [], replay: false };
			})
		]).then(function(results) {
			var guide = results[2] || {};
			self.__cfiGuide = {
				seen: guide.seen || [],
				replay: guide.replay === true,
				loaded: true
			};
			return results.slice(0, 2);
		});
	},

	render: function(data) {
		utils.loadSharedCSS();
		var self = this;
		var status = data[1] || {};
		var enabled = (uci.get('cf_ip', 'hosts', 'enabled') || '0') === '1';
		var ceiling = countCeiling();
		var root = E('div', { 'class': 'cbi-hosts-page' });

		var rowSequence = 0;
		function makeRow(row) {
			return { id: 'hosts-row-' + (++rowSequence), domain: row.domain, count: String(row.count), invalid: !!row.invalid, legacy: !!row.legacy };
		}
		function rowsFromSaved() {
			return savedBindings().map(makeRow);
		}
		var saved = rowsFromSaved();
		saved.forEach(function(row) { row.savedId = row.id; });
		var draft = saved.map(function(row) {
			var copy = makeRow(row);
			copy.savedId = row.savedId;
			return copy;
		});
		var initialMapping = mappingSnapshot(status);
		var actual = initialMapping.rows.map(function(row) { return { ip: row.ip, domain: row.domain }; });
		var mappingsKnown = initialMapping.known;
		var configUnconfirmed = false;
		var busy = false;
		var toggleBusy = false;
		var toggleTarget = false;
		var toggleUncertain = false;
		var currentToggle = null;
		var currentToggleText = null;
		var cardContext = {
			enabled: function() { return enabled; },
			savedCount: function() { return savedBindingCount(saved); },
			locked: function() { return busy || configUnconfirmed || toggleBusy || toggleUncertain; },
			busy: function() { return toggleBusy; },
			target: function() { return toggleTarget; },
			onToggle: function(next) { return changeHostsEnabled(next); },
			register: function(input, text) {
				currentToggle = input || null;
				currentToggleText = text || null;
			}
		};

		var tbody = E('tbody');
		var mappingCells = new Map();
		var table = E('table', { 'class': 'table cfi-hosts-binding-table' }, [
			E('thead', {}, E('tr', { 'class': 'tr cbi-section-table-titles' }, [
				E('th', { 'class': 'th cfi-hosts-domain', 'scope': 'col' }, _('Domain')),
				E('th', { 'class': 'th cfi-hosts-count', 'scope': 'col' }, _('Number of optimized IPs')),
				E('th', { 'class': 'th', 'scope': 'col' }, _('Current mappings')),
				E('th', { 'class': 'th', 'scope': 'col' }, _('Actions'))
			])),
			tbody
		]);

		var liveMappings = E('div', { 'class': 'cfi-hosts-mappings' });
		var notice = E('div', { 'aria-live': 'polite' });
		var syncHint = E('p', { 'id': 'cfi-hosts-sync-hint', 'aria-live': 'polite', 'class': 'cbi-value-description' });
		var syncButton = E('button', { 'id': 'cfi-hosts-sync', 'aria-describedby': 'cfi-hosts-sync-hint', 'class': 'cbi-button cfi-hosts-sync-button', 'type': 'button' }, _('Sync current optimized result'));
		var statusNode = renderControlCard(status, cardContext);

		function cell(name, cls, children) {
			return E('td', { 'class': 'td ' + cls, 'data-title': name }, children);
		}
		function savedRowFor(row) {
			return row.savedId ? saved.find(function(candidate) { return candidate.id === row.savedId; }) : null;
		}
		function isDirty() {
			if (draft.length !== saved.length)
				return true;
			return draft.some(function(row) {
				var original = savedRowFor(row);
				return !original || normalized(row.domain) !== normalized(original.domain) || String(row.count) !== String(original.count);
			});
		}
		function notify(message, warn, detail) {
			notice.replaceChildren(E('p', { 'class': 'alert-message ' + (warn ? 'warning' : 'info') }, message));
			if (detail)
				notice.appendChild(utils.technicalDetails(detail));
		}
		function hostsConfigReadUncertain() {
			return status.hostsEnabledKnown === false;
		}
		function writeLocked() {
			return busy || configUnconfirmed || toggleBusy || toggleUncertain || hostsConfigReadUncertain();
		}
		function refreshControls() {
			var locked = writeLocked();
			Array.prototype.forEach.call(tbody.querySelectorAll('input, select, button'), function(node) { node.disabled = locked; });
			addButton.disabled = locked;
			nativeActionButtons().forEach(function(button) {
				var key = 'data-cfi-original-disabled';
				if (locked) {
					if (!button.hasAttribute(key))
						button.setAttribute(key, button.disabled ? '1' : '0');
					button.disabled = true;
				}
				else if (button.hasAttribute(key)) {
					button.disabled = button.getAttribute(key) === '1';
					button.removeAttribute(key);
				}
			});
			refreshSync();
			refreshToggle();
		}
		function refreshToggle() {
			if (!currentToggle)
				return;
			var locked = writeLocked();
			currentToggle.disabled = locked;
			if (toggleBusy)
				currentToggle.setAttribute('aria-busy', 'true');
			else
				currentToggle.removeAttribute('aria-busy');
			if (currentToggleText)
				currentToggleText.textContent = toggleBusy
					? (toggleTarget ? _('Enabling...') : _('Disabling...'))
					: (enabled ? _('Enabled') : _('Disabled'));
		}
		function refreshSync() {
			var dirty = isDirty();
			var hint;
			syncButton.disabled = writeLocked() || dirty || !enabled || status.canSync !== true;
			if (configUnconfirmed)
				hint = _('Reload the page and confirm the saved Hosts configuration before synchronizing.');
			else if (dirty)
				hint = _('Save changes before synchronizing the current result.');
			else if (!enabled)
				hint = _('Enable Hosts above before synchronizing.');
			else if (status.canSync !== true)
				hint = _('No compatible result is available yet; the next optimization run provides one.');
			else
				hint = _('Apply the latest compatible optimization result to the saved domain list.');
			if (syncHint.textContent !== hint)
				syncHint.textContent = hint;
		}
		function refreshMappings() {
			liveMappings.replaceChildren();
			if (!mappingsKnown || !actual.length) {
				liveMappings.textContent = mappingsKnown ? _('No managed mappings') : _('The managed mappings could not be read.');
				return;
			}
			// Group only live entries. Draft changes must not affect this list.
			var groups = new Map();
			actual.forEach(function(row) {
				var key = normalized(row.domain);
				if (!groups.has(key))
					groups.set(key, { domain: row.domain, ips: [] });
				groups.get(key).ips.push(row.ip);
			});
			var list = E('dl');
			groups.forEach(function(group) {
				list.appendChild(E('div', { 'class': 'cfi-hosts-entry' }, [
					E('dt', {}, group.domain),
					E('dd', { 'class': 'cfi-hosts-ip-list' }, group.ips.map(function(ip) {
						return E('span', {}, ip);
					}))
				]));
			});
			liveMappings.appendChild(list);
		}
		function optionsFor(count) {
			// Only the new-input range is generated. A historical value above
			// the current bound is a single selected option with a warning;
			// never build a select containing millions of entries.
			var values = [], n;
			for (n = 1; n <= ceiling; n++)
				values.push(String(n));
			if (count === 'all')
				values.push('all');
			else if (/^[1-9][0-9]{3,9}$/.test(String(count)) || Number(count) > ceiling)
				values.push(String(count));
			if (values.indexOf(String(count)) < 0 && count !== '')
				values.push(String(count));
			return values;
		}
		/* Row evidence is derived from the live managed block, never from the
		 * editable row or a global DNS verdict: a global sample cannot mark one
		 * domain as verified, and an unreadable file is not "zero addresses". */
		function renderMapping(row, index, host) {
			var name = normalized(row.domain);
			var savedRow = savedRowFor(row);
			var changed = !savedRow || normalized(savedRow.domain) !== name || String(savedRow.count) !== String(row.count);
			var ips = actual.filter(function(x) { return normalized(x.domain) === name; }).map(function(x) { return x.ip; });
			var orphan = null;
			if (!ips.length && savedRow && normalized(savedRow.domain) !== name) {
				var claimed = draft.some(function(other) { return other.id !== row.id && normalized(other.domain) === normalized(savedRow.domain); });
				if (!claimed) {
					var previous = actual.filter(function(x) { return normalized(x.domain) === normalized(savedRow.domain); }).map(function(x) { return x.ip; });
					if (previous.length)
						orphan = { domain: savedRow.domain, ips: previous };
				}
			}
			var children = [];
			var meta = [];
			var conflict = (status.conflicts || []).some(function(domain) { return normalized(domain) === name; });
			var sameSaved = savedRow && normalized(savedRow.domain) === name && !changed;
			var requested = sameSaved ? String(savedRow.count) : '';
			var numericRequest = /^[1-9][0-9]*$/.test(requested) ? Number(requested) : null;
			var insufficient = numericRequest !== null && ips.length < numericRequest;
			if (!mappingsKnown) {
				meta.push(label(_('Mappings unreadable'), 'warning'));
				if (status.state === 'failed')
					meta.push(label(_('Application state unknown'), 'warning'));
			}
			else if (status.state === 'failed') {
				meta.push(label(_('Application failed'), 'warning'));
				if (ips.length)
					meta.push(E('span', {}, _('%s mapped').format(ips.length)));
			}
			else if (conflict) {
				meta.push(label(_('External conflict'), 'warning'));
				if (ips.length)
					meta.push(E('span', {}, _('%s mapped').format(ips.length)));
			}
			else if (!ips.length) {
				meta.push(label(_('Not mapped'), ''));
			}
			else {
				meta.push(E('span', {}, numericRequest !== null && insufficient
					? _('%s/%s mapped').format(ips.length, requested)
					: _('%s mapped').format(ips.length)));
				if (sameSaved && insufficient)
					meta.push(label(_('Insufficient IPs'), 'warning'));
				else if (sameSaved)
					meta.push(label(_('Written'), 'success'));
			}
			if (changed)
				meta.push(label(_('Pending changes'), ''));
			if (row.invalid || (savedRow && savedRow.count === ''))
				meta.push(label(_('Saved value needs correction'), 'warning'));
			if (/^[1-9][0-9]+$/.test(String(row.count)) && Number(row.count) > ceiling)
				children.push(E('div', { 'class': 'cbi-value-description' }, _('This historical request is %s, while Basic Settings currently retains %s IPs. The shared pool is never expanded silently; reduce this value or adjust IP Count deliberately.').format(row.count, ceiling)));
			children.push(E('div', { 'class': 'cfi-hosts-row-meta' }, meta));
			if (ips.length) {
				var visible = ips.slice(0, 3).map(function(ip) { return E('div', {}, ip); });
				children.push(E('div', { 'class': 'cfi-hosts-ip-list' }, visible));
				if (ips.length > 3)
					children.push(disclosure(_('More addresses'), E('div', { 'class': 'cfi-hosts-ip-list' }, ips.slice(3).map(function(ip) { return E('div', {}, ip); }))));
			}
			if (orphan)
				children.push(E('div', { 'class': 'cbi-value-description' }, _('The mappings for %s remain in the Hosts file until this change is saved.').format(orphan.domain)));
			if (changed && ips.length)
				children.push(E('div', { 'class': 'cbi-value-description' }, _('Current mappings remain unchanged until the change is saved.')));
			host.replaceChildren.apply(host, children);
		}
		function renderRows() {
			tbody.replaceChildren();
			mappingCells.clear();
			if (!draft.length) {
				/* A placeholder cell must not carry data-title: the theme turns any
				 * labelled cell into a stacked block, which would shrink this row to
				 * one column on every width. The header row stays available to
				 * assistive technology through the table itself. */
				tbody.appendChild(E('tr', { 'class': 'tr placeholder' }, E('td', { 'class': 'td', 'colspan': '4' }, _('No domains configured'))));
				return;
			}
			draft.forEach(function(row, index) {
				if (!row.savedId && savedRowFor(row))
					row.savedId = row.id;
				var nameInput = E('input', {
					'type': 'text', 'class': 'cbi-input-text', 'spellcheck': 'false', 'autocapitalize': 'none', 'autocomplete': 'off', 'value': row.domain,
					'aria-label': _('Domain %s').format(index + 1)
				});
				var countInput = E('select', { 'class': 'cbi-input-select', 'aria-label': _('Number of optimized IPs for domain %s').format(index + 1) });
				optionsFor(row.count).forEach(function(value) {
					countInput.appendChild(E('option', { 'value': value }, value === 'all' ? _('All') : value));
				});
				countInput.value = row.count;
				var mapped = cell(_('Current mappings'), 'cfi-hosts-mapped', []);
				mappingCells.set(row.id, mapped);
				var remove = E('button', { 'type': 'button', 'class': 'cbi-button cbi-button-remove' }, _('Delete'));
				remove.setAttribute('aria-label', _('Delete domain %s').format(row.domain || (index + 1)));
				nameInput.addEventListener('input', function() {
					if (writeLocked())
						return;
					row.domain = nameInput.value;
					remove.setAttribute('aria-label', _('Delete domain %s').format(row.domain || (index + 1)));
					renderMapping(row, index, mapped);
					refreshSync();
				});
				countInput.addEventListener('change', function() {
					if (writeLocked())
						return;
					row.count = countInput.value;
					renderMapping(row, index, mapped);
					refreshSync();
				});
				remove.addEventListener('click', function() {
					if (writeLocked())
						return;
					draft.splice(index, 1);
					renderRows();
					refreshSync();
					var inputs = tbody.querySelectorAll('input');
					(inputs[index] || inputs[index - 1] || addButton).focus();
				});
				renderMapping(row, index, mapped);
				tbody.appendChild(E('tr', { 'class': 'tr cbi-section-table-row' }, [
					cell(_('Domain'), 'cfi-hosts-domain', [ nameInput ]),
					cell(_('Number of optimized IPs'), 'cfi-hosts-count', [ countInput ]),
					mapped,
					cell(_('Actions'), 'cbi-section-actions', [ E('div', { 'class': 'cfi-table-actions' }, [ remove ]) ])
				]));
			});
		}
		function addRow() {
			if (writeLocked())
				return;
			draft.push({ domain: '', count: '1' });
			renderRows();
			refreshSync();
			var inputs = tbody.querySelectorAll('input');
			if (inputs.length)
				inputs[inputs.length - 1].focus();
		}
		function nativeActionButtons() {
			return document.querySelectorAll('#view .cbi-page-actions button');
		}
		function setBusy(value) {
			busy = value;
			refreshControls();
		}
		/* Runtime refreshes must never rebuild the editor rows: the user may
		 * hold unsaved domain drafts and focus while the switch or status
		 * changes. Only the read-only mapping cells are re-derived. */
		function applyStatus(next) {
			status = next || {};
			var nextMapping = mappingSnapshot(status);
			actual = nextMapping.rows.map(function(row) { return { ip: row.ip, domain: row.domain }; });
			mappingsKnown = nextMapping.known;
			var replacement = renderControlCard(status, cardContext);
			statusNode.replaceWith(replacement);
			statusNode = replacement;
			refreshMappingCells();
			refreshMappings();
			refreshControls();
		}
		function refreshMappingCells() {
			draft.forEach(function(row, index) {
				var target = mappingCells.get(row.id);
				if (target)
					renderMapping(row, index, target);
			});
		}
		function changeHostsEnabled(next) {
			if (toggleBusy || toggleUncertain || busy || configUnconfirmed || hostsConfigReadUncertain()) {
				if (currentToggle)
					currentToggle.checked = enabled;
				return Promise.resolve();
			}
			if (next)
				return performToggle(true);
			var confirmed = false;
			var draftNote = isDirty() ? ' ' + _('Unsaved domain edits are not applied by this action.') : '';
			utils.confirmAction(_('Disable Hosts mappings?'),
				_('Disabling removes the Hosts mappings managed by CFI but keeps the configured domains. Proxy nodes that rely on these mappings may temporarily fail to connect.') + draftNote,
				function() {
					confirmed = true;
					return performToggle(false);
				},
				_('Disable Hosts'));
			if (!confirmed && currentToggle)
				currentToggle.checked = enabled;
			return Promise.resolve();
		}
		/* The backend may commit hosts.enabled before reconciling the mappings,
		 * so an RPC failure does not prove that nothing changed. The switch and
		 * the card are always derived from a fresh UCI and status readback. */
		function performToggle(next) {
			toggleBusy = true;
			toggleTarget = next;
			refreshControls();
			return utils.callHostsEnable(next ? '1' : '0').then(function(result) {
				if (!result || result.success !== true)
					throw Object.assign(new Error(errorLabel((result && result.error) || 'hosts_enable_failed')), { code: result && result.error });
				return { failure: null };
			}).catch(function(failure) {
				return { failure: failure };
			}).then(function(outcome) {
				if (typeof uci.unload === 'function')
					uci.unload('cf_ip');
				return uci.load('cf_ip').then(function() {
					enabled = (uci.get('cf_ip', 'hosts', 'enabled') || '0') === '1';
					return callHostsStatus().then(function(nextStatus) {
						applyStatus(nextStatus);
						return outcome;
					}, function(statusError) {
						applyStatus({ _rpcError: true, error: statusError, mappedKnown: false });
						outcome.statusError = statusError;
						return outcome;
					});
				}, function(readError) {
					toggleUncertain = true;
					outcome.readError = readError;
					return outcome;
				});
			}).then(function(outcome) {
				notifyToggleOutcome(next, outcome);
			}).finally(function() {
				toggleBusy = false;
				refreshToggle();
				refreshSync();
				refreshControls();
			});
		}
		function notifyToggleOutcome(next, outcome) {
			var mapping = mappingSnapshot(status);
			var cleanup = cleanupProblem(status);
			var enabledConfirmed = status.hostsEnabledKnown === true
				? status.hostsEnabled === next
				: enabled === next && status.hostsEnabledKnown !== false;
			if (outcome.failure) {
				var code = outcome.failure.error || outcome.failure.code;
				notify(code ? _('Unable to change the Hosts setting: %s').format(errorLabel(code)) :
					_('Unable to change the Hosts setting.'), true, outcome.failure);
				return;
			}
			if (outcome.readError || status.hostsEnabledKnown === false) {
				notify(_('The Hosts setting could not be read back. Reload the page to confirm the actual state.'), true, outcome.readError);
				return;
			}
			if (outcome.statusError) {
				notify(_('Unable to refresh Hosts status. The displayed mapping may be outdated. Check the service and try again.'), true, outcome.statusError);
				return;
			}
			if (!enabledConfirmed) {
				notify(next
					? _('The enable request finished, but UCI still reports Hosts disabled or did not confirm the requested value. Check the status before retrying.')
					: _('The disable request finished, but UCI did not confirm that Hosts is disabled. Reload and check the actual setting before retrying.'), true);
				return;
			}
			if (next) {
				if (!mapping.known)
					notify(_('Hosts is enabled, but the live mapping state could not be read. Enabled does not mean that mappings were applied; inspect the status before synchronizing.'), true);
				else if (operationHasError(status))
					notify(_('Hosts is enabled and its setting was read back, but the mapping operation failed or was rolled back. Review the status above; this is not a successful application confirmation.'), true);
				else if (status.state === 'waiting')
					notify(_('Hosts mappings enabled. The current result will be applied when a compatible result is available.'), false);
				else
					notify(_('Hosts is enabled and the UCI setting was read back. Mapping application is shown separately above.'), false);
			}
			else if (!mapping.known)
				notify(_('Hosts was disabled in UCI, but the live managed mapping state is unknown. No cleanup success is claimed; inspect the Hosts file and CFI service access.'), true);
			else if (mapping.count > 0)
				notify(_('Hosts mappings disabled, but the CFI-managed mappings are still present. Review the error and retry, or inspect the Hosts file.'), true);
			else if (operationHasError(status))
				notify(_('Hosts is disabled in UCI and the managed block has no readable mappings, but the operation failed, rolled back, or has an unverified recovery state. Cleanup success is not claimed.'), true);
			else if (cleanup === 'residual')
				notify(_('The Hosts file was cleared, but CFI DNS drop-in/runtime state remains. Hosts file cleanup is visible; DNS cleanup is not complete. Review the status before retrying.'), true);
			else if (cleanup === 'legacy_unreported')
				notify(_('Hosts mappings disabled. CFI-managed mappings were removed from the Hosts file; the domain list was kept.'), false);
			else if (cleanup === 'unknown' || cleanup === 'not_reported')
				notify(_('Hosts is disabled and the managed block is empty, but applicable DNS cleanup was not confirmed. The domain list was kept; inspect DNS integration if CFI projection was in use.'), true);
			else
				notify(_('Hosts mappings disabled. CFI-managed mappings were removed from the Hosts file; the domain list was kept.'), false);
		}
		function refreshStatus() {
			return callHostsStatus().then(function(next) { applyStatus(next); }).catch(function(error) {
				var unavailable = { _rpcError: true, error: error, mappedKnown: false };
				applyStatus(unavailable);
				notify(_('Unable to refresh Hosts status. The displayed mapping may be outdated. Check the service and try again.'), true, error);
			});
		}
		function collect() {
			return draft.map(function(row) {
				return { domain: normalized(row.domain), count: String(row.count) };
			});
		}
		function save() {
			if (hostsConfigReadUncertain()) {
				notify(_('The saved Hosts enabled setting could not be read from UCI. Reload the page before changing domain bindings.'), true);
				return Promise.resolve();
			}
			if (toggleBusy || toggleUncertain) {
				notify(_('Wait for the Hosts switch to finish before saving domain changes.'), true);
				return Promise.resolve();
			}
			if (busy)
				return Promise.resolve();
			if (configUnconfirmed) {
				notify(_('The saved Hosts configuration is unconfirmed. Reload the page and read it from UCI before saving again.'), true);
				return Promise.resolve();
			}
			var payload = collect();
			if (draft.length && payload.some(function(row) { return !row.domain; })) {
				notify(_('Enter a domain in every remaining row, or delete the rows explicitly before saving. Deleting all rows removes only CFI-managed mappings.'), true);
				return Promise.resolve();
			}
			setBusy(true);
			return callHostsConfigure(payload).then(function(result) {
				if (!result || result.success !== true)
					throw Object.assign(new Error(errorLabel((result && result.error) || 'unknown')), { code: result && result.error });
				// Status bindings describe the last operation or mapping
				// snapshot, not necessarily the UCI transaction just
				// completed. Accept only an explicit committed/readback list;
				// otherwise force a fresh UCI read after the acknowledged save.
				var committed = confirmedBindings(result);
				var persistedPromise = committed ? Promise.resolve(committed) : Promise.resolve().then(function() {
					if (typeof uci.unload === 'function')
						uci.unload('cf_ip');
					return uci.load('cf_ip');
				}).then(function() {
					return savedBindings().map(function(row) {
						return { domain: row.domain, count: String(row.count), invalid: row.invalid, legacy: row.legacy };
					});
				});
				return persistedPromise.then(function(persisted) {
					configUnconfirmed = false;
					saved = persisted.map(function(row) {
						var made = makeRow({ domain: row.domain, count: String(row.count), invalid: row.invalid, legacy: row.legacy });
						made.savedId = made.id;
						return made;
					});
					draft = saved.map(function(row) {
						var copy = makeRow(row);
						copy.savedId = row.savedId;
						return copy;
					});
					renderRows();
					applyStatus(result);
					if (result.configurationSaved === true && result.configurationError)
						notify(_('The Hosts configuration was saved, but applying it failed: %s').format(errorLabel(result.configurationError)), true);
					else if (result.state === 'failed')
						notify(_('The Hosts configuration was saved, but applying it failed: %s').format(errorLabel(result.error)), true);
					else if (result.state === 'conflict' || result.state === 'dns_mismatch')
						notify(_('Hosts configuration saved with an application or DNS warning. Review the status above; existing external entries were preserved.'), true);
					else if (result.state === 'waiting')
						notify(_('Hosts configuration saved. The mappings will be written when a compatible result is available.'), false);
					else
						notify(_('Hosts configuration saved.'), false);
				}).catch(function(readError) {
					// The configure RPC already acknowledged success. Keep the
					// submitted rows but do not call them a verified baseline
					// or replace them with stale status bindings.
					configUnconfirmed = true;
					applyStatus(result);
					notify(_('The saved Hosts list could not be read back. Reload the page and confirm the submitted rows before saving or deleting again.'), true, readError);
				});
			}).catch(function(error) {
				var code = error && (error.error || error.code);
				notify(code ? _('Unable to save the Hosts configuration: %s').format(errorLabel(code)) :
					_('Unable to save the Hosts configuration. Reload the page and try again.'), true, error);
				return refreshStatus();
			}).finally(function() { setBusy(false); });
		}
		function reset() {
			if (writeLocked())
				return Promise.resolve();
			if (configUnconfirmed) {
				notify(_('The saved Hosts configuration is unconfirmed. Reload the page before resetting the submitted rows.'), true);
				return Promise.resolve();
			}
			draft = saved.map(function(row) {
				var copy = makeRow(row);
				copy.savedId = row.savedId;
				return copy;
			});
			renderRows();
			refreshSync();
			notice.replaceChildren();
			return Promise.resolve();
		}
		function sync() {
			if (writeLocked())
				return Promise.resolve();
			if (configUnconfirmed) {
				notify(_('Reload the page and confirm the saved Hosts configuration before synchronizing.'), true);
				return Promise.resolve();
			}
			if (syncButton.disabled)
				return Promise.resolve();
			if (isDirty()) {
				notify(_('Save the domain list before synchronizing the current result.'), true);
				return Promise.resolve();
			}
			setBusy(true);
			return callHostsSync().then(function(result) {
				if (!result || result.success !== true)
					throw Object.assign(new Error(errorLabel((result && result.error) || 'unknown')), { code: result && result.error });
				applyStatus(result);
				if (result.state === 'verified' || result.state === 'synced')
					notify(_('Hosts synchronization finished.'), false);
				else
					notify(_('Hosts synchronization finished with a warning: %s').format(writeState(result.state)[0]), true);
			}).catch(function(error) {
				notify(error && error.code ? _('Hosts synchronization failed: %s').format(errorLabel(error.code)) :
					_('Unable to synchronize Hosts. Check the status and try again.'), true, error);
				return refreshStatus();
			}).finally(function() { setBusy(false); });
		}

		var addButton = E('button', { 'type': 'button', 'class': 'cbi-button cbi-button-add' }, _('Add domain'));
		addButton.addEventListener('click', addRow);
		syncButton.addEventListener('click', sync);

		var proxyHelp = disclosure(_('Proxy client and DNS cooperation (OpenClash / Mihomo / others)'), [
			statusItem(_('Connection address'), [ _('CFI only manages Hosts aliases. The optimized IP is the TCP connection address; the original node domain or your chosen alias still determines TLS SNI and HTTP Host, and the proxy protocol keeps its own parameters. Replacing those fields with the IP would usually break certificate validation or routing.') ]),
			statusItem(_('Node example'), [ _('Example concept: if a node server is cf-best.home.arpa and its original TLS server name / Host remains node.example, CFI maps cf-best.home.arpa to the selected Cloudflare IP. Do not copy subscription URLs, credentials or proxy secrets into CFI. CFI never edits OpenClash, Mihomo, MosDNS or firewall settings.') ]),
			statusItem(_('Client DNS'), [ _('Check that your proxy client uses system Hosts and, for dnsmasq-based resolution, that use-hosts / use-system-hosts or equivalent options are enabled. Fake-IP, a separate DNS listener, MosDNS caching or remote proxy-side DNS may bypass the router Hosts file; a successful file write therefore does not prove every client path uses it.') ]),
			statusItem(_('IP allocation'), [ _('All aliases take their own leading N addresses from the same ranked result pool. Different aliases can share the same IP. N is not “use only the Nth IP”; to select one particular position, publish only that address in the validated result pool or use a separate explicitly managed alias outside CFI.') ]),
			statusItem(_('Check the mapping'), [ _('Read-only checks: compare the current mappings with local DNS answers; inspect dnsmasq addn-hosts/SIGHUP status and the client DNS path. Do not restart OpenClash or flush unrelated configuration merely to apply CFI Hosts.') ])
		], 'cbi-section cfi-proxy-hosts-guide');

		var bindings = E('section', { 'class': 'cbi-section' }, [
			E('h3', {}, _('Domain bindings')),
			E('p', { 'class': 'cbi-section-descr' }, _('Each alias takes its own leading N addresses from one shared ranked result, not a separate speed test. IPv4 and IPv6 share that count; fewer real addresses are shown as insufficient rather than duplicated.')),
			E('div', { 'class': 'cfi-table-scroll' }, table),
			E('div', { 'class': 'cbi-section-create' }, addButton),
			notice
		]);

		self.__cfiHostsSaveApply = save;
		self.__cfiHostsReset = reset;

		renderRows();
		refreshMappings();
		refreshSync();
		/* Custom views render their own page heading: LuCI 26.x no longer injects
		 * one from the menu title, so without it this page has no h2 while the
		 * other CFI pages (form.Map or explicit h2) do. */
		root.appendChild(E('h2', { 'name': 'content' }, _('Hosts')));
		var guideState = self.__cfiGuide;
		if (guideState && guideState.loaded &&
			!onboarding.isSeen(guideState.seen, onboarding.HOSTS_GUIDE_ID) &&
			(guideState.replay === true || !onboarding.isSeen(guideState.seen, onboarding.BASIC_GUIDE_ID)))
			root.appendChild(hostsGuideNode(guideState.seen, saved.length, enabled, guideState.replay));
		root.appendChild(statusNode);
		root.appendChild(bindings);
		root.appendChild(E('section', { 'class': 'cbi-section' }, [
			E('h3', {}, _('Current CFI-managed mappings')),
			liveMappings,
			disclosure(_('Manual synchronization'), E('div', {}, [ syncButton, syncHint ]))
		]));
		root.appendChild(proxyHelp);
		return utils.renderWithFooter(root, utils.FOOTER_OPTIONS);
	}
});
