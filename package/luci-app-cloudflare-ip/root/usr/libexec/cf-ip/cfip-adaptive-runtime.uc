// Adaptive measurement state, evidence window, qualification, audit records,
// runtime metrics and status assembly. Ported from adaptive-measurement.sh.
import * as j from "./cfip-json.uc";
import * as core from "./cfip-core.uc";

export function num(v, def) {
	return core.to_num(v, def);
};

function coalesce(v, def) {
	return core.coalesce(v, def);
};

function has_text(s) {
	if (type(s) != "string") return false;
	for (let i = 0; i < length(s); i++)
		if (ord(substr(s, i, 1)) > 32) return true;
	return false;
};

// --- context fingerprint ----------------------------------------------------

function names(s) {
	let norm = "";
	for (let i = 0; i < length(s); i++) {
		let code = ord(substr(s, i, 1));
		let lo = code >= 65 && code <= 90 ? code + 32 : code;
		if (lo == 44 || lo == 32 || (lo >= 9 && lo <= 13)) lo = 32;
		norm += chr(lo);
	}
	let parts = split(norm, " ");
	let out = [], seen = {};
	for (let i = 0; i < length(parts); i++) {
		if (parts[i] == "" || exists(seen, parts[i])) continue;
		seen[parts[i]] = true;
		push(out, parts[i]);
	}
	return sort(out);
};

export function fingerprint_payload() {
	let domains = names(core.coalesce(core.env("CFIP_TARGET_DOMAINS", ""), core.env("CFIP_VALIDATION_CONTEXT_KEY", "")));
	let targets = core.env("CFIP_VALIDATION_TARGETS_FINGERPRINT", "");
	if (length(domains) == 0 && length(targets) == 0)
		return "";
	let payload = {
		version: 2,
		domains: domains,
		targets: targets,
		resolver: core.env("CFIP_DNS_RESOLVER", ""),
		validationMode: core.env("CFIP_VALIDATION_MODE", "legacy"),
		family: core.env("CFIP_IP_TYPE", "ipv4"),
		protocol: core.env("CFIP_SPEEDTEST_PROTOCOL", "tcp"),
		colo: names(core.env("CFIP_SPEEDTEST_CFCOLO", "")),
		bypass: core.env("CFIP_BYPASS_PROXY", "1"),
		sources: names(core.env("CFIP_BUILTIN_SOURCES", "")),
		policy: core.env("CFIP_SOURCE_POLICY", "balanced"),
		count: core.env("CFIP_IP_COUNT", "4"),
		budget: core.env("CFIP_CANDIDATE_BUDGET", "128"),
		top: core.env("CFIP_PROBE_TOP_COUNT", "8"),
		timeout: core.env("CFIP_PROBE_TIMEOUT", "8"),
		ratio: core.env("CFIP_ADAPTIVE_TARGET_RATIO_PERCENT", "25"),
		explore: core.env("CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT", "10"),
		min: core.env("CFIP_ADAPTIVE_MIN_PROBE_COUNT", "8"),
		max: core.env("CFIP_ADAPTIVE_MAX_PROBE_COUNT", "60"),
		batch: core.env("CFIP_ADAPTIVE_EXPANSION_BATCH_SIZE", "8")
	};
	return j.json_compact(payload, true);
};

// --- default state / validation --------------------------------------------

export function default_state(now) {
	return {
		schemaVersion: 1, requestedMode: "shadow", effectiveMode: "shadow",
		qualificationState: "insufficient", qualificationReason: "no_eligible_audit_evidence",
		evidenceCount: 0, freshAt: null, contextFingerprint: null, lastContextFingerprint: null,
		schedulerVersion: num(core.env("CFIP_ADAPTIVE_SCHEDULER_VERSION", "3"), 3),
		featureContractVersion: num(core.env("CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION", "1"), 1),
		targetRatioPercent: 25, minProbeCount: 8, explorationRatioPercent: 10,
		selectedK: 0, lastRunId: null, runCount: 0, auditSequence: 0,
		lastAuditAt: null, lastAuditDue: false, lastFallbackReason: null,
		lastExpansionCount: 0, updatedAt: int(now)
	};
};

