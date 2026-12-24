// Higher-level Rill reductions (history/priors/reward/safe-candidates/
// qualification recovery). Pure JSON transforms; file I/O is read-only.
import * as j from "./cfip-json.uc";
import * as r from "./cfip-rill-core.uc";
import * as qual from "./cfip-rill-qualrecord.uc";
import * as hist from "./cfip-rill-history.uc";
import * as ctx from "./cfip-rill-context.uc";
import * as dom from "./cfip-rill-domain.uc";

function anum(v, def) {
	if (def == null) def = 0;
	if (r.is_num(v)) return v;
	if (r.is_str(v)) { let t = r.trim(v); if (t == "") return def; let x = null; try { x = +t; } catch (e) { x = null; } if (r.is_num(x)) return x; }
	return def;
};

function copy_obj(o) {
	let out = {};
	if (r.is_obj(o)) for (let k in o) out[k] = o[k];
	return out;
};

function tail(arr, n) {
	if (n <= 0) return [];
	if (length(arr) <= n) return slice(arr, 0, length(arr));
	return slice(arr, length(arr) - n, length(arr));
};

function median_lower(arr) {
	let n = sort(r.nums(arr));
	let len = length(n);
	if (len == 0) return null;
	return n[(len - 1) / 2 | 0];
};

function p95_of(arr) {
	let n = sort(r.nums(arr));
	let len = length(n);
	if (len == 0) return null;
	let idx = (len * 0.95) | 0;
	if (idx > len - 1) idx = len - 1;
	return n[idx];
};

function mean_num(arr, def) {
	let n = r.nums(arr);
	if (length(n) == 0) return def;
	let s = 0;
	for (let x in n) s += x;
	return s / (length(n) * 1.0);
};

function jdefault(v, def) {
	return (v == null || v == false) ? def : v;
};

function emit(v) { printf("%s\n", j.json_compact(v)); };

function fabs(x) { return x < 0 ? -x : x; };


function file_obj(path) {
	let v = r.load_file(path);
	return r.is_obj(v) ? v : {};
};

function rows_from_file(path) {
	let v = r.load_file(path);
	if (r.is_arr(v)) return v;
	if (r.is_obj(v)) {
		let out = [];
		for (let k in v) push(out, v[k]);
		return out;
	}
	return [];
};


function append_num(dst, v) {
	if (r.is_num(v)) push(dst, v);
};




function ewma(oldv, val, alpha) {
	if (!r.is_num(val)) return oldv == null ? null : oldv;
	if (!r.is_num(oldv)) return val;
	return (1 - alpha) * oldv + alpha * val;
};


function sorted_entries_tail(obj, tailn) {
	let entries = [];
	for (let k in obj) push(entries, { key: k, value: obj[k] });
	entries = sort(entries, (a, b) => {
		let x = r.num(a.value.lastSeen, 0), y = r.num(b.value.lastSeen, 0);
		return x < y ? -1 : (x > y ? 1 : 0);
	});
	entries = tail(entries, tailn);
	let out = {};
	for (let e in entries) out[e.key] = e.value;
	return out;
};

// ---- safe-candidates / evidence rule ---------------------------------------
function ev_range(v, lo, hi) { return r.is_num(v) && v >= lo && v <= hi; };

function evidence_reason(c, h) {
	let ps = c.probeSummary;
	if (c.eligible != true) return "not_eligible";
	if (!r.is_obj(ps)) return "probe_summary_missing";
	if (!ev_range(ps.totalMs, 0, 5000)) return "total_ms_invalid";
	if (!ev_range(ps.ttfbMs, 0, 3000)) return "ttfb_ms_invalid";
	if (!ev_range(ps.connectMs, 0, 30000)) return "connect_ms_invalid";
	if (!ev_range(ps.tlsMs, 0, 30000)) return "tls_ms_invalid";
	if (!(ev_range(c.lossRate, 0, 0.25) || ev_range(ps.lossRate, 0, 0.25))) return "loss_rate_invalid";
	if (!ev_range(c.downloadMBps, 0, 100000)) return "throughput_invalid";
	let cf = exists(h, "consecutiveFailures") ? h.consecutiveFailures : null;
	if (cf == null || cf == false) cf = 0;
	if (!r.is_num(cf)) return "history_invalid";
	if (cf >= 3) return "consecutive_failures";
	return null;
};

