// History, reward, prefix/colo priors, probe priority and action features.
// Ports the legacy JSON tool reductions in candidate-rill.sh. Pure functions; no network or
// state mutation. Imported only by the cfip-rill facade.
import * as j from "./cfip-json.uc";
import * as r from "./cfip-rill-core.uc";

let fs = require("fs");

function nums(a) { return r.nums(a); };

function max_of(a, def) {
	let n = nums(a);
	if (length(n) == 0) return def;
	let m = n[0];
	for (let x in n) if (x > m) m = x;
	return m;
};

function mean_of(a, def) {
	let n = nums(a);
	if (length(n) == 0) return def;
	let s = 0;
	for (let x in n) s += x;
	return s / (length(n) * 1.0);
};

function median_of(a) {
	let n = sort(nums(a));
	let len = length(n);
	if (len == 0) return null;
	if (len % 2 == 1) return n[(len - 1) / 2 | 0];
	return (n[len / 2 - 1] + n[len / 2]) / 2.0;
};

function p95_of(a, def) {
	let n = sort(nums(a));
	let len = length(n);
	if (len == 0) return def;
	let idx = (len * 0.95) | 0;
	if (idx > len - 1) idx = len - 1;
	return n[idx];
};

function clamp(v, lo, hi) {
	if (!r.is_num(v)) return lo;
	return v < lo ? lo : v > hi ? hi : v;
};

// legacy JSON tool n($v;$d): finite number otherwise fallback.
function n(v, def) {
	return r.is_num(v) ? v : def;
};

// ---- reward_json (cfip_rill_reward_json) -----------------------------------
function reward_from_outcome(outcome) {
	let probes = r.is_arr(outcome.probes) ? outcome.probes : [];
	let ok = [];
	for (let p in probes) if (p != null && p.success == true) push(ok, p);
	let totals = [], ttfbs = [], losses = [], throughputs = [];
	for (let p in probes) {
		push(totals, n(p.totalMs, 10000));
		push(ttfbs, n(p.ttfbMs, 10000));
		let loss = null;
		if (r.is_num(p.lossRate)) loss = p.lossRate;
		else if (r.is_num(p.candidateLossRate)) loss = p.candidateLossRate;
		push(losses, loss);
		let cand = r.is_num(p.candidateDownloadMBps) ? p.candidateDownloadMBps : 0;
		push(throughputs, n(p.downloadMBps, cand));
	}
	let okTotals = [], okTtfbs = [];
	for (let p in ok) { push(okTotals, n(p.totalMs, 10000)); push(okTtfbs, n(p.ttfbMs, 10000)); }
	let p95Total = p95_of(okTotals, 10000);

	// group_by(.domain) -> per-domain worst total/ttfb/loss
	let groups = {};
	for (let p in probes) {
		let d = p.domain == null ? "" : "" + p.domain;
		if (!exists(groups, d)) groups[d] = [];
		push(groups[d], p);
	}
	let domains = [];
	let worstTotal = -1, worstTtfb = -1, worstLoss = null;
	for (let g in groups) {
		let t = [], t2 = [], gl = [];
		for (let p in groups[g]) {
			push(t, n(p.totalMs, 10000));
			push(t2, n(p.ttfbMs, 10000));
			let loss = null;
			if (r.is_num(p.lossRate)) loss = p.lossRate;
			else if (r.is_num(p.candidateLossRate)) loss = p.candidateLossRate;
			if (loss != null) push(gl, loss);
		}
		let gt = max_of(t, 10000), gt2 = max_of(t2, 10000), glMax = length(gl) > 0 ? max_of(gl, null) : null;
		push(domains, { total: gt, ttfb: gt2, loss: glMax });
		if (gt > worstTotal) worstTotal = gt;
		if (gt2 > worstTtfb) worstTtfb = gt2;
		if (glMax != null && (worstLoss == null || glMax > worstLoss)) worstLoss = glMax;
	}
	if (worstTotal < 0) worstTotal = 10000;
	if (worstTtfb < 0) worstTtfb = 10000;
	let lossScore = worstLoss == null ? 0 : 0.20 * (1 - clamp(worstLoss, 0, 1));

	let probeCount = length(probes);
	let okCount = length(ok);
	let failRatio = probeCount > 0 ? (probeCount - okCount) * 1.0 / probeCount : 0;

	let meanTotals = mean_of(okTotals, 10000);
	let meanTtfbs = mean_of(okTtfbs, 10000);
	let meanThrough = mean_of(throughputs, 0);
	let delayed = n(outcome.delayedStability, 0.5);

	let base = 0.25
		+ 0.12 * (1 / (1 + meanTotals / 1000.0))
		+ 0.08 * (1 / (1 + p95Total / 1000.0))
		+ 0.15 * (1 / (1 + meanTtfbs / 1000.0))
		+ lossScore
		+ 0.10 * clamp(meanThrough / 100.0, 0, 1)
		+ 0.10 * clamp(delayed, 0, 1)
		- 0.15 * clamp(worstTotal / 10000.0, 0, 1)
		- 0.10 * clamp(worstTtfb / 10000.0, 0, 1);

	let dead = (probeCount > 0 && okCount == 0) || (probeCount == 0 && outcome.candidateOutcome == "failure");
	let reward = dead ? -1 : base - failRatio;

	let success = dead ? -1 : 0.25 * (1 - failRatio);
	let comp = {
		success: success,
		partialFailurePenalty: -failRatio,
		latency: 0.12 * (1 / (1 + meanTotals / 1000.0)),
		p95: 0.08 * (1 / (1 + p95Total / 1000.0)),
		ttfb: 0.15 * (1 / (1 + meanTtfbs / 1000.0)),
		loss: worstLoss == null ? null : lossScore,
		throughput: 0.10 * clamp(meanThrough / 100.0, 0, 1),
		stability: 0.10 * clamp(delayed, 0, 1),
		worstDomainPenalty: -0.15 * clamp(worstTotal / 10000.0, 0, 1) - 0.10 * clamp(worstTtfb / 10000.0, 0, 1)
	};
	return {
		reward: clamp(reward, -1, 1),
		rewardVersion: 2,
		components: comp,
		worstDomain: { totalMs: worstTotal, ttfbMs: worstTtfb, lossRate: worstLoss }
	};
};

export function cli(argv) {
	let args = r.parse_args(argv);
	let cmd = length(args.pos) > 0 ? args.pos[0] : "";

	if (cmd == "reward") {
		let outcome = r.load_input(length(args.pos) > 1 ? args.pos[1] : null);
		if (outcome == null) outcome = {};
		j.emit(reward_from_outcome(outcome));
		return 0;
	}

	return null;
};

export const reward_json = reward_from_outcome;