export function valid_state(v, scheduler) {
	return type(v) == "object" && v.schemaVersion == 1 && v.schedulerVersion == scheduler;
};

export function valid_evidence(v, limit) {
	return type(v) == "array" && length(v) <= limit;
};

export function contract() {
	return {
		version: num(core.env("CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION", "1"), 1),
		fields: ["cfstRank", "family", "sourceCount", "sources", "origin", "sourceStale",
			"sourceReliability", "historyMedianTotalMs", "historyP95TotalMs", "historyEWMA",
			"historyConsecutiveFailures", "historyLastSeen", "historyLastSuccess", "prefixHistory",
			"coloHistory", "previousWinner", "candidateId", "ip", "protected", "dnsAnchor",
			"anchorDomain", "anchorResolver"],
		forbiddenFields: ["probes", "probeSummary", "eligible", "lossRate", "avgLatencyMs",
			"downloadMBps", "sent", "received", "targetProbe", "currentRunMetrics"],
		rule: "Only pre-probe fields may reach the adaptive scheduler."
	};
};

// --- pre-probe enrichment ----------------------------------------------------

export function enrich(input_arr, history, prefix, colo, now) {
	let h_map = type(history) == "object" ? history : {};
	let p_map = type(prefix) == "object" ? prefix : {};
	let c_entries = type(colo) == "object" && type(colo.entries) == "object" ? colo.entries : {};
	return map(input_arr, c => {
		let h = exists(h_map, c.ip) && type(h_map[c.ip]) == "object" ? h_map[c.ip] : {};
		let pkey = exists(c, "prefixKey") && c.prefixKey != null ? c.prefixKey : "";
		let p = exists(p_map, pkey) && type(p_map[pkey]) == "object" ? p_map[pkey] : {};
		let ckey = exists(c, "colo") && c.colo != null ? c.colo : "";
		let co = exists(c_entries, ckey) && type(c_entries[ckey]) == "object" ? c_entries[ckey] : {};
		let prefix_out = (type(p) == "object" && num(coalesce(p.samples, 0), 0) > 0) ? {
			samples: num(p.samples, 0),
			successRate: num(coalesce(p.successRate, 0.5), 0.5),
			p95TotalMs: exists(p, "p95TotalMs") ? p.p95TotalMs : null,
			lastSeen: num(coalesce(p.lastSeen, 0), 0),
			consecutiveFailures: num(coalesce(p.consecutiveFailures, 0), 0)
		} : null;
		let colo_out = (type(co) == "object" && num(coalesce(co.samples, 0), 0) > 0) ? {
			samples: num(co.samples, 0),
			successRate: num(coalesce(co.successRate, 0.5), 0.5),
			lastSeen: num(coalesce(co.lastSeen, 0), 0)
		} : null;
		let out = {};
		for (let k in keys(c)) out[k] = c[k];
		out.historyMedianTotalMs = exists(h, "medianTotalMs") ? h.medianTotalMs : null;
		out.historyP95TotalMs = exists(h, "p95TotalMs") ? h.p95TotalMs : null;
		out.historyEWMA = exists(h, "ewmaTotalMs") ? h.ewmaTotalMs : null;
		out.historyConsecutiveFailures = num(coalesce(h.consecutiveFailures, 0), 0);
		out.historyLastSeen = num(coalesce(h.lastSeen, 0), 0);
		out.historyLastSuccess = num(coalesce(h.lastSuccess, 0), 0);
		out.prefixHistory = prefix_out;
		out.coloHistory = colo_out;
		out.previousWinner = h.lastSelected == true;
		return out;
	});
};

// --- window / assessment -----------------------------------------------------