function safe_candidates(native, k, history) {
	if (!r.is_arr(native)) return [];
	if (k < 1) k = 3;
	let hmap = r.is_obj(history) ? history : {};
	let out = [];
	let end = length(native) < k ? length(native) : k;
	for (let i = 0; i < end; i++) {
		let c = native[i];
		if (!r.is_obj(c)) continue;
		let id = "" + c.ip;
		let h = r.is_obj(hmap[id]) ? hmap[id] : {};
		let reason = evidence_reason(c, h);
		if (reason != null) continue;
		let item = copy_obj(c);
		item.evidenceReason = null;
		push(out, item);
	}
	return out;
};

// ---- prefix / colo history updates -----------------------------------------
function new_prefix_row() {
	return { samples: 0, successes: 0, failures: 0, successRate: 0.5, failureRate: 0.5,
		latencySamples: [], ttfbSamples: [], lossSamples: [], throughputSamples: [],
		medianTotalMs: null, p95TotalMs: null, medianTtfbMs: null,
		lossRate: 0.5, throughput: 0, consecutiveFailures: 0, lastSeen: 0, rewardEWMA: 0 };
};

function new_colo_row() {
	return { samples: 0, successes: 0, failures: 0, successRate: 0.5, failureRate: 0.5,
		latencySamples: [], ttfbSamples: [], lossSamples: [], throughputSamples: [],
		medianLatency: null, p95Latency: null, medianTtfb: null,
		loss: 0.5, throughput: 0, rewardEWMA: 0, lastSeen: 0 };
};

function sample_array(oldv, additions) {
	let out = r.is_arr(oldv) ? slice(oldv, 0, length(oldv)) : [];
	for (let x in additions) push(out, x);
	out = tail(out, 32);
	let nums = [];
	for (let x in out) append_num(nums, x);
	return nums;
};

function update_prefix(current, rows, now) {
	let out = r.is_obj(current) ? copy_obj(current) : {};
	for (let c in rows) {
		if (!r.is_obj(c)) continue;
		if (!r.is_str(c.prefixKey) || c.prefixKey == "") continue;
		let key = c.prefixKey;
		let old = r.is_obj(out[key]) ? copy_obj(out[key]) : new_prefix_row();
		let ps = r.is_obj(c.probeSummary) ? c.probeSummary : {};
		let ok = c.eligible == true && r.is_num(ps.totalMs);
		let lat = sample_array(old.latencySamples, [jdefault(ps.totalMs, null)]);
		let ttfb = sample_array(old.ttfbSamples, [jdefault(ps.ttfbMs, null)]);
		let loss = sample_array(old.lossSamples, [jdefault(c.lossRate, null)]);
		let thru = sample_array(old.throughputSamples, [jdefault(c.downloadMBps, null)]);
		let samples = r.num(jdefault(old.samples, 0), 0) + 1;
		let successes = r.num(jdefault(old.successes, 0), 0) + (ok ? 1 : 0);
		let failures = r.num(jdefault(old.failures, 0), 0) + (ok ? 0 : 1);
		let reward = ok ? 0.5 : -0.5;
		let lossRate = length(loss) > 0 ? mean_num(loss, r.num(jdefault(old.lossRate, 0.5), 0.5)) : r.num(jdefault(old.lossRate, 0.5), 0.5);
		let throughput = length(thru) > 0 ? mean_num(thru, r.num(jdefault(old.throughput, 0), 0)) : r.num(jdefault(old.throughput, 0), 0);
		let next = copy_obj(old);
		next.samples = samples;
		next.successes = successes;
		next.failures = failures;
		next.successRate = successes * 1.0 / samples;
		next.failureRate = failures * 1.0 / samples;
		next.latencySamples = lat;
		next.ttfbSamples = ttfb;
		next.lossSamples = loss;
		next.throughputSamples = thru;
		next.medianTotalMs = median_lower(lat);
		next.p95TotalMs = p95_of(lat);
		next.medianTtfbMs = median_lower(ttfb);
		next.lossRate = lossRate;
		next.throughput = throughput;
		next.consecutiveFailures = ok ? 0 : r.num(jdefault(old.consecutiveFailures, 0), 0) + 1;
		next.lastSeen = now;
		next.rewardEWMA = ewma(old.rewardEWMA, reward, 0.2);
		out[key] = next;
	}
	return sorted_entries_tail(out, 256);
};

function tostring(v) {
	if (v == null) return "null";
	if (r.is_bool(v)) return v ? "true" : "false";
	if (r.is_num(v)) return "" + v;
	if (r.is_str(v)) return v;
	return j.json_compact(v);
};

