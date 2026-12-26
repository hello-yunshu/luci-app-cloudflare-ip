'use strict';
'require uci';
'require ui';
'require cloudflare-ip/utils as utils';
'require baseclass';

var ADAPTERS = [ 'http', 'https', 'ws', 'wss', 'grpc', 'grpcs', 'tls', 'tcp' ];
var METHODS = [ 'GET', 'HEAD', 'POST', 'PUT', 'OPTIONS' ];
var HTTP_ADAPTERS = { http: true, https: true, ws: true, wss: true, grpc: true, grpcs: true };
var FORCED_ADAPTERS = { ws: true, wss: true, grpc: true, grpcs: true };
var DEFAULT_PORTS = { http: 80, ws: 80, grpc: 80, https: 443, wss: 443, grpcs: 443 };
var FORBIDDEN_HEADER = /^(host|connection|upgrade|content-length|transfer-encoding|authorization|proxy-authorization|cookie|set-cookie|x-api-key|api-key|x-auth-token|sec-websocket-key|sec-websocket-version|te)$/i;
var ERROR_LABELS = {
	timeout: _('Timed out'),
	certificate_invalid: _('Certificate validation failed'),
	tls_handshake_failed: _('TLS handshake failed'),
	connection_refused: _('Connection refused'),
	connection_failed: _('Connection failed'),
	connect: _('Connection failed'),
	http_or_transport: _('Connection or HTTP transport failed'),
	dns: _('DNS resolution failed'),
	dns_failed: _('DNS resolution failed'),
	http_status_mismatch: _('HTTP status did not match'),
	http_status_unexpected: _('Unexpected HTTP response'),
	content_type_mismatch: _('Content-Type did not match'),
	header_missing: _('Expected response header was missing'),
	header_mismatch: _('Expected response header did not match'),
	ws_upgrade_missing: _('WebSocket upgrade was rejected'),
	grpc_status_failed: _('gRPC status was not OK'),
	grpc_no_response: _('gRPC did not return response headers within the budget'),
	http2_unsupported: _('HTTP/2 is not supported by the active measurement executor'),
	invalid_host: _('The host is invalid'),
	invalid_port: _('The port is invalid'),
	invalid_scheme: _('The URL scheme is not supported'),
	reserved_host: _('Local or reserved domains cannot be used as validation targets.'),
	cfi_hosts_alias: _('CFI Hosts aliases cannot be used as validation targets.'),
	adapter_unsupported: _('This adapter is not supported by the active measurement executor'),
	protocol_unsupported_in_mode: _('This protocol is not supported in the active measurement mode'),
	measurement_budget: _('Measurement time budget was exhausted'),
	measurement_path_intervention: _('The measurement path was redirected'),
	http2_required: _('HTTP/2 is required'),
	no_enabled_targets: _('No enabled advanced validation'),
	multi_target_failed: _('A validation rule failed'),
	resolution_failed: _('Direct DNS resolution failed'),
	invalid_resolver: _('The upstream DNS resolver is invalid'),
	invalid_input: _('The rule input is invalid'),
	invalid_path: _('The rule path is invalid'),
	invalid_sni: _('The TLS server name is invalid'),
	path_indistinguishable: _('The direct path cannot be distinguished from an existing policy route'),
	multi_ip_mismatch: _('Different resolved addresses gave conflicting results for the rule'),
	unstable: _('The rule response was unstable across probes'),
	dns_path_unsupported: _('The direct DNS path could not be proven in this measurement mode'),
	path_unconfirmed: _('The direct path for this rule could not be confirmed'),
	tcp_unreachable: _('The rule TCP port is unreachable'),
	measurement_executor_failed: _('The measurement executor could not run'),
	ws_accept_mismatch: _('WebSocket Sec-WebSocket-Accept did not match'),
	ws_subprotocol_mismatch: _('WebSocket subprotocol did not match'),
	alpn_mismatch: _('ALPN negotiation did not match'),
	derived_config_invalid: _('The detected configuration could not be validated'),
	dns_mark_executor_unavailable: _('The mark-mode DNS probe helper is unavailable'),
	no_dns_resolver: _('No upstream DNS resolver is available'),
	no_dns_anchor_targets: _('No enabled rule participates in DNS Anchor'),
	protected_candidates_unplaced: _('Protected candidates exceed the maximum probe count')
};

function errorLabel(code) {
	if (!code) return '';
	return ERROR_LABELS[code] || _('Validation failed');
}

function appendTechnicalDetails(container, result) {
	if (!container || !result || !result.error || result.error === result.errorCode) return;
	if (typeof utils === 'undefined' || !utils || typeof utils.technicalDetails !== 'function') return;
	try { container.appendChild(utils.technicalDetails({ message: String(result.error) })); } catch (e) {}
}

function parseTargets(raw) {
	var value = raw;
	if (typeof raw === 'string') {
		try { value = JSON.parse(raw || '[]'); } catch (e) { return { targets: [], error: _('Advanced validation must be valid JSON.') }; }
	}
	if (!Array.isArray(value))
		return { targets: [], error: _('Advanced validation must be a JSON array.') };
	var list = [];
	for (var i = 0; i < value.length; i++) {
		if (value[i] && typeof value[i] === 'object' && !Array.isArray(value[i]))
			list.push(value[i]);
	}
	return { targets: list, error: null };
}

function validateDomain(value) {
	var domain = String(value == null ? '' : value).trim().toLowerCase().replace(/\.$/, '');
	if (!domain) return _('Enter a valid DNS hostname.');
	if (domain.indexOf('://') !== -1 || domain.indexOf('/') !== -1)
		return _('Enter a hostname only, without a scheme or path.');
	if (!/^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$/.test(domain))
		return _('Enter a valid DNS hostname.');
	return true;
}

