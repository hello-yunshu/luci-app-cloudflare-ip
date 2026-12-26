'use strict';
'require view';
'require ui';
'require rpc';
'require uci';
'require form';
'require cloudflare-ip/utils as utils';
'require cloudflare-ip/onboarding as onboarding';

var callRefreshEnv = rpc.declare({
	object: 'cf_ip',
	method: 'refresh-env',
	expect: { '': {} }
});

var callRun = rpc.declare({
	object: 'cf_ip',
	method: 'run',
	expect: { '': {} }
});

var callSpeedtestStatus = rpc.declare({
	object: 'cf_ip',
	method: 'speedtest-status',
	expect: { '': {} }
});

var callServiceStart = rpc.declare({
	object: 'cf_ip',
	method: 'start',
	expect: { '': {} }
});

var callServiceStop = rpc.declare({
	object: 'cf_ip',
	method: 'stop',
	expect: { '': {} }
});

var callRepairSchedule = rpc.declare({
	object: 'cf_ip',
	method: 'repair-schedule',
	expect: { '': {} }
});

var callDownloadCfst = rpc.declare({
	object: 'cf_ip',
	method: 'download-cfst',
	expect: { '': {} }
});

var SPEEDTEST_POLL_INTERVAL = 3000;

var STATUS_LABELS = {
	scheduled: _('Scheduled'),
	running: _('Running'),
	success: _('Success'),
	warning: _('Warning'),
	error: _('Error'),
	stopped: _('Stopped'),
	unknown: _('Unknown')
};

function translateStatus(status) {
	if (typeof status !== 'string')
		return STATUS_LABELS.unknown || status;
	if (STATUS_LABELS[status])
		return STATUS_LABELS[status];
	if (status.indexOf('success') === 0)
		return STATUS_LABELS.success;
	return status;
}

function showSpeedtestModal() {
	var statusNode = E('span', { 'class': 'label success' }, '\u23F3 ' + _('Running'));
	var logNode = E('textarea', {
		'class': 'cbi-input-textarea cfi-log-area is-loading',
		'rows': 20,
		'readonly': 'readonly'
	}, _('Loading...'));
	var modalOpen = true;

	function setLogText(text) {
		logNode.value = text;
	}

	function update(result) {
		result = result || {};
		var status = result.last_result || STATUS_LABELS.unknown;
		var isRunning = status === 'running';

		if (status === 'success' || (typeof status === 'string' && status.indexOf('success') === 0)) {
			statusNode.className = 'label success';
			statusNode.textContent = '\u2714 ' + translateStatus(status);
		} else if (status === 'running') {
			statusNode.className = 'label success';
			statusNode.textContent = '\u23F3 ' + translateStatus(status);
		} else if (status === 'error') {
			statusNode.className = 'label important';
			statusNode.textContent = '\u2718 ' + translateStatus(status);
		} else {
			statusNode.className = 'label';
			statusNode.textContent = translateStatus(status);
		}

		var logData = result.log_data || {};
		var logs = logData.logs || '';
		if (logs && logs.trim()) {
			logNode.className = 'cbi-input-textarea cfi-log-area';
			setLogText(logs);
			logNode.scrollTop = logNode.scrollHeight;
		} else if (!isRunning) {
			logNode.className = 'cbi-input-textarea cfi-log-area is-empty';
			setLogText(_('No log output yet.'));
		}

		if (modalOpen && isRunning)
			setTimeout(refresh, SPEEDTEST_POLL_INTERVAL);
	}

	function refresh() {
		callSpeedtestStatus().then(update).catch(function(err) {
			logNode.className = 'cbi-input-textarea cfi-log-area is-error';
			setLogText(_('Unable to load status: %s').format(String(err)));
		});
	}

	ui.showModal(_('Speed Test Log'), [
		E('div', { 'class': 'cbi-value' }, [
			E('label', { 'class': 'cbi-value-title' }, _('Status')),
			E('div', { 'class': 'cbi-value-field' }, statusNode)
		]),
		E('div', { 'class': 'cbi-value' }, [
			E('label', { 'class': 'cbi-value-title' }, _('Log')),
			E('div', { 'class': 'cbi-value-field' }, logNode)
		]),
		E('div', { 'class': 'right' }, [
			E('button', { 'class': 'btn', 'click': refresh }, _('Refresh')),
			E('button', {
				'class': 'btn',
				'click': function() {
					modalOpen = false;
					ui.hideModal();
				}
			}, _('Close'))
		])
	]);

	refresh();
}

function waitReadyAndReload() {
	return utils.waitForServiceReady(utils.callStatus).then(function(status) {
		if (status && (status.jobRunning === true || status.active_run === true))
			ui.addNotification(null, E('p', _('Service action completed, but the speed test is still in progress. Refreshing current status.')), 'warning');
		utils.reloadSoon(300);
		return status;
	});
}

function scheduleRepairErrorText(code) {
	if (code === 'invalid_configuration')
		return _('The configuration did not pass validation. Fix it in Settings before repairing the schedule.');
	if (code === 'busy')
		return _('The service is busy. Wait for the current task to finish and try again.');
	if (code === 'service_disabled')
		return _('The service is disabled. Enable it in Settings before repairing the schedule.');
	return _('The scheduling state was not changed. Check Settings and the system log, then try again.');
}

function makeEnvBadge(installed, label) {
	if (typeof installed !== 'boolean')
		return E('span', { 'class': 'label' }, '? ' + _('Unknown'));
	if (installed) {
		return E('span', { 'class': 'label success' }, '\u2714 ' + (label || _('Installed')));
	}
	return E('span', { 'class': 'label warning' }, '\u2718 ' + (label || _('Missing')));
}