export function window(evidence, ctx, now) {
	let age = num(core.env("CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS", "604800"), 604800);
	let window_len = num(core.env("CFIP_ADAPTIVE_EVIDENCE_WINDOW", "100"), 100);
	let scheduler = num(core.env("CFIP_ADAPTIVE_SCHEDULER_VERSION", "3"), 3);
	let contract = num(core.env("CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION", "1"), 1);
	let out = [], seen = {};
	let ev_keys = ["winnerRecall", "topNRecall", "severeMiss", "eligibleInsufficiencyRate", "probeSavings"];
	for (let i = 0; i < length(evidence); i++) {
		let e = evidence[i];
		if (type(e) != "object") continue;
		if (!has_text(ctx)) continue;
		if (type(e.runId) != "string" || !has_text(e.runId)) continue;
		if (e.fullAudit != true || e.auditComplete != true || e.auditCensored != false) continue;
		if (e.contextFingerprint != ctx || e.schedulerVersion != scheduler || e.featureContractVersion != contract) continue;
		if (!j.is_num(e.at) || !(e.at > 0) || e.at > now || e.at < (now - age)) continue;
		let ok = true;
		for (let k = 0; k < length(ev_keys); k++)
			if (!j.is_num(e[ev_keys[k]]) || e[ev_keys[k]] < 0 || e[ev_keys[k]] > 1) ok = false;
		if (!ok) continue;
		if (exists(seen, e.runId)) continue;
		seen[e.runId] = true;
		push(out, e);
	}
	out = sort(out, (a, b) => a.at - b.at);
	if (window_len > 0 && length(out) > window_len)
		out = slice(out, length(out) - window_len, length(out));
	return out;
};

export function assessment(win) {
	let min = num(core.env("CFIP_ADAPTIVE_MIN_EVIDENCE", "50"), 50);
	let n = length(win);
	let sums = [0, 0, 0, 0, 0];
	let keys = ["winnerRecall", "topNRecall", "severeMiss", "eligibleInsufficiencyRate", "probeSavings"];
	for (let i0 = 0; i0 < length(win); i0++) {
		let e = win[i0];
		for (let i = 0; i < 5; i++) sums[i] += e[keys[i]];
	}
	let means = [];
	for (let i = 0; i < 5; i++) push(means, n > 0 ? (sums[i] * 1.0) / n : 0);
	let reason = "insufficient_evidence";
	if (n > 0) {
		if (n >= min && means[0] >= 0.98 && means[1] >= 0.95 && means[2] <= 0.01 &&
			means[3] <= 0.01 && means[4] >= 0.20)
			reason = "thresholds_met";
		else if (means[2] > 0.05 || means[0] < 0.90)
			reason = "negative_evidence";
	}
	return {
		qualificationState: reason == "thresholds_met" ? "qualified" : "insufficient",
		qualificationReason: reason,
		evidenceCount: n,
		freshAt: n == 0 ? null : win[length(win) - 1].at
	};
};

// --- probe rows / protected merge -------------------------------------------

export function probe_rows(input_arr, plan) {
	let ips = type(plan) == "object" && type(plan.selectedIps) == "array" ? plan.selectedIps : [];
	let selected = [], remaining = [], seen = {};
	for (let i = 0; i < length(input_arr); i++) {
		let row = input_arr[i];
		if (exists(seen, row.ip)) continue;
		seen[row.ip] = true;
		if (index(ips, row.ip) >= 0) push(selected, row);
		else push(remaining, row);
	}
	if (!(length(selected) == length(ips) && length(selected) > 0))
		return null;
	return { selected: selected, remaining: remaining };
};

