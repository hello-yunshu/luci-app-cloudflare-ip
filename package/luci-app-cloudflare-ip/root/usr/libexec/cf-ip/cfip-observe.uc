// Observation / probe-record / native-ranking helpers ported from observe.sh.
// Kept dependency-free: only the shared JSON primitives are imported.
import * as j from "./cfip-json.uc";

// --- small scalar helpers --------------------------------------------------

export function num(v, def) {
	let t = type(v);
	if (t == "int" || t == "double")
		return v;
	if (t == "string") {
		let n = +v;
		if (v != "" && (type(n) == "int" || type(n) == "double") && n == n)
			return n;
	}
	return def;
};

export function truthy(v) {
	return v != null && !(type(v) == "bool" && v == false);
};

function coalesce(v, def) {
	return truthy(v) ? v : def;
};

// Whitespace class shared with the legacy trim helper.
function is_space(c) {
	return (c >= 9 && c <= 13) || c == 32 || c == 133 || c == 160 || c == 5760 ||
		(c >= 8192 && c <= 8202) || c == 8232 || c == 8233 || c == 8239 ||
		c == 8287 || c == 12288;
};

export function trim_ws(s) {
	if (type(s) != "string")
		return "";
	let a = 0, b = length(s);
	while (a < b && is_space(ord(substr(s, a, 1))))
		a++;
	while (b > a && is_space(ord(substr(s, b - 1, 1))))
		b--;
	return substr(s, a, b - a);
};

export function arr_min(a, def) {
	if (length(a) == 0)
		return def;
	let m = a[0];
	for (let i = 1; i < length(a); i++)
		if (a[i] < m)
			m = a[i];
	return m;
};

export function arr_max(a, def) {
	if (length(a) == 0)
		return def;
	let m = a[0];
	for (let i = 1; i < length(a); i++)
		if (a[i] > m)
			m = a[i];
	return m;
};

export function any_of(a, fn) {
	for (let i = 0; i < length(a); i++)
		if (fn(a[i], i))
			return true;
	return false;
};

export function all_of(a, fn) {
	for (let i = 0; i < length(a); i++)
		if (!fn(a[i], i))
			return false;
	return true;
};

// First occurrence wins, mirroring the legacy filter's reduce over a filtered array.
export function dedup_by_ip(arr) {
	let out = [], seen = {};
	for (let i = 0; i < length(arr); i++) {
		let c = arr[i];
		if (type(c) != "object" || !exists(c, "ip"))
			continue;
		if (exists(seen, c.ip))
			continue;
		seen[c.ip] = true;
		push(out, c);
	}
	return out;
};

// --- candidate CSV row accumulation ---------------------------------------

export function candidate_row(ip, family, protocol, colo, prefix_key, rank,
	sent, received, loss, latency, download, meta) {
	let meta_obj = type(meta) == "object" ? meta : {};
	let colo_t = trim_ws(colo);
	return {
		schemaVersion: 1,
		candidateId: "cfst:" + ip,
		ip: ip,
		family: family,
		cfstRank: rank,
		sent: sent,
		received: received,
		lossRate: loss,
		avgLatencyMs: latency,
		downloadMBps: download,
		colo: colo_t == "" ? null : colo_t,
		prefixKey: prefix_key == "" ? null : prefix_key,
		testProtocol: protocol,
		origin: exists(meta_obj, "origin") ? meta_obj.origin : "unknown",
		sources: exists(meta_obj, "sources") ? meta_obj.sources : [],
		sourceCount: exists(meta_obj, "sourceCount") ? meta_obj.sourceCount : 0,
		sourceStale: exists(meta_obj, "stale") ? meta_obj.stale : false
	};
};

export function meta_lookup(pool, ip) {
	if (type(pool) != "array")
		return {};
	for (let i = 0; i < length(pool); i++)
		if (type(pool[i]) == "object" && pool[i].ip == ip)
			return pool[i];
	return {};
};