function update_colo(current, rows, now) {
	let doc = r.is_obj(current) ? copy_obj(current) : { schemaVersion: 1, entries: {}, unknownCount: 0, lastObserved: null };
	let entries = r.is_obj(doc.entries) ? copy_obj(doc.entries) : {};
	let unknown = r.num(jdefault(doc.unknownCount, 0), 0);
	for (let c in rows) {
		if (!r.is_obj(c)) continue;
		let colo = r.trim(tostring(c.colo));
		if (colo == "" || colo == "null" || !r.is_str(c.colo)) {
			unknown++;
			continue;
		}
		let ps = r.is_obj(c.probeSummary) ? c.probeSummary : {};
		let ok = c.eligible == true && r.is_num(ps.totalMs);
		let old = r.is_obj(entries[colo]) ? copy_obj(entries[colo]) : new_colo_row();
		let lat = sample_array(old.latencySamples, [jdefault(ps.totalMs, null)]);
		let ttfb = sample_array(old.ttfbSamples, [jdefault(ps.ttfbMs, null)]);
		let loss = sample_array(old.lossSamples, [jdefault(c.lossRate, null)]);
		let thru = sample_array(old.throughputSamples, [jdefault(c.downloadMBps, null)]);
		let samples = r.num(jdefault(old.samples, 0), 0) + 1;
		let successes = r.num(jdefault(old.successes, 0), 0) + (ok ? 1 : 0);
		let failures = r.num(jdefault(old.failures, 0), 0) + (ok ? 0 : 1);
		let reward = ok ? 0.5 : -0.5;
		let next = copy_obj(old);
		next.samples = samples;
		next.successes = successes;
		next.failures = failures;
		next.successRate = successes * 1.0 / samples;
		next.failureRate = failures * 1.0 / samples;
		next.latencySamples = lat;
		next.ttfbSamples = ttfb;
		next.lossSamples = loss;
		next.throughputSamples = thru;
		next.medianLatency = median_lower(lat);
		next.p95Latency = p95_of(lat);
		next.medianTtfb = median_lower(ttfb);
		next.loss = length(loss) > 0 ? mean_num(loss, r.num(jdefault(old.loss, 0.5), 0.5)) : r.num(jdefault(old.loss, 0.5), 0.5);
		next.throughput = length(thru) > 0 ? mean_num(thru, r.num(jdefault(old.throughput, 0), 0)) : r.num(jdefault(old.throughput, 0), 0);
		next.rewardEWMA = ewma(old.rewardEWMA, reward, 0.2);
		next.lastSeen = now;
		entries[colo] = next;
		doc.lastObserved = colo;
	}
	doc.schemaVersion = 1;
	doc.entries = sorted_entries_tail(entries, 128);
	doc.unknownCount = unknown;
	return doc;
};

// ---- history update --------------------------------------------------------
function new_history_row() {
	return { successCount: 0, failureCount: 0, latencySamples: [], ttfbSamples: [],
		lossSamples: [], throughputSamples: [], ewmaTotalMs: null, medianTotalMs: null,
		p95TotalMs: null, ewmaTtfbMs: null, ewmaLoss: null, lastSeen: 0, lastSuccess: 0,
		consecutiveFailures: 0, lastSelected: false, previousWinner: false,
		prefixScore: 0.5, sourceReliability: 0.5, delayedStability: 0.5 };
};

function update_history(current, rows, now) {
	let out = r.is_obj(current) ? copy_obj(current) : {};
	for (let c in rows) {
		if (!r.is_obj(c)) continue;
		let id = tostring(c.ip);
		let old = r.is_obj(out[id]) ? copy_obj(out[id]) : new_history_row();
		let ps = r.is_obj(c.probeSummary) ? c.probeSummary : {};
		let ok = c.eligible == true && r.is_num(ps.totalMs);
		let lat = sample_array(old.latencySamples, [jdefault(ps.totalMs, null)]);
		let ttfb = sample_array(old.ttfbSamples, [jdefault(ps.ttfbMs, null)]);
		let loss = sample_array(old.lossSamples, [jdefault(c.lossRate, null)]);
		let thru = sample_array(old.throughputSamples, [jdefault(c.downloadMBps, null)]);
		let psScore = r.num(jdefault(old.prefixScore, 0.5), 0.5);
		let srcRel = r.num(jdefault(old.sourceReliability, 0.5), 0.5);
		let stab = r.num(jdefault(old.delayedStability, 0.5), 0.5);
		let next = copy_obj(old);
		next.successCount = r.num(jdefault(old.successCount, 0), 0) + (ok ? 1 : 0);
		next.failureCount = r.num(jdefault(old.failureCount, 0), 0) + (ok ? 0 : 1);
		next.latencySamples = lat;
		next.ttfbSamples = ttfb;
		next.lossSamples = loss;
		next.throughputSamples = thru;
		next.ewmaTotalMs = ewma(old.ewmaTotalMs, ps.totalMs, 0.3);
		next.medianTotalMs = median_lower(lat);
		next.p95TotalMs = p95_of(lat);
		next.ewmaTtfbMs = ewma(old.ewmaTtfbMs, ps.ttfbMs, 0.3);
		next.ewmaLoss = ewma(old.ewmaLoss, c.lossRate, 0.3);
		next.prefixScore = ok ? 0.7 * psScore + 0.3 : 0.7 * psScore;
		next.sourceReliability = ok ? 0.7 * srcRel + 0.3 : 0.7 * srcRel;
		next.lastSeen = now;
		next.lastSuccess = ok ? now : r.num(jdefault(old.lastSuccess, 0), 0);
		next.consecutiveFailures = ok ? 0 : r.num(jdefault(old.consecutiveFailures, 0), 0) + 1;
		next.delayedStability = ok ? 0.8 * stab + 0.2 : 0.8 * stab;
		out[id] = next;
	}
	return sorted_entries_tail(out, 256);
};

