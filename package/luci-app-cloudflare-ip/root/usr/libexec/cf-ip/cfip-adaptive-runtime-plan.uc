// Adaptive scheduler orders, plan selection, exploration and ranked fill.
// Ported from the legacy filters in adaptive-measurement.sh; thresholds, default
// ratios and ordering rules are unchanged.
import * as j from "./cfip-json.uc";
import * as core from "./cfip-core.uc";

export function num(v, def) {
	return core.to_num(v, def);
};

function to_str(v) {
	return core.to_str(v);
};

export function dedup_ip(arr) {
	let out = [], seen = {};
	for (let i = 0; i < length(arr); i++) {
		let c = arr[i];
		if (type(c) != "object") continue;
		if (exists(seen, c.ip)) continue;
		seen[c.ip] = true;
		push(out, c);
	}
	return out;
};

function fresh(x, now) {
	return j.is_num(x) && x > 0 && x <= now && x >= (now - 604800);
};

function reliability(hist, now) {
	if (type(hist) != "object") return 0;
	if (!fresh(hist.lastSeen, now)) return 0;
	return (core.coalesce(hist.successRate, 0.5) - 0.5);
};

function reduce_sum(a) {
	let s = 0;
	for (let i = 0; i < length(a); i++) s += a[i];
	return s;
};

function parse_hex(s) {
	let v = 0;
	for (let i = 0; i < length(s); i++) {
		let ch = ord(substr(s, i, 1));
		let d = ch >= 48 && ch <= 57 ? ch - 48 :
			ch >= 97 && ch <= 102 ? ch - 87 : ch >= 65 && ch <= 70 ? ch - 55 : 0;
		v = v * 16 + d;
	}
	return v;
};

function max(a, b) { return a > b ? a : b; };
function min3(a, b, d) { return a < b ? (a < d ? a : d) : (b < d ? b : d); };

function first_ip(arr, pred) {
	for (let i = 0; i < length(arr); i++)
		if (pred(arr[i])) return arr[i].ip;
	return null;
};

function merge_unique(a, b) {
	let out = [], seen = {};
	for (let i = 0; i < length(a); i++) {
		if (!exists(seen, a[i])) { seen[a[i]] = true; push(out, a[i]); }
	}
	for (let i = 0; i < length(b); i++) {
		if (!exists(seen, b[i])) { seen[b[i]] = true; push(out, b[i]); }
	}
	return out;
};

// --- orders -----------------------------------------------------------------