// --- probe records ---------------------------------------------------------

export function budget_record(ip, domain, family) {
	return {
		schemaVersion: 1,
		ip: ip,
		domain: domain,
		family: family,
		success: false,
		errorClass: "measurement_budget",
		curlExit: 124,
		httpCode: 0,
		connectMs: 0,
		tlsMs: 0,
		ttfbMs: 0,
		totalMs: 0,
		remoteIp: "",
		expectedIp: ip,
		pathEvidence: "unavailable",
		pathInterventionSuspected: false
	};
};

export function probe_record(f) {
	return {
		schemaVersion: 1,
		ip: f.ip,
		domain: f.domain,
		family: f.family,
		success: f.success,
		errorClass: f.err,
		curlExit: f.rc,
		httpCode: f.code,
		connectMs: f.connect,
		tlsMs: f.tls,
		ttfbMs: f.ttfb,
		totalMs: f.total,
		remoteIp: f.remote_ip,
		expectedIp: f.expected_ip,
		pathEvidence: f.path_evidence,
		pathInterventionSuspected: f.path_blocked,
		executorFailure: f.executor_failure
	};
};

function failed_probe(v) {
	return type(v) == "object" &&
		((v.executorFailure == true) || (v.errorClass == "measurement_executor_failed"));
};

// Returns true / false / null (invalid record shape).
export function executor_failed(v) {
	if (type(v) == "array") {
		for (let i = 0; i < length(v); i++) {
			let r = v[i];
			if (type(r) == "object" && type(r.probes) == "array") {
				if (any_of(r.probes, failed_probe))
					return true;
			} else if (failed_probe(r)) {
				return true;
			}
		}
		return false;
	}
	if (type(v) == "object" && type(v.probes) == "array")
		return any_of(v.probes, failed_probe);
	return failed_probe(v) ? true : false;
};

function intervention(v) {
	return type(v) == "object" &&
		(v.pathInterventionSuspected == true || v.errorClass == "measurement_path_intervention");
};

function inspectable(v) {
	if (type(v) != "object")
		return false;
	return exists(v, "success") || exists(v, "pathEvidence") || exists(v, "pathInterventionSuspected") ||
		exists(v, "remoteIp") || exists(v, "expectedIp") || exists(v, "curlExit") ||
		exists(v, "httpCode") || exists(v, "errorClass");
};

// Returns true / false / null (invalid record shape).
export function record_path_blocked(v) {
	if (type(v) != "object")
		return null;
	if (intervention(v))
		return true;
	if (inspectable(v))
		return false;
	return null;
};

function blocked_probe(v) {
	if (type(v) == "object" && intervention(v))
		return true;
	if (type(v) == "object" && inspectable(v))
		return false;
	return null;
};

// Returns true / false / null (invalid record shape).
export function records_path_blocked(v) {
	function record_blocked(r) {
		if (type(r) != "object")
			return null;
		if (intervention(r))
			return true;
		if (exists(r, "probes")) {
			if (type(r.probes) != "array")
				return null;
			for (let i = 0; i < length(r.probes); i++) {
				let b = blocked_probe(r.probes[i]);
				if (b == null)
					return null;
				if (b)
					return true;
			}
			return false;
		}
		if (inspectable(r))
			return false;
		if (exists(r, "ip"))
			return false;
		return null;
	}
	if (type(v) == "array") {
		for (let i = 0; i < length(v); i++) {
			let b = record_blocked(v[i]);
			if (b == null)
				return null;
			if (b)
				return true;
		}
		return false;
	}
	return record_blocked(v);
};

// --- candidate context ------------------------------------------------------

