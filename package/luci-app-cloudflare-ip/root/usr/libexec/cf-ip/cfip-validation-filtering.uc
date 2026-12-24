// Smart filtering JSON operations: probe summaries, protected injection,
// shortlisting, anchor colos, review confidence and flaky ranking. Ports the
// inline legacy filters from validation-targets.sh faithfully.
import * as j from "./cfip-json.uc";
import * as c from "./cfip-validation-common.uc";

let fs = require("fs");

const BIG = 1e18;

function index_by_ip(list, ip) {
	for (let i = 0; i < length(list); i++)
		if (type(list[i]) == "object" && list[i].ip == ip) return i;
	return -1;
};

function cmp(a, b) {
	if (a < b) return -1;
	if (a > b) return 1;
	return 0;
};

// Insertion sort by a key array of comparable scalars.
function sort_by_keys(arr, keyfn) {
	for (let i = 1; i < length(arr); i++) {
		let cur = arr[i], k = keyfn(cur);
		let j = i - 1;
		while (j >= 0) {
			let kj = keyfn(arr[j]);
			let move = false;
			for (let d = 0; d < length(k); d++) {
				let cc = cmp(kj[d], k[d]);
				if (cc < 0) { move = false; break; }
				if (cc > 0) { move = true; break; }
				if (d == length(k) - 1) move = false;
			}
			if (!move) break;
			arr[j + 1] = arr[j];
			j--;
		}
		arr[j + 1] = cur;
	}
	return arr;
};

function colos_of(rec) {
	let cols = c.coalesce_get(rec, "colos", []);
	let colo = c.coalesce_get(rec, "colo", null);
	if (colo != null) { cols = slice(cols, 0, length(cols)); push(cols, colo); }
	let out = [];
	for (let x in cols) push(out, c.upper("" + x));
	return c.unique_sorted(out);
};

// {successCount,probeCount,connectMs,tlsMs,ttfbMs,totalMs,worstTotalMs,worstTtfbMs,failureRate,validator}
export function probe_summary(stdin) {
	let a = stdin == null ? {} : stdin;
	let targetCount = c.coalesce_get(a, "targetCount", c.coalesce_get(a, "probeCount", 0));
	let successCount = c.coalesce_get(a, "successCount", 0);
	let failureRate = targetCount > 0 ? ((targetCount - successCount) * 1.0 / targetCount) : 1;
	return { emit: {
		successCount: successCount,
		probeCount: targetCount,
		connectMs: c.coalesce_get(a, "connectMs", 0),
		tlsMs: c.coalesce_get(a, "tlsMs", 0),
		ttfbMs: c.coalesce_get(a, "ttfbMs", 0),
		totalMs: c.coalesce_get(a, "totalMs", 0),
		worstTotalMs: c.coalesce_get(a, "totalMs", 0),
		worstTtfbMs: c.coalesce_get(a, "ttfbMs", 0),
		failureRate: failureRate,
		validator: "multi-target"
	} };
};

// Candidate record: $c + {eligible,colo,colos,probes,probeSummary,targetResults}.
export function candidate_record(args) {
	let cand = c.argv_json(args[0]) || {};
	let agg = c.argv_json(args[1]) || {};
	let summary = c.argv_json(args[2]) || {};
	let eligible = args[3] == "true";
	let out = c.copy_obj(cand);
	out.eligible = eligible;
	out.colo = c.coalesce_get(agg, "colo", null);
	out.colos = c.coalesce_get(agg, "colos", []);
	out.probes = [agg];
	out.probeSummary = summary;
	out.targetResults = c.coalesce_get(agg, "targetResults", []);
	return { emit: out };
};

// Slurp per-candidate result files, keep objects with an ip, dedupe first.
export function coarse_merge(args) {
	let out = [], seen = {};
	for (let path in args) {
		let rec = c.read_file_json(path);
		if (rec == null || type(rec) != "object" || !exists(rec, "ip")) continue;
		if (exists(seen, rec.ip)) continue;
		seen[rec.ip] = true;
		push(out, rec);
	}
	return { emit: out };
};

function is_v6(ip) { return index("" + ip, ":") >= 0; }

