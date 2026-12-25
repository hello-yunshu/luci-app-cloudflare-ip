'use strict';

'require uci';
'require rpc';
'require ui';
'require baseclass';

var ONBOARDING_CONFIG = 'cf_ip';
var ONBOARDING_SECTION = 'onboarding';
var ONBOARDING_OPTION = 'seen';
var BASIC_GUIDE_ID = 'basic';
var SETTINGS_GUIDE_ID = 'page:settings';
var HOSTS_GUIDE_ID = 'page:hosts';
var PAGE_GUIDE_IDS = [ SETTINGS_GUIDE_ID, HOSTS_GUIDE_ID ];

var callApplyUci = rpc.declare({ object: 'uci', method: 'apply', params: [ 'timeout', 'rollback' ], reject: true });
var callConfirmUci = rpc.declare({ object: 'uci', method: 'confirm', reject: true });

function parseSeen(value) {
	if (value && typeof value === 'object' && !Array.isArray(value)) {
		if (value._loadError)
			return [];
		value = value.seen;
	}
	if (Array.isArray(value))
		return value.map(function(id) { return String(id).trim(); }).filter(Boolean);
	return String(value || '').split(/[\s,]+/).filter(Boolean);
}

function isSeen(seen, id) {
	return parseSeen(seen).indexOf(id) >= 0;
}

function listFromUci(value) {
	if (Array.isArray(value))
		return value.map(function(item) { return String(item == null ? '' : item).trim(); }).filter(Boolean);
	return String(value || '').split(/[\s,]+/).map(function(item) { return item.trim(); }).filter(Boolean);
}

function hasEnabledValidationTarget(raw) {
	var parsed = raw;
	if (typeof raw === 'string') {
		try { parsed = JSON.parse(raw || '[]'); } catch (e) { return false; }
	}
	if (!Array.isArray(parsed))
		return false;
	return parsed.some(function(target) {
		return target && typeof target === 'object' && !Array.isArray(target) && target.enabled !== false;
	});
}

function validationSetup() {
	var domains = listFromUci(uci.get('cf_ip', 'main', 'validation_domains'));
	var targets = hasEnabledValidationTarget(uci.get('cf_ip', 'main', 'validation_targets'));
	return { domains: domains.length, targets: targets, configured: domains.length > 0 || targets };
}

function readState() {
	return uci.load(ONBOARDING_CONFIG).then(function() {
		var seen = uci.get(ONBOARDING_CONFIG, ONBOARDING_SECTION, ONBOARDING_OPTION) || '';
		var replay = uci.get(ONBOARDING_CONFIG, ONBOARDING_SECTION, 'replay') || '';
		return {
			seen: parseSeen(seen),
			replay: String(replay).trim() === '1'
		};
	}).catch(function(error) {
		console.error('cloudflare-ip: onboarding state load failed', error);
		return { seen: [], replay: false };
	});
}

function isUciNoData(error) {
	var message = error && error.message ? error.message : String(error);
	return error === 5 || /\bubus code 5\b/.test(message) || /No data|未收到数据/.test(message);
}

function applyAndConfirm() {
	/* Confirm immediately so a page reload cannot leave the saved guide state
	 * waiting for rollback. */
	return callApplyUci(30, true).then(function(code) {
		if (code === 5) return false;
		if (code !== 0) throw new Error(_('Unable to verify the applied configuration. Reload and try again.'));
		return callConfirmUci().then(function(confirmCode) {
			if (confirmCode !== 0) throw new Error(_('Unable to verify the applied configuration. Reload and try again.'));
			return true;
		});
	}, function(error) {
		if (isUciNoData(error)) return false;
		throw error;
	});
}

var pendingSave = null;

function persistState(seen, replay) {
	if (pendingSave)
		return pendingSave;
	var values = parseSeen(seen);
	var replayActive = !!replay;
	var operation = uci.load(ONBOARDING_CONFIG).then(function() {
		var section = uci.get(ONBOARDING_CONFIG, ONBOARDING_SECTION);
		var sid = ONBOARDING_SECTION;
		if (!section)
			sid = uci.add(ONBOARDING_CONFIG, 'guide', ONBOARDING_SECTION) || ONBOARDING_SECTION;
		if (values.length)
			uci.set(ONBOARDING_CONFIG, sid, ONBOARDING_OPTION, values.join(','));
		else
			uci.unset(ONBOARDING_CONFIG, sid, ONBOARDING_OPTION);
		if (replayActive)
			uci.set(ONBOARDING_CONFIG, sid, 'replay', '1');
		else
			uci.unset(ONBOARDING_CONFIG, sid, 'replay');
		return uci.save().then(applyAndConfirm);
	});
	pendingSave = operation.then(function(result) {
		pendingSave = null;
		return result;
	}, function(error) {
		pendingSave = null;
		throw error;
	});
	return pendingSave;
}

function markSeen(id, currentlySeen, options) {
	var ids = parseSeen(currentlySeen);
	var opts = options || {};
	if (ids.indexOf(id) < 0)
		ids.push(id);
	return persistState(ids, opts.preserveReplay ? !!opts.replay : false);
}

function resetSeen(id, currentlySeen) {
	var ids = parseSeen(currentlySeen).filter(function(item) {
		if (item == id)
			return false;
		/* Resetting the basic guide is the global "Show guide again"
		 * action, so it also clears page-local dismissals while keeping
		 * future guide IDs intact. */
		if (id == BASIC_GUIDE_ID && PAGE_GUIDE_IDS.indexOf(item) >= 0)
			return false;
		return true;
	});
	return persistState(ids, true);
}

function hasDismissedGuide(seen) {
	var ids = parseSeen(seen);
	if (ids.indexOf(BASIC_GUIDE_ID) >= 0)
		return true;
	return PAGE_GUIDE_IDS.some(function(id) { return ids.indexOf(id) >= 0; });
}

function canPersistGuide() {
	return !(typeof L !== 'undefined' && L.hasViewPermission && L.hasViewPermission() === false);
}

function createDismissButton(seenGuides, options) {
	var opts = options || {};
	var guideId = opts.guideId || BASIC_GUIDE_ID;
	var button = E('button', {
		'class': 'btn cbi-button',
		'type': 'button',
		'data-cfi-guide-dismiss': '1'
	}, [ _('Hide guide') ]);
	if (!canPersistGuide())
		button.disabled = true;
	button.addEventListener('click', function() {
		if (button.disabled || !canPersistGuide())
			return;
		var original = button.textContent;
		button.disabled = true;
		button.textContent = _('Saving...');
		var saveOptions = opts.preserveReplay
			? { preserveReplay: true, replay: !!opts.replay }
			: undefined;
		markSeen(guideId, seenGuides, saveOptions).then(function() {
			window.location.reload();
		}).catch(function(error) {
			button.disabled = false;
			button.textContent = original;
			ui.addNotification(null, E('p', {}, _('Unable to save guide state: ') + (error && error.message ? error.message : error)), 'error');
		});
	});
	return button;
}

return baseclass.extend({
	BASIC_GUIDE_ID: BASIC_GUIDE_ID,
	SETTINGS_GUIDE_ID: SETTINGS_GUIDE_ID,
	HOSTS_GUIDE_ID: HOSTS_GUIDE_ID,
	parseSeen: parseSeen,
	isSeen: isSeen,
	readState: readState,
	validationSetup: validationSetup,
	markSeen: markSeen,
	resetSeen: resetSeen,
	hasDismissedGuide: hasDismissedGuide,
	canPersistGuide: canPersistGuide,
	createDismissButton: createDismissButton
});