export function merge_protected(base, protected_arr) {
	let base_arr = type(base) == "array" ? base : [];
	let mapped = map(protected_arr, p => {
		let fam = exists(p, "family") && p.family != null ? p.family :
			(index("" + p.ip, ":") >= 0 ? "ipv6" : "ipv4");
		return {
			ip: p.ip, family: fam, cfstRank: 999999, sourceCount: 0,
			sources: [exists(p, "origin") && p.origin != null ? p.origin : "protected"],
			origin: exists(p, "origin") && p.origin != null ? p.origin : "protected",
			sourceStale: false, sourceReliability: 0.5, protected: true,
			dnsAnchor: p.dnsAnchor == true || (exists(p, "origin") && p.origin == "dns-anchor"),
			anchorDomain: exists(p, "anchorDomain") ? p.anchorDomain : null,
			anchorResolver: exists(p, "anchorResolver") ? p.anchorResolver : null
		};
	});
	let all = [];
	push(all, ...base_arr);
	push(all, ...mapped);
	let out = [], by_ip = {};
	for (let i = 0; i < length(all); i++) {
		let c = all[i];
		if (exists(by_ip, c.ip)) {
			let old = by_ip[c.ip];
			if (c.protected == true) {
				old.protected = true;
				old.dnsAnchor = old.dnsAnchor == true || c.dnsAnchor == true;
				old.anchorDomain = exists(old, "anchorDomain") && old.anchorDomain != null ? old.anchorDomain : c.anchorDomain;
				old.anchorResolver = exists(old, "anchorResolver") && old.anchorResolver != null ? old.anchorResolver : c.anchorResolver;
			}
			continue;
		}
		by_ip[c.ip] = c;
		push(out, c);
	}
	return sort(out, (a, b) => {
		let sa = a.protected == true ? 0 : 1, sb = b.protected == true ? 0 : 1;
		if (sa != sb) return sa - sb;
		if (a.cfstRank != b.cfstRank) return a.cfstRank - b.cfstRank;
		return a.ip < b.ip ? -1 : (a.ip > b.ip ? 1 : 0);
	});
};

export function unique(arr) {
	let out = [], seen = {};
	for (let i = 0; i < length(arr); i++) {
		let c = arr[i];
		if (type(c) != "object" || exists(seen, c.ip)) continue;
		seen[c.ip] = true;
		push(out, c);
	}
	return out;
};

function coalesce_ps(c, key, def) {
	let v = c.probeSummary != null ? c.probeSummary[key] : null;
	return v == null ? def : v;
};

export function safe_count(arr) {
	let seen = {}, n = 0;
	for (let i = 0; i < length(arr); i++) {
		let c = arr[i];
		if (type(c) != "object" || c.eligible != true) continue;
		let total = coalesce_ps(c, "totalMs", 1e18);
		let ttfb = coalesce_ps(c, "ttfbMs", 1e18);
		let loss = coalesce_ps(c, "lossRate", coalesce(c.lossRate, 1));
		if (!(total <= 5000) || !(ttfb <= 3000) || !(loss <= 0.25)) continue;
		if (!exists(seen, c.ip)) { seen[c.ip] = true; n++; }
	}
	return n;
};

// --- state patches ------------------------------------------------------------

export function note_run(state, count, run, ctx, due, now) {
	let out = core.copy_obj(state);
	out.runCount = count;
	out.lastRunId = run;
	out.lastAuditDue = due;
	out.lastContextFingerprint = ctx;
	out.updatedAt = int(now);
	return out;
};

export function runtime_patch(state, reason, selected, expansion) {
	let out = core.copy_obj(state);
	out.lastFallbackReason = reason == "" ? null : reason;
	out.selectedK = selected;
	out.lastExpansionCount = expansion;
	out.updatedAt = int(time());
	return out;
};

export function stale_patch(state, now) {
	let out = core.copy_obj(state);
	out.qualificationState = "stale";
	out.qualificationReason = "evidence_stale";
	out.lastFallbackReason = "evidence_stale";
	out.updatedAt = int(now);
	return out;
};

export function record_audit(state, assessment, ctx, now) {
	let out = core.copy_obj(state);
	for (let k in keys(assessment)) out[k] = assessment[k];
	out.contextFingerprint = ctx;
	out.auditSequence = num(coalesce(state.auditSequence, 0), 0) + 1;
	out.lastAuditAt = assessment.freshAt;
	out.updatedAt = int(now);
	return out;
};