export function candidate_ips(v) {
	let arr;
	if (type(v) == "array")
		arr = v;
	else if (type(v) == "object" && type(v.candidates) == "array")
		arr = v.candidates;
	else
		return null;
	let out = [];
	for (let i = 0; i < length(arr); i++) {
		let c = arr[i];
		if (type(c) == "object" && type(c.ip) == "string" && length(c.ip) > 0)
			push(out, c.ip);
		else
			push(out, "__INVALID_CANDIDATE_CONTEXT__");
	}
	return out;
};

// --- probe batches ----------------------------------------------------------

function avg(a) {
	if (length(a) == 0)
		return null;
	let s = 0;
	for (let i = 0; i < length(a); i++)
		s += a[i];
	return s / (length(a) * 1.0);
};

export function probes_summary(probes) {
	let ok = filter(probes, p => p.success == true);
	let sums = { connectMs: [], tlsMs: [], ttfbMs: [], totalMs: [] };
	for (let i = 0; i < length(ok); i++) {
		push(sums.connectMs, ok[i].connectMs);
		push(sums.tlsMs, ok[i].tlsMs);
		push(sums.ttfbMs, ok[i].ttfbMs);
		push(sums.totalMs, ok[i].totalMs);
	}
	let have = length(ok) > 0;
	return {
		successCount: length(ok),
		probeCount: length(probes),
		connectMs: have ? avg(sums.connectMs) : null,
		tlsMs: have ? avg(sums.tlsMs) : null,
		ttfbMs: have ? avg(sums.ttfbMs) : null,
		totalMs: have ? avg(sums.totalMs) : null
	};
};

export function candidate_record(candidate, probes, eligible, summary) {
	let out = {};
	if (type(candidate) == "object")
		for (let k in keys(candidate))
			out[k] = candidate[k];
	out.eligible = eligible;
	out.probes = probes;
	out.probeSummary = summary;
	return out;
};

export function aggregate_concat(a, b) {
	let out = [];
	push(out, ...a);
	push(out, ...b);
	return dedup_by_ip(out);
};

export function safe_count_batch(arr) {
	let seen = {}, n = 0;
	for (let i = 0; i < length(arr); i++) {
		let c = arr[i];
		if (type(c) != "object" || c.eligible != true)
			continue;
		let loss = coalesce(c.probeSummary != null ? c.probeSummary.lossRate : null,
			coalesce(c.lossRate, 0));
		let ttfb = coalesce(c.probeSummary != null ? c.probeSummary.ttfbMs : null, 0);
		let total = coalesce(c.probeSummary != null ? c.probeSummary.totalMs : null, 0);
		if (!(loss <= 0.25) || !(ttfb <= 3000) || !(total <= 5000))
			continue;
		if (!exists(seen, c.ip)) {
			seen[c.ip] = true;
			n++;
		}
	}
	return n;
};

export function best_rank(arr) {
	let ranks = [];
	for (let i = 0; i < length(arr); i++)
		if (type(arr[i]) == "object" && arr[i].eligible == true)
			push(ranks, num(coalesce(arr[i].cfstRank, 999999), 999999));
	return arr_min(ranks, 999999);
};

export function rank_within(arr, rank) {
	let n = 0;
	for (let i = 0; i < length(arr); i++) {
		let r = num(coalesce(arr[i].cfstRank, 999999), 999999);
		if (r <= rank + 3)
			n++;
	}
	return n;
};

// --- native ranking ---------------------------------------------------------

function upper(s) {
	let out = "";
	for (let i = 0; i < length(s); i++) {
		let c = ord(substr(s, i, 1));
		out += (c >= 97 && c <= 122) ? chr(c - 32) : substr(s, i, 1);
	}
	return out;
};

function split_unique_upper(s) {
	let parts = split(s, ",");
	let out = [], seen = {};
	for (let i = 0; i < length(parts); i++) {
		let p = upper(trim_ws(parts[i]));
		if (p == "" || exists(seen, p))
			continue;
		seen[p] = true;
		push(out, p);
	}
	return out;
};