// ---- probe priority --------------------------------------------------------
function probe_priority(rows, history, prefix_history, colo_history, now) {
	if (!r.is_arr(rows)) return [];
	let scored = [];
	for (let row in rows) {
		if (!r.is_obj(row)) continue;
		let id = tostring(row.ip);
		let h = r.is_obj(history[id]) ? history[id] : {};
		let samples = r.num(jdefault(h.successCount, 0), 0) + r.num(jdefault(h.failureCount, 0), 0);
		let prior = r.num(jdefault(h.successCount, 0), 0 ) / ((samples + 1) * 1.0);
		let latency = r.num(jdefault(h.ewmaTotalMs, 10000), 10000) / 10000.0;
		if (latency < 0) latency = 0; else if (latency > 1) latency = 1;
		let sourceRaw = jdefault(h.sourceReliability, jdefault(row.sourceReliability, 0.5));
		let source = r.num(sourceRaw, 0.5);
		if (source < 0) source = 0; else if (source > 1) source = 1;
		let pk = row.prefixKey == null ? "" : tostring(row.prefixKey);
		let prefix = r.is_obj(prefix_history[pk]) ? prefix_history[pk] : {};
		let prefixScore = 0.5;
		if (r.num(jdefault(prefix.samples, 0), 0) > 0) {
			let freshness = 1 - (now - r.num(jdefault(prefix.lastSeen, 0), 0)) / 604800;
			if (freshness < 0) freshness = 0;
			let cf = r.num(jdefault(prefix.consecutiveFailures, 0), 0);
			if (cf > 3) cf = 3;
			prefixScore = 0.5 + ((r.num(jdefault(prefix.successRate, 0.5), 0.5) - 0.5) * freshness) - cf * 0.05 * freshness;
		}
		let coloKey = tostring(row.colo);
		let colo = r.is_obj(colo_history.entries) && r.is_obj(colo_history.entries[coloKey]) ? colo_history.entries[coloKey] : {};
		let coloScore = r.num(jdefault(colo.samples, 0), 0) > 0 ? r.num(jdefault(colo.successRate, 0.5), 0.5) : 0.5;
		let rank = r.num(jdefault(row.cfstRank, 128), 128);
		let p = 0.30 * prior + 0.20 * (1 - latency) + 0.15 * source + 0.15 * prefixScore + 0.10 * coloScore + 0.10 * (1 - (rank / 128.0));
		let item = copy_obj(row);
		item.prefixHistoryScore = prefixScore;
		item.coloQuality = coloScore;
		item.probePriority = p;
		push(scored, { item: item, p: p, cf: r.num(jdefault(h.consecutiveFailures, 0), 0), rank: r.num(jdefault(row.cfstRank, 999999), 999999), id: id });
	}
	scored = sort(scored, (a, b) => {
		if (a.p != b.p) return a.p > b.p ? -1 : 1;
		if (a.cf != b.cf) return a.cf < b.cf ? -1 : 1;
		if (a.rank != b.rank) return a.rank < b.rank ? -1 : 1;
		return a.id < b.id ? -1 : (a.id > b.id ? 1 : 0);
	});
	let out = [];
	for (let x in scored) push(out, x.item);
	return out;
};

// ---- qualification helpers -------------------------------------------------