function validateDomains(values) {
	var domains = L.toArray(values);
	for (var i = 0; i < domains.length; i++) {
		var result = validateDomain(domains[i]);
		if (result !== true) return result;
	}
	return true;
}

function validateResolver(value) {
	var resolver = String(value == null ? '' : value).trim();
	if (!resolver || resolver === 'auto') return true;
	if (/[\s/@]/.test(resolver) || resolver.indexOf('://') !== -1)
		return _('Enter one DNS server IP address, without a port, path or protocol.');
	if (/^127\./.test(resolver) || /^0\./.test(resolver) || /^224\./.test(resolver) || /^::1$/.test(resolver) || /^::$/.test(resolver) || /^ff/i.test(resolver))
		return _('The DNS resolver must be a non-loopback unicast address.');
	if (resolver.indexOf(':') === -1) {
		if (!/^([0-9]{1,3}\.){3}[0-9]{1,3}$/.test(resolver))
			return _('Enter one DNS server IP address, without a port, path or protocol.');
		var octets = resolver.split('.').map(Number);
		if (octets.some(function(n) { return n > 255; }) || octets[0] < 1 || octets[0] > 223)
			return _('Enter a valid DNS server IP address.');
		return true;
	}
	if (!/^[0-9a-fA-F:]+(%[A-Za-z0-9_.:-]+)?$/.test(resolver))
		return _('Enter one DNS server IP address, without a port, path or protocol.');
	var bare = resolver.split('%')[0];
	if (bare.indexOf('::') === -1 && (bare.match(/:/g) || []).length !== 7)
		return _('Enter a valid DNS server IP address.');
	if (/%(?!.*[A-Za-z0-9])/.test(resolver))
		return _('Enter a valid DNS server IP address.');
	if (/^fe80:/i.test(bare) && resolver.indexOf('%') === -1)
		return _('Link-local IPv6 DNS servers require an interface scope, for example fe80::1%br-lan.');
	return true;
}

function validHost(host) {
	if (!host || host.length > 253) return false;
	if (host.charAt(0) === '[' && host.charAt(host.length - 1) === ']')
		host = host.slice(1, -1);
	if (host.indexOf(':') !== -1)
		return /^[0-9a-fA-F:]+$/.test(host) && host.indexOf('::') !== -1 || /^[0-9a-fA-F:]+$/.test(host) && (host.match(/:/g) || []).length === 7;
	if (/^([0-9]{1,3}\.){3}[0-9]{1,3}$/.test(host))
		return host.split('.').every(function(p) { return Number(p) <= 255; });
	return /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$/.test(host);
}

function parseQuickInput(raw) {
	var text = String(raw == null ? '' : raw).trim();
	if (!text) return { ok: false, error: _('Enter a domain or URL.') };
	if (text.length > 4096 || /[\u0000-\u001f\u007f\s]/.test(text))
		return { ok: false, error: _('The address contains spaces or control characters.') };
	if (text.indexOf('@') !== -1 || text.indexOf('?') !== -1 || text.indexOf('#') !== -1)
		return { ok: false, error: _('Credentials, query strings and fragments are not accepted.') };
	var scheme = '', rest = text, idx = text.indexOf('://');
	if (idx !== -1) {
		scheme = text.slice(0, idx).toLowerCase();
		if ([ 'http', 'https', 'ws', 'wss', 'grpc', 'grpcs' ].indexOf(scheme) === -1)
			return { ok: false, error: _('Only http, https, ws, wss, grpc and grpcs addresses are accepted.') };
		rest = text.slice(idx + 3);
	}
	var slash = rest.indexOf('/');
	var authority = slash === -1 ? rest : rest.slice(0, slash);
	var path = slash === -1 ? '/' : rest.slice(slash);
	if (!authority) return { ok: false, error: _('Host is required.') };
	if (path.length > 1024 || /[\u0000-\u001f\u007f\s]/.test(path))
		return { ok: false, error: _('The path is too long or contains control characters.') };
	var host = '', portText = '';
	if (authority.charAt(0) === '[') {
		var close = authority.indexOf(']');
		if (close === -1) return { ok: false, error: _('Invalid IPv6 address.') };
		host = authority.slice(0, close + 1);
		var after = authority.slice(close + 1);
		if (after) {
			if (after.charAt(0) !== ':') return { ok: false, error: _('Port must follow the host.') };
			portText = after.slice(1);
		}
	} else {
		var c = authority.lastIndexOf(':');
		if (c !== -1) {
			if (authority.indexOf(':') !== c) return { ok: false, error: _('IPv6 addresses must use brackets.') };
			host = authority.slice(0, c); portText = authority.slice(c + 1);
		} else host = authority;
	}
	host = host.toLowerCase().replace(/\.$/, '');
	if (!validHost(host)) return { ok: false, error: _('Enter a valid hostname or IP address.') };
	if (host === 'cf-best.home.arpa' || host === 'cf-pool.home.arpa' || host.endsWith('.home.arpa'))
		return { ok: false, error: _('CFI local Hosts aliases cannot be used in advanced validation.') };
	if (/^(localhost|.+\.(localhost|local|invalid|onion|arpa))$/.test(host))
		return { ok: false, error: _('Local or reserved domains cannot be used as validation targets.') };
	var defaultPort = scheme ? DEFAULT_PORTS[scheme] : 443;
	var port = portText === '' ? defaultPort : Number(portText);
	if (!portText && scheme && DEFAULT_PORTS[scheme] == null) defaultPort = 443;
	if (!Number.isInteger(port) || port < 1 || port > 65535 || (portText && !/^[0-9]+$/.test(portText)))
		return { ok: false, error: _('Port must be 1-65535.') };
	var adapter = FORCED_ADAPTERS[scheme] ? scheme : '';
	return { ok: true, host: host, port: port, path: path, adapter: adapter,
		scheme: scheme === 'http' || scheme === 'https' ? scheme : null,
		label: host + (port !== defaultPort ? ':' + port : '') + (path !== '/' ? path : '') };
}