// Inject protected/anchor candidates ahead of the normal budget.
export function inject_protected(stdin, args) {
	let cur = type(stdin) == "array" ? stdin : [];
	let prot = c.argv_json(args[0]) || [];
	let budget = +(args[1] == null ? 128 : args[1]);
	let normalized = [];
	for (let p in prot) {
		let origin = c.coalesce_get(p, "origin", "protected");
		let family = c.coalesce_get(p, "family", is_v6(p.ip) ? "ipv6" : "ipv4");
		push(normalized, {
			ip: p.ip, family: family, origin: origin, sources: [origin],
			sourceClass: origin, sourceCount: 0, stale: false, protected: true,
			dnsAnchor: c.coalesce_get(p, "dnsAnchor", origin == "dns-anchor"),
			anchorDomain: c.coalesce_get(p, "anchorDomain", null),
			anchorResolver: c.coalesce_get(p, "anchorResolver", null)
		});
	}
	let merged = [];
	for (let cnd in cur) {
		let hit = index_by_ip(normalized, cnd.ip);
		if (hit >= 0) {
			let incoming = normalized[hit];
			let copy = c.copy_obj(cnd);
			if (incoming.protected == true) {
				copy.protected = true;
				copy.dnsAnchor = copy.dnsAnchor == true || incoming.dnsAnchor == true;
				if (copy.anchorDomain == null) copy.anchorDomain = incoming.anchorDomain;
				if (copy.anchorResolver == null) copy.anchorResolver = incoming.anchorResolver;
			}
			let mi = index_by_ip(merged, cnd.ip);
			if (mi >= 0) merged[mi] = copy; else push(merged, copy);
		} else {
			push(merged, cnd);
		}
	}
	for (let cnd in normalized) {
		if (index_by_ip(merged, cnd.ip) < 0) push(merged, cnd);
	}
	let prot_ips = {};
	for (let p in prot) prot_ips[p.ip] = true;
	for (let i = 0; i < length(merged); i++) {
		if (type(merged[i]) == "object" && exists(prot_ips, merged[i].ip)) {
			let copy = c.copy_obj(merged[i]);
			copy.protected = true;
			merged[i] = copy;
		}
	}
	let p = [], n = [];
	for (let cnd in merged) {
		if (type(cnd) == "object" && cnd.protected == true) push(p, cnd);
		else push(n, cnd);
	}
	let normalBudget = budget - length(p);
	if (normalBudget < 0) normalBudget = 0;
	return { emit: c.arr_concat(p, slice(n, 0, normalBudget)) };
};

// Shortlist eligible candidates: protected, in-window colo, latency, ttfb, ip.
export function select_shortlist(stdin, args) {
	let size = +(args[0] == null ? 12 : args[0]);
	let cols = c.argv_json(args[1]);
	if (type(cols) != "array") cols = [];
	let elig = [];
	for (let rec in type(stdin) == "array" ? stdin : []) {
		if (type(rec) == "object" && rec.eligible == true) push(elig, rec);
	}
	let wms = function(rec) {
		return c.coalesce_get(rec, "probeSummary.worstTotalMs", c.coalesce_get(rec, "probeSummary.totalMs", BIG));
	};
	let best = BIG;
	for (let rec in elig) {
		let w = wms(rec);
		if (w < best) best = w;
	}
	let win = best >= BIG ? BIG : (best * 1.15 + 30);
	let decorated = [];
	for (let rec in elig) {
		let cs = colos_of(rec);
		let match = false;
		if (length(cols) > 0) {
			for (let ac in cols) {
				let u = c.upper("" + ac);
				for (let x in cs) if (x == u) { match = true; break; }
				if (match) break;
			}
		}
		push(decorated, {
			rec: rec, wms: wms(rec), match: match,
			protected: rec.protected == true, inwin: wms(rec) <= win,
			ttfb: c.coalesce_get(rec, "probeSummary.ttfbMs", BIG), ip: rec.ip
		});
	}
	let keyfn = function(d) {
		return [d.protected ? 0 : 1, d.inwin ? 0 : 1, d.match ? 0 : 1, d.wms, d.ttfb, d.ip];
	};
	decorated = sort_by_keys(decorated, keyfn);
	let out = [];
	for (let d in slice(decorated, 0, size)) push(out, d.ip);
	return { emit: out };
};

