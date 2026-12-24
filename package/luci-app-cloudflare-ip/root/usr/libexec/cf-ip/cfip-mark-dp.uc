// Read-only scope selection, direct-path/mark evidence and Mark task projections.
import * as j from "./cfip-json.uc";
import * as core from "./cfip-core.uc";

let fs = require("fs");

export function boolval(v) {
	if (type(v) == "bool") return v;
	if (type(v) == "string") {
		if (v == "true" || v == "1") return true;
		if (v == "false" || v == "0") return false;
		return null;
	}
	if (j.is_num(v)) return v != 0;
	return null;
};
export function config_basis_matches(rec, ip_type, budget, bypass) {
	if (type(rec) != "object")
		return false;
	let c = type(rec.config) == "object" ? rec.config : {};
	if (type(c.ipType) != "string" || c.ipType != ip_type) return false;
	if (!j.is_num(c.budget) || c.budget != budget) return false;
	if (boolval(c.bypassEnabled) != (bypass != 0)) return false;
	return true;
};
export function floor_num(v) {
	let i = int(v);
	return (v < 0 && i != v) ? i - 1 : i;
};
export function jqeq(a, b) {
	if (a == null || b == null)
		return a == null && b == null;
	if (j.is_num(a) && j.is_num(b))
		return a == b;
	if (type(a) != type(b))
		return false;
	if (type(a) == "string" || type(a) == "bool")
		return a == b;
	return j.json_compact(a) == j.json_compact(b);
};
export function status_scope_fragment(obj, ip_type, budget) {
	if (type(obj) != "object")
		return {};
	let ips = [];
	if (j.is_arr(obj.measurementScope) && length(obj.measurementScope) > 0)
		ips = obj.measurementScope;
	else if (j.is_arr(obj.best_ips))
		ips = obj.best_ips;
	else if (j.is_arr(obj.measurementScope))
		ips = obj.measurementScope;
	let hasScope = j.is_arr(obj.measurementScope) && length(obj.measurementScope) > 0;
	let prior = core.coalesce(obj.candidateScope, null);
	let priorObj = type(prior) == "object";
	let priorConfig = priorObj && type(prior.config) == "object" ? prior.config : null;
	let hasProof = false;
	if (obj.measurementScopeComplete == true && priorObj && prior.scopeComplete == true && prior.poolComplete == true
		&& prior.source == "run_pool"
		&& jqeq(prior.totalCount, core.coalesce(obj.measurementScopeTotal, -1))
		&& jqeq(prior.validCount, prior.rawCount)
		&& jqeq(prior.invalidCount, 0)
		&& jqeq(core.coalesce(prior.totalCount, null) + core.coalesce(prior.duplicateCount, 0), prior.validCount)
		&& priorConfig != null && jqeq(priorConfig.ipType, obj.ip_type) && jqeq(priorConfig.budget, obj.candidate_budget))
		hasProof = true;
	let configMatches = jqeq(core.coalesce(obj.ip_type, null), ip_type) && jqeq(core.coalesce(obj.candidate_budget, null), budget);
	let complete = hasProof && configMatches
		&& jqeq(obj.measurementScopeTotal, length(ips))
		&& jqeq(obj.measurementScopeCheckedCount, length(ips))
		&& jqeq(prior.totalCount, length(ips))
		&& jqeq(prior.checkedCount, length(ips))
		&& jqeq(prior.validCount, prior.rawCount)
		&& jqeq(prior.invalidCount, 0)
		&& jqeq(prior.authoritativeIps, ips);
	let checkedRaw = core.coalesce(obj.measurementScopeCheckedAt, core.coalesce(obj.last_run, core.coalesce(obj.ts, core.coalesce(obj.updatedAt, null))));
	let cs;
	if (complete) {
		cs = core.copy_obj(prior);
		cs.checkedCount = length(ips);
		cs.totalCount = length(ips);
		cs.authoritativeIps = ips;
		cs.config = { ipType: ip_type, budget: budget };
		cs.configMatches = true;
		cs.historyOnly = false;
		cs.reasonCode = null;
	} else {
		cs = core.copy_obj(priorObj ? prior : {});
		cs.schemaVersion = 1;
		cs.source = priorObj && core.coalesce(prior.source, null) == "run_pool" ? "run_pool" : (hasScope ? "legacy_status" : "selected_best_ips");
		cs.rawCount = priorObj ? prior.rawCount : length(ips);
		cs.validCount = priorObj ? prior.validCount : null;
		cs.invalidCount = priorObj ? prior.invalidCount : null;
		cs.duplicateCount = priorObj ? prior.duplicateCount : null;
		cs.reportedTotalCount = priorObj ? core.coalesce(core.coalesce(prior.reportedTotalCount, obj.measurement_input_count), null) : core.coalesce(obj.measurement_input_count, null);
		cs.overflow = priorObj ? prior.overflow : null;
		cs.totalCount = null;
		cs.checkedCount = 0;
		cs.poolComplete = false;
		cs.scopeComplete = false;
		cs.historyOnly = true;
		cs.authoritativeIps = [];
		cs.config = { ipType: ip_type, budget: budget };
		cs.configMatches = configMatches;
		if (configMatches != true) cs.reasonCode = "config_changed";
		else if (priorObj && core.coalesce(prior.reasonCode, null) != null) cs.reasonCode = prior.reasonCode;
		else if (length(ips) == 0) cs.reasonCode = "empty_history";
		else cs.reasonCode = "legacy_incomplete_scope";
	}
	return {
		measurementScope: ips,
		measurementScopeTotal: complete ? core.coalesce(obj.measurementScopeTotal, null) : null,
		measurementScopeCheckedCount: complete ? length(ips) : 0,
		measurementScopeComplete: complete,
		measurementScopePoolComplete: complete && obj.measurementScopePoolComplete != false,
		measurementScopeLimitedHistory: !complete,
		measurementScopeConfigMatches: configMatches,
		measurementScopeCheckedAt: checkedRaw,
		candidateScope: cs
	};
};
export function scope_select(status_file, mark_file, ip_type_in, budget_in, bypass_in, status_obj, now) {
	if (status_obj == null && status_file != "") {
		let sr = j.read(status_file, { type: "object" });
		if (sr.ok) status_obj = sr.value;
	}
	let ttl = core.env_int("CFIP_SCOPE_FRESHNESS_TTL", 86400);
	let maxcount = core.env_int("CFIP_SCOPE_MAX_COUNT", 512);
	let skew = core.env_int("CFIP_SCOPE_CLOCK_SKEW", 300);
	let budget = core.to_num(budget_in, 128);
	if (budget < 0) budget = 128;
	let ip_type = (ip_type_in == "ipv4" || ip_type_in == "ipv6") ? ip_type_in : "both";
	let bypass = core.to_num(bypass_in, 1);
	let explicit = false, rec = null;
	let state = "", reason = "", checked = 0, scope_complete = false;
	let config_matches = true, valid = true;
	let kept = [];
	let source = "", complete = false, stale = false, scope_key = "", scope_id = "";
	if (mark_file != "") {
		let mst = fs.stat(mark_file);
		if (mst != null && mst.type == "file" && mst.size > 0) {
			explicit = true;
			let r = j.read(mark_file);
			let parsed = r.ok && type(r.value) == "object" && r.value.schemaVersion == 1;
			if (parsed) {
				let o = r.value;
				rec = {
					state: core.coalesce(o.state, "unknown"),
					reasonCode: core.coalesce(o.reasonCode, ""),
					checkedAt: core.coalesce(o.checkedAt, 0),
					scopeComplete: o.scopeComplete == true,
					addresses: j.is_arr(o.addresses) ? o.addresses : [],
					config: core.coalesce(o.config, {})
				};
			} else {
				rec = { state: "scope_unavailable", reasonCode: "path_check_record_invalid", checkedAt: 0, scopeComplete: false, addresses: [], config: {} };
			}
		}
	}
	if (explicit) {
		state = core.to_str(rec.state);
		if (state == "scope_unavailable") reason = core.to_str(rec.reasonCode);
		let ck = rec.checkedAt;
		if (j.is_num(ck) && ck > 0 && floor_num(ck) == ck) checked = ck;
		else if (type(ck) == "string" && core.all_digits(ck)) checked = int(ck);
		else checked = 0;
		scope_complete = rec.scopeComplete == true;
		let cfg = type(rec.config) == "object" ? rec.config : {};
		let c = type(cfg.ipType) == "string" ? cfg.ipType : "";
		let b = j.is_num(cfg.budget) ? cfg.budget : null;
		let bp = boolval(cfg.bypassEnabled);
		let cm = (c == ip_type) && b != null && b == budget && bp != null && bp == (bypass != 0);
		config_matches = cm;
		for (let a in rec.addresses) {
			let ip = core.to_str(a);
			if (ip == "") continue;
			let ok;
			if (ip_type == "ipv4") ok = core.is_ipv4_literal(ip);
			else if (ip_type == "ipv6") ok = core.is_ipv6_literal(ip);
			else ok = core.is_ipv4_literal(ip) || core.is_ipv6_literal(ip);
			if (!ok) valid = false;
			push(kept, ip);
		}
		let count = length(kept);
		let uniq = core.unique_sorted(kept);
		if (bypass == 0) {
			complete = false;
			reason = "bypass_disabled";
		} else if (state == "scope_unavailable") {
			complete = false;
			if (reason == "") reason = "candidate_source_unavailable";
		} else if (config_matches != true) {
			complete = false;
			reason = "config_changed";
		} else if (scope_complete != true) {
			complete = false;
			if (reason == "") reason = "scope_incomplete";
		} else if (count < 1 || count > maxcount || count > budget) {
			complete = false;
			reason = "scope_shape_invalid";
		} else if (length(uniq) != count || valid != true) {
			complete = false;
			reason = "scope_address_invalid";
		} else {
			complete = true;
			source = "path_check";
		}
		if (checked > 0) {
			if (checked > now + skew) {
				complete = false;
				stale = false;
				if (reason == "") reason = "scope_time_invalid";
			} else if (now - checked > ttl) {
				stale = true;
			}
		} else {
			checked = 0;
			complete = false;
			if (reason == "") reason = "scope_time_unknown";
		}
	} else if (status_obj != null) {
		let hist = status_scope_fragment(status_obj, ip_type, budget);
		if (hist.measurementScopeComplete == true) {
			complete = true;
			source = "run_pool";
			let ck = core.coalesce(hist.measurementScopeCheckedAt, 0);
			checked = (j.is_num(ck) && ck > 0 && floor_num(ck) == ck) ? ck : 0;
			let auth = hist.candidateScope.authoritativeIps;
			if (j.is_arr(auth)) {
				for (let a in auth) {
					let ip = core.to_str(a);
					if (ip != "") push(kept, ip);
				}
			}
			if (length(kept) < 1) complete = false;
			if (checked > 0) {
				if (checked > now + skew) {
					complete = false;
					stale = false;
					if (reason == "") reason = "scope_time_invalid";
				} else if (now - checked > ttl) {
					stale = true;
				}
			} else {
				checked = 0;
				stale = true;
				if (reason == "") reason = "scope_time_unknown";
			}
		} else {
			reason = core.to_str(core.coalesce(hist.candidateScope.reasonCode, "candidate_scope_pending"));
			let ms = j.is_arr(hist.measurementScope) ? hist.measurementScope : [];
			for (let a in ms) {
				let ip = core.to_str(a);
				if (ip != "") push(kept, ip);
			}
		}
	} else {
		reason = "candidate_scope_pending";
	}
	let count = length(kept);
	if (complete == true) {
		let uniq = core.unique_sorted(kept);
		let comma = length(uniq) > 0 ? join(",", uniq) + "," : "";
		scope_key = source + "|" + checked + "|" + ip_type + "|" + budget + "|" + comma;
		scope_id = j.sha256_hex(scope_key);
	} else if (reason == "") {
		reason = "candidate_scope_pending";
	}
	return {
		measurementScope: kept,
		measurementScopeTotal: complete ? count : null,
		measurementScopeCheckedCount: complete ? count : 0,
		measurementScopeComplete: complete,
		measurementScopePoolComplete: complete,
		measurementScopeLimitedHistory: !complete,
		measurementScopeConfigMatches: config_matches,
		measurementScopeSource: source == "" ? null : source,
		measurementScopeCheckedAt: checked > 0 ? checked : null,
		measurementScopeAgeSeconds: checked > 0 ? (now - checked) : null,
		measurementScopeStale: stale,
		measurementScopeId: scope_id == "" ? null : scope_id,
		measurementScopeExplicitDiagnostic: explicit,
		measurementScopeReason: reason,
		candidateScope: {
			schemaVersion: 1,
			source: source == "" ? "none" : source,
			totalCount: complete ? count : null,
			checkedCount: complete ? count : 0,
			poolComplete: complete,
			scopeComplete: complete,
			historyOnly: !complete,
			authoritativeIps: complete ? kept : [],
			config: { ipType: ip_type, budget: budget },
			configMatches: config_matches,
			checkedAt: checked > 0 ? checked : null,
			stale: stale,
			scopeId: scope_id == "" ? null : scope_id,
			reasonCode: reason
		}
	};
};
export function dp_ip_type(v) {
	return (v == "ipv4" || v == "ipv6" || v == "both") ? v : "ipv4";
};
export function dp_mark_analysis_default(app, reason) {
	return { applicability: app, reasonCode: reason, candidates: [], checkedCount: 0, totalCount: 0, scopeComplete: false };
};
export function dp_load_evidence(c, status_dir, now) {
	let bypass = c.CFIP_BYPASS_PROXY;
	if (bypass == "" || bypass == null) bypass = "1";
	let base = {
		mode: "", reason: "", proven: false, uid: "", gid: "", identity_kind: "", identity_detail: "",
		mark: "", mask: "", families: {}, mark_detected: false, fingerprint: "",
		scope_complete: false, scope_known: false, scope_json: [], checked_at_raw: "",
		evidence: "stored", scope_id: "", mark_analysis: dp_mark_analysis_default("unknown", "not_evaluated")
	};
	if (bypass == "0") {
		let r = core.copy_obj(base);
		r.mode = "disabled";
		r.reason = "bypass_disabled";
		r.mark_analysis = dp_mark_analysis_default("not_needed", "bypass_disabled");
		return r;
	}
	let file = status_dir + "/mark-path.json";
	let st = fs.stat(file);
	if (st == null || st.type != "file" || st.size <= 0)
		return base;
	let rr = j.read(file, { type: "object" });
	if (!rr.ok || rr.value.schemaVersion != 1)
		return base;
	let rec = rr.value;
	let o = base;
	o.state = core.coalesce(rec.state, "unknown");
	let pathObj = type(rec.path) == "object" ? rec.path : {};
	let maskObj = type(rec.mark) == "object" ? rec.mark : {};
	let identObj = type(rec.identity) == "object" ? rec.identity : {};
	o.mode = core.coalesce(pathObj.mode, "");
	if (o.mode != null && type(o.mode) != "string") o.mode = core.to_str(o.mode);
	let reason = core.coalesce(rec.reasonCode, "");
	o.reason = type(reason) == "string" ? reason : core.to_str(reason);
	let app = core.coalesce(rec.markApplicability, "unknown");
	o.app = type(app) == "string" ? app : core.to_str(app);
	let value = core.coalesce(maskObj.value, "");
	o.mark = value == null ? "" : (type(value) == "string" ? value : core.to_str(value));
	let mask = core.coalesce(maskObj.mask, "");
	o.mask = mask == null ? "" : (type(mask) == "string" ? mask : core.to_str(mask));
	let fp = core.coalesce(pathObj.fingerprint, "");
	o.fingerprint = type(fp) == "string" ? fp : core.to_str(fp);
	let checked_raw = rec.checkedAt;
	let checked = (j.is_num(checked_raw)) ? floor_num(checked_raw) : 0;
	let scope_complete = rec.scopeComplete == true;
	let address_count = j.is_arr(rec.addresses) ? length(rec.addresses) : -1;
	let config_matches = config_basis_matches(rec, dp_ip_type(c.CFIP_IP_TYPE), core.to_num(c.CFIP_CANDIDATE_BUDGET, 0), bypass);
	let record_ok = (type(rec.state) == "string") && (type(rec.path) == "object")
		&& (type(pathObj.mode) == "string") && j.is_num(rec.checkedAt)
		&& (type(rec.scopeComplete) == "bool") && j.is_arr(rec.addresses)
		&& (type(rec.config) == "object");
	let ttl = core.env_int("CFIP_SCOPE_FRESHNESS_TTL", 86400);
	let skew = core.env_int("CFIP_SCOPE_CLOCK_SKEW", 300);
	let mode_basis_ok = true;
	if (o.mode == "native") {
		/* ok */
	} else if (o.mode == "identity") {
		let id = type(rec.identity) == "object" ? rec.identity : null;
		mode_basis_ok = id != null && ((j.is_num(id.uid)) || (j.is_num(id.gid)));
	} else if (o.mode == "mark") {
		mode_basis_ok = (type(rec.mark) == "object") && j.is_num(maskObj.value)
			&& (type(pathObj.fingerprint) == "string") && length(pathObj.fingerprint) > 0;
	} else {
		mode_basis_ok = false;
	}
	let checked_at_raw = checked;
	let uidv = identObj.uid;
	let gidv = identObj.gid;
	o.uid = (uidv == null || (type(uidv) == "string" && length(uidv) == 0)) ? "" : core.to_str(uidv);
	o.gid = (gidv == null || (type(gidv) == "string" && length(gidv) == 0)) ? "" : core.to_str(gidv);
	let ik = core.coalesce(identObj.kind, "");
	o.identity_kind = type(ik) == "string" ? ik : core.to_str(ik);
	let idt = core.coalesce(identObj.detail, "");
	o.identity_detail = type(idt) == "string" ? idt : core.to_str(idt);
	o.families = type(rec.families) == "object" ? core.copy_obj(rec.families) : {};
	let proxyObj = type(rec.proxy) == "object" ? rec.proxy : {};
	o.mark_detected = proxyObj.detected == true;
	let sid = core.coalesce(rec.scopeId, "");
	o.scope_id = type(sid) == "string" ? sid : core.to_str(sid);
	let state = type(o.state) == "string" ? o.state : core.to_str(o.state);
	o.proven = (state == "not_needed" || state == "ready");
	let mode = o.mode;
	let reason2 = o.reason;
	if (state == "not_needed") {
		if (mode == "") mode = "native";
	} else if (state == "ready") {
		if (mode == "") mode = "mark";
	} else if (state == "needs_component") {
		mode = "mark";
		if (reason2 == "") reason2 = "socket_mark_not_enforceable";
	} else if (state == "unsupported") {
		mode = "unsupported";
	} else if (state == "scope_unavailable") {
		mode = "";
		reason2 = reason2 == "" ? "candidate_source_unavailable" : reason2;
	} else {
		mode = "";
	}
	let evidence = "stored";
	if (config_matches != true) {
		o.proven = false;
		reason2 = "config_changed";
		o.app = "unknown";
		evidence = "stored_config_changed";
	} else if (record_ok != true) {
		o.proven = false;
		reason2 = "record_invalid";
		o.app = "unknown";
		evidence = "stored_record_invalid";
	} else if (checked <= 0) {
		o.proven = false;
		reason2 = "scope_time_unknown";
		evidence = "stored_time_invalid";
	} else if (checked > now + skew) {
		o.proven = false;
		reason2 = "scope_time_invalid";
		evidence = "stored_time_invalid";
	} else if (now - checked > ttl) {
		o.proven = false;
		reason2 = "evidence_stale";
		evidence = "stored_stale";
	} else if (scope_complete != true || address_count < 1) {
		o.proven = false;
		reason2 = "scope_incomplete";
		evidence = "stored_scope_incomplete";
	} else if (o.fingerprint == "" || mode_basis_ok != true) {
		o.proven = false;
		reason2 = "evidence_incomplete";
		evidence = "stored_incomplete";
	}
	if (o.proven == true && mode == "identity" && reason2 == "path_proven_for_checked_scope" && pathObj.reason == "openclash_exempt_identity")
		reason2 = "openclash_exempt_identity";
	if (o.proven == true && mode == "mark" && type(rec.component) == "object" && rec.component.state == "installed") {
		let libdir = core.env("CFIP_LIB_DIR", "/usr/libexec/cf-ip");
		let curl_bin = core.env("CFIP_MARK_CURL_BIN", libdir + "/cfip-mark-curl");
		let cfst_bin = core.env("CFIP_MARK_CFST_BIN", libdir + "/cfst-mark");
		if (fs.stat(curl_bin) == null && fs.stat(cfst_bin) == null) {
			o.proven = false;
			reason2 = "mark_static_applicable_component_absent";
			evidence = "stored_component_gone";
		}
	}
	o.mode = mode;
	o.reason = reason2;
	o.evidence = evidence;
	o.checked_at_raw = checked_at_raw;
	o.scope_complete = scope_complete;
	o.scope_json = j.is_arr(rec.addresses) ? rec.addresses : [];
	o.scope_known = scope_complete;
	let stored = type(proxyObj.analysis) == "object" ? proxyObj.analysis : {};
	function num_or_null(s) {
		if (s == "") return null;
		let n = core.to_num(s, null);
		return n == null ? null : n;
	}
	o.mark_analysis = {
		applicability: o.app,
		reasonCode: reason2 == "" ? null : reason2,
		value: num_or_null(o.mark),
		mask: num_or_null(o.mask),
		detected: o.mark_detected,
		candidates: core.coalesce(stored.candidates, []),
		checkedCount: core.coalesce(stored.checkedCount, 0),
		totalCount: core.coalesce(stored.totalCount, 0),
		scopeComplete: scope_complete
	};
	return o;
};
export function dp_legacy_mode(mode, reason) {
	if (mode == "disabled") return "off";
	if (mode == "unsupported") return "blocked";
	if (mode == "identity") {
		if (length(reason) >= 9 && substr(reason, 0, 9) == "openclash_") return "openclash";
		return "exempt";
	}
	if (mode == "mark") return "mark";
	return "standard";
};
export function dp_direct_json(c, dp, now) {
	let mark_detected = dp.mark_detected;
	let mode = dp.mode;
	let identity = null;
	if (dp.gid != "") {
		identity = {
			uid: core.to_num(dp.uid, null), gid: core.to_num(dp.gid, null),
			kind: dp.identity_kind == "" ? null : dp.identity_kind,
			role: dp.identity_detail == "" ? null : dp.identity_detail
		};
	}
	let socket_mark = null;
	if (dp.mark != "") {
		socket_mark = { value: core.to_num(dp.mark, null), mask: dp.mask == "" ? null : core.to_num(dp.mask, null) };
	}
	let checked_raw = dp.checked_at_raw;
	let evidence_at = checked_raw == "" ? null : core.to_num(core.to_str(checked_raw), null);
	let bypass = c.CFIP_BYPASS_PROXY == "" ? "1" : c.CFIP_BYPASS_PROXY;
	return {
		schemaVersion: 1,
		mode: mode,
		reason: dp.reason == "" ? null : dp.reason,
		proven: dp.proven == true,
		detectedMechanism: mark_detected ? "mark" : (mode == "identity" ? "identity" : null),
		identity: identity,
		socketMark: socket_mark,
		markAnalysis: dp.mark_analysis,
		families: dp.families,
		fingerprint: dp.fingerprint == "" ? null : dp.fingerprint,
		evidence: dp.evidence,
		evidenceAt: evidence_at,
		scopeId: dp.scope_id == "" ? null : dp.scope_id,
		ipType: dp_ip_type(c.CFIP_IP_TYPE),
		bypassEnabled: bypass != "0",
		checkedAt: checked_raw == "" ? int(now) : core.to_num(core.to_str(checked_raw), int(now))
	};
};
export function cfst_executor(c, dp) {
	if (!(dp.mode == "native" || dp.mode == "identity" || dp.mode == "mark"))
		return null;
	let libdir = core.env("CFIP_LIB_DIR", "/usr/libexec/cf-ip");
	let work_dir = core.env("CFIP_SHELL_WORK_DIR", c.CFIP_WORK_DIR);
	let kind, path, binary, installed, version, required;
	if (dp.mode == "mark") {
		kind = "cfst-mark";
		binary = core.env("CFIP_MARK_CFST_BIN", libdir + "/cfst-mark");
		installed = core.env("CFIP_SHELL_MARK_CFST_INSTALLED", "false") == "true";
		version = core.env("CFIP_SHELL_MARK_CFST_VERSION", "");
		required = core.env("CFIP_MARK_CFST_VERSION", "v2.3.5-cfi-mark");
	} else {
		kind = "standard";
		binary = work_dir + "/cfst/cfst";
		installed = core.env("CFIP_SHELL_STD_CFST_INSTALLED", "false") == "true";
		version = core.env("CFIP_SHELL_STD_CFST_VERSION", "");
		required = null;
	}
	let compatible = installed && (required == null || version == required);
	return {
		kind: kind,
		binary: binary,
		installed: installed,
		version: version == "" ? null : version,
		requiredVersion: required,
		compatible: compatible
	};
};
export function dp_last_run_json(c) {
	let runtime_dir = core.env("CFIP_RUNTIME_DIR", "/tmp/cf_ip");
	let file = core.env("CFIP_DP_STATE_FILE", runtime_dir + "/measurement-path.json");
	let st = fs.stat(file);
	if (st == null || st.type != "file" || st.size <= 0) return null;
	let r = j.read(file, { type: "object" });
	if (!r.ok || r.value.schemaVersion != 1) return null;
	let out = core.copy_obj(r.value);
	out.source = "last_run";
	return out;
};
export function reconcile_mark_path(record, capability) {
	if (record == null) return null;
	if (type(record) != "object") return record;
	if (core.coalesce(record.state, "") == "ready") {
		let comp_state = capability == null ? null : capability.component;
		if (comp_state != "installed") {
			let out = core.copy_obj(record);
			out.state = "needs_component";
			out.reasonCode = "mark_static_applicable_component_absent";
			out.proven = false;
			out.componentGone = true;
			return out;
		}
	}
	return record;
};
