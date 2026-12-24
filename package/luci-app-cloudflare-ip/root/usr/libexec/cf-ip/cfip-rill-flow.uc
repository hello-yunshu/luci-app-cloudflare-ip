// CFI Rill runtime flow helpers: request builders, response validation,
// status projection, shadow decision shaping, holdout/cadence, evidence,
// feedback/queue shaping and inspect summary. Pure JSON in / JSON out.

import * as r from "./cfip-rill-core.uc";
import * as tail from "./cfip-rill-flowtail.uc";
let fs = require("fs");


const CLIENTS = { name: "cloudflare-ip", version: "2.0.0" };

function emit(v) { printf("%s\n", r.compact(v)); }
function jstr(v, def) { return r.is_str(v) ? v : (def != null ? def : ""); }
function coal(a, b) { return (a == null || a == false) ? b : a; }
function as_arr(v) { return r.is_arr(v) ? v : []; }
function as_obj(v) { return r.is_obj(v) ? v : {}; }
function jval(s) {
	if (s == null) return null;
	if (r.is_str(s)) {
		if (fs.stat(s) != null) return r.load_file(s);
		try { return json(s); } catch (e) { return s; }
	}
	return s;
}
function coalition_bool(v) { return v == true; }
function numstr(s) { if (s == null) return null; let t = trim("" + s); if (t == "" || t == "null") return null; try { let v = +t; return ("" + v == t) ? v : null; } catch (e) { return null; } }
function lower(s) { let o = ""; for (let i = 0; i < length(s); i++) { let c = ord(substr(s, i, 1)); o += (c >= 65 && c <= 90) ? chr(c + 32) : substr(s, i, 1); } return o; }
function sorted_str(arr) {
	let out = [];
	for (let i = 0; i < length(arr); i++) push(out, "" + arr[i]);
	// insertion sort, legacy JSON tool `unique` sorts by unicode codepoint order
	for (let i = 1; i < length(out); i++) {
		let v = out[i], k = i - 1;
		while (k >= 0 && out[k] > v) { out[k + 1] = out[k]; k--; }
		out[k + 1] = v;
	}
	let ded = [];
	for (let i = 0; i < length(out); i++) if (i == 0 || out[i] != out[i - 1]) push(ded, out[i]);
	return ded;
}
function in_obj(v, key) { return r.is_obj(v) && exists(v, key); }

// ---- request builders / response validation ----
function anum(v, def) {
	if (def == null) def = 0;
	if (r.is_num(v)) return v;
	if (r.is_str(v)) { let t = r.trim(v); if (t == "") return def; let x = null; try { x = +t; } catch (e) { x = null; } if (r.is_num(x)) return x; }
	return def;
};

function request(id, schema, partition, capability, generation, method, extra) {
	let req = {
		requestId: id, apiVersion: 3, clientIdentity: CLIENTS, partitionKey: partition,
		capability: capability, featureSchemaHash: schema, modelGeneration: 2,
		stateGeneration: anum(generation, 0), payloadLimit: 1048576,
		request: extra == null ? { method: method } : extra
	};
	return req;
}

