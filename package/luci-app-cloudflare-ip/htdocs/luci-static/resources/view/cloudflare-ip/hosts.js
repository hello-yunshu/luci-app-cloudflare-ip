'use strict';
'require view';
'require rpc';
'require uci';
'require ui';
'require cloudflare-ip/utils as utils';

var callHostsStatus = rpc.declare({ object: 'cf_ip', method: 'hosts-status', expect: { '': {} } });
var callHostsConfigure = rpc.declare({ object: 'cf_ip', method: 'hosts-configure', params: [ 'domains', 'ipCount' ], expect: { '': {} } });
var callHostsSync = rpc.declare({ object: 'cf_ip', method: 'hosts-sync', expect: { '': {} } });

function domainsFromUci() {
	var values = uci.get('cf_ip', 'hosts', 'domains') || [];
	return Array.isArray(values) ? values.join('\n') : String(values);
}

function stateLabel(status) {
	var labels = {
		disabled: _('Not enabled'), waiting: _('Waiting for the next valid optimization result'),
		synced: _('Hosts file updated; DNS not verified'), verified: _('Hosts file updated and local DNS verified'), conflict: _('Updated with domain conflicts'),
		failed: _('Update failed'), dns_mismatch: _('DNS response does not match the Hosts mapping')
	};
	return labels[(status && status.state) || 'waiting'] || _('Status unavailable');
}

function errorLabel(code) {
	var labels = {
		no_current_result: _('Waiting for a compatible current result.'),
		invalid_domains: _('One or more domain names are invalid.'),
		domain_count: _('The domain list exceeds the supported limit.'),
		domain_input_size: _('The domain list is too large.'),
		domain_length: _('A domain name is too long.'),
		domain_syntax: _('A domain name uses unsupported syntax.'),
		reserved_domain: _('Local or reserved domain names cannot be used.'),
		ip_literal_not_domain: _('Enter a DNS hostname instead of an IP address.'),
		invalid_ip_count: _('The IP count is invalid.'),
		domain_read_failed: _('The Hosts domain list could not be read; existing mappings were left unchanged.'),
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

function renderStatus(status) {
	var section = E('section', { 'class': 'cbi-section' });
	var state = status || {};
	section.appendChild(E('h3', {}, _('Status')));
	if (state._rpcError) {
		section.appendChild(E('p', { 'role': 'status' }, [ E('span', { 'class': 'label important' }, _('Status unavailable')) ]));
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('Unable to read the Hosts status from the router. Reload this page; if the problem continues, check whether the CFI service is running.')));
		return section;
	}
	var badgeClasses = { disabled: 'label', waiting: 'label warning', synced: 'label warning', verified: 'label success', conflict: 'label warning', failed: 'label important', dns_mismatch: 'label warning' };
	section.appendChild(E('p', { 'role': 'status' }, [ E('span', { 'class': badgeClasses[state.state] || 'label' }, stateLabel(state)) ]));
	if (state.updatedAt && (state.state !== 'disabled' && state.state !== 'waiting' || state.mappingStale))
		section.appendChild(E('p', {}, _('Last synchronization: %s').format(new Date(state.updatedAt * 1000).toLocaleString())));
	if (state.dnsCheckedAt && state.dnsCheckedDomains > 0) {
		section.appendChild(E('p', {}, _('Local DNS sample check: %s/%s domains at %s').format(state.dnsCheckedDomains, state.dnsTotalDomains, new Date(state.dnsCheckedAt * 1000).toLocaleString())));
		section.appendChild(E('p', { 'class': 'cbi-value-description' }, _('This covers only the sampled domains and the selected address families. It does not guarantee that every client or application uses this Hosts data.')));
		var hasV4 = false, hasV6 = false;
		(state.ips || []).forEach(function(ip) { if (String(ip).indexOf(':') >= 0) hasV6 = true; else hasV4 = true; });
		if (hasV4 !== hasV6)
			section.appendChild(E('p', { 'class': 'cbi-value-description' }, hasV4
				? _('Only IPv4 mappings are present; the IPv6 (AAAA) path is not verified.')
				: _('Only IPv6 mappings are present; the IPv4 (A) path is not verified.')));
	}
	if (state.error)
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('Details: %s').format(errorLabel(state.error))));
	if (state.conflicts && state.conflicts.length)
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('These names already exist outside the CFI block and were left unchanged: %s').format(state.conflicts.join(', '))));
	if (state.ips && state.ips.length)
		section.appendChild(E('p', {}, _('Selected IP addresses: %s').format(state.ips.join(', '))));
	if (state.state !== 'disabled' && state.state !== 'waiting' && state.actualIpCount < Number(state.requestedIpCount) && state.requestedIpCount !== 'all')
		section.appendChild(E('p', {}, _('Only %s of the requested IP addresses are available; all available addresses are used.').format(state.actualIpCount)));
	if (state.mappings && state.mappings.length) {
		section.appendChild(E('h3', {}, _('Current CFI-managed mappings')));
		section.appendChild(E('pre', { 'class': 'cfi-hosts-mappings' }, state.mappings.map(function(row) { return row.ip + '  ' + row.domain; }).join('\n')));
	}
	if (state.mappingStale)
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('The last verified mappings remain in the Hosts file until a new compatible optimization result is available.')));
	if (state.dnsState === 'unverified' && state.state !== 'disabled')
		section.appendChild(E('p', {}, _('The file update does not confirm that clients use this Hosts data. DNS may be served by another resolver, cached, or rewritten by a local DNS chain.')));
	if (state.dnsState === 'mismatch')
		section.appendChild(E('p', { 'class': 'alert-message warning' }, _('The local DNS response does not match the CFI-managed mappings. The Hosts entries were kept; check whether the active DNS service reads /etc/hosts.')));
	if (state.state === 'disabled')
		section.appendChild(E('p', {}, [ _('Enable Hosts in Basic Settings to apply mappings. You can still edit and save this list while disabled.'), ' ', E('a', { 'href': '/cgi-bin/luci/admin/services/cf_ip/settings' }, _('Open Basic Settings')) ]));
	if (state.state === 'waiting')
		section.appendChild(E('p', {}, _('No current compatible result is available. Saving will keep the configuration and wait for the next optimization; it will not start a speed test.')));
	return section;
}