function normalize_legacy(doc, at) {
	let out = copy_obj(doc);
	let rowsSrc = r.is_arr(doc.trainingWindow) ? doc.trainingWindow : (r.is_arr(doc.window) ? doc.window : []);
	let rows = [], accepted = [], errors = [], censored = [];
	for (let row in rowsSrc) {
		if (!r.is_obj(row)) continue;
		if (row.candidateOutcome == "success" || row.candidateOutcome == "failure") {
			push(rows, row);
			if (row.attributed == true && row.error != true) push(accepted, row);
			if (row.error == true) push(errors, row);
			if (row.attributed != true && row.error != true) push(censored, row);
		}
	}
	if (length(rows) > 0) {
		let valid0 = exists(doc, "validFeedback") ? r.num(jdefault(doc.validFeedback, 0), 0) : length(accepted);
		let validated = valid0 < length(accepted) ? valid0 : length(accepted);
		let attr0 = exists(doc, "attributedFeedback") ? r.num(jdefault(doc.attributedFeedback, 0), 0) : validated;
		let attributed = attr0 < validated ? attr0 : validated;
		out.validFeedback = validated;
		out.attributedFeedback = attributed;
		out.feedbackAttempted = length(rows);
		out.feedbackAccepted = validated;
		out.feedbackRejected = length(errors);
		out.feedbackCensored = length(censored);
		out.feedbackExpired = 0;
		out.feedbackAttributionFailed = 0;
		out.feedbackRuntimeError = 0;
		out.feedbackDuplicateSuppressed = 0;
		out.statisticsRecalculated = true;
		out.statisticsRecalculatedAt = at;
		out.statisticsRecalculation = "legacy_training_window";
	} else {
		let vf = r.num(jdefault(doc.validFeedback, 0), 0);
		let er = r.num(jdefault(doc.errors, 0), 0);
		out.feedbackAccepted = vf;
		out.feedbackAttempted = vf + er;
		out.feedbackRejected = er;
		out.feedbackCensored = 0;
		out.feedbackExpired = 0;
		out.feedbackAttributionFailed = 0;
		out.feedbackRuntimeError = 0;
		out.feedbackDuplicateSuppressed = 0;
		out.statisticsRecalculated = true;
		out.statisticsRecalculatedAt = at;
		out.statisticsRecalculation = "legacy_counters";
	}
	return out;
};

function latest_eval(doc) {
	if (!r.is_obj(doc)) return 0;
	if (doc.evaluationFreshAt != null && doc.evaluationFreshAt != false) return doc.evaluationFreshAt;
	let max = null;
	let rows = r.is_arr(doc.evaluationWindow) ? doc.evaluationWindow : [];
	for (let row in rows) {
		if (!r.is_obj(row)) continue;
		let cr = row.comparisonResult;
		if (cr != "win" && cr != "tie" && cr != "loss") continue;
		if (!r.is_num(row.at)) continue;
		if (max == null || row.at > max) max = row.at;
	}
	return max == null ? 0 : max;
};

function reval_unverified(q) {
	if (!r.is_obj(q)) return false;
	if (q.state != "shadow-qualified" && q.state != "guarded-assisted") return false;
	return !r.is_num(q.revalidationCompletedAt);
};


function decode_state_model(handler_snapshot) {
	if (!r.is_obj(handler_snapshot)) return null;
	let st = handler_snapshot.state;
	let raw = null;
	if (r.is_arr(st)) {
		raw = "";
		for (let c in st) {
			if (r.is_num(c)) raw += chr(int(c));
		}
	} else if (r.is_str(st)) raw = st;
	if (raw == null) return null;
	return r.parse_json(raw);
};

function tonum_loose(v) {
	if (r.is_num(v)) return v;
	if (r.is_str(v)) {
		let x = r.parse_json(v);
		if (r.is_num(x)) return x;
	}
	return null;
};

function distinct_count(arr, keyf) {
	let seen = {}, n = 0;
	for (let row in arr) {
		let k = keyf(row);
		if (!exists(seen, k)) { seen[k] = true; n++; }
	}
	return n;
};