export function run(cmd, a, x) {
	if (cmd == "first-raw") {
		let v = r.read_input(a[1] != null && a[1] != "" ? a[1] : "-");
		let out = r.walk(v, a[0]);
		if (out != null && out != false) printf("%s\n", r.raw_text(out));
		return 0;
	}
	if (cmd == "health-request") {
		emit({ requestId: a[0], apiVersion: 3, clientIdentity: CLIENTS, partitionKey: a[2], featureSchemaHash: a[1], modelGeneration: 2, stateGeneration: 0, payloadLimit: 1048576, request: { method: "health" } });
		return 0;
	}
	if (cmd == "status-request") {
		emit({ requestId: a[0], apiVersion: 3, clientIdentity: CLIENTS, partitionKey: a[2], featureSchemaHash: a[1], modelGeneration: 2, stateGeneration: 0, payloadLimit: 1048576, request: { method: "handshake" } });
		return 0;
	}
	if (cmd == "health-ok-simple") {
		let v = r.load_input(a[0]);
		exit(r.is_obj(v) && v.response.kind == "health" && r.is_str(v.response.status) ? 0 : 1);
	}
	if (cmd == "status-static-build") {
		// argv: state mode partition package
		if (a[0] == "disabled") emit({ available: false, state: "disabled", mode: "off", protocolChannel: null, packageChannel: a[3], partitionKey: a[2], featureSchemaVersion: 2, modelGeneration: 2 });
		else if (a[0] == "not-installed") emit({ available: false, state: "not-installed", mode: a[1], protocolChannel: null, packageChannel: a[3], partitionKey: a[2], featureSchemaVersion: 2, modelGeneration: 2, runtimePath: "/usr/bin/rill-runtime", runtimeInstallHint: "Install the stable rill-runtime package matching the OpenWrt release and CPU architecture." });
		else emit({ available: false, state: "schema-unavailable", mode: a[1], protocolChannel: null, packageChannel: a[3], partitionKey: a[2] });
		return 0;
	}
	if (cmd == "decision-request") {
		let actions = as_arr(jval(a[4]));
		let acts = [];
		for (let i = 0; i < length(actions); i++) {
			let ac = as_obj(actions[i]);
			push(acts, { id: jstr(ac.id), features: as_arr(ac.features) });
		}
		emit(request(a[0], a[1], a[2], "org.rill.preview.decide", a[3], "decide", { method: "decide", context: { actions: acts } }));
		return 0;
	}
	if (cmd == "inspect-request") { emit(request("inspect-" + a[0], a[1], a[2], "org.rill.preview.inspect", a[3], "inspect", null)); return 0; }

	if (cmd == "health-response-ok") {
		let s = r.load_input(a[0]);
		exit(r.is_obj(s) && s.requestId == a[1] && s.apiVersion == 3 && s.response.kind == "health" && s.requestKind == "health" && s.ok == true && r.looks_like_lineage_id(s.stateLineage) ? 0 : 1);
	}
	if (cmd == "status-response-ok") {
		let s = r.load_input(a[0]);
		let ok = r.is_obj(s) && s.requestId == a[1] && s.apiVersion == 3 && s.response.kind == "status" && s.requestKind == "status" && s.ok == true &&
			r.is_arr(s.response.capabilities) && index(s.response.capabilities, "org.rill.preview.feedback") >= 0 &&
			s.modelGeneration == 2 && s.featureSchemaHash == a[2] && r.finite_num(s.stateGeneration) && r.is_obj(s.response.handler) && s.response.handler.apiVersion == a[3] && r.is_obj(s.response.health) &&
			r.is_str(s.runtimeIdentity.version) && r.is_obj(s.response.channel);
		exit(ok ? 0 : 1);
	}
	if (cmd == "inspect-response") {
		let v = r.load_input(a[0]);
		emit(r.is_obj(v) && v.response.kind == "inspection" && r.is_obj(v.response.summary) ? v.response.summary : {});
		return 0;
	}
	if (cmd == "health-summary") {
		let v = r.load_input(a[0]);
		let h = as_obj(v.response);
		if (r.is_obj(v) && v.response.kind == "health" && r.is_str(h.status)) emit({ status: h.status, healthy: coalition_bool(h.healthy), reasonCodes: as_arr(h.reasonCodes) });
		else emit({ status: "unknown", healthy: false, reasonCodes: [] });
		return 0;
	}
	if (cmd == "health-status-from-response") {
		let v = r.load_input(a[0]);
		let h = as_obj(v.response);
		printf("%s\n", coal(h.status, "unknown"));
		return 0;
	}

	// ---- decision / actions ----
	if (cmd == "has-field-value") {
		let v = r.load_input(a[1]);
		if (!r.is_obj(v)) exit(1);
		if (exists(v, a[0])) { printf("%s", r.raw_text(v[a[0]])); return 0; }
		return 0;
	}
	if (cmd == "budget-unavailable") {
		emit({ performed: false, reason: "budget_unavailable", feedbackEligible: false, holdoutFailure: false, comparison: "unavailable" });
		return 0;
	}
	if (cmd == "field-string") {
		// get a field (dot path, optional object keys) rendering legacy JSON tool -r; empty when absent/null
		let v = r.load_input(a[2]);
		let cur = v;
		let parts = split(a[1], ".");
		for (let i = 0; i < length(parts); i++) { if (r.is_obj(cur)) cur = cur[parts[i]]; else { cur = null; break; } }
		printf("%s", r.raw_text(cur));
		return 0;
	}
	if (cmd == "first-json") {
		let v = r.load_input(a[0]);
		let cur = v;
		let parts = split(a[1], ".");
		for (let i = 0; i < length(parts); i++) {
			if (r.is_arr(cur)) {
				let idx = +parts[i];
				cur = (idx >= 0 && idx < length(cur)) ? cur[idx] : null;
			} else if (r.is_obj(cur)) cur = cur[parts[i]];
			else { cur = null; break; }
		}
		emit(cur);
		return 0;
	}
	if (cmd == "actions-json") {
		// argv: candidates-file history-file prefix-history-file now
		let cands = as_arr(r.load_input(a[0]));
		let history = as_obj(r.load_input(a[1]));
		let prefix = as_obj(r.load_input(a[2]));
		let now = anum(a[3], 0);
		let out = [];
		for (let i = 0; i < length(cands); i++) {
			let c = as_obj(cands[i]);
			let ip = ("" + c.ip);
			let h = as_obj(history[ip]);
			let ph = as_obj(prefix[coal(c.prefixKey, "")]);
			let lat = [];
			let ls = as_arr(h.latencySamples);
			for (let k = 0; k < length(ls); k++) if (r.is_num(ls[k])) push(lat, ls[k]);
			sort(lat, (x, y) => x < y ? -1 : (x > y ? 1 : 0));
			let len = length(lat);
			let median = len > 0 ? lat[int((len - 1) / 2)] : 10000;
			let p95i = min(int(len * 0.95), len - 1);
			let p95 = len > 0 ? lat[p95i] : 10000;
			let ps = as_obj(c.probeSummary);
			let success = r.num(h.successCount, 0);
			let failure = r.num(h.failureCount, 0);
			let total = success + failure;
			let srcs = as_arr(c.sources);
			let has_src = (needle) => {
				for (let q = 0; q < length(srcs); q++) if (index(lower(r.raw_text(srcs[q])), needle) >= 0) return 1;
				return 0;
			};
			let clamp = (v, def, lo, hi) => { let n = r.num(v, def); return n < lo ? lo : (n > hi ? hi : n); };
			let ms = (v) => clamp(v, 10000, 0, 10000) / 10000.0;
			let seen = coal(h.lastSeen, now);
			let stale = clamp((now - seen) / 86400.0, 1, 0, 1);
			let features = [
				ms(c.avgLatencyMs), clamp(c.downloadMBps, 0, 0, 10000) / 100.0,
				clamp(c.lossRate, 1, 0, 1), ms(ps.connectMs), ms(ps.tlsMs),
				ms(ps.ttfbMs), ms(ps.totalMs), clamp(c.cfstRank, 128, 1, 128) / 128.0,
				c.family == "ipv6" ? 1 : 0, clamp(c.sourceCount, 0, 0, 16) / 16.0,
				c.sourceStale == true ? 1 : 0, has_src("official"), has_src("community"), has_src("manual"),
				total > 0 ? clamp(success * 1.0 / total, 0.5, 0, 1) : 0.5,
				total > 0 ? clamp(failure * 1.0 / total, 0.5, 0, 1) : 0.5,
				clamp(median, 10000, 0, 10000) / 10000.0, clamp(p95, 10000, 0, 10000) / 10000.0,
				clamp(h.consecutiveFailures, 0, 0, 10) / 10.0, stale,
				h.lastSelected == true ? 1 : 0
			];
			let psamp = r.num(ph.samples, 0);
			if (psamp > 0) {
				let pfresh = 1 - (now - r.num(ph.lastSeen, 0)) / 604800.0;
				if (pfresh < 0) pfresh = 0;
				let psucc = r.num(ph.successRate, 0.5);
				let pcf = r.num(ph.consecutiveFailures, 0);
				if (pcf > 3) pcf = 3;
				push(features, clamp(0.5 + (psucc - 0.5) * pfresh - pcf * 0.05 * pfresh, 0.5, 0, 1));
			} else push(features, 0.5);
			push(out, { id: ip, features: features });
		}
		emit(out);
		return 0;
	}
	if (cmd == "set-subset") {
		// predicate: is first array's ip set subset of second array's ip set (scope contains ids)
		let ids = as_arr(r.load_input(a[0]));
		let scope = as_arr(r.load_input(a[1]));
		let have = {};
		for (let i = 0; i < length(scope); i++) if (r.is_obj(scope[i]) && scope[i].ip != null) have["" + scope[i].ip] = true;
		for (let i = 0; i < length(ids); i++) {
			let id = r.is_obj(ids[i]) ? "" + ids[i].ip : "" + ids[i];
			if (!have[id]) exit(1);
		}
		exit(0);
	}
	if (cmd == "selected-in-scope") {
		let scope = as_arr(r.load_input(a[0]));
		for (let i = 0; i < length(scope); i++) if (r.is_obj(scope[i]) && "" + scope[i].ip == "" + a[1]) { emit(scope[i]); return 0; }
		exit(1);
	}
	if (cmd == "decision-ok") {
		let s = r.load_input(a[0]);
		let ok = r.is_obj(s) && s.requestId == a[1] && s.apiVersion == 3 && s.response.kind == "decision" && s.requestKind == "decision" && s.ok == true &&
			r.is_arr(s.response.selectedActions) && r.is_arr(s.response.scores) && r.is_num(s.stateGeneration);
		exit(ok ? 0 : 1);
	}
	if (cmd == "scores-sorted") {
		let sc = as_arr(r.load_input(a[0]));
		// legacy JSON tool sort_by([-.score, .id]) stable: descending score, ascending id
		let out = [];
		for (let i = 0; i < length(sc); i++) push(out, sc[i]);
		sort(out, (x, y) => {
			let sx = r.num(x.score, 0), sy = r.num(y.score, 0);
			if (sx != sy) return sx > sy ? -1 : 1;
			let ix = jstr(x.id), iy = jstr(y.id);
			return ix < iy ? -1 : (ix > iy ? 1 : 0);
		});
		emit(out);
		return 0;
	}
	if (cmd == "decision-build") {
		// argv: response-file candidates-file scope-file selected partition generation
		let s = as_obj(r.load_input(a[0]));
		let cands = as_arr(r.load_input(a[1]));
		let scope = as_arr(r.load_input(a[2]));
		let selected = a[3], partition = a[4], generation = anum(a[5], 0);
		let scores = as_arr(s.response.scores);
		let out = [];
		for (let i = 0; i < length(cands); i++) {
			let c = as_obj(cands[i]);
			let ip = "" + c.ip, idx = -1;
			for (let k = 0; k < length(scores); k++) if (r.is_obj(scores[k]) && "" + scores[k].id == ip) { idx = k; break; }
			let nb = {};
			if (r.is_obj(c)) { for (let k in c) nb[k] = c[k]; }
			nb.rillScore = idx >= 0 ? scores[idx].score : null;
			nb.rillRank = idx >= 0 ? idx + 1 : null;
			nb.scoreMargin = (idx >= 0 && idx + 1 < length(scores) && r.is_num(scores[idx].score) && r.is_num(scores[idx + 1].score)) ? scores[idx].score - scores[idx + 1].score : null;
			push(out, nb);
		}
		sort(out, (x, y) => {
			let rx = x.rillRank == null ? 99999 : x.rillRank, ry = y.rillRank == null ? 99999 : y.rillRank;
			return rx < ry ? -1 : (rx > ry ? 1 : 0);
		});
		emit({
			schemaVersion: 2, decisionId: a[7] != null ? a[7] : coal(s.response.decisionId, null),
			partitionKey: partition, generation: generation,
			decisionGeneration: coal(s.decisionGeneration, null),
			runtimeSelectedActionId: r.is_arr(s.response.selectedActions) && length(s.response.selectedActions) > 0 ? coal(s.response.selectedActions[0], null) : null,
			selectedActionId: selected,
			runtimeTopScoredActionId: length(scores) > 0 ? coal(scores[0].id, null) : null,
			candidates: out, scopeIps: (() => { let ips = []; for (let i = 0; i < length(scope); i++) if (r.is_obj(scope[i]) && scope[i].ip != null) push(ips, "" + scope[i].ip); return ips; })()
		});
		return 0;
	}

	if (cmd == "decision-candidate") {
		let d = as_obj(r.load_input(a[0]));
		let arr = as_arr(d.candidates), ip = "" + a[1];
		for (let i = 0; i < length(arr); i++) if (r.is_obj(arr[i]) && "" + arr[i].ip == ip) { emit(arr[i]); return 0; }
		return 2;
	}
	if (cmd == "array-candidate") {
		let arr = as_arr(r.load_input(a[0]));
		let ip = "" + a[1];
		for (let i = 0; i < length(arr); i++) if (r.is_obj(arr[i]) && "" + arr[i].ip == ip) { emit(arr[i]); return 0; }
		return 2;
	}
	if (cmd == "scores-ids-sorted") {
		let s = as_obj(r.load_input(a[0]));
		let sc = r.is_obj(s.response) && r.is_obj(s.response.output) && r.is_arr(s.response.output.scores) ? s.response.output.scores : [];
		let ids = [];
		for (let i = 0; i < length(sc); i++) push(ids, "" + sc[i].id);
		let out = [];
		for (let i = 0; i < length(ids); i++) push(out, ids[i]);
		sort(out, (x, y) => x < y ? -1 : (x > y ? 1 : 0));
		emit(out);
		return 0;
	}
	if (cmd == "ips-json-sorted") {
		let arr = r.load_input(a[0]);
		let ips = [];
		if (r.is_arr(arr)) for (let i = 0; i < length(arr); i++) if (r.is_obj(arr[i]) && arr[i].ip != null) push(ips, "" + arr[i].ip);
		sort(ips, (x, y) => x < y ? -1 : (x > y ? 1 : 0));
		emit(ips);
		return 0;
	}
	if (cmd == "rank-shadow-response-ok") {
		let s = r.load_input(a[0]);
		let ok = r.is_obj(s) && s.requestId == a[1] && s.response.kind == "result" && s.response.output.accepted == true &&
			r.is_str(s.response.output.selectedActionId) && length(s.response.output.selectedActionId) > 0 &&
			r.is_arr(s.response.output.scores) && length(s.response.output.scores) > 0;
		if (ok) for (let i = 0; i < length(s.response.output.scores); i++) {
			let sc = s.response.output.scores[i];
			if (!r.is_obj(sc) || !r.is_str(sc.id) || !r.is_num(sc.score)) { ok = false; break; }
		}
		exit(ok ? 0 : 1);
	}
	if (cmd == "rank-shadow-build") {
		// argv: response-file candidates-file scope-file selected partition generation scopeKind
		let s = as_obj(r.load_input(a[0]));
		let cands = as_arr(r.load_input(a[1]));
		let scope = as_arr(r.load_input(a[2]));
		let selected = a[3], partition = a[4];
		let scores = r.is_obj(s.response) && r.is_obj(s.response.output) && r.is_arr(s.response.output.scores) ? s.response.output.scores : [];
		let sc = [];
		for (let i = 0; i < length(scores); i++) push(sc, scores[i]);
		sort(sc, (x, y) => {
			let sx = r.num(x.score, 0), sy = r.num(y.score, 0);
			if (sx != sy) return sx > sy ? -1 : 1;
			let ix = "" + x.id, iy = "" + y.id;
			return ix < iy ? -1 : (ix > iy ? 1 : 0);
		});
		let out = [];
		for (let i = 0; i < length(cands); i++) {
			let c = as_obj(cands[i]);
			let ip = "" + c.ip, idx = -1;
			for (let k = 0; k < length(sc); k++) if ("" + sc[k].id == ip) { idx = k; break; }
			let nb = {};
			for (let k in c) nb[k] = c[k];
			nb.rillScore = idx >= 0 ? sc[idx].score : null;
			nb.rillRank = idx >= 0 ? idx + 1 : null;
			nb.scoreMargin = (idx >= 0 && idx + 1 < length(sc)) ? sc[idx].score - sc[idx + 1].score : null;
			push(out, nb);
		}
		sort(out, (x, y) => {
			let rx = x.rillRank == null ? 99999 : x.rillRank, ry = y.rillRank == null ? 99999 : y.rillRank;
			return rx < ry ? -1 : (rx > ry ? 1 : 0);
		});
		let scopeIps = [];
		for (let i = 0; i < length(scope); i++) if (r.is_obj(scope[i])) push(scopeIps, scope[i].ip);
		emit({
			success: true, decisionKind: "candidate", partitionKey: partition, decisionId: s.requestId,
			selectedActionId: selected, runtimeSelectedActionId: selected,
			runtimeTopScoredActionId: length(sc) > 0 ? coal(sc[0].id, null) : null,
			runtimeDecisionGeneration: coal(s.decisionGeneration, null),
			actionScope: a[6], scopeIps: scopeIps, generation: numstr(a[5]),
			candidates: out, runtimeApiVersion: s.apiVersion, shadowCandidateInvariant: true
		});
		return 0;
	}
	// ---- probes / outcomes ----
	if (cmd == "probe-valid") {
		let p = r.load_input(a[0]);
		let ok = r.is_obj(p) && r.is_str(p.ip) && r.is_str(p.domain) && r.is_bool(p.success) && r.is_num(p.connectMs) && r.is_num(p.tlsMs) && r.is_num(p.ttfbMs) && r.is_num(p.totalMs);
		exit(ok ? 0 : 1);
	}
	if (cmd == "probe-append") {
		// argv: probes-json probe-json loss throughput
		let arr = as_arr(jval(a[0]));
		let p = as_obj(jval(a[1]));
		let nb = {};
		for (let k in p) nb[k] = p[k];
		nb.lossRate = a[2] == null || a[2] == "null" ? null : anum(a[2], null);
		nb.candidateLossRate = nb.lossRate;
		nb.downloadMBps = anum(a[3], 0);
		push(arr, nb);
		emit(arr);
		return 0;
	}
	if (cmd == "probes-length") {
		let p = r.load_input(a[0]);
		printf("%d\n", r.is_arr(p) ? length(p) : 0);
		return 0;
	}
	if (cmd == "outcome-build") {
		// argv: runId ip decisionId ok probes-json measurement-json flags
		let flags = a[6] != null ? a[6] : "";
		let ok = a[3] == "true";
		let o = {
			schemaVersion: 2, runId: a[0], decisionId: a[2], validated: ok,
			candidateOutcome: ok ? "success" : "failure", hostOutcome: "success",
			censored: false, observedIp: a[1], decisionActionId: a[1],
			probes: as_arr(jval(a[4])), measurementContext: jval(a[5])
		};
		if (index(flags, "delayed") >= 0) o.delayedObservation = true;
		if (index(flags, "holdout") >= 0) o.holdout = true;
		emit(o);
		return 0;
	}
	if (cmd == "outcome-enrich-shadow") {
		// stdin outcome temp; argv: reward-json native-original-json disagreement epsilon
		let o = as_obj(r.load_input(a[0]));
		let rw = as_obj(jval(a[1]));
		let native = jval(a[2]);
		let disagree = a[3] == "true";
		let nb = {};
		for (let k in o) nb[k] = o[k];
		nb.reward = rw.reward;
		nb.rewardVersion = rw.rewardVersion;
		nb.rewardComponents = rw.components;
		nb.worstDomain = rw.worstDomain;
		nb.nativeCounterfactualReward = native;
		nb.rillShadowReward = rw.reward;
		nb.rewardDelta = r.is_num(native) ? rw.reward - native : null;
		nb.disagreement = disagree;
		nb.comparison = !r.is_num(native) ? "unavailable" : (rw.reward - native > anum(a[4], 0) ? "win" : (rw.reward - native < -anum(a[4], 0) ? "loss" : "tie"));
		emit(nb);
		return 0;
	}
	if (cmd == "outcome-enrich-delayed") {
		// argv: tmp outcome file reward-json original-file ; stdin not used
		let o = as_obj(r.load_input(a[0]));
		let rw = as_obj(jval(a[1]));
		let orig = as_obj(r.load_input(a[2]));
		let native = coal(orig.nativeCounterfactualReward, null);
		let nb = {};
		for (let k in o) nb[k] = o[k];
		nb.reward = rw.reward; nb.rewardVersion = rw.rewardVersion;
		nb.rewardComponents = rw.components; nb.worstDomain = rw.worstDomain;
		nb.nativeCounterfactualReward = native; nb.rillShadowReward = rw.reward;
		nb.rewardDelta = r.is_num(native) ? rw.reward - native : null;
		nb.disagreement = orig.disagreement == true;
		emit(nb);
		return 0;
	}
	if (cmd == "holdout-result") {
		// argv: native ok actualReward raw nativeHoldoutReward raw epsilon
		let native = a[0] != null ? a[0] : "";
		let ok = a[1] == "true";
		let actual = numstr(a[2]), holdout = numstr(a[3]);
		let eps = anum(a[4], 0);
		let delta = (r.is_num(actual) && r.is_num(holdout)) ? actual - holdout : null;
		let cmp = !r.is_num(delta) ? "unavailable" : (delta > eps ? "win" : (delta < -eps ? "loss" : "tie"));
		emit({ performed: true, evaluationSource: "holdout", nativeTop1: native, actualCandidateReward: actual, nativeHoldoutReward: holdout, rewardDelta: delta, comparison: cmp, failure: !ok, holdoutFailure: !ok, feedbackEligible: false });
		return 0;
	}
	if (cmd == "censor-check") {
		let o = r.load_input(a[0]);
		if (!r.is_obj(o)) exit(1);
		exit((o.censored == true || o.observationUnavailable == true) ? 0 : 1);
	}
	if (cmd == "holdout-censor-check") {
		let o = r.load_input(a[0]);
		if (!r.is_obj(o)) exit(1);
		exit((o.censored == true || o.observationUnavailable == true) ? 0 : 1);
	}
	if (cmd == "reward-field") {
		// argv: outcome-file fallback (candidateOutcome failure -> -1 else 0 already computed by caller)
		let o = r.load_input(a[0]);
		let rw = r.is_obj(o) ? o.reward : null;
		if (r.is_num(rw)) printf("%s", r.raw_text(rw));
		else {
			let co = o.candidateOutcome;
			printf("%s", co == "failure" ? "-1" : "0");
		}
		return 0;
	}
	if (cmd == "candidate-outcome-field") {
		let o = r.load_input(a[0]);
		let v = r.is_obj(o) ? o.candidateOutcome : null;
		if (v == null && r.is_obj(o)) v = o.validated == true ? "success" : "unknown";
		printf("%s", r.raw_text(v));
		return 0;
	}
	if (cmd == "outcome-result") {
		// argv: outcome-file epsilon
		let o = as_obj(r.load_input(a[0]));
		let eps = anum(a[1], 0);
		if (r.is_str(o.comparison)) printf("%s", o.comparison);
		else if (!r.is_num(o.rewardDelta)) printf("unavailable");
		else if (o.rewardDelta > eps) printf("win");
		else if (o.rewardDelta < -eps) printf("loss");
		else printf("tie");
		return 0;
	}
	if (cmd == "num-delta") {
		let x = numstr(a[0]), y = numstr(a[1]);
		emit((r.is_num(x) && r.is_num(y)) ? x - y : null);
		return 0;
	}
	if (cmd == "delta-result") {
		// argv: delta raw epsilon
		let d = numstr(a[0]), eps = anum(a[1], 0);
		if (!r.is_num(d)) printf("unavailable");
		else if (d > eps) printf("win");
		else if (d < -eps) printf("loss");
		else printf("tie");
		return 0;
	}
	if (cmd == "outcome-reward-or-null") {
		let o = r.load_input(a[0]);
		let v = r.is_obj(o) ? o.rillShadowReward : null;
		if (v == null && r.is_obj(o)) v = exists(o, "reward") ? o.reward : null;
		emit(v);
		return 0;
	}

	// ---- cadence / holdout ----
	if (cmd == "holdout-cadence-init") {
		// argv: file fp lineage
		let o = null;
		if (fs.stat(a[0]) != null) { try { let v = r.load_file(a[0]); if (r.is_obj(v)) o = v; } catch (e) { o = null; } }
		if (o != null && o.contextFingerprint == a[1] && o.stateLineage == a[2]) emit(o);
		else emit({ schemaVersion: 1, contextFingerprint: a[1], stateLineage: a[2], assistedDisagreementCount: 0, lastDecisionId: null });
		return 0;
	}
	if (cmd == "holdout-cadence-next") {
		// stdin cadence; argv fp lineage decisionId now
		let c = as_obj(r.load_input("-"));
		let n = {};
		for (let k in c) n[k] = c[k];
		let last = coal(c.lastDecisionId, "");
		if (last != a[2]) {
			let cnt = r.num(c.assistedDisagreementCount, 0);
			if (cnt != int(cnt) || cnt < 0) cnt = 0;
			n.schemaVersion = 1; n.contextFingerprint = a[0]; n.stateLineage = a[1];
			n.assistedDisagreementCount = cnt + 1; n.lastDecisionId = a[2]; n.updatedAt = anum(a[3], 0);
		}
		emit(n);
		return 0;
	}
	// ---- evaluation / evidence ----
	if (cmd == "evaluation-window-append") {
		// argv: window-json source fp lineage decisionId native rill delta result holdout at
		let w = as_arr(jval(a[0]));
		push(w, { evaluationSource: a[1], contextFingerprint: a[2], stateLineage: a[3], decisionId: a[4],
			nativeReward: numstr(a[5]), rillReward: numstr(a[6]), rewardDelta: numstr(a[7]),
			comparisonResult: a[8], holdoutPerformed: a[9] == "true", feedbackEligible: false, at: anum(a[10], 0) });
		while (length(w) > 64) shift(w);
		emit(w);
		return 0;
	}
	if (cmd == "eval-latest-at") {
		let w = as_arr(r.load_input(a[0]));
		let best = null;
		for (let i = 0; i < length(w); i++) {
			let e = as_obj(w[i]);
			if (e.comparisonResult == "win" || e.comparisonResult == "tie" || e.comparisonResult == "loss") {
				if (r.is_num(e.at) && (best == null || e.at > best)) best = e.at;
			}
		}
		emit(best);
		return 0;
	}
	if (cmd == "qual-set-eval") {
		// stdin qualification; arg evaluation-json
		let q = as_obj(r.load_input("-"));
		let n = {};
		for (let k in q) n[k] = q[k];
		n.evaluationWindow = as_arr(jval(a[0]));
		n.legacyEvaluationCompatibility = false;
		emit(n);
		return 0;
	}
	if (cmd == "qual-set-confidence") {
		// stdin qualification; args level reasons-json
		let q = as_obj(r.load_input("-"));
		let n = {};
		for (let k in q) n[k] = q[k];
		n.lastDecisionConfidenceLevel = a[0] == null || a[0] == "" ? null : a[0];
		n.lastDecisionConfidenceReasons = as_arr(jval(a[1]));
		emit(n);
		return 0;
	}
	if (cmd == "qual-set-conf-suppressed") {
		let q = as_obj(r.load_input("-"));
		let n = {};
		for (let k in q) n[k] = q[k];
		n.lastDecisionConfidenceLevel = null;
		n.lastDecisionConfidenceReasons = ["cold_start"];
		emit(n);
		return 0;
	}
	if (cmd == "evidence-censor-push") {
		// stdin current evidence; argv: runId fp reason at limit
		let all = as_arr(r.load_input("-"));
		push(all, { runId: a[0], at: anum(a[3], 0), contextFingerprint: a[1], censored: true, evidenceSuccess: false,
			comparisonResult: "unavailable", evaluationSource: null, feedbackEligible: false, reward: null, rewardDelta: null, censorReason: a[2] });
		let lim = anum(a[4], 64);
		while (length(all) > lim) shift(all);
		emit(all);
		return 0;
	}
	if (cmd == "evidence-push") {
		// stdin current evidence array; args evidence-json limit
		let all = as_arr(r.load_input("-"));
		push(all, as_obj(jval(a[0])));
		let lim = anum(a[1], 64);
		while (length(all) > lim) shift(all);
		emit(all);
		return 0;
	}
	if (cmd == "evidence-build") {
		// argv: decision-file outcome-file holdout-file context-json qualification lineage fp actual native rill delta result holdoutPerformed holdoutReward feedbackEligible confidenceLevel confidenceReasons at runId evaluationSource
		let d = as_obj(r.load_input(a[0]));
		let o = as_obj(r.load_input(a[1]));
		let h = as_obj(r.load_input(a[2]));
		let context = jval(a[3]);
		let lineage = a[5], fp = a[6];
		let requested = coal(d.requestedMode, "off"), effective = coal(d.effectiveMode, "off");
		let authority = jstr(coal(d.authorityActionId, ""));
		let nativeTop1 = "";
		if (r.is_arr(d.nativeOrder) && length(d.nativeOrder) > 0 && d.nativeOrder[0] != null) nativeTop1 = "" + d.nativeOrder[0];
		let rillTop1 = d.rillOrder != null && r.is_arr(d.rillOrder) && length(d.rillOrder) > 0 && d.rillOrder[0] != null ? "" + d.rillOrder[0] : (d.runtimeSelectedActionId != null ? "" + d.runtimeSelectedActionId : (d.rillSelectedActionId != null ? "" + d.rillSelectedActionId : ""));
		let runtimeSelected = d.runtimeSelectedActionId != null ? "" + d.runtimeSelectedActionId : (d.selectedActionId != null ? "" + d.selectedActionId : "");
		let decisionId = d.decisionId != null && "" + d.decisionId != "" ? d.decisionId : null;
		let actual = numstr(a[7]), native = numstr(a[8]), rill = numstr(a[9]), delta = numstr(a[10]);
		let result = a[11];
		let holdoutPerformed = a[12] == "true", holdoutReward = numstr(a[13]);
		let feedbackEligible = a[14] == "true";
		let confidenceLevel = a[15];
		let confidenceReasons = as_arr(jval(a[16]));
		let at = anum(a[17], 0), runId = a[18], evaluationSource = a[19] == "null" ? null : a[19];
		let ev = {
			runId: runId, at: at, contextSchemaVersion: 2, contextFingerprint: fp, stateLineage: lineage,
			contextSummary: context, requestedMode: requested, effectiveMode: effective,
			decisionId: decisionId, actionScope: coal(d.actionScope, "native"),
			runtimeSelectedActionId: runtimeSelected == "" ? null : runtimeSelected,
			nativeTop1: nativeTop1, rillTop1: rillTop1, authorityActionId: authority,
			nativeRillTop1Agreement: d.nativeRillTop1Agreement == true,
			evaluationSource: evaluationSource, holdoutPerformed: holdoutPerformed,
			actualReward: actual, nativeCounterfactualReward: r.is_num(native) ? native : (r.is_num(holdoutReward) ? holdoutReward : null),
			rewardDelta: delta, comparisonResult: result,
			holdoutFailure: h.failure == true, feedbackEligible: feedbackEligible,
			stateGeneration: coal(d.generation, 0), modelGeneration: 2,
			qualificationState: a[4], confidenceLevel: confidenceLevel, confidenceReasons: confidenceReasons, holdout: h
		};
		emit(ev);
		return 0;
	}
	if (cmd == "evidence-aggregate") {
		// argv: fp meta-json context-json ; stdin evidence array
		let all = as_arr(r.load_input("-"));
		let fp = a[0];
		let meta = as_obj(jval(a[1]));
		let context = jval(a[2]);
		let lineage = r.looks_like_lineage_id(meta.lineageId) ? meta.lineageId : "";
		let changedAt = coal(meta.contextChangedAt, null);
		let current = [], c = [];
		for (let i = 0; i < length(all); i++) {
			let e = as_obj(all[i]);
			let sl = e.stateLineage;
			if (e.contextFingerprint == fp && (sl == null || sl == lineage || (lineage == "" && sl == null))) {
				// baseline: .stateLineage == $lineage or .stateLineage == null (when $lineage=="", null matches null and "")
				if (sl == null || sl == lineage) push(current, e);
			}
		}
		let wins = 0, ties = 0, losses = 0, deltas = [], severe = 0, assisted = 0, holdoutCount = 0, holdoutFailures = 0, lastFp = null;
		for (let i = 0; i < length(current); i++) {
			let e = current[i];
			if (e.comparisonResult == "win" || e.comparisonResult == "tie" || e.comparisonResult == "loss") {
				push(c, e);
				if (e.comparisonResult == "win") wins++;
				else if (e.comparisonResult == "tie") ties++;
				else losses++;
				if (r.is_num(e.rewardDelta)) { push(deltas, e.rewardDelta); if (e.rewardDelta < -0.25) severe++; }
			}
			if (e.effectiveMode == "assisted") assisted++;
			if (e.holdoutPerformed == true) holdoutCount++;
			if (e.holdoutFailure == true) holdoutFailures++;
			if (e.contextFingerprint != null) lastFp = e.contextFingerprint;
		}
		let mean = null, median = null;
		if (length(deltas) > 0) {
			let sum = 0; for (let i = 0; i < length(deltas); i++) sum += deltas[i];
			mean = sum / (length(deltas) * 1.0);
			let s = [];
			for (let i = 0; i < length(deltas); i++) push(s, deltas[i]);
			sort(s, (x, y) => x < y ? -1 : (x > y ? 1 : 0));
			median = s[int((length(s) - 1) / 2)];
		}
		emit({
			comparableDecisions: length(c), wins: wins, ties: ties, losses: losses,
			winRate: length(c) > 0 ? wins * 1.0 / length(c) : null,
			meanRewardDelta: mean, medianRewardDelta: median, severeRegressionCount: severe,
			assistedSelections: assisted, holdoutCount: holdoutCount, holdoutFailures: holdoutFailures,
			currentContextFingerprint: fp != "" ? fp : lastFp,
			currentLineageId: lineage != "" ? lineage : null,
			contextSummary: context, contextChangedAt: changedAt
		});
		return 0;
	}

	// ---- feedback / queue ----
	let tail_rc = tail.run_tail(cmd, a, x);
	if (tail_rc != null) return tail_rc;
	return null;
};