export function drop_first(arr) {
	return slice(arr, 1, length(arr));
};

export function audit_has(current, item) {
	if (type(item) != "object" || !exists(item, "runId")) return false;
	for (let i = 0; i < length(current); i++) {
		let e = current[i];
		if (type(e) == "object" && e.runId == item.runId) return true;
	}
	return false;
};

export function audit_append(current, item, limit) {
	let out = core.copy_arr(current);
	push(out, item);
	if (limit > 0 && length(out) > limit)
		out = slice(out, length(out) - limit, length(out));
	return out;
};

// --- full-record validation (censor gate) ------------------------------------

export function validate_full(arr, generic) {
	if (type(arr) != "array") return false;
	for (let i = 0; i < length(arr); i++) {
		let c = arr[i];
		if (type(c) != "object" || type(c.ip) != "string") return false;
		if (type(c.probes) != "array" || type(c.probeSummary) != "object") return false;
		if (!generic && c.probeSummary.probeCount != length(c.probes)) return false;
		for (let p = 0; p < length(c.probes); p++) {
			let ec = exists(c.probes[p], "errorClass") ? c.probes[p].errorClass : "";
			if (ec == "measurement_budget" || ec == "probe_infrastructure" || ec == "partial_batch")
				return false;
		}
	}
	return true;
};

export function probe_metrics(selected, probed, expansion, fallback) {
	return {
		adaptiveSelectedK: selected,
		adaptiveProbed: probed,
		adaptiveFallback: fallback,
		expansionCount: expansion
	};
};

export function fallback_metrics(reason, expansion) {
	return { adaptiveFallback: true, reason: reason, expansionCount: expansion };
};

// --- audit record -------------------------------------------------------------

function mean(a) {
	if (length(a) == 0) return null;
	let s = 0;
	for (let i = 0; i < length(a); i++) s += a[i];
	return s / (length(a) * 1.0);
};

function arr_unique_ips(arr) {
	let out = [], seen = {};
	for (let i = 0; i < length(arr); i++) {
		let c = arr[i];
		if (type(c) != "object") continue;
		if (!exists(seen, c.ip)) { seen[c.ip] = true; push(out, c.ip); }
	}
	return out;
};

function metric_pct(order, winner, topn, n, pct) {
	let raw = int((n * pct + 99) / 100.0);
	let k = raw < 1 ? 1 : raw;
	let p = slice(order, 0, k);
	let recall = index(p, winner) >= 0 ? 1 : 0;
	let top_recall = length(topn) == 0 ? 0 :
		length(filter(topn, x => index(p, x) >= 0)) * 1.0 / length(topn);
	return { selectedK: k, winnerRecall: recall, topNRecall: top_recall };
};