function buildEnvironmentTable(environment, cfstVersion) {
	var table = E('table', { 'class': 'table cfi-env-table' });
	var items = [
		{ label: _('tar'), key: 'tar' },
		{ label: _('CFST'), key: 'cfst_installed', cfst: true }
	];

	for (var i = 0; i < items.length; i++) {
		var item = items[i];
		var val = environment[item.key];
		var badge;

		if (item.cfst) {
			if (typeof val !== 'boolean') {
				badge = makeEnvBadge(null);
			} else if (val) {
				badge = E('span', { 'class': 'label success' }, '\u2714 ' + (cfstVersion || _('Installed')));
			} else {
				badge = E('span', { 'class': 'label important' }, '\u2718 ' + _('Not Installed'));
			}
		} else {
			badge = makeEnvBadge(val);
		}

		table.appendChild(E('tr', { 'class': 'tr' }, [
			E('th', { 'class': 'th cfi-overview-label', 'scope': 'row' }, item.label),
			E('td', { 'class': 'td' }, [badge])
		]));
	}

	return table;
}

function buildDepSection(missingDeps, pkgManager) {
	if (!missingDeps || missingDeps.length === 0)
		return null;

	var section = E('div', { 'class': 'cbi-section' });
	section.appendChild(E('h3', {}, _('Missing Dependencies & Fix Commands')));
	var installCmd = pkgManager === 'apk' ?
		'apk add --allow-untrusted ' + missingDeps.join(' ') :
		'opkg install ' + missingDeps.join(' ');
	section.appendChild(E('p', {},
		'\u2718 ' + _('Missing dependencies:') + ' ' + missingDeps.join(', ')));
	section.appendChild(E('div', { 'class': 'cfi-cmd-box' }, installCmd));
	return section;
}