return view.extend({
	/* LuCI's View.addFooter() renders the native Save / Save & Apply / Reset
	 * bar whenever these handlers exist. Keep the handlers on the view so the
	 * button markup, classes and placement stay entirely in LuCI core. */
	handleSave: function(ev) {
		return this.__cfiHostsSave ? this.__cfiHostsSave(ev) : Promise.resolve();
	},
	handleSaveApply: function(ev, mode) {
		return this.__cfiHostsSaveApply ? this.__cfiHostsSaveApply(ev, mode) : this.handleSave(ev);
	},
	handleReset: function(ev) {
		return this.__cfiHostsReset ? this.__cfiHostsReset(ev) : Promise.resolve();
	},

	load: function() {
		return Promise.all([ uci.load('cf_ip'), callHostsStatus().catch(function(error) { return { _rpcError: true, error: error }; }) ]);
	},

	render: function(data) {
		utils.loadSharedCSS();
		var self = this;
		var status = data[1] || {};
		var enabled = (uci.get('cf_ip', 'hosts', 'enabled') || '0') === '1';
		var root = E('div', { 'class': 'cbi-hosts-page' });
		var section = E('section', { 'class': 'cbi-section' });
		var domainLabel = E('label', { 'for': 'cfi-hosts-domains', 'class': 'cbi-value-title' }, _('Target domains'));
		var domains = E('textarea', { 'id': 'cfi-hosts-domains', 'class': 'cbi-input-textarea cfi-hosts-domain-input', 'rows': '7', 'spellcheck': 'false', 'placeholder': 'www.cloudflare.com\ndocs.cloudflare.com', 'aria-describedby': 'cfi-hosts-domain-help' }, domainsFromUci());
		var count = E('select', { 'id': 'cfi-hosts-ip-count', 'class': 'cbi-input-select' });
		var retainedCount = Number(uci.get('cf_ip', 'main', 'ip_count') || '4');
		var maxCount = Number.isInteger(retainedCount) && retainedCount >= 1 && retainedCount <= 20 ? retainedCount : 4;
		var savedCount = uci.get('cf_ip', 'hosts', 'ip_count') || '1';
		var currentCount = savedCount === 'all' ? String(maxCount) :
			String(/^[1-9][0-9]*$/.test(savedCount) ? Math.min(Number(savedCount), maxCount) : 1);
		var help = E('p', { 'id': 'cfi-hosts-domain-help', 'class': ' cbi-value-description' }, _('Enter one domain per line, such as www.cloudflare.com. Leave out https:// and any path. List each subdomain separately.'));
		var countLabel = E('label', { 'for': 'cfi-hosts-ip-count', 'class': 'cbi-value-title' }, _('Number of optimized IPs'));
		var syncLabel = E('label', { 'for': 'cfi-hosts-sync', 'class': 'cbi-value-title' }, _('Manual synchronization'));
		var syncButton = E('button', { 'id': 'cfi-hosts-sync', 'class': 'cbi-button cfi-hosts-sync-button', 'type': 'button' }, _('Sync current optimized result'));
		var syncRow = E('div', { 'class': 'cbi-value' }, [ syncLabel, E('div', { 'class': 'cbi-value-field' }, [
			syncButton,
			E('p', { 'class': 'cbi-value-description' }, _('Apply the latest compatible optimization result to the saved domain list.'))
		]) ]);
		var notice = E('div', { 'aria-live': 'polite' });
		var statusNode = renderStatus(status);
		var initial = { domains: domains.value, count: currentCount };
		var busy = false;

		for (var i = 1; i <= maxCount; i++) count.appendChild(E('option', { 'value': String(i), 'selected': currentCount === String(i) }, String(i)));
		count.value = currentCount;
		domains.value = domainsFromUci();

		function nativeActionButtons() {
			return document.querySelectorAll('#view .cbi-page-actions button');
		}
		function setBusy(value) {
			busy = value;
			domains.disabled = value;
			count.disabled = value;
			nativeActionButtons().forEach(function(button) {
				var key = 'data-cfi-original-disabled';
				if (value) {
					if (!button.hasAttribute(key))
						button.setAttribute(key, button.disabled ? '1' : '0');
					button.disabled = true;
				}
				else if (button.hasAttribute(key)) {
					button.disabled = button.getAttribute(key) === '1';
					button.removeAttribute(key);
				}
			});
			syncButton.disabled = value || !enabled || !status.canSync;
		}
		function showMessage(message, error) {
			notice.replaceChildren(E('p', { 'class': error ? 'alert-message warning' : 'alert-message info' }, message));
		}
		function readDomains() {
			return domains.value.split(/\r?\n/).map(function(value) { return value.trim(); }).filter(Boolean);
		}
		function applyStatus(next) {
			status = next || {};
			var replacement = renderStatus(status);
			statusNode.replaceWith(replacement);
			statusNode = replacement;
			syncButton.disabled = busy || !enabled || !status.canSync;
		}
		function refreshStatus() {
			return callHostsStatus().then(function(next) { applyStatus(next); }).catch(function() {});
		}
		function save() {
			if (busy) return Promise.resolve();
			setBusy(true);
			return callHostsConfigure(readDomains(), count.value).then(function(result) {
				if (!result || result.success !== true) throw new Error(errorLabel((result && result.error) || 'unknown'));
				savedCount = count.value;
				initial = { domains: domains.value, count: count.value };
				applyStatus(result);
				if (result.configurationSaved === true && result.configurationError)
					showMessage(_('Hosts configuration was saved, but applying it failed: %s').format(errorLabel(result.configurationError)), true);
				else
					showMessage(_('Hosts configuration saved.'), false);
			}).catch(function(error) {
				showMessage(_('Unable to save Hosts configuration: %s').format(error.message || errorLabel('unknown')), true);
				return refreshStatus();
			}).finally(function() { setBusy(false); });
		}
		function reset() {
			if (busy) return Promise.resolve();
			domains.value = initial.domains;
			count.value = initial.count;
			notice.replaceChildren();
			return Promise.resolve();
		}
		function sync() {
			if (busy || !enabled || !status.canSync) return Promise.resolve();
			if (domains.value !== initial.domains || count.value !== savedCount) {
				showMessage(_('Save the domain list and IP count before syncing the current result.'), true);
				return Promise.resolve();
			}
			setBusy(true);
			return callHostsSync().then(function(result) {
				if (!result || result.success !== true) throw new Error(errorLabel((result && result.error) || 'unknown'));
				applyStatus(result);
				if (result.state === 'verified')
					showMessage(_('Hosts synchronization finished.'), false);
				else
					showMessage(_('Hosts synchronization finished with a warning: %s').format(stateLabel(result)), true);
			}).catch(function(error) {
				showMessage(_('Hosts synchronization failed: %s').format(error.message || error), true);
				return refreshStatus();
			}).finally(function() { setBusy(false); });
		}

		syncButton.addEventListener('click', sync);
		syncButton.disabled = !enabled || !status.canSync;
		self.__cfiHostsSave = save;
		self.__cfiHostsSaveApply = save;
		self.__cfiHostsReset = reset;

		section.appendChild(E('div', { 'class': 'cbi-value' }, [ domainLabel, E('div', { 'class': 'cbi-value-field' }, [ domains, help ]) ]));
		section.appendChild(E('div', { 'class': 'cbi-value' }, [ countLabel, E('div', { 'class': 'cbi-value-field' }, [ count, E('p', { 'class': 'cbi-value-description' }, _('If fewer IPs are available, all available IPs are used. IPv4 and IPv6 share this total; one address is not guaranteed to include both families.')) ]) ]));
		section.appendChild(syncRow);
		root.appendChild(statusNode);
		section.appendChild(notice);
		root.appendChild(section);
		return utils.renderWithFooter(root, utils.FOOTER_OPTIONS);
	}
});