export function audit_record(plan, full, native, metrics, censor_reason, complete, censored) {
	let candidate_count = num(coalesce(plan.candidateCount, 0), 0);
	let actual_count = type(full) == "array" ? length(full) : 0;
	let unique_count = type(full) == "array" ? length(unique(full)) : 0;
	let candidate_ips = sort(arr_unique_ips(type(plan) == "object" && type(plan.candidates) == "array" ? plan.candidates : []));
	let probed_ips = sort(arr_unique_ips(type(full) == "array" ? full : []));

	let winner = (type(native) == "array" && length(native) > 0 && type(native[0]) == "object" && exists(native[0], "ip")) ? native[0].ip : "";
	let top_n = num(core.env("CFIP_IP_COUNT", "3"), 3);
	let topn = (type(native) == "array" ? slice(native, 0, top_n) : []);
	let topn_ips = map(topn, c => c.ip);
	let planned = type(plan) == "object" && type(plan.selectedIps) == "array" ? plan.selectedIps : [];
	let k = num(coalesce(plan.selectedK, 0), 0);

	let production_probed = arr_unique_ips(type(full) == "array" ? full : []);
	let production_selected = topn_ips;
	let metrics_obj = type(metrics) == "object" ? metrics : {};

	let inside = winner != "" && index(planned, winner) >= 0;
	let top_inside = length(topn_ips) == 0 ? 0 :
		length(filter(topn_ips, x => { return index(planned, x) >= 0; })) * 1.0 / length(topn_ips);

	let subset_safe = 0;
	let uniq_full = unique(type(full) == "array" ? full : []);
	for (let i = 0; i < length(uniq_full); i++) {
		let c = uniq_full[i];
		if (index(planned, c.ip) < 0) continue;
		if (c.eligible != true) continue;
		let total = coalesce_ps(c, "totalMs", 1e18);
		let ttfb = coalesce_ps(c, "ttfbMs", 1e18);
		let loss = exists(c, "lossRate") ? c.lossRate :
			(c.probeSummary != null ? c.probeSummary.lossRate : 1);
		if (total <= 5000 && ttfb <= 3000 && loss <= 0.25) subset_safe++;
	}
	let required = num(core.env("CFIP_IP_COUNT", "1"), 1);
	let insuff = subset_safe >= required ? 0 : 1;

	let order = type(plan) == "object" && type(plan.adaptiveOrder) == "array" ? plan.adaptiveOrder : [];
	let k25 = metric_pct(order, winner, topn_ips, candidate_count, 25);
	let k40 = metric_pct(order, winner, topn_ips, candidate_count, 40);
	let k60 = metric_pct(order, winner, topn_ips, candidate_count, 60);

	let quality = null, severe = 0;
	if (inside != true) {
		let by_ip = {};
		for (let i = 0; i < length(full); i++) {
			let c = full[i];
			if (type(c) == "object" && c.eligible == true) by_ip[c.ip] = c;
		}
		let best = winner != "" ? winner : "";
		let alt = "";
		for (let i = 0; i < length(native); i++) {
			let c = native[i];
			if (index(planned, c.ip) >= 0) { alt = c.ip; break; }
		}
		let a = by_ip[best] != null && by_ip[best].probeSummary != null ? by_ip[best].probeSummary.totalMs : null;
		let b = by_ip[alt] != null && by_ip[alt].probeSummary != null ? by_ip[alt].probeSummary.totalMs : null;
		if (j.is_num(a) && a > 0 && j.is_num(b) && b > 0) {
			let delta = b - a;
			if (delta < 0) delta = 0;
			quality = delta;
			severe = (delta >= 50 && delta >= 0.2 * a) ? 1 : 0;
		} else {
			quality = null;
			severe = 1;
		}
	}

	let savings = candidate_count > 0 ? 1 - (k * 1.0) / candidate_count : 0;
	let generic = core.env("CFIP_VALIDATION_MODE", "legacy") == "generic";

	return {
		schemaVersion: 1, fullAudit: true, auditRun: true, auditComplete: complete,
		auditCensored: censored,
		censorReason: censor_reason == "" ? null : censor_reason,
		runId: core.env("CFIP_RUN_ID", ""),
		at: num(core.env("CFIP_ADAPTIVE_NOW", "0"), 0),
		contextFingerprint: core.env("CFIP_ADAPTIVE_CONTEXT_FINGERPRINT", ""),
		candidateCount: candidate_count, actualProbeCount: actual_count,
		uniqueProbeCount: length(production_probed),
		baselineOrder: type(plan) == "object" && type(plan.baselineOrder) == "array" ? plan.baselineOrder : [],
		cfstOrder: type(plan) == "object" && type(plan.cfstOrder) == "array" ? plan.cfstOrder : [],
		adaptiveOrder: order,
		adaptivePlannedCandidates: planned,
		productionProbedCandidates: production_probed,
		nativeSelectedCandidates: production_selected,
		productionSelectedCandidates: [], finalSelectedCandidates: [], appliedCandidates: [],
		transactionApplied: false, candidateDecisionMode: null, candidateAuthority: null,
		fullNativeWinner: winner == "" ? null : winner,
		fullNativeTopN: topn_ips,
		selectedK: k, plannedK: k,
		adaptivePlannedCandidateRecall: inside ? 1 : 0,
		bestCandidateWithinK: inside,
		winnerRecall: inside ? 1 : 0, topNRecall: top_inside,
		appliedCandidateRecall: null,
		qualityDeltaUnit: "ms", qualityDeltaToFullWinner: quality, severeMiss: severe,
		subsetSafeCount: subset_safe, eligibleInsufficiency: insuff == 1,
		eligibleInsufficiencyRate: insuff, probeSavings: savings,
		measurementDurationMs: exists(metrics_obj, "measurementDurationMs") ? metrics_obj.measurementDurationMs : null,
		schedulerDurationMs: exists(metrics_obj, "schedulerDurationMs") ? metrics_obj.schedulerDurationMs : null,
		probeDurationMs: exists(metrics_obj, "probeDurationMs") ? metrics_obj.probeDurationMs : null,
		fullCandidateCount: exists(metrics_obj, "fullCandidateCount") ? metrics_obj.fullCandidateCount : candidate_count,
		actualUniqueProbeCount: exists(metrics_obj, "actualUniqueProbeCount") ? metrics_obj.actualUniqueProbeCount : length(production_probed),
		expansionCount: exists(metrics_obj, "expansionCount") ? metrics_obj.expansionCount : 0,
		fallbackUsed: exists(metrics_obj, "fallbackUsed") ? metrics_obj.fallbackUsed : false,
		effectiveAdaptiveMode: exists(metrics_obj, "effectiveAdaptiveMode") ? metrics_obj.effectiveAdaptiveMode : null,
		K25: k25, K40: k40, K60: k60,
		schedulerVersion: num(core.env("CFIP_ADAPTIVE_SCHEDULER_VERSION", "3"), 3),
		featureContractVersion: num(core.env("CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION", "1"), 1)
	};
};