function parseHeaders(text) {
	var headers = {};
	String(text || '').split('\n').forEach(function(line) {
		line = line.trim();
		if (!line) return;
		var idx = line.indexOf(':');
		if (idx <= 0) throw new Error(_('Headers must use Name: value, one per line.'));
		var name = line.slice(0, idx).trim(), value = line.slice(idx + 1).trim();
		if (!/^[A-Za-z0-9-]+$/.test(name))
			throw new Error(_('Header names may contain only letters, digits and hyphens.'));
		if (FORBIDDEN_HEADER.test(name))
			throw new Error(_('Header is not allowed: ') + name);
		headers[name] = value;
	});
	return headers;
}

function headersToText(headers) {
	if (!headers || typeof headers !== 'object') return '';
	return Object.keys(headers).map(function(k) { return k + ': ' + headers[k]; }).join('\n');
}

function contractText(t) {
	var adapter = String(t.adapter || 'https').toLowerCase();
	var parts = [ adapter.toUpperCase(), String(t.port || DEFAULT_PORTS[adapter] || 443) ];
	if (t.ipFamily && t.ipFamily !== 'auto') parts.push(t.ipFamily);
	if (adapter === 'tcp') {
		parts.push(_('TCP connect'));
	} else if (adapter === 'tls') {
		parts.push(_('TLS handshake + certificate validation') + (t.sni ? ' (SNI ' + t.sni + ')' : ''));
	} else if (adapter === 'ws' || adapter === 'wss') {
		parts.push((t.method || 'GET') + ' ' + (t.path || '/') + ' → 101 ' + _('Switching Protocols'));
		if (t.subprotocol) parts.push(_('Subprotocol') + ' ' + t.subprotocol);
	} else if (adapter === 'grpc' || adapter === 'grpcs') {
		parts.push('POST ' + (t.path || '/') + ' → HTTP/2 200 application/grpc');
	} else {
		var status = Array.isArray(t.expectedStatus) && t.expectedStatus.length ? t.expectedStatus.join(',') : '200-499';
		parts.push((t.method || 'GET') + ' ' + (t.path || '/') + ' → ' + status);
		if (t.expectContentTypePrefix) parts.push('Content-Type ' + t.expectContentTypePrefix);
		if (t.expectHeader && t.expectHeader.name) parts.push(_('Header') + ' ' + t.expectHeader.name);
	}
	if (t.sni && (adapter === 'http' || adapter === 'https' || adapter === 'grpc' || adapter === 'grpcs')) parts.push('SNI ' + t.sni);
	if (t.dnsAnchor) parts.push(_('DNS Anchor'));
	return parts.join(' · ');
}

function makeEl(tag, attrs, children) {
	var node = document.createElement(tag);
	if (attrs) {
		Object.keys(attrs).forEach(function(key) {
			var value = attrs[key];
			if (value == null || value === false) return;
			if (key === 'class') node.className = value;
			else if (key === 'text') node.textContent = value;
			else if (key === 'value') node.value = value;
			else if (key === 'checked') node.checked = true;
			else if (key.indexOf('on') === 0 && typeof value === 'function') node.addEventListener(key.slice(2), value);
			else node.setAttribute(key, value === true ? '' : String(value));
		});
	}
	if (children != null) {
		(Array.isArray(children) ? children : [ children ]).forEach(function(child) {
			if (child == null) return;
			node.appendChild(typeof child === 'string' ? document.createTextNode(child) : child);
		});
	}
	return node;
}

function field(label, control, hint, wide) {
	var wrap = makeEl('label', { 'class': 'cfi-vt-field' + (wide ? ' wide' : '') }, [
		makeEl('span', { 'class': 'cfi-vt-label', text: label }), control
	]);
	if (hint) wrap.appendChild(makeEl('span', { 'class': 'cfi-vt-hint', text: hint }));
	return wrap;
}

function input(type, value, attrs) {
	var a = attrs || {};
	a.type = type;
	if (value != null) a.value = value;
	if (type !== 'checkbox' && !a['class']) a['class'] = 'cbi-input-text';
	return makeEl('input', a);
}

function select(options, value) {
	var sel = makeEl('select', { 'class': 'cbi-select' });
	options.forEach(function(opt) {
		var label = Array.isArray(opt) ? opt[1] : opt;
		var val = Array.isArray(opt) ? opt[0] : opt;
		var o = makeEl('option', { value: val, text: label });
		if (String(val) === String(value == null ? '' : value)) o.selected = true;
		sel.appendChild(o);
	});
	return sel;
}

function checkbox(checked, labelText) {
	var cb = input('checkbox', null, { checked: !!checked });
	return { input: cb, node: makeEl('label', { 'class': 'cfi-vt-inline' }, [ cb, labelText || '' ]) };
}

function findRow(rendered, name) {
	if (!rendered || !rendered.querySelector) return null;
	return rendered.querySelector('.cbi-value[data-name="' + name + '"]') ||
		rendered.querySelector('#cbi-cf_ip-main-' + name) || null;
}

function targetUrl(t, parsed) {
	var adapter = String(t.adapter || 'https');
	var scheme = adapter;
	if (!FORCED_ADAPTERS[adapter]) scheme = (adapter === 'http' ? 'http' : 'https');
	var host = String(t.host || '');
	if (host.indexOf(':') !== -1 && host.charAt(0) !== '[') host = '[' + host + ']';
	return scheme + '://' + host + ':' + (t.port || DEFAULT_PORTS[adapter] || 443) + (t.path || '/');
}