export function native_rank(arr, cols_json, hard_colo, mode) {
	if (mode == "generic") {
		let hl = split_unique_upper(hard_colo == null ? "" : hard_colo);
		let anchor = type(cols_json) == "array" ? cols_json : [];
		let anchor_up = [];
		let seen_a = {};
		for (let i = 0; i < length(anchor); i++) {
			let p = upper("" + anchor[i]);
			if (exists(seen_a, p))
				continue;
			seen_a[p] = true;
			push(anchor_up, p);
		}
		function ccolos(c) {
			let base = type(c.colos) == "array" ? c.colos : [];
			let colo = type(c.colo) == "string" ? [c.colo] : [];
			let out = [], seen = {};
			for (let i = 0; i < length(base); i++) {
				let p = upper("" + base[i]);
				if (!exists(seen, p)) { seen[p] = true; push(out, p); }
			}
			for (let i = 0; i < length(colo); i++) {
				let p = upper("" + colo[i]);
				if (!exists(seen, p)) { seen[p] = true; push(out, p); }
			}
			return out;
		}
		function hardok(c) {
			if (length(hl) == 0)
				return true;
			let cs = ccolos(c);
			return any_of(cs, x => any_of(hl, h => h == x));
		}
		function matchcol(c) {
			let cs = ccolos(c);
			return any_of(anchor_up, ac => any_of(cs, x => x == ac));
		}
		function wms(c) {
			let ps = c.probeSummary != null ? c.probeSummary : {};
			return coalesce(ps.worstTotalMs, coalesce(ps.totalMs, 1e18));
		}
		function review_class(c) {
			if (c.reviewed == true)
				return c.review != null && c.review.flaky == true ? 1 : 0;
			return 2;
		}
		let e = filter(arr, c => c.eligible == true && hardok(c));
		let wms_list = map(e, c => wms(c));
		let best = arr_min(wms_list, 1e18);
		let win = best >= 1e18 ? 1e18 : best * 1.15 + 30;
		let auto_colo = length(hl) == 0 && length(anchor_up) > 0;
		let decorated = map(e, c => {
			let w = wms(c);
			return {
				__cls: review_class(c),
				__wms: w,
				__inwin: (auto_colo && w <= win) ? 0 : 1,
				__match: auto_colo ? matchcol(c) : false,
				__c: c,
				__ttfb: coalesce(c.probeSummary != null ? c.probeSummary.ttfbMs : null, 1e18),
				__fail: coalesce(c.probeSummary != null ? c.probeSummary.failureRate : null, 0),
				__dl: -(coalesce(c.downloadMBps, 0))
			};
		});
		decorated = sort(decorated, (a, b) => {
			if (a.__cls != b.__cls) return a.__cls - b.__cls;
			if (a.__inwin != b.__inwin) return a.__inwin - b.__inwin;
			let ma = a.__match ? 0 : 1, mb = b.__match ? 0 : 1;
			if (ma != mb) return ma - mb;
			if (a.__wms != b.__wms) return a.__wms - b.__wms;
			if (a.__ttfb != b.__ttfb) return a.__ttfb - b.__ttfb;
			if (a.__fail != b.__fail) return a.__fail - b.__fail;
			if (a.__dl != b.__dl) return a.__dl - b.__dl;
			return a.__c.ip < b.__c.ip ? -1 : (a.__c.ip > b.__c.ip ? 1 : 0);
		});
		return map(decorated, (d, i) => {
			let out = {};
			for (let k in keys(d.__c)) out[k] = d.__c[k];
			out.nativeRank = i + 1;
			return out;
		});
	}
	let e = filter(arr, c => c.eligible == true);
	e = sort(e, (a, b) => {
		let sa = a.probeSummary != null && a.probeSummary.stable == false ? 1 : 0;
		let sb = b.probeSummary != null && b.probeSummary.stable == false ? 1 : 0;
		if (sa != sb) return sa - sb;
		let ta = coalesce(a.probeSummary != null ? a.probeSummary.totalMs : null, 1e18);
		let tb = coalesce(b.probeSummary != null ? b.probeSummary.totalMs : null, 1e18);
		if (ta != tb) return ta - tb;
		let ua = coalesce(a.probeSummary != null ? a.probeSummary.ttfbMs : null, 1e18);
		let ub = coalesce(b.probeSummary != null ? b.probeSummary.ttfbMs : null, 1e18);
		if (ua != ub) return ua - ub;
		let la = coalesce(a.lossRate, 1e18), lb = coalesce(b.lossRate, 1e18);
		if (la != lb) return la - lb;
		let va = coalesce(a.avgLatencyMs, 1e18), vb = coalesce(b.avgLatencyMs, 1e18);
		if (va != vb) return va - vb;
		let da = -(coalesce(a.downloadMBps, 0)), db = -(coalesce(b.downloadMBps, 0));
		if (da != db) return da - db;
		let ra = num(coalesce(a.cfstRank, 999999), 999999), rb = num(coalesce(b.cfstRank, 999999), 999999);
		if (ra != rb) return ra - rb;
		return a.ip < b.ip ? -1 : (a.ip > b.ip ? 1 : 0);
	});
	return map(e, (c, i) => {
		let out = {};
		for (let k in keys(c)) out[k] = c[k];
		out.nativeRank = i + 1;
		return out;
	});
};

