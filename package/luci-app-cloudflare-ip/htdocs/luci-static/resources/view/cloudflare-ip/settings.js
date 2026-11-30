'use strict';
'require view';
'require ui';
'require form';
'require uci';
'require cloudflare-ip/utils as utils';

function rpcFailure(error) {
	return { _rpcError: true, error: (error && (error.message || error)) || _('Unknown') };
}

return view.extend({
	load: function() {
		return Promise.all([
			uci.load('cf_ip'),
			utils.callCheckEnv().catch(rpcFailure)
		]);
	},

	render: function(data) {
		utils.loadSharedCSS();
		var env = data[1] || {};
		var envError = env._rpcError;
		var passwallInstalled = env.passwall_installed || false;
		var passwall2Supported = env.passwall2_supported || false;
		var openclashInstalled = env.openclash_installed || false;
		var homeproxySupported = env.homeproxy_supported || false;

		var m, s, o;
		var hostsEnabledInitial = uci.get('cf_ip', 'hosts', 'enabled') || '0';
		var desiredHostsEnabled = null;

		function commitHostsToggle() {
			var value = desiredHostsEnabled;
			desiredHostsEnabled = null;
			if (value === null || value === hostsEnabledInitial)
				return Promise.resolve();
			return utils.callHostsEnable(value).then(function(result) {
				if (!result || result.success !== true)
					throw new Error('hosts_enable_failed');
				hostsEnabledInitial = value;
				return uci.load('cf_ip');
			}).catch(function(error) {
				// The configuration itself stays applied; only the Hosts
				// reconciliation failed and can be retried from the Hosts page.
				var failure = new Error(_('The Hosts mapping was not updated.'));
				failure.cfipPostConfirm = true;
				failure.cause = error;
				throw failure;
			});
		}

		m = new form.Map('cf_ip', _('Settings'));

		s = m.section(form.TypedSection, 'service', _('Service'));
		s.anonymous = true;

		o = s.option(form.Flag, 'enabled', _('Enable Service'),
			_('Run the background service to periodically optimize Cloudflare IPs.'));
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

		o = s.option(form.ListValue, 'mode', _('Mode'),
			_('Select which proxy service to update.'));
		if (passwallInstalled)
			o.value('passwall', 'PassWall');
		if (passwall2Supported)
			o.value('passwall2', 'PassWall2');
		if (openclashInstalled)
			o.value('openclash', 'OpenClash');
		if (homeproxySupported)
			o.value('homeproxy', 'HomeProxy');
		var storedMode = uci.get('cf_ip', 'main', 'mode');
		if (env.homeproxy_installed && !homeproxySupported)
			o.value('homeproxy', _('HomeProxy (unsupported installed version)'));
		if (env.passwall2_installed && !passwall2Supported)
			o.value('passwall2', _('PassWall2 (unsupported installed version)'));
		if (envError) {
			o.value(storedMode === 'openclash' ? 'openclash' : (storedMode === 'homeproxy' ? 'homeproxy' : (storedMode === 'passwall2' ? 'passwall2' : 'passwall')), _('Unknown (environment check failed)'));
			o.description = _('Unable to check the proxy environment. Retry from Overview and expand the technical details there.');
		} else if (!passwallInstalled && !passwall2Supported && !openclashInstalled && !homeproxySupported) {
			o.value(storedMode === 'openclash' ? 'openclash' : (storedMode === 'homeproxy' ? 'homeproxy' : (storedMode === 'passwall2' ? 'passwall2' : 'passwall')), _('None (No proxy service detected)'));
			o.readonly = true;
			o.description = _('No supported proxy service is available. Install PassWall, PassWall2, OpenClash, or a qualified HomeProxy version before using this service.');
		} else if (env.homeproxy_installed && !homeproxySupported) {
			o.description = _('Installed HomeProxy version is not qualified for CFI persistence-only updates: %s').format(env.homeproxy_version || _('unknown'));
		} else if (env.passwall2_installed && !passwall2Supported) {
			o.description = _('Installed PassWall2 version is not qualified for CFI persistence-only updates: %s').format(env.passwall2_version || _('unknown'));
		}
		var defaultMode = storedMode === 'openclash' || storedMode === 'homeproxy' || storedMode === 'passwall2' ? storedMode : 'passwall';
		if (homeproxySupported) defaultMode = 'homeproxy';
		if (openclashInstalled) defaultMode = 'openclash';
		if (passwall2Supported) defaultMode = 'passwall2';
		if (passwallInstalled) defaultMode = 'passwall';
		o.default = defaultMode;
		o.rmempty = false;

		s = m.section(form.TypedSection, 'hosts', _('Hosts'));
		s.anonymous = true;

		o = s.option(form.Flag, 'enabled', _('Enable Hosts Domain Optimization'),
			_('Use the final selected IPs to update the system Hosts file automatically.'));
		o.default = '0';
		o.rmempty = false;
		o.write = function(section_id, value) {
			if (value !== hostsEnabledInitial) desiredHostsEnabled = value;
			return Promise.resolve();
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

		s = m.section(form.TypedSection, 'service', _('Service Handling'));
		s.anonymous = true;

		o = s.option(form.Flag, 'stop_service', _('Allow Maintenance Stop for Speed Test'),
			_('Allow a temporary proxy outage during measurement when no verified firewall bypass is available. Without this option, CFI fails closed instead of measuring through a running proxy. OpenClash uses its narrowly scoped runtime bypass when available.'));
		o.default = '0';
		o.rmempty = false;

		o = s.option(form.Flag, 'cfst_persist', _('Keep CFST Across Upgrades'),
			_('Preserve CFST binary during OpenWrt sysupgrade so it survives system upgrades.'));
		o.default = '1';
		o.rmempty = false;

		utils.createHandleSave(m, this);
		utils.createHandleSaveApply(m, this);

		// Reconcile the Hosts toggle only after the whole configuration has been
		// saved, validated, applied and confirmed; never from option.write().
		this.handlePostConfirm = commitHostsToggle;

		return utils.renderWithFooter(m.render().then(function(node) {
			if (envError)
				node.appendChild(utils.errorPanel(
					_('Unable to check the proxy environment.'),
					_('The proxy selection may be incomplete until the environment check succeeds.'),
					env.error
				));
			return node;
		}), utils.FOOTER_OPTIONS);
	}
});