function recovery_sample(fp, now, minimum) {
	let m = file_obj(r.env("CFIP_RILL_STATE_META_FILE", ""));
	let audit = r.load_file(r.env("CFIP_RILL_EVIDENCE_FILE", ""));
	let old = file_obj(r.env("CFIP_RILL_QUALIFICATION_FILE", ""));
	let state = r.load_file(r.env("CFIP_RILL_STATE", ""));
	if (!r.is_obj(old) || !r.is_arr(audit)) return null;
	if (m.resetRequired != true || m.quarantinedState != true || m.resetReason != "invalid_or_legacy_snapshot") return null;
	if (m.featureSchemaVersion != 2 || m.contextTransitionPending != false) return null;
	if (m.contextFingerprint != fp || m.currentContextFingerprint != fp) return null;
	if (!r.is_str(m.lineageId) || length(m.lineageId) != 64) return null;
	for (let i = 0; i < length(m.lineageId); i++) {
		let c = ord(substr(m.lineageId, i, 1));
		if (!((c >= 48 && c <= 57) || (c >= 97 && c <= 102))) return null;
	}
	if (!r.is_num(m.at) || !(m.at > 0 && m.at < now)) return null;
	if (!r.is_obj(state) || state.formatVersion != 1 || !r.is_arr(state.partitions)) return null;
	let parts = [];
	for (let p in state.partitions) {
		if (r.is_obj(p) && p.clientIdentityName == "cloudflare-ip" && p.partitionKey == "candidate") push(parts, p);
	}
	if (length(parts) != 1) return null;
	let part = parts[0];
	let model = decode_state_model(part.handlerSnapshot);
	if (!r.is_obj(model) || model.featureCount != 22 || !(r.num(model.feedback, 0) >= minimum)) return null;
	let events = [];
	for (let e in audit) {
		if (!r.is_obj(e)) continue;
		if (e.stateLineage == m.lineageId && e.contextFingerprint == fp
			&& r.is_num(e.at) && e.at > m.at && e.at <= now
			&& e.modelGeneration == 2 && e.effectiveMode == "shadow") push(events, e);
	}
	if (distinct_count(events, e => j.json_compact(e.runId)) != length(events)) return null;
	let oldTraining = r.is_arr(old.trainingWindow) ? old.trainingWindow : [];
	let windowRows = [];
	for (let row in oldTraining) {
		if (!r.is_obj(row)) continue;
		if (r.is_num(row.at) && row.at > m.at && row.at <= now) push(windowRows, row);
	}
	let identityRows = [], anonymousRows = [];
	for (let row in windowRows) {
		if (r.is_str(row.decisionId) && length(row.decisionId) > 0) push(identityRows, row);
		if (row.decisionId == null) push(anonymousRows, row);
	}
	let completed = r.is_obj(part.completedDecisions) ? part.completedDecisions : {};
	let pending = r.is_obj(part.pendingDecisions) ? part.pendingDecisions : {};
	let snapshot = r.is_obj(part.handlerSnapshot) ? part.handlerSnapshot : {};
	if (length(identityRows) > 0) {
		if (length(anonymousRows) != 0) return null;
		for (let row in identityRows) {
			let id = row.decisionId;
			if (!(exists(completed, id) || exists(pending, id))) return null;
		}
	}
	let proof0 = [];
	for (let e in events) {
		let id = "decision-" + ("" + e.runId);
		let c = (r.is_obj(completed) && completed[id] != null) ? completed[id] : null;
		if (c == null || !r.is_obj(c)) continue;
		if (!(c.decisionId == id && c.modelGeneration == 2 && c.stateGeneration == e.stateGeneration
			&& r.is_num(c.stateGeneration) && r.is_num(snapshot.stateGeneration)
			&& c.stateGeneration <= snapshot.stateGeneration
			&& r.is_num(c.createdAtUnixMs) && c.createdAtUnixMs / 1000.0 > m.at
			&& r.is_num(c.outcomeTimeUnixMs) && c.outcomeTimeUnixMs >= c.createdAtUnixMs
			&& c.outcomeTimeUnixMs / 1000.0 <= now + 1)) continue;
		let cReward = tonum_loose(c.reward);
		if (cReward == null) continue;
		let byIdentity = null;
		for (let row in identityRows) {
			if (row.decisionId == id && row.stateLineage == m.lineageId && row.contextFingerprint == fp
				&& row.modelGeneration == 2 && row.stateGeneration == c.stateGeneration
				&& row.attributed == true && row.delayed == true && row.error == false
				&& r.is_num(row.reward) && fabs(row.reward - cReward) < 1e-9) {
				byIdentity = row;
				break;
			}
		}
		let legacy = null, legacyMatches = [];
		for (let row in anonymousRows) {
			if (row.attributed == true && row.delayed == true && row.error == false
				&& r.is_num(row.reward) && fabs(row.reward - cReward) < 1e-9
				&& r.is_num(row.at) && fabs(row.at - c.outcomeTimeUnixMs / 1000.0) <= 5) push(legacyMatches, row);
		}
		if (length(legacyMatches) == 1) legacy = legacyMatches[0];
		push(proof0, { id: id, training: byIdentity, legacy: legacy, event: e });
	}
	let proof = [];
	for (let row in proof0) {
		if (row.training != null) push(proof, row);
		else if (length(identityRows) == 0 && row.legacy != null) {
			let copy = copy_obj(row);
			copy.training = row.legacy;
			push(proof, copy);
		}
	}
	if (length(proof) < minimum) return null;
	if (length(identityRows) > 0) {
		let expected = 0;
		for (let row in identityRows) if (!exists(pending, row.decisionId)) expected++;
		if (length(proof) != expected) return null;
		if (distinct_count(proof, x => j.json_compact(x.id)) != length(proof)) return null;
	} else {
		if (length(proof) != length(windowRows)) return null;
		if (distinct_count(proof, x => j.json_compact([x.training.at, x.training.reward])) != length(proof)) return null;
	}
	let train = [];
	for (let row in proof) push(train, row.training);
	train = sort(train, (a, b) => {
		let x = r.num(a.at, 0), y = r.num(b.at, 0);
		return x < y ? -1 : (x > y ? 1 : 0);
	});
	let oldEval = r.is_arr(old.evaluationWindow) ? old.evaluationWindow : [];
	let comparisons = [];
	for (let row in oldEval) {
		if (!r.is_obj(row)) continue;
		if (r.is_num(row.at) && row.at > m.at && row.at <= now
			&& row.stateLineage == m.lineageId && row.contextFingerprint == fp
			&& row.evaluationSource == "shadow") push(comparisons, row);
	}
	let evalRows = [];
	for (let v in comparisons) {
		for (let row in proof) {
			if (row.id == v.decisionId && r.is_obj(row.event)
				&& row.event.comparisonResult == v.comparisonResult
				&& r.is_num(row.event.rewardDelta) && r.is_num(v.rewardDelta)
				&& fabs(row.event.rewardDelta - v.rewardDelta) < 1e-9) {
				push(evalRows, v);
				break;
			}
		}
	}
	if (length(evalRows) < 10) return null;
	if (distinct_count(evalRows, x => j.json_compact(x.decisionId)) != length(evalRows)) return null;
	for (let v in comparisons) {
		let found = exists(pending, v.decisionId);
		if (!found) for (let x in evalRows) if (x.decisionId == v.decisionId) { found = true; break; }
		if (!found) return null;
	}
	let recent = [], failures = 0;
	for (let row in train) {
		push(recent, row.reward);
		if (row.candidateOutcome == "failure") failures++;
	}
	recent = tail(recent, 32);
	return { state: "shadow", trainingWindow: train, evaluationWindow: evalRows,
		validFeedback: length(train), attributedFeedback: length(train),
		delayedCompleted: length(train), errors: 0, candidateFailures: failures,
		recentRewards: recent, legacyEvaluationCompatibility: false };
};