var stagingChain = Promise.resolve();
function stageTargets(value) {
	if (typeof uci === 'undefined' || !uci || typeof uci.set !== 'function' || typeof uci.save !== 'function')
		return stagingChain;
	stagingChain = stagingChain.then(function() {
		uci.set('cf_ip', 'main', 'validation_targets', value || null);
		return uci.save();
	}).then(function() {
		if (typeof ui !== 'undefined' && ui && ui.changes && typeof ui.changes.renderChangeIndicator === 'function' && typeof uci.changes === 'function')
			return uci.changes().then(function(changes) {
				ui.changes.renderChangeIndicator(changes || {});
			});
	}).catch(function() {});
	return stagingChain;
}

function attach(rendered, status) {
	if (typeof document === 'undefined' || !rendered) return;
	var parsed = parseTargets((typeof uci !== 'undefined' && uci.get ? uci.get('cf_ip', 'main', 'validation_targets') : '') || '');
	var state = { targets: parsed.targets };
	if (parsed.error && ui && typeof ui.addNotification === 'function')
		ui.addNotification(null, makeEl('p', { text: parsed.error }), 'warning');

	var validation = status && status.validation && typeof status.validation === 'object' ? status.validation : null;
	var targetStatus = {};
	if (validation && validation.lastValidation && Array.isArray(validation.lastValidation.targetStatus)) {
		validation.lastValidation.targetStatus.forEach(function(item) {
			if (item && item.id) targetStatus[item.id] = item;
		});
	}

	var domainsRow = findRow(rendered, 'validation_domains');
	var targetsRow = findRow(rendered, 'validation_targets');
	var dnsRow = findRow(rendered, 'dns_resolver');
	var targetsField = targetsRow && targetsRow.querySelector ? targetsRow.querySelector('.cbi-value-field') : null;
	var hiddenInput = targetsRow && targetsRow.querySelector ? targetsRow.querySelector('input, textarea') : null;
	if (hiddenInput && hiddenInput.style) hiddenInput.style.display = 'none';
	if (targetsRow && targetsRow.style) targetsRow.style.display = '';
	if (dnsRow && dnsRow.style) dnsRow.style.display = '';

	var panel = makeEl('div', { 'class': 'cfi-vt-panel', 'data-cfi-validation-panel': '1' });

	var quickIn = input('text', '', { 'class': 'cbi-input-text cfi-vt-input', placeholder: _('example.com/ws or https://example.com:443/path'), 'aria-label': _('Domain or URL') });
	var quickBtn = makeEl('button', { type: 'button', 'class': 'btn cbi-button cfi-vt-add', text: _('Auto-detect and add') });
	var quickStatus = makeEl('div', { 'class': 'cfi-vt-note' });
	var quickResult = makeEl('div', { 'class': 'cfi-vt-quick-result' });
	var busy = false;
	panel.appendChild(makeEl('div', { 'class': 'cfi-vt-quick' }, [ quickIn, quickBtn ]));
	panel.appendChild(quickStatus);
	panel.appendChild(quickResult);

	var listEl = makeEl('div', { 'class': 'cfi-vt-list' });
	panel.appendChild(listEl);

	var candBox = null;
	if (validation && validation.lastValidation && Array.isArray(validation.lastValidation.candidates)) {
		var candRows = validation.lastValidation.candidates.filter(function(c) { return c && c.ip; });
		if (candRows.length) {
			var counts = { ok: 0, low: 0, flaky: 0, bad: 0 };
			var candTableBody = makeEl('tbody');
			var candTable = makeEl('table', { 'class': 'table cfi-vt-cand-table' }, [
				makeEl('thead', {}, makeEl('tr', { 'class': 'tr table-titles' }, [
					makeEl('th', { 'class': 'th', text: _('IP Address') }),
					makeEl('th', { 'class': 'th', text: _('Result') }),
					makeEl('th', { 'class': 'th', text: _('Details') })
				])),
				candTableBody
			]);
			var candBody = makeEl('div', { 'class': 'cfi-vt-candidates-body' });
			candBody.appendChild(makeEl('div', { 'class': 'cfi-table-scroll' }, candTable));
			candRows.forEach(function(c) {
				var label, tone;
				if (c.eligible !== true) {
					label = _('Failed') + (c.errorClass ? ': ' + errorLabel(c.errorClass) : '');
					tone = 'is-bad';
					counts.bad++;
				} else if (c.reviewed !== true) {
					label = _('Low confidence (not re-reviewed)');
					tone = 'is-muted';
					counts.low++;
				} else if (c.review && c.review.flaky === true) {
					label = _('Flaky');
					tone = 'is-warn';
					counts.flaky++;
				} else if (c.lowConfidence === true) {
					label = _('Low confidence');
					tone = 'is-muted';
					counts.low++;
				} else {
					label = _('Qualified');
					tone = 'is-ok';
					counts.ok++;
				}
				var meta = [];
				if (c.colo) meta.push(_('colo') + ' ' + String(c.colo));
				if (c.review && c.review.sampleCount) meta.push(_('samples') + ' ' + String(c.review.sampleCount));
				if (c.protected === true) meta.push(_('protected'));
				candTableBody.appendChild(makeEl('tr', { 'class': 'tr' }, [
					makeEl('td', { 'class': 'td cfi-vt-cand-ip', text: String(c.ip) }),
					makeEl('td', { 'class': 'td' }, [
						makeEl('span', { 'class': 'cfi-vt-cand-badge ' + tone, text: label })
					]),
					makeEl('td', { 'class': 'td cfi-vt-cand-meta', text: meta.join(' · ') })
				]));
			});
			if (validation.lastValidation.anchorColos && validation.lastValidation.anchorColos.length)
				candBody.appendChild(makeEl('div', { 'class': 'cfi-vt-cand-anchor', text: _('Anchor colos this round:') + validation.lastValidation.anchorColos.join(', ') }));
			var summaryItems = [];
			if (counts.ok) summaryItems.push({ tone: 'is-ok', text: String(counts.ok) + ' ' + _('Passed') });
			if (counts.low) summaryItems.push({ tone: 'is-muted', text: String(counts.low) + ' ' + _('Low confidence') });
			if (counts.flaky) summaryItems.push({ tone: 'is-warn', text: String(counts.flaky) + ' ' + _('Flaky') });
			if (counts.bad) summaryItems.push({ tone: 'is-bad', text: String(counts.bad) + ' ' + _('Failed') });
			var summaryCounts = makeEl('span', { 'class': 'cfi-vt-candidates-counts' }, summaryItems.map(function(item) {
				return makeEl('span', { 'class': 'cfi-vt-cand-badge cfi-vt-cand-count ' + item.tone, text: item.text });
			}));
			candBox = makeEl('details', { 'class': 'cfi-vt-candidates' }, [
				makeEl('summary', {}, makeEl('span', { 'class': 'cfi-vt-candidates-summary' }, [
					makeEl('span', { 'class': 'cfi-vt-candidates-title', text: _('Candidate IPs from the last validation') + ' (' + String(candRows.length) + ')' }),
					summaryCounts
				])),
				candBody
			]);
		}
	}

	if (targetsField) {
		var descEl = targetsField.querySelector ? targetsField.querySelector('.cbi-value-description') : null;
		if (descEl && descEl.parentNode === targetsField && targetsField.insertBefore) {
			targetsField.insertBefore(panel, descEl);
			if (candBox) targetsField.insertBefore(candBox, descEl.nextSibling);
		} else {
			targetsField.appendChild(panel);
			if (candBox) targetsField.appendChild(candBox);
		}
	} else {
		var section = (domainsRow && typeof domainsRow.closest === 'function' ? domainsRow.closest('.cbi-section') : null) ||
			(domainsRow && domainsRow.parentNode) || rendered;
		if (section && section.appendChild) {
			section.appendChild(panel);
			if (candBox) section.appendChild(candBox);
		}
	}
	function resolverValue() {
		if (dnsRow && dnsRow.querySelector) {
			var node = dnsRow.querySelector('input, textarea');
			if (node) return String(node.value || '').trim();
		}
		if (typeof uci !== 'undefined' && uci.get) return String(uci.get('cf_ip', 'main', 'dns_resolver') || '').trim();
		return '';
	}

	function statusLine(target) {
		var info = target.id ? targetStatus[target.id] : null;
		if (!validation || !validation.lastValidation)
			return { text: _('No completed validation run for this configuration yet.'), cls: '' };
		if (info && info.lastSuccess) {
			if (Number(info.failedCount || 0) > 0) {
				var passed = Number(info.passedCount || 0);
				var total = passed + Number(info.failedCount || 0);
				return { text: _('Last run: rule passed') + ' — ' + String(passed) + '/' + String(total) + ' ' + _('probes passed'), cls: 'ok' };
			}
			return { text: _('Last run: all probes passed.'), cls: 'ok' };
		}
		if (info && info.lastError)
			return { text: _('Last failure: ') + errorLabel(info.lastError), cls: 'bad' };
		return { text: _('Not yet evaluated in the last completed run.'), cls: '' };
	}

	function setBusy(flag) {
		busy = !!flag;
		quickBtn.disabled = busy;
		quickIn.disabled = busy;
	}

	function sync(stage) {
		var serialized = state.targets.length ? JSON.stringify(state.targets) : '';
		if (hiddenInput) {
			hiddenInput.value = serialized;
			try {
				if (typeof Event === 'function') {
					hiddenInput.dispatchEvent(new Event('input', { bubbles: true }));
					hiddenInput.dispatchEvent(new Event('change', { bubbles: true }));
				}
			} catch (e) {}
		}
		if (stage !== false)
			stageTargets(serialized);
		renderList();
	}

	function buildAdvanced(t, cardError) {
		var refs = {};
		refs.host = input('text', t.host || '', { placeholder: 'www.example.com' });
		refs.port = input('number', t.port || 443, { min: 1, max: 65535 });
		refs.adapter = select(ADAPTERS.map(function(a) { return [ a, a.toUpperCase() ]; }), t.adapter || 'https');
		refs.ipFamily = select([ [ 'auto', _('Auto') ], [ 'ipv4', 'IPv4' ], [ 'ipv6', 'IPv6' ] ], t.ipFamily || 'auto');
		refs.path = input('text', t.path || '/', { placeholder: '/' });
		refs.method = select(METHODS, t.method || 'GET');
		refs.httpVersion = select([ [ 'auto', _('Auto') ], [ '1.1', 'HTTP/1.1' ], [ '2', 'HTTP/2' ] ], t.httpVersion || 'auto');
		refs.expectedStatus = input('text', Array.isArray(t.expectedStatus) ? t.expectedStatus.join(',') : '', { placeholder: '200-499' });
		refs.expectContentTypePrefix = input('text', t.expectContentTypePrefix || '', { placeholder: 'application/grpc' });
		refs.expectHeaderName = input('text', t.expectHeader && t.expectHeader.name || '', { placeholder: 'server' });
		refs.expectHeaderContains = input('text', t.expectHeader && t.expectHeader.contains || '', {});
		refs.dnsAnchor = checkbox(t.dnsAnchor !== false, _('Participate in DNS Anchor resolution'));
		refs.subprotocol = input('text', t.subprotocol || '', { placeholder: 'graphql-ws' });
		refs.sni = input('text', t.sni || '', { placeholder: _('Defaults to host when it is a domain name') });
		refs.alpn = input('text', Array.isArray(t.alpn) ? t.alpn.join(',') : '', { placeholder: 'h2,http/1.1' });
		refs.timeoutSec = input('number', t.timeoutSec || '', { min: 1, max: 30, placeholder: _('Use global timeout') });
		refs.headers = makeEl('textarea', { 'class': 'cbi-input-text cfi-vt-textarea', placeholder: 'Accept: application/json' });
		refs.headers.value = headersToText(t.headers);
		refs.enabled = checkbox(t.enabled !== false, _('Enable this rule'));

		var httpFields = makeEl('div', { 'class': 'cfi-vt-form-grid', style: 'grid-column:1/-1' }, [
			field(_('Path'), refs.path, _('Must start with / and contain no spaces.')),
			field(_('Method'), refs.method),
			field(_('HTTP version'), refs.httpVersion, _('gRPC requires HTTP/2.')),
			field(_('Expected status'), refs.expectedStatus, _('Comma-separated codes or ranges, e.g. 200-299,101.')),
			field(_('Expected Content-Type prefix'), refs.expectContentTypePrefix, _('Optional, e.g. text/html or application/grpc.')),
			field(_('Expected header name'), refs.expectHeaderName, _('Optional response header that must be present.')),
			field(_('Expected header contains'), refs.expectHeaderContains, _('Optional substring expected in the response header.'), true)
		]);
		var headerFields = [ refs.expectHeaderName, refs.expectHeaderContains ].map(function(n) { return n.parentNode; });
		function updateVisibility() {
			var adapter = refs.adapter.value;
			httpFields.style.display = HTTP_ADAPTERS[adapter] ? '' : 'none';
			var showHeader = adapter === 'http' || adapter === 'https';
			headerFields.forEach(function(n) { if (n) n.style.display = showHeader ? '' : 'none'; });
			if (!HTTP_ADAPTERS[adapter]) {
				refs.path.disabled = refs.method.disabled = refs.httpVersion.disabled = refs.expectedStatus.disabled = true;
			} else {
				refs.path.disabled = refs.method.disabled = refs.httpVersion.disabled = refs.expectedStatus.disabled = false;
			}
		}
		function commit() {
			try {
				var adapter = refs.adapter.value;
				var host = String(refs.host.value || '').trim().toLowerCase();
				var port = parseInt(refs.port.value, 10);
				if (!host) throw new Error(_('Host is required.'));
				if (!port || port < 1 || port > 65535) throw new Error(_('Port must be 1-65535.'));
				var next = {
					id: t.id,
					name: String(t.name || '').trim() || (host + ':' + port),
					enabled: !!refs.enabled.input.checked,
					host: host,
					port: port,
					adapter: adapter,
					ipFamily: refs.ipFamily.value,
					path: String(refs.path.value || '/').trim() || '/',
					method: refs.method.value,
					httpVersion: refs.httpVersion.value,
					expectedStatus: String(refs.expectedStatus.value || '').split(',').map(function(v) { return v.trim(); }).filter(function(v) { return v.length > 0; }).map(function(v) { return /^[0-9]{3}$/.test(v) ? Number(v) : v; }),
					expectContentTypePrefix: String(refs.expectContentTypePrefix.value || '').trim() || null,
					expectHeader: (String(refs.expectHeaderName.value || '').trim() && (adapter === 'http' || adapter === 'https'))
						? { name: String(refs.expectHeaderName.value).trim(), contains: String(refs.expectHeaderContains.value || '') }
						: null,
					headers: parseHeaders(refs.headers.value),
					sni: String(refs.sni.value || '').trim() || null,
					alpn: String(refs.alpn.value || '').split(',').map(function(v) { return v.trim(); }).filter(function(v) { return v.length > 0; }),
					timeoutSec: refs.timeoutSec.value ? parseInt(refs.timeoutSec.value, 10) : null,
					dnsAnchor: !!refs.dnsAnchor.input.checked,
					subprotocol: String(refs.subprotocol.value || '').trim() || null,
					auth: t.auth && typeof t.auth === 'object' ? t.auth : { mode: 'none' }
				};
				if (adapter === 'tcp' || adapter === 'tls') {
					next.httpVersion = null;
					next.path = null;
					next.method = null;
					next.expectedStatus = [];
				}
				if (adapter === 'ws' || adapter === 'wss') {
					next.method = 'GET';
					next.httpVersion = '1.1';
					next.expectedStatus = [ 101 ];
				}
				if (adapter === 'grpc' || adapter === 'grpcs') {
					next.method = 'POST';
					next.httpVersion = '2';
					next.expectedStatus = [ 200 ];
					next.expectContentTypePrefix = 'application/grpc';
				}
				if (next.id === undefined) delete next.id;
				var ti = state.targets.indexOf(t);
				if (ti >= 0) state.targets[ti] = next;
				t = next;
				cardError.textContent = '';
				sync();
				return next;
			} catch (err) {
				cardError.textContent = err && err.message ? err.message : String(err);
				return null;
			}
		}
		refs.adapter.addEventListener('change', function() { updateVisibility(); commit(); });

		var adv = makeEl('details', { 'class': 'cfi-vt-adv' });
		adv.appendChild(makeEl('summary', { text: _('Advanced') }));
		adv.appendChild(makeEl('div', { 'class': 'cfi-vt-form-grid' }, [
			field(_('Host'), refs.host),
			field(_('Port'), refs.port),
			field(_('Adapter'), refs.adapter),
			field(_('IP family'), refs.ipFamily),
			field(_('SNI'), refs.sni, _('TLS server name; must be a DNS hostname.')),
			field(_('ALPN'), refs.alpn, _('Comma-separated h2 and/or http/1.1.')),
			field(_('WebSocket subprotocol'), refs.subprotocol),
			field(_('Timeout (seconds)'), refs.timeoutSec, _('1-30, optional.')),
			field(_('DNS Anchor'), refs.dnsAnchor.node, _('Resolve this rule hostname through the upstream resolver and protect its resolved addresses during candidate selection.'), true),
			httpFields,
			field(_('Custom headers'), refs.headers, _('One Name: value per line. Sensitive and protocol-managed headers are refused.'), true),
			field(_('Enabled'), refs.enabled.node, '', true),
			makeEl('div', { 'class': 'cfi-vt-field wide' }, [
				makeEl('span', { 'class': 'cfi-vt-note', text: _('Authentication credentials are not entered here. Self-signed certificate skipping, proxy overrides and raw curl arguments are not exposed.') })
			])
		]));
		[ refs.host, refs.port, refs.ipFamily, refs.path, refs.method, refs.httpVersion, refs.expectedStatus,
			refs.expectContentTypePrefix, refs.expectHeaderName, refs.expectHeaderContains, refs.sni, refs.alpn,
			refs.subprotocol, refs.timeoutSec, refs.headers, refs.dnsAnchor.input, refs.enabled.input ].forEach(function(node) {
			if (!node || !node.addEventListener) return;
			node.addEventListener('change', commit);
		});
		updateVisibility();
		return { node: adv, refs: refs, commit: commit };
	}

	function renderList() {
		listEl.replaceChildren();
		if (!state.targets.length) return;
		state.targets.forEach(function(t) {
			var enabled = t.enabled !== false;
			var toggle = input('checkbox', null, { checked: enabled, 'aria-label': _('Enable this rule') });
			toggle.addEventListener('change', function() { t.enabled = toggle.checked; sync(); });
			var cardError = makeEl('div', { 'class': 'cfi-vt-error' });
			var advParts = buildAdvanced(t, cardError);
			var statusText = enabled ? statusLine(t) : { text: _('Disabled'), cls: '' };
			var canRedetect = [ 'tcp', 'tls' ].indexOf(String(t.adapter || '').toLowerCase()) === -1;
			var cardActions = [];
			if (canRedetect)
				cardActions.push(makeEl('button', { type: 'button', 'class': 'btn cbi-button cfi-vt-action', text: _('Re-detect'), onclick: function() { redetectTarget(t, card); } }));
			cardActions.push(makeEl('button', { type: 'button', 'class': 'btn cbi-button cbi-button-remove cfi-vt-action', text: _('Delete'), onclick: function() {
				if (typeof window !== 'undefined' && typeof window.confirm === 'function' && !window.confirm(_('Delete this validation rule?'))) return;
				var idx = state.targets.indexOf(t);
				if (idx >= 0) state.targets.splice(idx, 1);
				sync();
			} }));
			var card = makeEl('div', { 'class': 'cfi-vt-card' + (enabled ? '' : ' is-disabled'), 'data-target-id': t.id || '' }, [
				makeEl('div', { 'class': 'cfi-vt-card-head' }, [
					toggle,
					makeEl('div', { 'class': 'cfi-vt-card-title', text: t.name || ((t.host || '') + ':' + (t.port || 443)) }),
					makeEl('div', { 'class': 'cfi-vt-card-actions' }, cardActions)
				]),
				makeEl('div', { 'class': 'cfi-vt-contract', text: contractText(t) }),
				makeEl('div', { 'class': 'cfi-vt-status ' + statusText.cls, text: statusText.text }),
				advParts.node,
				cardError,
				makeEl('div', { 'class': 'cfi-vt-fallback', style: 'display:none' })
			]);
			card._adv = advParts;
			listEl.appendChild(card);
		});
	}
	function describeResult(result) {
		var summary = result && result.summary && typeof result.summary === 'object' ? result.summary : {};
		var cfg = result && result.config ? result.config : {};
		var parts = [];
		if (summary.adapter) parts.push(String(summary.adapter).toUpperCase());
		if (summary.validationLevel) parts.push(String(summary.validationLevel));
		if (summary.latencyMs != null) parts.push(Math.round(Number(summary.latencyMs)) + 'ms');
		if (summary.chosenIp) parts.push(String(summary.chosenIp));
		return parts.join(' · ');
	}

	function addManual(prefill) {
		var host = prefill && prefill.host || '';
		var port = prefill && prefill.port || 443;
		var draft = {
			enabled: true, host: host, port: port, adapter: prefill && prefill.adapter || (prefill && prefill.scheme === 'http' ? 'http' : 'https'),
			ipFamily: prefill && prefill.family || 'auto', path: prefill && prefill.path || '/', method: 'GET', httpVersion: 'auto',
			expectedStatus: [ '200-499' ], dnsAnchor: host.indexOf(':') === -1, auth: { mode: 'none' },
			name: host ? (host + ':' + port) : _('New rule')
		};
		state.targets.push(draft);
		sync();
		var cards = listEl.querySelectorAll ? listEl.querySelectorAll('.cfi-vt-card') : [];
		var last = cards && cards.length ? cards[cards.length - 1] : null;
		if (last && last._adv) last._adv.node.open = true;
	}

	function requestForTarget(t) {
		return {
			input: targetUrl(t),
			host: t.host,
			port: Number(t.port || 443),
			path: t.path || '/',
			family: t.ipFamily || 'auto',
			adapter: FORCED_ADAPTERS[String(t.adapter || '').toLowerCase()] ? String(t.adapter).toLowerCase() : '',
			scheme: String(t.adapter || '').toLowerCase() === 'http' ? 'http' : 'https',
			sni: t.sni || undefined,
			resolver: resolverValue() || undefined,
			timeoutSec: t.timeoutSec || 4
		};
	}

	function makeFallback(container, req, result) {
		container.replaceChildren();
		container.style.display = 'flex';
		container.style.flexDirection = 'column';
		container.style.alignItems = 'stretch';
		container.style.gap = '.45rem';
		var msg = makeEl('div', { 'class': 'cfi-vt-fallback-msg' }, [
			makeEl('div', { 'class': 'cfi-vt-error', text: errorLabel(result && (result.errorCode || result.error)) || _('Detection was not conclusive.') })
		]);
		appendTechnicalDetails(msg, result);
		container.appendChild(msg);
		var actions = makeEl('div', { 'class': 'cfi-vt-fallback-actions' });
		container.appendChild(actions);
		var retry = makeEl('button', { type: 'button', 'class': 'btn cbi-button cfi-vt-action', text: _('Retry detection') });
		actions.appendChild(retry);
		var tlsBtn = null;
		if (result && result.tlsAvailable === true) {
			tlsBtn = makeEl('button', { type: 'button', 'class': 'btn cbi-button cfi-vt-action', text: _('TLS handshake only') });
			actions.appendChild(tlsBtn);
		}
		var manual = makeEl('button', { type: 'button', 'class': 'btn cbi-button cfi-vt-action', text: _('Manual configuration') });
		actions.appendChild(manual);
		if (tlsBtn)
			container.appendChild(makeEl('div', { 'class': 'cfi-vt-note', text: _('TLS handshake only verifies the handshake, not the website path.') }));
		manual.addEventListener('click', function() {
			addManual(req || result.suggestion || {});
			container.replaceChildren();
			container.style.display = 'none';
		});
		if (tlsBtn) tlsBtn.addEventListener('click', function() {
			var cfg = {
				host: (result.suggestion && result.suggestion.host) || (req && req.host) || '',
				port: (result.suggestion && result.suggestion.port) || (req && req.port) || 443,
				adapter: 'tls'
			};
			addManual(cfg);
			container.replaceChildren();
			container.style.display = 'none';
		});
		return retry;
	}

	function applyDetected(result, replaceTarget) {
		if (!result || result.success !== true || !result.config) return false;
		var cfg = JSON.parse(JSON.stringify(result.config));
		cfg.enabled = replaceTarget ? replaceTarget.enabled !== false : true;
		if (replaceTarget) {
			cfg.id = replaceTarget.id;
			cfg.dnsAnchor = replaceTarget.dnsAnchor !== false && String(cfg.host || '').indexOf(':') === -1;
			var idx = state.targets.indexOf(replaceTarget);
			if (idx >= 0) state.targets[idx] = cfg;
		} else {
			cfg.dnsAnchor = String(cfg.host || '').indexOf(':') === -1;
			delete cfg.id;
			state.targets.push(cfg);
		}
		sync();
		return true;
	}

	function runDetect(req, statusEl, resultEl, onSuccess, onFallback, fallbackContainer, busyBtn, isUpdate) {
		if (busy) return;
		var busyLabel = busyBtn ? busyBtn.textContent : '';
		setBusy(true);
		if (busyBtn) busyBtn.textContent = _('Detecting…');
		if (statusEl) statusEl.textContent = _('Detecting…');
		quickStatus.textContent = '';
		quickResult.replaceChildren();
		Promise.resolve().then(function() {
			return utils.callTargetAutodetect(req);
		}).then(function(result) {
			quickStatus.textContent = '';
			if (result && result.success === true && result.config) {
				onSuccess(result);
				quickStatus.textContent = (isUpdate ? _('Updated: ') : _('Added: ')) + describeResult(result) + ' — ' + _('Click Save & Apply at the bottom to keep this rule.');
				return;
			}
			var uncertain = result && (result.uncertain === true || [ 'grpc_no_response', 'multi_ip_mismatch', 'unstable', 'path_indistinguishable', 'path_unconfirmed', 'measurement_budget' ].indexOf(result.errorCode) !== -1);
			if (uncertain) {
				if (onFallback) {
					var host = makeFallback(fallbackContainer, req, result);
					if (host) host.addEventListener('click', function() { runDetect(req, statusEl, resultEl, onSuccess, onFallback, fallbackContainer, host); });
				} else {
					var retry = makeFallback(resultEl, req, result);
					retry.addEventListener('click', function() { runDetect(req, statusEl, resultEl, onSuccess, onFallback, resultEl, retry); });
				}
				if (statusEl) statusEl.textContent = '';
			} else {
				var errText = errorLabel(result && result.errorCode) || _('Detection failed.');
				if (statusEl) statusEl.textContent = '';
				var errOut = resultEl || quickResult;
				errOut.replaceChildren(makeEl('div', { 'class': 'cfi-vt-error', text: errText }));
				appendTechnicalDetails(errOut, result);
			}
		}, function(err) {
			var text = err && (err.errorCode || err.code) ? errorLabel(err.errorCode || err.code) : (err && err.message ? err.message : String(err));
			quickStatus.textContent = '';
			(resultEl || quickResult).replaceChildren(makeEl('div', { 'class': 'cfi-vt-error', text: text }));
		}).then(function() {
			setBusy(false);
			if (busyBtn) busyBtn.textContent = busyLabel;
		});
	}

	function redetectTarget(t, card) {
		var fb = card.querySelector ? card.querySelector('.cfi-vt-fallback') : null;
		if (!fb) return;
		var req = requestForTarget(t);
		runDetect(req, null, quickResult, function(result) { applyDetected(result, t); }, true, fb, null, true);
	}

	quickBtn.addEventListener('click', function() {
		var parsedInput = parseQuickInput(quickIn.value);
		quickResult.replaceChildren();
		if (parsedInput.ok !== true) {
			quickResult.appendChild(makeEl('div', { 'class': 'cfi-vt-error', text: parsedInput.error }));
			return;
		}
		var req = {
			input: String(quickIn.value || '').trim(),
			host: parsedInput.host,
			port: parsedInput.port,
			path: parsedInput.path,
			adapter: parsedInput.adapter,
			scheme: parsedInput.scheme,
			resolver: resolverValue() || undefined,
			timeoutSec: 4
		};
		runDetect(req, null, quickResult, function(result) {
			applyDetected(result, null);
			quickIn.value = '';
			quickResult.replaceChildren();
		}, false, null, quickBtn);
	});

	sync(false);
}

return baseclass.extend({
	attach: attach,
	parseTargets: parseTargets,
	validateDomains: validateDomains,
	validateResolver: validateResolver,
	parseHeaders: parseHeaders,
	headersToText: headersToText,
	contractText: contractText,
	parseQuickInput: parseQuickInput,
	errorLabel: errorLabel
});