// --- post-apply outcome ------------------------------------------------------

export function outcome_record(run_id, ip, action_id, success, observed_at, probes) {
	let primary = filter(probes, p => p.ip == ip);
	let primary_ok = filter(primary, p => p.success == true);
	let primary_validated = length(primary) > 0 && length(primary_ok) == length(primary);
	let applied = [], seen = {};
	for (let i = 0; i < length(probes); i++) {
		if (!exists(seen, probes[i].ip)) {
			seen[probes[i].ip] = true;
			push(applied, probes[i].ip);
		}
	}
	let reward = -1;
	if (primary_validated) {
		let t = map(primary_ok, p => p.totalMs), f = map(primary_ok, p => p.ttfbMs);
		reward = ((1.0 / (1 + avg(t) / 1000.0)) + (1.0 / (1 + avg(f) / 1000.0))) / 2.0;
	}
	return {
		schemaVersion: 2,
		runId: run_id,
		validated: success,
		candidateOutcome: primary_validated ? "success" : "failure",
		hostOutcome: "success",
		censored: false,
		reason: success ? null : "candidate_probe_failed",
		observedAt: observed_at,
		probes: probes,
		ip: ip,
		appliedIps: applied,
		observedIp: ip,
		decisionActionId: action_id,
		primaryValidated: primary_validated,
		reward: reward
	};
};

export function reward_patch(outcome, reward) {
	let out = {};
	for (let k in keys(outcome)) out[k] = outcome[k];
	if (type(reward) == "object") {
		out.reward = reward.reward;
		out.rewardVersion = reward.rewardVersion;
		out.rewardComponents = reward.components;
		out.worstDomain = reward.worstDomain;
		out.rillShadowReward = reward.reward;
		out.nativeCounterfactualReward = reward.reward;
	}
	out.rewardDelta = 0;
	out.disagreement = false;
	return out;
};

export function failure_summary(outcome) {
	if (type(outcome) != "object" || type(outcome.probes) != "array")
		return "";
	let probes = outcome.probes;
	let failed = filter(probes, p => p.success != true);
	if (length(probes) == 0 || length(failed) == 0)
		return "";
	let detail = "";
	let head = slice(failed, 0, 2);
	let parts = map(head, p => p.ip + " -> " + p.domain + " (" +
		(exists(p, "errorClass") ? p.errorClass : "probe_failed") + ")");
	detail = join("; ", parts);
	return length(failed) + "/" + length(probes) + " probes failed" + (detail == "" ? "" : ": " + detail);
};