return view.extend({
	/* Actions use their own RPC controls; this view has no editable UCI map. */
	handleSave: null,
	handleSaveApply: null,
	handleReset: null,

	load: function() {
		var self = this;
		return Promise.all([
			utils.callStatus().catch(function(err) {
				console.error('cloudflare-ip: status RPC failed', err);
				return { _loadError: err };
			}),
			uci.load('cf_ip').catch(function(err) {
				console.error('cloudflare-ip: uci load failed', err);
				return null;
			}),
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
			var status = results[0];
			if (status && status._loadError) return status;
			if (!status || typeof status !== 'object' || Array.isArray(status) || status.success === false || typeof status.running !== 'boolean')
				return { _loadError: new Error(_('Unable to load status: %s').format(status && status.error || _('Unknown'))) };
			return status;
		});
	},

	render: function(data) {
		utils.loadSharedCSS();
		data = data || {};

		if (data._loadError)
			return E('div', { 'class': 'cbi-map cfi-dashboard' }, [
				E('h2', { 'name': 'content' }, _('Overview')),
				E('div', { 'class': 'cbi-section' }, [
					E('h3', {}, _('Unable to load status')),
					E('p', {}, _('Retry the page. If it keeps failing, open Logs & Records.')),
					utils.technicalDetails(data._loadError),
					E('button', {
						'class': 'btn cbi-button',
						'click': function() { location.reload(); }
					}, _('Retry'))
				])
			]);

		var activeRun = data.active_run === true || data.jobRunning === true;
		var scheduleState = data.scheduleState || 'unknown';
		var scheduleKnown = [ 'scheduled', 'missing', 'invalid', 'disabled' ].indexOf(scheduleState) >= 0;
		var scheduleAttention = scheduleState === 'missing' || scheduleState === 'invalid' || data.schedulingHealthy === false;
		var scheduleRepairable = !activeRun && data.enabled === true && data.configValid === true && scheduleAttention;
		var scheduleUnknown = !scheduleKnown;
		// data.running is the legacy UCI-enabled mirror, not proof of a live
		// task or cron. Unknown schedule state therefore offers Start (which
		// repairs/validates scheduling) instead of hiding it as running.
		var running = activeRun || scheduleState === 'scheduled';
		var lastRun = data.last_run ? utils.formatTimestamp(data.last_run) : '-';
		var lastResult = data.last_result || '-';
		var ipCount = data.ip_count || 0;
		var bestIps = data.best_ips || [];
		var cfstVersion = data.cfst_version || '-';
		var scriptVersion = data.script_version || '-';
		if (scriptVersion.charAt(0) === '@') scriptVersion = '-';

		/* v2 idle status nests environment; legacy status exposes root fields. */
		var environment = Object.assign({}, data, data.env || {});
		var envUpdatedAt = environment.updated_at || '';

		var container = E('div', { 'class': 'cbi-map cfi-dashboard' });

		container.appendChild(E('h2', { 'name': 'content' }, _('Overview')));

		var isRunningTest = activeRun;

		function startSpeedTest(btn) {
			if (isRunningTest) {
				showSpeedtestModal();
				return;
			}
			utils.setBusy(btn, '\u23F3 ' + _('Running...'));
			isRunningTest = true;
			// Trigger speedtest in background (non-blocking RPC)
			return callRun().then(function(result) {
				return utils.waitForRunStatus(utils.callStatus, result, {
					isActive: function() { return container.isConnected; }
				});
			}).then(function() {
				if (container.isConnected) utils.reloadSoon(300, function() { return container.isConnected; });
			}).catch(function(e) {
				if (container.isConnected && e.code !== 'ServiceReadyCancelled')
					utils.noticeError(_('Unable to confirm speed test status.'), _('Check the service status and logs before starting another run.'), e);
				isRunningTest = false;
				utils.resetBusy(btn);
			});
		}

		var guideCard = null;
		var guideVisible = false;
		var guideState = this.__cfiGuide;
		if (guideState && guideState.loaded) {
			var seenGuides = guideState.seen || [];
			var replayGuide = guideState.replay === true;
			var basicGuideSeen = onboarding.isSeen(seenGuides, onboarding.BASIC_GUIDE_ID);
			var canPersistGuide = onboarding.canPersistGuide();
			var validationInfo = onboarding.validationSetup();
			var settingsUrl = L.url('admin/services/cf_ip/settings');
			var logsUrl = L.url('admin/services/cf_ip/logs');
			var hostsUrl = L.url('admin/services/cf_ip/hosts');

			function downloadCfstButton() {
				var button = E('button', {
					'class': 'btn cbi-button cbi-button-apply',
					'type': 'button',
					'data-cfi-guide-download-cfst': '1'
				}, [ _('Download CFST') ]);
				button.addEventListener('click', function() {
					if (button.disabled)
						return;
					var original = button.textContent;
					button.disabled = true;
					button.textContent = _('Downloading...');
					ui.addNotification(null, E('p', _('Downloading CFST, please wait...')), 'info');
					callDownloadCfst().then(function(result) {
						result = result || {};
						if (result.success !== true)
							throw new Error(result.error || _('Unable to update CFST.'));
						ui.addNotification(null, E('p', _('CFST updated successfully.') + (result.cfst_version ? ' (' + result.cfst_version + ')' : '')), 'info');
						utils.reloadSoon(1200);
					}).catch(function(error) {
						button.disabled = false;
						button.textContent = original;
						utils.noticeError(_('Unable to update CFST.'), _('The existing CFST binary, if any, was left unchanged.'), error);
					});
				});
				return button;
			}

			function guideRunButton() {
				var button = E('button', {
					'class': 'btn cbi-button cbi-button-apply',
					'type': 'button',
					'data-cfi-guide-run': '1'
				}, [ _('Run Speed Test') ]);
				button.addEventListener('click', function() {
					if (button.disabled)
						return;
					return startSpeedTest(button);
				});
				return button;
			}

			var step1;
			if (environment.tar === false) {
				step1 = {
					state: 'blocked',
					title: _('Prepare CFST'),
					text: _('The tar package is missing. Install it with the router package manager, then reload this page.')
				};
			} else if (environment.cfst_installed === true) {
				step1 = {
					state: 'done',
					title: _('Prepare CFST'),
					text: _('CFST is installed and ready.')
				};
			} else if (environment.cfst_installed === false) {
				step1 = {
					state: 'action',
					title: _('Prepare CFST'),
					text: _('The CFST component is not installed yet. Download it to start testing Cloudflare IPs.'),
					actionNode: downloadCfstButton()
				};
			} else {
				step1 = {
					state: 'waiting',
					title: _('Prepare CFST'),
					text: _('Waiting for environment detection. Use Refresh Environment below if this persists.')
				};
			}

			var step2Title = _('Set a verification domain');
			var step2;
			if (data.configValid === false) {
				step2 = {
					state: 'blocked',
					title: step2Title,
					text: _('The CFI configuration did not pass validation. Check Settings, fix the error, and Save & Apply.'),
					action: { href: settingsUrl, label: _('Open Settings') }
				};
			} else if (!validationInfo.configured) {
				step2 = {
					state: 'action',
					title: step2Title,
					text: _('Add one domain such as www.cloudflare.com under Verification Domains, then click Save & Apply.'),
					action: { href: settingsUrl, label: _('Open Settings') }
				};
			} else {
				step2 = {
					state: 'done',
					title: step2Title,
					text: validationInfo.domains > 0 ? _('A verification domain is configured.') : _('A verification target is configured.')
				};
			}

			var step3Title = _('Run the first speed test');
			var resultText = typeof lastResult === 'string' ? lastResult : '';
			var successResult = resultText === 'success' || resultText.indexOf('success') === 0;
			var failureResult = resultText !== '' && resultText !== '-' && resultText !== 'unknown' &&
				resultText !== 'scheduled' && resultText !== 'running' && !successResult;
			var step3;
			if (isRunningTest || resultText === 'running') {
				step3 = { state: 'waiting', title: step3Title, text: _('A speed test is running. Wait for it to finish.') };
			} else if (step1.state !== 'done') {
				step3 = { state: 'waiting', title: step3Title, text: _('Waiting for CFST.') };
			} else if (step2.state !== 'done') {
				step3 = { state: 'waiting', title: step3Title, text: _('Waiting for a verification domain.') };
			} else if (failureResult) {
				step3 = {
					state: 'blocked',
					title: step3Title,
					text: _('The last speed test failed. Open Logs & Records, fix the issue, then run it again.'),
					action: { href: logsUrl, label: _('Open Logs & Records') }
				};
			} else if (successResult && bestIps.length > 0) {
				step3 = { state: 'done', title: step3Title, text: _('Validated Cloudflare IPs are ready.') };
			} else if (successResult) {
				step3 = {
					state: 'blocked',
					title: step3Title,
					text: _('No optimized IPs were produced. Open Logs & Records and run the test again.'),
					action: { href: logsUrl, label: _('Open Logs & Records') }
				};
			} else {
				step3 = {
					state: 'action',
					title: step3Title,
					text: _('Run the first speed test to get validated Cloudflare IPs.'),
					actionNode: guideRunButton()
				};
			}

			var guideComplete = step1.state === 'done' && step2.state === 'done' && step3.state === 'done';
			guideVisible = replayGuide || (!basicGuideSeen && !(guideComplete && canPersistGuide));
			if (!replayGuide && !basicGuideSeen && guideComplete && canPersistGuide) {
				onboarding.markSeen(onboarding.BASIC_GUIDE_ID, seenGuides).catch(function(error) {
					console.error('cloudflare-ip: onboarding state save failed', error);
				});
			}

			if (guideVisible) {
				var guideNext;
				if (step1.state !== 'done')
					guideNext = step1;
				else if (step2.state !== 'done')
					guideNext = step2;
				else if (step3.state !== 'done')
					guideNext = step3;
				else
					guideNext = {
						state: 'done',
						title: _('You are ready to use CFI'),
						text: _('The first speed test produced validated IPs. You can optionally open Hosts to bind domains, or enable scheduled optimization in Settings.'),
						action: { href: hostsUrl, label: _('Open Hosts') }
					};

				var kicker = {
					done: _('All set'),
					action: _('Next step'),
					blocked: _('Needs your attention'),
					waiting: _('Please wait')
				}[guideNext.state] || _('Please wait');
				var badgeMap = {
					done: [ _('Done'), 'success' ],
					action: [ _('Needs your action'), 'warning' ],
					waiting: [ _('Waiting'), '' ],
					blocked: [ _('Needs your attention'), 'important' ]
				};
				var nextAction = guideNext.actionNode || (guideNext.action
					? E('a', {
						'class': 'btn cbi-button' + (guideNext.state === 'action' ? ' cbi-button-action' : ''),
						'href': guideNext.action.href
					}, [ guideNext.action.label ])
					: null);
				var nextChildren = [
					E('div', { 'class': 'cfi-guide-next-kicker' }, [ kicker ]),
					E('h3', {}, [ guideNext.title ]),
					E('p', {}, [ guideNext.text ])
				];
				if (nextAction)
					nextChildren.push(E('div', { 'class': 'cfi-guide-next-actions' }, [ nextAction ]));

				function renderGuideStep(number, step) {
					var badge = badgeMap[step.state] || badgeMap.waiting;
					return E('li', { 'class': 'cfi-guide-step cfi-guide-step--' + step.state, 'data-cfi-guide-step': String(number) }, [
						E('div', { 'class': 'cfi-guide-step-head' }, [
							E('span', { 'class': 'cfi-guide-step-number', 'aria-hidden': 'true' }, [ String(number) ]),
							E('strong', {}, [ step.title ]),
							E('span', { 'class': 'label' + (badge[1] ? ' ' + badge[1] : '') }, [ badge[0] ])
						]),
						E('p', { 'class': 'cfi-guide-step-text' }, [ step.text ])
					]);
				}

				guideCard = E('div', { 'class': 'cbi-section cfi-guide', 'data-cfi-guide': 'overview' }, [
					E('div', { 'class': 'cfi-guide-head' }, [
						E('h3', {}, [ _('Start with CFI') ]),
						onboarding.createDismissButton(seenGuides)
					]),
					E('p', { 'class': 'cfi-guide-intro' }, [ _('Follow the highlighted step to prepare CFST, choose a verification domain, and run your first speed test.') ]),
					E('div', { 'class': 'cfi-guide-next cfi-guide-next--' + guideNext.state }, nextChildren),
					E('ol', { 'class': 'cfi-guide-steps' }, [
						renderGuideStep(1, step1),
						renderGuideStep(2, step2),
						renderGuideStep(3, step3)
					])
				]);
			}
		}

		var banner = E('div', {
			'class': 'cbi-section alert-message ' + (isRunningTest || running ? 'success' : 'warning'),
			'role': 'status',
			'aria-live': 'polite',
			'aria-atomic': 'true'
		});
		var bannerTitle = isRunningTest ? _('Speed Test Running') :
			(scheduleAttention ? _('Schedule Needs Attention') :
			(scheduleUnknown ? _('Service Status Unknown') :
			(running ? _('Service Enabled') : _('Service Stopped'))));
		var bannerMessage = isRunningTest ?
			_('Cloudflare IP speed test is in progress. Please wait.') :
			(scheduleAttention ?
				E('span', {}, [
					scheduleRepairable
						? _('CFI is enabled in UCI, but its managed cron entry is missing. Use Repair Schedule below to restore it. The previous run history remains unchanged.')
						: _('CFI is enabled in UCI, but the managed cron entry is missing or the current runtime configuration did not pass read-only validation. Open Settings to check the schedule, verification domains and Rill/runtime settings, then restart the service. The previous run history remains unchanged.'),
					data.configError ? E('code', {}, ' ' + data.configError) : ''
				]) :
			(scheduleUnknown ?
				_('The current UCI and cron schedule could not be read reliably. CFI does not infer that scheduling is healthy or stopped from stale status alone. Check Settings and the system log before starting or stopping the service.') :
			(running ?
				_('Cloudflare IP optimization is enabled and its managed schedule is present. The next run follows the configured cron schedule.') :
				_('Cloudflare IP automatic optimization is disabled. Existing Hosts mappings are not removed merely by stopping the schedule; disable Hosts explicitly to remove them.'))));
		/* While the beginner guide is on screen the status block shrinks to a
		 * single compact line (the small-board form), matching PM; the full
		 * heading + explanation block returns once the guide is collapsed. */
		if (guideVisible) {
			banner.appendChild(E('strong', {}, bannerTitle));
		} else {
			banner.appendChild(E('h3', {}, bannerTitle));
			banner.appendChild(E('p', {}, bannerMessage));
		}
		if (scheduleRepairable) {
			var repairBtn = E('button', {
				'class': 'cbi-button cfi-schedule-repair-button',
				'type': 'button',
				'click': function() {
					var btn = this;
					utils.setBusy(btn, '\u21BB ' + _('Repairing schedule...'));
					return callRepairSchedule().then(function(result) {
						if (!result || result.success !== true) {
							var code = result && (result.error || result.errorCode) || 'repair_failed';
							var error = new Error(result && result.configError || code);
							error.code = code;
							error.userMessage = scheduleRepairErrorText(code);
							throw error;
						}
						return result;
					}).then(function() {
						ui.addNotification(null, E('p', {}, _('Schedule repaired. The previous run history was preserved.')), 'info');
						return waitReadyAndReload();
					}).catch(function(e) {
						utils.noticeError(_('Unable to repair schedule.'),
							e && e.userMessage ? e.userMessage : scheduleRepairErrorText(e && e.code), e);
						utils.resetBusy(btn);
					});
				}
			}, '\u21BB ' + _('Repair Schedule'));
			banner.appendChild(E('div', { 'class': 'cfi-schedule-repair-actions' }, [ repairBtn ]));
		}
		container.appendChild(banner);

		if (data.migration && data.migration.visible) {
			var migration = data.migration;
			var migrationSection = E('div', { 'class': 'cbi-section alert-message warning', 'role': 'status' });
			migrationSection.appendChild(E('h3', {}, _('Upgrade migration needs confirmation')));
			migrationSection.appendChild(E('p', {}, migration.reason === 'validation_domains_required'
				? _('Automatic optimization was paused because no real verification domain could be migrated. CFI 3.x validates candidates against your own target domains; it no longer reads a selected proxy section automatically.')
				: _('Automatic optimization was paused after the legacy proxy-client mode was retired. This is intentional: CFI 3.x does not rewrite OpenClash, Mihomo or other proxy node settings. Check the migrated verification domains and Hosts aliases, then explicitly enable scheduling. Third-party proxy configuration was not changed.')));
			if (migration.targetsCarried === true)
				migrationSection.appendChild(E('p', {}, _('Verification domains were carried forward from the legacy CFI proxy section. Review them before resuming.')));
			if (migration.backup)
				migrationSection.appendChild(E('p', {}, _('Pre-upgrade configuration backup: %s').format(migration.backup)));
			migrationSection.appendChild(E('div', { 'class': 'ys-actions' }, [
				E('a', { 'class': 'cbi-button', 'href': L.url('admin/services/cf_ip/settings') }, _('Review verification domains')),
				E('a', { 'class': 'cbi-button', 'href': L.url('admin/services/cf_ip/hosts') }, _('Review Hosts aliases')),
				E('button', {
					'class': 'cbi-button cbi-button-apply',
					'click': function(ev) {
						if (!window.confirm(_('Resume automatic optimization only after the verification domains and Hosts aliases are correct. CFI will not modify proxy-client settings. Continue?')))
							return;
						var btn = ev.currentTarget;
						utils.setBusy(btn, _('Starting...'));
						return callServiceStart().then(utils.requireSuccess).then(function() {
							ui.addNotification(null, E('p', _('Service start validated. Migration notice cleared.')), 'info');
							return waitReadyAndReload();
						}).catch(function(err) {
							utils.noticeError(_('Unable to resume service.'), _('The paused state was retained. Fix the reported configuration problem and try again.'), err);
							utils.resetBusy(btn);
						});
					}
				}, _('Confirm and resume'))
			]));
			container.appendChild(migrationSection);
		}
		if (guideCard)
			container.appendChild(guideCard);

		if (isRunningTest) {
			// Auto-refresh status while speedtest is running; user can click the Running button or Last Result badge to view the log
			utils.waitForServiceReady(utils.callStatus, {
				isActive: function() { return container.isConnected; }
			}).then(function() {
				if (container.isConnected)
					utils.reloadSoon(300);
			}).catch(function() {});
		} else if (running) {
			// Edge case: page loaded right after callRun() but before backend wrote "running" status
			// Re-check after short delay to catch the transition
			setTimeout(function() {
				utils.callStatus().then(function(s) {
					if (s && (s.jobRunning === true || s.active_run === true))
						utils.reloadSoon(300);
				});
			}, 2000);
		}

		var statsGrid = E('div', { 'class': 'cfi-stats-grid' });

		var ipCountClass = ipCount > 0 ? 'cfi-stat-value green' : 'cfi-stat-value';
		statsGrid.appendChild(E('div', { 'class': 'cbi-section cfi-stat-card' }, [
			E('div', { 'class': ipCountClass }, String(ipCount)),
			E('div', { 'class': 'cfi-stat-label' }, _('Best IP Count'))
		]));

		var lastRunText = _('Not run yet');
		var lastRunClass = 'cfi-stat-value';
		if (lastResult && lastResult !== '-' && lastResult !== 'unknown' && lastResult !== 'scheduled') {
			lastRunText = translateStatus(lastResult);
			if (lastResult === 'success' || (typeof lastResult === 'string' && lastResult.indexOf('success') === 0))
				lastRunClass = 'cfi-stat-value green';
			else if (lastResult === 'error' || lastResult === 'warning')
				lastRunClass = 'cfi-stat-value red';
		}
		statsGrid.appendChild(E('div', { 'class': 'cbi-section cfi-stat-card' }, [
			E('div', { 'class': lastRunClass }, lastRunText),
			E('div', { 'class': 'cfi-stat-label' }, _('Last Run'))
		]));

		var validation = data.validation && typeof data.validation === 'object' ? data.validation : null;
		var lastValidation = validation && validation.lastValidation && typeof validation.lastValidation === 'object' ? validation.lastValidation : null;
		var validationStatuses = lastValidation && Array.isArray(lastValidation.targetStatus)
			? lastValidation.targetStatus.filter(function(t) { return t && t.enabled !== false; })
			: [];
		var validationTotal = validationStatuses.length;
		var validationPassed = validationStatuses.filter(function(t) { return t.lastSuccess === true; }).length;
		var validationText = _('Not verified');
		var validationClass = 'cfi-stat-value';
		if (validationTotal > 0) {
			validationText = String(validationPassed) + '/' + String(validationTotal);
			validationClass = validationPassed === validationTotal ? 'cfi-stat-value green' : 'cfi-stat-value red';
		}
		statsGrid.appendChild(E('div', { 'class': 'cbi-section cfi-stat-card' }, [
			E('div', { 'class': validationClass }, validationText),
			E('div', { 'class': 'cfi-stat-label' }, _('Validation Passed'))
		]));

		var hostsEnabled = uci.get('cf_ip', 'hosts', 'enabled') === '1';
		var hostsHealth = data.hostsHealth && typeof data.hostsHealth === 'object' ? data.hostsHealth : {};
		var hostsText = _('Not verified');
		var hostsClass = 'cfi-stat-value';
		if (!hostsEnabled) {
			hostsText = _('Not enabled');
		} else if (hostsHealth.current === true && hostsHealth.dnsCurrent === true) {
			hostsText = _('Normal');
			hostsClass = 'cfi-stat-value green';
		} else if (typeof hostsHealth.current === 'boolean' || typeof hostsHealth.dnsCurrent === 'boolean' || typeof hostsHealth.dnsState === 'string') {
			hostsText = _('Abnormal');
			hostsClass = 'cfi-stat-value red';
		}
		statsGrid.appendChild(E('div', { 'class': 'cbi-section cfi-stat-card' }, [
			E('div', { 'class': hostsClass }, hostsText),
			E('div', { 'class': 'cfi-stat-label' }, _('Hosts & DNS'))
		]));

		container.appendChild(statsGrid);

		var controlSection = E('div', { 'class': 'cbi-section cfi-overview-control-section' });
		controlSection.appendChild(E('h3', {}, _('Service Control')));

		var btnGroup = E('div', { 'class': 'ys-actions' });

		if (!running) {
			btnGroup.appendChild(E('button', {
				'class': 'cbi-button cbi-button-apply',
				'click': function() {
					var btn = this;
					utils.setBusy(btn, _('Loading...'));
					return callServiceStart().then(utils.requireSuccess).then(function() {
						ui.addNotification(null, E('p', _('Service started.')), 'info');
						return waitReadyAndReload();
					}).catch(function(e) {
						utils.noticeError(_('Unable to start service.'), _('The service state was not changed.'), e);
						utils.resetBusy(btn);
					});
				}
			}, '\u25B6 ' + _('Start')));
		}

		if (running) {
			btnGroup.appendChild(E('button', {
				'class': 'cbi-button cbi-button-reset',
				'click': function() {
					var btn = this;
					utils.setBusy(btn, _('Loading...'));
					return callServiceStop().then(utils.requireSuccess).then(function() {
						ui.addNotification(null, E('p', _('Service stopped.')), 'info');
						utils.reloadSoon();
					}).catch(function(e) {
						utils.noticeError(_('Unable to stop service.'), _('The service state was not changed.'), e);
						utils.resetBusy(btn);
					});
				}
			}, '\u25A0 ' + _('Stop')));
		}

		btnGroup.appendChild(E('button', {
			'class': 'cbi-button cbi-button-apply',
			'click': function() {
				var btn = this;
				utils.setBusy(btn, _('Loading...'));
				return utils.callServiceRestart().then(utils.requireSuccess).then(function() {
					ui.addNotification(null, E('p', _('Service restarted.')), 'info');
					return waitReadyAndReload();
				}).catch(function(e) {
					utils.noticeError(_('Unable to restart service.'), _('The previous service state was preserved.'), e);
					utils.resetBusy(btn);
				});
			}
		}, '\u21BB ' + _('Restart')));

		/* Manual --run is independent of the managed schedule. Keep its entry
		 * visible even when automatic optimization is stopped or needs repair. */
		var speedtestBtn = E('button', {
			'class': 'cbi-button cbi-button-apply',
			'click': function() {
				return startSpeedTest(this);
			}
		}, isRunningTest ? '\u23F3 ' + _('Running...') : '\u26A1 ' + _('Run Speed Test'));
		btnGroup.appendChild(speedtestBtn);

		controlSection.appendChild(btnGroup);

		/* CFST button in button group */
		var cfstInstalled = data.cfst_installed || false;
		btnGroup.appendChild(E('button', {
			'class': 'cbi-button cbi-button-apply',
			'click': function() {
				var btn = this;
				utils.setBusy(btn, cfstInstalled ? _('Updating...') : _('Downloading...'));
				ui.addNotification(null, E('p', cfstInstalled
					? _('Updating CFST, please wait...')
					: _('Downloading CFST, please wait...')), 'info');
				return callDownloadCfst().then(function(result) {
					result = result || {};
					if (result.success !== true) {
						utils.noticeError(_('Unable to update CFST.'), _('The existing CFST binary, if any, was left unchanged.'), result.error);
					} else {
						ui.addNotification(null, E('p', _('CFST updated successfully.') + (result.cfst_version ? ' (' + result.cfst_version + ')' : '')), 'info');
						utils.reloadSoon(1500);
					}
					}).catch(function(e) {
						utils.noticeError(_('Unable to update CFST.'), _('The existing CFST binary, if any, was left unchanged.'), e);
				}).finally(function() {
					utils.resetBusy(btn);
				});
			}
		}, cfstInstalled ? '\u21BB ' + _('Update CFST') : '\u2B07 ' + _('Download CFST')));

		container.appendChild(controlSection);

		var infoSection = E('div', { 'class': 'cbi-section' });
		infoSection.appendChild(E('h3', {}, _('Service Information')));

		var infoTable = E('table', { 'class': 'table' });

		infoTable.appendChild(E('tr', { 'class': 'tr' }, [
			E('th', { 'class': 'th cfi-overview-label', 'scope': 'row' }, _('Last Run Time')),
			E('td', { 'class': 'td' }, lastRun)
		]));

		var lastResultBadge;
		if (lastResult === 'running') {
			lastResultBadge = E('button', {
				'class': 'cbi-button cbi-button-apply',
				'type': 'button',
				'click': showSpeedtestModal
			}, '\u23F3 ' + translateStatus(lastResult));
		} else if (lastResult === 'warning') {
			lastResultBadge = E('span', { 'class': 'label warning' }, '\u26A0 ' + translateStatus(lastResult));
		} else if (lastResult === 'success' || (typeof lastResult === 'string' && lastResult.indexOf('success') === 0)) {
			lastResultBadge = E('span', { 'class': 'label success' }, '\u2714 ' + translateStatus(lastResult));
		} else if (lastResult === '-' || lastResult === 'unknown' || lastResult === 'scheduled') {
			lastResultBadge = E('span', { 'class': 'label' }, _('Not run yet'));
		} else {
			var rolledBack = data.transaction && data.transaction.rolledBack === true;
			lastResultBadge = E('span', { 'class': 'label important' },
				'\u2718 ' + translateStatus(lastResult) + (rolledBack ? ' \u00b7 ' + _('Rolled back') : ''));
		}
		infoTable.appendChild(E('tr', { 'class': 'tr' }, [
			E('th', { 'class': 'th cfi-overview-label', 'scope': 'row' }, _('Last Result')),
			E('td', { 'class': 'td' }, lastResultBadge)
		]));
		var bestIpsText = bestIps.length > 0 ? bestIps.slice(0, 5).join(', ') + (bestIps.length > 5 ? ' ...' : '') : '-';
		infoTable.appendChild(E('tr', { 'class': 'tr' }, [
			E('th', { 'class': 'th cfi-overview-label', 'scope': 'row' }, _('Best IPs')),
			E('td', { 'class': 'td' }, bestIpsText)
		]));

		if (uci.get('cf_ip', 'hosts', 'enabled') === '1') {
			var h = data.hostsHealth || {};
			var dnsLabel = h.dnsState === 'verified' ? _('Current mapping sample verified')
				: h.dnsState === 'mismatch' ? _('Current DNS mismatch')
				: h.dnsState === 'failed' ? _('Current DNS reload failed') : _('Current DNS not verified');
			infoTable.appendChild(E('tr', { 'class': 'tr' }, [
				E('th', { 'class': 'th cfi-overview-label', 'scope': 'row' }, _('Current Hosts & DNS Health')),
				E('td', { 'class': 'td' }, E('span', { 'class': 'cfi-runtime-summary' }, [
					E('span', { 'class': 'label ' + (h.dnsState === 'verified' ? 'success' : (h.dnsState === 'mismatch' || h.dnsState === 'failed' ? 'warning' : '')) }, dnsLabel),
					E('a', { 'href': L.url('admin/services/cf_ip/hosts') }, _('Open Hosts diagnostics'))
				]))
			]));
		}

		var pathInfo = (data.measurementPath && typeof data.measurementPath === 'object') ? data.measurementPath : null;
		var pathSuspect = !!(pathInfo && pathInfo.state === 'suspected');
		var pathMode = pathInfo && pathInfo.mode ? pathInfo.mode : null;
		var pathProven = !!(pathInfo && pathInfo.proven === true);
		var pathReason = pathInfo && pathInfo.reason ? String(pathInfo.reason) : '';
		var pathLabel = null, pathCls = '';
		if (pathSuspect) { pathLabel = _('Measurement path blocked'); pathCls = 'warning'; }
		else if (pathMode === 'disabled' || data.probeGuard === 'off') { pathLabel = _('Proxy bypass is disabled'); pathCls = 'warning'; }
		else if (pathMode === 'unsupported') { pathLabel = _('No trustworthy direct path yet'); pathCls = 'warning'; }
		else if (pathMode && pathProven && pathMode === 'identity') { pathLabel = _('Process identity exemption matched'); pathCls = 'success'; }
		else if (pathMode && pathProven && pathMode === 'mark') { pathLabel = _('Traffic mark exemption matched'); pathCls = 'success'; }
		else if (pathMode && pathProven && pathMode === 'combined') { pathLabel = _('Combined direct mechanism matched'); pathCls = 'success'; }
		else if (pathMode && pathProven) { pathLabel = _('Direct conditions passed'); pathCls = 'success'; }
		else if (pathMode) { pathLabel = _('Checking measurement path'); }
		else if (data.probeGuard === 'blocked') { pathLabel = _('Proxy bypass unavailable'); pathCls = 'warning'; }
		else if (data.probeGuard === 'openclash') { pathLabel = _('OpenClash bypass ready'); pathCls = 'success'; }
		else if (data.probeGuard === 'standard' || data.probeGuard === 'exempt' || data.probeGuard === 'mark') { pathLabel = _('Route checks passed'); pathCls = 'success'; }
		if (pathLabel) {
			infoTable.appendChild(E('tr', { 'class': 'tr' }, [
				E('th', { 'class': 'th cfi-overview-label', 'scope': 'row' }, _('Measurement path')),
				E('td', { 'class': 'td' }, E('span', { 'class': 'cfi-runtime-summary' }, [
					E('span', { 'class': 'label ' + pathCls }, pathLabel),
					pathInfo && pathProven && pathInfo.identity
						? E('span', { 'class': 'cbi-value-description' }, ' ' + _('Socket group exemption') + ' ' + pathInfo.identity.uid + ':' + pathInfo.identity.gid)
						: ''
				]))
			]));
			if (pathInfo && pathInfo.families && typeof pathInfo.families === 'object') {
				var famBits = [];
				['ipv4', 'ipv6'].forEach(function (fam) {
					var state = pathInfo.families[fam] && pathInfo.families[fam].state;
					if (!state) return;
					famBits.push((fam === 'ipv4' ? 'IPv4' : 'IPv6') + ': ' +
						(state === 'direct' ? _('ready') : (state === 'blocked' ? _('unavailable') : _('unverified'))));
				});
				if (famBits.length)
					infoTable.appendChild(E('tr', { 'class': 'tr' }, [
						E('th', { 'class': 'th cfi-overview-label', 'scope': 'row' }, _('Address family readiness')),
						E('td', { 'class': 'td' }, famBits.join(' · '))
					]));
			}
		}

		infoTable.appendChild(E('tr', { 'class': 'tr' }, [
			E('th', { 'class': 'th cfi-overview-label', 'scope': 'row' }, _('Script Version')),
			E('td', { 'class': 'td' }, scriptVersion)
		]));

		infoTable.appendChild(E('tr', { 'class': 'tr' }, [
			E('th', { 'class': 'th cfi-overview-label', 'scope': 'row' }, _('CFST Version')),
			E('td', { 'class': 'td' }, cfstVersion)
		]));

		infoTable.appendChild(E('tr', { 'class': 'tr' }, [
			E('th', { 'class': 'th cfi-overview-label', 'scope': 'row' }, _('GitHub')),
			E('td', { 'class': 'td' }, E('a', {
				'href': 'https://github.com/hello-yunshu/luci-app-cloudflare-ip',
				'target': '_blank',
				'rel': 'noopener'
			}, 'hello-yunshu/luci-app-cloudflare-ip'))
		]));

		infoSection.appendChild(infoTable);
		container.appendChild(infoSection);

		/* Environment Detection */
		var envSection = E('div', { 'class': 'cbi-section' });
		envSection.appendChild(E('h3', {}, _('Environment Detection')));

		var envTable = buildEnvironmentTable(environment, data.cfst_version);

		var pathHints = {
			direct_egress: _('Local output rules do not intercept HTTPS measurement traffic.'),
			identity_exempt: _('CFST and HTTPS probes use the socket-group exemption found in the firewall rules.'),
			openclash_exempt_identity: _('CFST and HTTPS probes use the socket-group exemption found in the firewall rules.'),
			candidate_scope_pending: _('The candidate scope is not known yet; the path is verified again before measuring.'),
			local_output_interception_unresolved: _('Local output rules redirect HTTPS traffic and no existing exemption matches a measurement identity.'),
			legacy_iptables_interception: _('Legacy iptables rules redirect local HTTPS traffic. CFI does not change them; remove the local output redirect or exempt the measurement group yourself.'),
			socket_mark_not_enforceable: _('A packet-mark exemption was found, but the required CFI Mark executables (`cloudflare-ip-mark-exec`) are not installed or failed preflight. CFI does not claim a direct path.'),
			mark_execution_not_proven: _('A packet-mark exemption was found, but the pinned CFST/HTTPS executables could not both apply and verify that mark. CFI does not claim a direct path.'),
			socket_mark_exempt: _('CFST and HTTPS probes use the verified packet-mark exemption.'),
			identity_enforcement_failed: _('The measurement identity could not be applied, so no direct path is claimed.'),
			family_unusable: _('A measured address family has no direct route.'),
			firewall_inventory_unavailable: _('The firewall inventory is unavailable, so this run does not verify the direct path.'),
			rule_inventory_unreadable: _('The firewall inventory could not be read, so this run does not verify the direct path.'),
			measurement_path_rule_intervention: _('A previous run stopped because local rules could intercept the measurement traffic. Results and Hosts were left unchanged.'),
			measurement_path_changed: _('Firewall or proxy rules changed during a previous run, so its results were not published.'),
			bypass_disabled: _('Proxy bypass is off. Transparent proxies may affect results. HTTPS destination checks remain active.')
		};

		if (pathSuspect) {
			envSection.appendChild(E('p', { 'class': 'alert-message warning' },
				pathHints[pathReason] || _('A previous run stopped because local rules could intercept the measurement traffic. Results and Hosts were left unchanged.')));
		} else if (pathMode === 'unsupported') {
			envSection.appendChild(E('p', { 'class': 'alert-message warning' },
				(pathHints[pathReason] || _('Local output rules may intercept HTTPS traffic, so no direct path could be proven.')) + ' ' +
				_('CFI does not stop proxy clients or change firewall rules. Check the router proxy and routing rules, then run the test again.')));
		} else if (pathMode === 'disabled' || data.probeGuard === 'off') {
			envSection.appendChild(E('p', { 'class': 'cbi-value-description' }, pathHints.bypass_disabled));
		} else if (pathInfo) {
			envSection.appendChild(E('p', { 'class': 'cbi-value-description' },
				pathHints[pathReason] || _('CFI checks local routing and proxy rules. Upstream proxies may still affect results.')));
		} else if (data.probeGuard === 'blocked') {
			envSection.appendChild(E('p', { 'class': 'alert-message warning' },
				_('A proxy or tunnel may affect measurements. CFI will stop before publishing until the measurement path is available. Check router proxy and routing rules.')));
		} else if (data.probeGuard === 'standard' || data.probeGuard === 'exempt' || data.probeGuard === 'mark') {
			envSection.appendChild(E('p', { 'class': 'cbi-value-description' }, _('CFI checks local routing and proxy rules. Upstream proxies may still affect results.')));
		} else if (data.probeGuard === 'openclash') {
			envSection.appendChild(E('p', { 'class': 'cbi-value-description' },
				_('CFST and HTTPS probes use the OpenClash bypass. Other tunnels and upstream proxies may still affect results.')));
		} else {
			envSection.appendChild(E('p', { 'class': 'cbi-value-description' },
				_('HTTPS candidate probes strip inherited proxy variables and use curl --noproxy. That does not exclude transparent DNAT/TUN routing or prove the CFST path is direct; no proxy-path warning is not proof of a direct path.')));
		}

		envSection.appendChild(envTable);

		var envBtnBar = E('div', { 'class': 'ys-actions' });
		envBtnBar.appendChild(E('button', {
			'class': 'cbi-button cbi-button-apply',
			'click': function() {
				var btn = this;
				utils.setBusy(btn, _('Checking...'));
				return callRefreshEnv().then(function(result) {
					if (!result || result.success !== true)
						throw new Error(result && result.error || _('Error'));
					var refreshedEnvironment = Object.assign({}, environment, result, result.env || {});
					var refreshedTable = buildEnvironmentTable(refreshedEnvironment, result.cfst_version);
					envSection.replaceChild(refreshedTable, envTable);
					envTable = refreshedTable;
					environment = refreshedEnvironment;

					var newMissing = result.missing_deps || [];
					var newDepSection = buildDepSection(newMissing, result.package_manager || 'opkg');
					if (depSection && depSection.parentNode) {
						var depSectionParent = depSection.parentNode;
						if (newDepSection)
							depSectionParent.replaceChild(newDepSection, depSection);
						else
							depSectionParent.removeChild(depSection);
					} else if (newDepSection) {
						container.insertBefore(newDepSection, envSection.nextSibling);
					}
					depSection = newDepSection;

					utils.resetBusy(btn);
						ui.addNotification(null, E('p', _('Environment detection refreshed.')), 'info');
					}).catch(function(e) {
						utils.noticeError(_('Unable to refresh environment.'), _('The previous environment detection is still shown.'), e);
					utils.resetBusy(btn);
				});
			}
		}, '\u21BB ' + _('Refresh Environment')));
		envSection.appendChild(envBtnBar);
		container.appendChild(envSection);

		var missingDeps = data.missing_deps || [];
		var depSection = buildDepSection(missingDeps, data.package_manager || 'opkg');
		if (depSection)
			container.appendChild(depSection);


		return utils.appendFooter(container, utils.FOOTER_OPTIONS);
	}
});