// Eligible DNS Anchor colos observed this round.
export function anchor_colos(stdin) {
	let out = [];
	for (let rec in type(stdin) == "array" ? stdin : []) {
		if (type(rec) != "object" || rec.eligible != true) continue;
		let isAnchor = rec.origin == "dns-anchor" || rec.dnsAnchor == true || exists(rec, "anchorDomain") && rec.anchorDomain != null;
		if (!isAnchor) continue;
		for (let x in colos_of(rec)) push(out, x);
	}
	return { emit: c.unique_sorted(out) };
};

// Find the first coarse candidate carrying the requested ip.
export function review_find(args) {
	let list = c.read_file_json(args[0]) || [];
	let want = args[1] || "";
	for (let rec in type(list) == "array" ? list : []) {
		if (type(rec) == "object" && rec.ip == want) return { emit: rec };
	}
	return { emit: null };
};

// Initial samples array: [.probes[0]].
export function review_samples_init(stdin) {
	let probes = c.coalesce_get(stdin, "probes", []);
	let first = length(probes) > 0 ? probes[0] : null;
	return { emit: [first] };
};

// Append one extra probe aggregate to the samples array.
export function review_samples_push(stdin, args) {
	let arr = type(stdin) == "array" ? stdin : [];
	return { emit: c.arr_push(arr, c.argv_json(args[0])) };
};

// Partial-budget review record (low confidence, unreviewed).
export function review_partial(args) {
	let cand = c.argv_json(args[0]) || {};
	let samples = c.argv_json(args[1]) || [];
	let ratio = +args[2], extra = +args[3], done = +args[4];
	let okn = 0;
	for (let s in samples) if (type(s) == "object" && s.success == true) okn++;
	let n = length(samples);
	let failureRate = n > 0 ? ((n - okn) * 1.0 / n) : 1;
	let worstTotal = c.max_field(samples, "totalMs");
	let eligible = cand.eligible == true;
	let out = c.copy_obj(cand);
	out.eligible = eligible;
	out.reviewed = false;
	out.lowConfidence = true;
	out.selectionState = eligible ? "low_confidence" : "coarse_failed";
	out.review = {
		sampleCount: n, requestedExtra: extra, extraProbes: done,
		successCount: okn, flaky: null, threshold: ratio,
		errorClass: "review_budget_skipped", partialSamples: slice(samples, 1, n)
	};
	out.probes = samples;
	let ps = c.coalesce_get(cand, "probeSummary", {});
	out.probeSummary = c.copy_obj(ps);
	out.probeSummary.failureRate = failureRate;
	out.probeSummary.worstTotalMs = worstTotal;
	out.probeSummary.stable = false;
	out.probeSummary.flaky = null;
	out.probeSummary.lowConfidence = true;
	out.probeSummary.validator = "multi-target";
	return { emit: out };
};

// Full review record with medians, spread and flaky classification.
export function review_full(args) {
	let cand = c.argv_json(args[0]) || {};
	let samples = c.argv_json(args[1]) || [];
	let ratio = +args[2], extra = +args[3];
	let ok = [], okn = 0;
	for (let s in samples) {
		if (type(s) == "object" && s.success == true) { push(ok, s); okn++; }
	}
	let n = length(samples);
	let mc = c.median_field(ok, "connectMs");
	let mt = c.median_field(ok, "tlsMs");
	let mtt = c.median_field(ok, "ttfbMs");
	let mtotal = c.median_field(ok, "totalMs");
	let totals = [];
	for (let s in samples) push(totals, c.coalesce_get(s, "totalMs", 0));
	let sortedTotals = sort(totals);
	let spreadAbs = n > 0 ? (c.max_field(samples, "totalMs") - (length(sortedTotals) > 0 ? sortedTotals[0] : 0)) : 0;
	let spread = (mtotal != null && mtotal > 0) ? (spreadAbs * 1.0 / mtotal) : 0;
	let allOk = okn == n && okn > 0;
	let unstable = spread > ratio;
	let flaky = (allOk && unstable) || (!allOk);
	let worstTotal = c.max_field(samples, "totalMs");
	let worstTtfb = c.max_field(samples, "ttfbMs");
	let failureRate = n > 0 ? ((n - okn) * 1.0 / n) : 1;
	let errClass = null;
	if (!allOk) {
		errClass = "review_failed";
		for (let s in samples) {
			if (type(s) == "object" && s.success != true && s.errorClass != null) { errClass = s.errorClass; break; }
		}
	}
	let out = c.copy_obj(cand);
	out.eligible = allOk;
	out.reviewed = true;
	out.lowConfidence = false;
	out.selectionState = allOk ? "reviewed" : "review_failed";
	out.review = {
		sampleCount: n, extraProbes: extra, successCount: okn,
		median: { connectMs: mc, tlsMs: mt, ttfbMs: mtt, totalMs: mtotal },
		worst: { totalMs: worstTotal, ttfbMs: worstTtfb },
		failureRate: failureRate, spreadRatio: spread, flaky: flaky, unstable: unstable,
		threshold: ratio, errorClass: errClass
	};
	out.probes = samples;
	let cps = c.coalesce_get(cand, "probeSummary", {});
	out.probeSummary = {
		successCount: allOk ? (c.coalesce_get(cps, "successCount", okn)) : 0,
		probeCount: c.coalesce_get(cps, "probeCount", 0),
		connectMs: mc, tlsMs: mt, ttfbMs: mtt, totalMs: mtotal,
		worstTotalMs: worstTotal, worstTtfbMs: worstTtfb,
		failureRate: failureRate, flaky: flaky,
		stable: allOk && flaky != true, lowConfidence: false, validator: "multi-target"
	};
	return { emit: out };
};