export function build_orders(input_arr, now) {
	let raw = map(input_arr, c => {
		let candidate_id = exists(c, "candidateId") && c.candidateId != null ? c.candidateId :
			(c.protected == true ? "protected:" + to_str(c.ip) : "cfst:" + to_str(c.ip));
		return {
			candidateId: candidate_id,
			ip: to_str(c.ip),
			family: exists(c, "family") && c.family != null ? c.family : "unknown",
			cfstRank: core.to_num(core.coalesce(c.cfstRank, 999999), 999999),
			sourceCount: core.to_num(core.coalesce(c.sourceCount, 0), 0),
			sources: type(c.sources) == "array" ? c.sources : [],
			origin: exists(c, "origin") && c.origin != null ? c.origin : "unknown",
			sourceStale: c.sourceStale == true,
			sourceReliability: core.to_num(core.coalesce(c.sourceReliability, 0.5), 0.5),
			historyMedianTotalMs: exists(c, "historyMedianTotalMs") ? c.historyMedianTotalMs : null,
			historyP95TotalMs: exists(c, "historyP95TotalMs") ? c.historyP95TotalMs : null,
			historyEWMA: exists(c, "historyEWMA") ? c.historyEWMA : null,
			historyConsecutiveFailures: core.to_num(core.coalesce(c.historyConsecutiveFailures, 0), 0),
			historyLastSeen: core.to_num(core.coalesce(c.historyLastSeen, 0), 0),
			historyLastSuccess: core.to_num(core.coalesce(c.historyLastSuccess, 0), 0),
			prefixHistory: exists(c, "prefixHistory") ? c.prefixHistory : null,
			coloHistory: exists(c, "coloHistory") ? c.coloHistory : null,
			previousWinner: c.previousWinner == true,
			protected: c.protected == true,
			dnsAnchor: c.dnsAnchor == true,
			anchorDomain: exists(c, "anchorDomain") ? c.anchorDomain : null,
			anchorResolver: exists(c, "anchorResolver") ? c.anchorResolver : null
		};
	});
	let c = dedup_ip(raw);

	let cfst_copy = [];
	push(cfst_copy, ...c);
	let cfst = sort(cfst_copy, (a, b) => {
		if (a.cfstRank != b.cfstRank) return a.cfstRank - b.cfstRank;
		return a.ip < b.ip ? -1 : (a.ip > b.ip ? 1 : 0);
	});

	let scored = map(c, x => {
		let latency_pool = [];
		let lat_keys = ["historyEWMA", "historyEWMA", "historyMedianTotalMs", "historyP95TotalMs"];
		for (let k = 0; k < length(lat_keys); k++)
			if (j.is_num(x[lat_keys[k]]) && x[lat_keys[k]] > 0)
				push(latency_pool, x[lat_keys[k]]);
		let ms = length(latency_pool) > 0 ? (reduce_sum(latency_pool) * 1.0) / length(latency_pool) : null;
		let recent = fresh(x.historyLastSuccess, now) ? ms : null;
		let score =
			40 / (1 + x.cfstRank / 4.0) +
			(recent != null ? 60 * (500.0 / (500.0 + recent) - 0.5) : 0) +
			8 * reliability(x.prefixHistory, now) + 4 * reliability(x.coloHistory, now) +
			8 * x.sourceReliability + (x.sourceStale ? 0 : 2) +
			(x.previousWinner ? 5 : 0) -
			(fresh(x.historyLastSeen, now) ? 10 * x.historyConsecutiveFailures : 0);
		let out = {};
		for (let k in keys(x)) out[k] = x[k];
		out.hasRecentLatency = recent != null;
		out.adaptiveScore = score;
		return out;
	});

	let adaptive = sort(scored, (a, b) => {
		if (a.adaptiveScore != b.adaptiveScore) return a.adaptiveScore > b.adaptiveScore ? -1 : 1;
		if (a.cfstRank != b.cfstRank) return a.cfstRank - b.cfstRank;
		return a.ip < b.ip ? -1 : (a.ip > b.ip ? 1 : 0);
	});

	return {
		schemaVersion: 1,
		schedulerVersion: num(core.env("CFIP_ADAPTIVE_SCHEDULER_VERSION", "3"), 3),
		featureContractVersion: num(core.env("CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION", "1"), 1),
		candidateCount: length(c),
		baselineOrder: map(c, x => x.ip),
		cfstOrder: map(cfst, x => x.ip),
		adaptiveOrder: map(adaptive, x => x.ip),
		candidates: c,
		scoredCandidates: adaptive
	};
};

// --- plan selection ----------------------------------------------------------