// --- metrics record -----------------------------------------------------------

export function metrics_record(plan, probed, current, actual, full, planned, expansion, fallback) {
	let out = type(current) == "object" ? core.copy_obj(current) : {};
	out.schemaVersion = 1;
	out.measurementDurationMs = num(core.env("CFIP_MEASUREMENT_DURATION_MS", "0"), 0);
	out.schedulerDurationMs = num(core.env("CFIP_ADAPTIVE_SCHEDULER_DURATION_MS", "0"), 0);
	out.probeDurationMs = num(core.env("CFIP_ADAPTIVE_PROBE_DURATION_MS", "0"), 0);
	out.fullCandidateCount = full;
	out.plannedK = planned;
	out.actualUniqueProbeCount = actual;
	out.expansionCount = expansion;
	out.fallbackUsed = fallback;
	out.auditRun = core.env("CFIP_ADAPTIVE_AUDIT_DUE", "false") == "true";
	out.effectiveAdaptiveMode = core.env("CFIP_ADAPTIVE_EFFECTIVE_MODE", "off");
	out.effectiveCandidateMode = core.env("CFIP_RILL_MODE", "off");
	return out;
};

export function patch_final(audit, selected_arr, applied, mode, authority) {
	let out = core.copy_obj(audit);
	let ips = type(selected_arr) == "array" ? map(selected_arr, c => c.ip) : [];
	out.productionSelectedCandidates = ips;
	out.finalSelectedCandidates = ips;
	out.appliedCandidates = applied ? ips : [];
	out.transactionApplied = applied;
	out.candidateDecisionMode = mode;
	out.candidateAuthority = authority;
	let winner = exists(audit, "fullNativeWinner") ? audit.fullNativeWinner : null;
	out.appliedCandidateRecall = (winner != null && index(ips, winner) >= 0) ? 1 : 0;
	return out;
};

// --- status -------------------------------------------------------------------