// Merge reviewed records back onto the coarse survivor set.
export function review_finalize(stdin, args) {
	let coarse = type(stdin) == "array" ? stdin : [];
	let rv = c.argv_json(args[0]) || [];
	let reviewed_ips = {};
	for (let r in rv) reviewed_ips[r.ip] = true;
	let kept = [];
	for (let rec in coarse) {
		if (type(rec) != "object") continue;
		if (exists(reviewed_ips, rec.ip)) continue;
		let copy = c.copy_obj(rec);
		if (copy.eligible == true) {
			copy.reviewed = false;
			copy.lowConfidence = true;
			copy.selectionState = "unreviewed";
			let ps = c.copy_obj(c.coalesce_get(rec, "probeSummary", {}));
			ps.stable = false;
			ps.lowConfidence = true;
			copy.probeSummary = ps;
		} else {
			copy.reviewed = false;
			copy.lowConfidence = true;
			copy.selectionState = "coarse_failed";
		}
		push(kept, copy);
	}
	let merged = c.arr_concat(kept, rv);
	let state_rank = function(rec) {
		if (rec.selectionState == "reviewed") return 0;
		if (rec.selectionState == "low_confidence" || rec.selectionState == "unreviewed") return 1;
		return 2;
	};
	let keyfn = function(rec) {
		return [state_rank(rec), c.coalesce_get(rec, "probeSummary.totalMs", BIG), rec.ip];
	};
	merged = sort_by_keys(merged, keyfn);
	return { emit: merged };
};

// Flaky penalty: ranking eligibility, reviewed flags, stable/flaky summary.
export function flaky_penalty(stdin) {
	let arr = type(stdin) == "array" ? stdin : [];
	let out = [];
	for (let rec in arr) {
		let copy = c.copy_obj(rec);
		copy.rankingEligible = rec.eligible == true;
		copy.reviewed = rec.reviewed == true;
		copy.lowConfidence = rec.lowConfidence == true || rec.reviewed != true;
		let ps = c.copy_obj(c.coalesce_get(rec, "probeSummary", {}));
		let review = c.coalesce_get(rec, "review", null);
		let reviewFlaky = type(review) == "object" && review.flaky == true;
		ps.stable = rec.reviewed == true && reviewFlaky != true;
		ps.flaky = reviewFlaky;
		ps.lowConfidence = copy.lowConfidence;
		copy.probeSummary = ps;
		push(out, copy);
	}
	let rank = function(rec) {
		if (rec.eligible != true) return 3;
		if (rec.selectionState == "reviewed") return rec.review != null && rec.review.flaky == true ? 1 : 0;
		if (rec.selectionState == "low_confidence" || rec.selectionState == "unreviewed") return 2;
		return 3;
	};
	let keyfn = function(rec) {
		return [rank(rec), c.coalesce_get(rec, "probeSummary.totalMs", BIG),
			c.coalesce_get(rec, "probeSummary.ttfbMs", BIG), rec.ip];
	};
	out = sort_by_keys(out, keyfn);
	return { emit: out };
};