export function build_plan(orders, now) {
	let c = orders.candidates;
	let n = length(c);
	let ratio = num(core.env("CFIP_ADAPTIVE_TARGET_RATIO_PERCENT", "25"), 25);
	let min_k = num(core.env("CFIP_ADAPTIVE_MIN_PROBE_COUNT", "8"), 8);
	let max_k = num(core.env("CFIP_ADAPTIVE_MAX_PROBE_COUNT", "60"), 60);
	let explore_ratio = num(core.env("CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT", "10"), 10);
	let required = num(core.env("CFIP_IP_COUNT", "1"), 1);
	if (!(ratio >= 0)) ratio = 25;
	if (!(min_k >= 1)) min_k = 8;
	if (!(max_k >= 1)) max_k = 60;
	if (!(explore_ratio >= 0)) explore_ratio = 10;

	let ceil_ratio = int((n * ratio + 99) / 100.0);
	let v = max(required, max(ceil_ratio, min_k));
	let k = min3(v, n, max_k);
	if (k < required) k = required;
	if (k > n) k = n;

	// Widen small cold pools while retaining at least 20% potential savings.
	if (n > k && n <= 32 && k >= 8) {
		let recent = 0;
		let scored = type(orders.scoredCandidates) == "array" ? orders.scoredCandidates : [];
		for (let i = 0; i < length(scored); i++)
			if (scored[i].hasRecentLatency == true) recent++;
		if (recent * 2 < orders.candidateCount) {
			let wider = int(n * 4 / 5);
			if (wider > max_k) wider = max_k;
			if (wider > k) k = wider;
		}
	}

	let protected_ips = [];
	for (let i = 0; i < length(c); i++)
		if (c[i].protected == true) push(protected_ips, c[i].ip);
	let protected_count = length(protected_ips);
	let max_allowed = max_k;
	if (max_allowed > n) max_allowed = n;

	let planned_k = k;
	if (protected_count > max_allowed) {
		let unplaced = slice(protected_ips, max_allowed, length(protected_ips));
		return {
			schemaVersion: 1, success: false, error: "protected_candidates_unplaced",
			plannedK: planned_k, requestedK: planned_k, maxProbeCount: max_k,
			effectiveMax: max_allowed, protectedCount: protected_count,
			protectedUnplaced: unplaced, selectedIps: [], candidateCount: orders.candidateCount
		};
	}
	let expanded = false;
	if (protected_count > k) {
		k = protected_count;
		expanded = true;
	}

	let anchors = expanded ? protected_ips : [];
	let prev = first_ip(orders.scoredCandidates, x => x.previousWinner == true);
	if (prev != null) anchors = merge_unique(anchors, [prev]);

	if (core.env("CFIP_IP_TYPE", "ipv4") == "both") {
		let fams = ["ipv4", "ipv6"];
		for (let fi = 0; fi < length(fams); fi++) {
			let fam = fams[fi];
			let ip = first_ip(orders.scoredCandidates, x => x.family == fam);
			if (ip != null) anchors = merge_unique(anchors, [ip]);
		}
	}

	let source_set = [], seen_s = {};
	for (let i = 0; i < length(orders.scoredCandidates); i++) {
		let srcs = orders.scoredCandidates[i].sources;
		if (type(srcs) != "array") continue;
		for (let s = 0; s < length(srcs); s++) {
			if (!exists(seen_s, srcs[s])) { seen_s[srcs[s]] = true; push(source_set, srcs[s]); }
		}
	}
	source_set = sort(source_set);
	for (let i = 0; i < length(source_set); i++) {
		let ip = first_ip(orders.scoredCandidates, x => type(x.sources) == "array" && index(x.sources, source_set[i]) >= 0);
		if (ip != null) anchors = merge_unique(anchors, [ip]);
	}

	if (length(orders.baselineOrder) > 0)
		anchors = merge_unique(anchors, [orders.baselineOrder[0]]);

	if (protected_count > 0)
		anchors = merge_unique(protected_ips, anchors);

	let run_sequence = num(core.env("CFIP_ADAPTIVE_RUN_SEQUENCE", "0"), 0);
	if (!(run_sequence >= 0)) run_sequence = 0;
	let seed = core.coalesce(core.env("CFIP_ADAPTIVE_CONTEXT_FINGERPRINT", "none"), "none") + ":" + sprintf("%d", run_sequence);
	let hash = j.sha256_hex(seed);
	let rotation = int(parse_hex(substr(hash, 0, 8)));
	let boundary = int(parse_hex(substr(hash, 8, 8))) % 2;

	let explore_count = int((k * explore_ratio + 99) / 100.0);
	let free_slots = k - length(anchors);
	if (explore_count > free_slots) explore_count = free_slots;
	if (explore_count < 0 || k == n) explore_count = 0;

	let tail = reverse(orders.adaptiveOrder);
	let free = filter(tail, x => index(anchors, x) < 0);
	let pool_len = max(0, length(tail) - k + explore_count);
	let pool = slice(free, 0, pool_len);

	let scored_by_ip = {};
	for (let i = 0; i < length(orders.scoredCandidates); i++)
		scored_by_ip[orders.scoredCandidates[i].ip] = orders.scoredCandidates[i].adaptiveScore;

	let offset = rotation;
	if (explore_count == 1 && boundary == 1 && length(free) > length(pool) && length(pool) > 0) {
		let next = scored_by_ip[free[length(pool)]];
		let last = scored_by_ip[pool[length(pool) - 1]];
		if (next != null && last != null && (next - last) <= 1)
			offset = length(pool) - 1;
	}

	let exploration = [];
	if (length(pool) > 0 && explore_count != 0) {
		let take = min(explore_count, length(pool));
		for (let i = 0; i < take; i++)
			push(exploration, pool[(offset + i) % length(pool)]);
	}

	let by_ip = {};
	for (let i = 0; i < length(c); i++) by_ip[c[i].ip] = c[i];
	function stratum(cand) {
		let srcs = type(cand.sources) == "array" ? cand.sources : [];
		let hit = false;
		for (let s = 0; s < length(srcs); s++) {
			let v = core.lower("" + srcs[s]);
			if (index(v, "rill") >= 0 || index(v, "recommend") >= 0 || index(v, "explor") >= 0) { hit = true; break; }
		}
		if (hit) return "rill";
		let first = type(srcs) == "array" && length(srcs) > 0 ? srcs[0] :
			(exists(cand, "origin") && cand.origin != null ? cand.origin : "cfst");
		return core.lower("" + first);
	}
	let groups = {};
	let group_order = [];
	for (let i = 0; i < length(orders.adaptiveOrder); i++) {
		let ip = orders.adaptiveOrder[i];
		if (index(anchors, ip) >= 0 || index(exploration, ip) >= 0) continue;
		let cand = by_ip[ip];
		if (cand == null) continue;
		let g = stratum(cand);
		if (!exists(groups, g)) { groups[g] = []; push(group_order, g); }
		push(groups[g], cand);
	}
	group_order = sort(group_order, (a, b) => a < b ? -1 : (a > b ? 1 : 0));
	let max_len = 0;
	for (let gi = 0; gi < length(group_order); gi++)
		max_len = max(max_len, length(groups[group_order[gi]]));
	let ranked_fill = [];
	for (let i = 0; i < max_len; i++) {
		for (let gi = 0; gi < length(group_order); gi++) {
			let row = groups[group_order[gi]][i];
			if (row != null) push(ranked_fill, row.ip);
		}
	}

	let selected = slice(merge_unique(merge_unique(merge_unique(protected_ips, anchors), exploration), ranked_fill), 0, k);
	let selected_set = {};
	for (let i = 0; i < length(selected); i++) selected_set[selected[i]] = true;
	let remaining = filter(c, x => !exists(selected_set, x.ip));

	let plan = core.copy_obj(orders);
	plan.success = true;
	plan.selectedK = k;
	plan.plannedK = planned_k;
	plan.selectedIps = selected;
	plan.remainingCandidates = remaining;
	plan.mandatoryAnchorIps = anchors;
	plan.protectedIps = protected_ips;
	plan.protectedCount = protected_count;
	plan.protectedExpanded = expanded;
	plan.protectedUnplaced = [];
	plan.explorationIps = exploration;
	plan.rankedFillIps = ranked_fill;
	plan.explorationOffset = rotation;
	plan.runSequence = run_sequence;
	plan.effectiveMode = core.env("CFIP_ADAPTIVE_EFFECTIVE_MODE", "shadow");
	plan.targetRatioPercent = ratio;
	plan.minProbeCount = min_k;
	plan.maxProbeCount = max_k;
	plan.mandatoryAnchors = anchors;
	return plan;
};