export function run(cmd, a, flags) {
	if (cmd == "safe-candidates") {
		let native = r.load_input(a[0]);
		let k = anum(a[1], 3);
		let history = r.load_input(a[2]);
		emit(safe_candidates(native, k, history));
		return 0;
	}
	if (cmd == "object-length") {
		let v = r.load_input(a[0]);
		printf("%d\n", r.is_obj(v) ? length(v) : 0);
		return 0;
	}
	if (cmd == "drop-first") {
		let arr = r.load_input(a[0]);
		emit(r.is_arr(arr) ? slice(arr, 1, length(arr)) : []);
		return 0;
	}
	if (cmd == "colo-or-default") {
		let v = r.load_input(a[0]);
		if (r.is_obj(v) && r.is_obj(v.entries)) emit(v);
		else emit({ schemaVersion: 1, entries: {}, unknownCount: 0, lastObserved: null });
		return 0;
	}
	if (cmd == "prefix-history-update") {
		let rows = rows_from_file(a[0]);
		let now = anum(a[1], 0);
		let current = r.read_input(null);
		emit(update_prefix(current, rows, now));
		return 0;
	}
	if (cmd == "colo-history-update") {
		let rows = rows_from_file(a[0]);
		let now = anum(a[1], 0);
		let current = r.read_input(null);
		emit(update_colo(current, rows, now));
		return 0;
	}
	if (cmd == "reward") {
		let outcome = r.load_input(a[0]);
		if (!r.is_obj(outcome)) outcome = {};
		emit(hist.reward_json(outcome));
		return 0;
	}
	if (cmd == "update-history") {
		let rows = rows_from_file(a[0]);
		let now = anum(a[1], 0);
		let current = r.read_input(null);
		emit(update_history(current, rows, now));
		return 0;
	}
	if (cmd == "probe-priority") {
		let rows = r.load_input(a[0]);
		let now = anum(a[1], 0);
		let history = file_obj(r.env("CFIP_RILL_HISTORY_FILE", ""));
		let prefix = file_obj(r.env("CFIP_RILL_PREFIX_HISTORY_FILE", ""));
		let colo = r.load_file(r.env("CFIP_RILL_COLO_HISTORY_FILE", ""));
		if (!r.is_obj(colo) || !r.is_obj(colo.entries)) colo = { schemaVersion: 1, entries: {}, unknownCount: 0, lastObserved: null };
		emit(probe_priority(rows, history, prefix, colo, now));
		return 0;
	}
	if (cmd == "mark-selected") {
		let id = a[0];
		let current = r.read_input(null);
		let out = {};
		if (r.is_obj(current)) for (let k in current) {
			let v = r.is_obj(current[k]) ? copy_obj(current[k]) : current[k];
			if (r.is_obj(v)) v.lastSelected = (k == id);
			out[k] = v;
		}
		emit(out);
		return 0;
	}
	if (cmd == "qualification-default") {
		let minimum = anum(a[0], 30);
		emit(qual.qualification_default(minimum));
		return 0;
	}
	if (cmd == "ledger-status") {
		let id = a[0];
		let q = r.read_input(null);
		let status = "none";
		if (id != "" && r.is_obj(q) && r.is_obj(q.feedbackLedger) && r.is_obj(q.feedbackLedger[id])) {
			let v = q.feedbackLedger[id].status;
			if (v != null && v != false) status = r.raw_text(v);
		}
		printf("%s", status);
		return 0;
	}
	if (cmd == "normalize-legacy") {
		let at = anum(a[0], 0);
		let doc = r.read_input(null);
		emit(normalize_legacy(r.is_obj(doc) ? doc : {}, at));
		return 0;
	}
	if (cmd == "latest-eval") {
		let doc = r.load_input(a[0]);
		let v = latest_eval(doc);
		printf("%s", r.raw_text(v));
		return 0;
	}
	if (cmd == "reval-unverified") {
		let q = r.read_input(null);
		exit(reval_unverified(q) ? 0 : 1);
	}
	if (cmd == "qual-record") {
		emit(qual.qual_record(a));
		return 0;
	}
	if (cmd == "recovery-sample") {
		let fp = a[0], now = anum(a[1], 0), minimum = anum(a[2], 30);
		let out = recovery_sample(fp, now, minimum);
		if (out == null) exit(1);
		emit(out);
		return 0;
	}
	if (cmd == "reset-invalid") {
		let m = file_obj(a[0]);
		exit(m.resetRequired == true && m.resetReason == "invalid_or_legacy_snapshot" ? 0 : 1);
	}
	if (cmd == "shadow-healthy") {
		let q = r.load_input(a[0]);
		let ok = r.is_obj(q) && q.state == "shadow-qualified" && q.trainingHealth == "healthy" && q.evaluationHealth == "healthy";
		if (ok) emit(q); else exit(1);
		return 0;
	}
	if (cmd == "recovery-status-ok") {
		let schema = a[0];
		let st = r.read_input(null);
		let ok = r.is_obj(st) && st.available == true && st.state == "healthy" && st.healthHealthy == true
			&& st.resourcePressure == false && st.packageChannel == "stable"
			&& st.contextTransitionPending == false && st.featureSchemaVersion == 2
			&& st.modelGeneration == 2 && st.featureSchemaHash == schema && st.resetRequired == true;
		exit(ok ? 0 : 1);
	}
	if (cmd == "meta-recovery-done") {
		let m = r.load_input(a[0]);
		let fp = a[1], now = anum(a[2], 0), backup = a[3];
		if (!r.is_obj(m) || m.resetRequired != true || m.contextFingerprint != fp) exit(1);
		let out = copy_obj(m);
		out.resetRequired = false;
		out.resetReason = "verified_replacement";
		out.recoveredAt = now;
		out.recoveryBackup = backup;
		emit(out);
		return 0;
	}
	if (cmd == "assisted-ready") {
		let schema = a[0];
		let st = r.read_input(null);
		let ok = r.is_obj(st) && st.available == true && st.state == "healthy" && st.health == "healthy"
			&& st.healthHealthy == true && st.resourcePressure == false
			&& st.featureSchemaVersion == 2 && st.modelGeneration == 2
			&& st.featureSchemaHash == schema
			&& (st.qualificationState == "shadow-qualified" || st.qualificationState == "guarded-assisted")
			&& st.resetRequired == false && (st.contextTransitionPending == null || st.contextTransitionPending == false);
		exit(ok ? 0 : 1);
	}
	if (cmd == "context-migrated") {
		let m = r.read_input(null);
		exit(r.is_obj(m) && m.contextMigrated == true ? 0 : 1);
	}
	return null;
};