function next_audit_count(run_count) {
	let interval = num(core.env("CFIP_ADAPTIVE_AUDIT_INTERVAL", "20"), 20);
	let quota = num(core.env("CFIP_ADAPTIVE_AUDITS_PER_INTERVAL", "1"), 1);
	if (!(interval > 0)) interval = 20;
	if (quota > interval) quota = interval;
	if (quota <= 1)
		return interval - (run_count % interval);
	for (let step = 1; step <= 2 * interval; step++) {
		let index = run_count + step - 1;
		let slot = ((index % interval) + int(index / interval)) % interval;
		if (int((slot + 1) * quota / interval) > int(slot * quota / interval))
			return step;
	}
	return null;
};

export function status(state, evidence, effective, policy) {
	let ctx = core.env("CFIP_ADAPTIVE_CONTEXT_FINGERPRINT", "");
	let now = num(core.env("CFIP_ADAPTIVE_NOW", "" + int(time())), int(time()));
	let current = window(evidence, ctx, now);
	let as = assessment(current);
	let min = num(core.env("CFIP_ADAPTIVE_MIN_EVIDENCE", "50"), 50);
	let age = num(core.env("CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS", "604800"), 604800);
	let interval = num(core.env("CFIP_ADAPTIVE_AUDIT_INTERVAL", "20"), 20);
	let quota = num(core.env("CFIP_ADAPTIVE_AUDITS_PER_INTERVAL", "1"), 1);
	let q = interval < quota ? interval : quota;
	if (q <= 0) q = 1;

	let enriched = core.copy_obj(state);
	for (let k in keys(as)) enriched[k] = as[k];
	enriched.contextFingerprint = ctx == "" ? null : ctx;
	enriched.qualificationReason = ctx == "" ? "context_unavailable" : as.qualificationReason;
	enriched.samplingRequirements = {
		minimumAudits: min,
		windowSeconds: age,
		auditsPerInterval: q,
		interval: interval,
		scheduledRunsNeeded: int((min * interval + q - 1) / q),
		averageRunsPerDayNeeded: (min * interval * 86400.0) / (age * q)
	};

	let aggregate;
	if (length(current) == 0) {
		aggregate = { available: false, reason: "insufficient" };
	} else {
		let sums = [0, 0, 0, 0, 0];
		let keys = ["winnerRecall", "topNRecall", "eligibleInsufficiencyRate", "severeMiss", "probeSavings"];
		for (let i0 = 0; i0 < length(current); i0++) {
			let e = current[i0];
			for (let i = 0; i < 5; i++) sums[i] += e[keys[i]];
		}
		aggregate = {
			available: true,
			winnerRecall: (sums[0] * 1.0) / length(current),
			topNRecall: (sums[1] * 1.0) / length(current),
			eligibleInsufficiencyRate: (sums[2] * 1.0) / length(current),
			severeMissRate: (sums[3] * 1.0) / length(current),
			estimatedProbeSavings: (sums[4] * 1.0) / length(current),
			measurementWallClockSaving: null,
			sampleCount: length(current)
		};
	}

	let last = length(current) == 0 ? null : current[length(current) - 1];
	let fresh_at = null;
	for (let i = 0; i < length(current); i++) {
		let e = current[i];
		if (fresh_at == null || e.at > fresh_at) fresh_at = e.at;
	}
	let run_count = num(coalesce(state.runCount, 0), 0);
	let next_due = next_audit_count(run_count);

	let out = core.copy_obj(enriched);
	out.requestedMode = core.env("CFIP_ADAPTIVE_MEASUREMENT_MODE", "off");
	out.effectiveMode = effective;
	out.evidenceWindowSize = length(current);
	out.evidenceFreshAt = fresh_at;
	out.available = true;
	out.partition = "native-adaptive-measurement";
	out.aggregate = aggregate;
	out.contextPolicy = policy;
	out.lastFullAudit = last;
	out.nextAuditInRuns = next_due;
	return out;
};
