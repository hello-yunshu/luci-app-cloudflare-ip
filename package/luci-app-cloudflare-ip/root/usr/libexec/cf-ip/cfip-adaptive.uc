// Adaptive measurement state, evidence window, qualification and audit helpers.
import * as j from "./cfip-json.uc";
import * as core from "./cfip-core.uc";

let fs = require("fs");

// legacy JSON tool integer division yields an integer when the quotient is whole; mirror that
// so JSON numbers keep the same type as the legacy legacy JSON tool implementation.
function json_div(a, b) {
	let v = (a * 1.0) / b;
	let i = int(v);
	if (v == i) return i;
	return v;
}

export function byte_name_list(s) {
	let raw = join(",", []); // placeholder to keep ucode simple
	// Replace comma/space/tab/newline with spaces, split, lowercase, unique.
	let b = [];
	for (let i = 0; i < length(s); i++) {
		let c = ord(substr(s, i, 1));
		if (c == 44 || c == 32 || (c >= 9 && c <= 13)) c = 32;
		push(b, c);
	}
	let txt = "";
	for (let c in b) txt += chr(c);
	let out = [];
	for (let w in core.split_literal(txt, " ")) {
		if (w == "") continue;
		push(out, core.lower(w));
	}
	return core.unique_sorted(out);
};

export function adaptive_context_fingerprint(c, val) {
	let domains_src = val.target_domains != "" ? val.target_domains : val.context_key;
	let domains = byte_name_list(domains_src);
	let targets = val.fingerprint;
	let colo = byte_name_list(c.CFIP_SPEEDTEST_CFCOLO);
	let sources = byte_name_list(c.CFIP_BUILTIN_SOURCES);
	if (length(domains) == 0 && targets == "")
		return "";
	let payload = {
		version: 2,
		domains: domains,
		targets: targets,
		resolver: val.resolver,
		validationMode: val.mode,
		family: c.CFIP_IP_TYPE,
		protocol: c.CFIP_SPEEDTEST_PROTOCOL,
		colo: colo,
		bypass: c.CFIP_BYPASS_PROXY,
		sources: sources,
		policy: c.CFIP_SOURCE_POLICY,
		count: c.CFIP_IP_COUNT,
		budget: c.CFIP_CANDIDATE_BUDGET,
		top: c.CFIP_PROBE_TOP_COUNT,
		timeout: c.CFIP_PROBE_TIMEOUT,
		ratio: c.CFIP_ADAPTIVE_TARGET_RATIO_PERCENT,
		explore: c.CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT,
		min: c.CFIP_ADAPTIVE_MIN_PROBE_COUNT,
		max: c.CFIP_ADAPTIVE_MAX_PROBE_COUNT,
		batch: c.CFIP_ADAPTIVE_EXPANSION_BATCH_SIZE
	};
	return j.sha256_hex(j.json_compact(payload, true));
};

export function adaptive_default_state(now, c, status_dir) {
	return {
		schemaVersion: 1, requestedMode: "shadow", effectiveMode: "shadow",
		qualificationState: "insufficient", qualificationReason: "no_eligible_audit_evidence",
		evidenceCount: 0, freshAt: null, contextFingerprint: null, lastContextFingerprint: null,
		schedulerVersion: core.to_num(c.CFIP_ADAPTIVE_SCHEDULER_VERSION, 3),
		featureContractVersion: core.to_num(c.CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION, 1),
		targetRatioPercent: 25, minProbeCount: 8, explorationRatioPercent: 10,
		selectedK: 0, lastRunId: null, runCount: 0, auditSequence: 0,
		lastAuditAt: null, lastAuditDue: false, lastFallbackReason: null,
		lastExpansionCount: 0, updatedAt: int(now)
	};
};

export function adaptive_persisted_state(now, c, status_dir) {
	let file = core.env("CFIP_ADAPTIVE_STATE_FILE", status_dir + "/adaptive-measurement-state.json");
	let r = j.read(file, { type: "object" });
	if (r.ok && r.value.schemaVersion == 1 && r.value.schedulerVersion == core.to_num(c.CFIP_ADAPTIVE_SCHEDULER_VERSION, 3))
		return r.value;
	return adaptive_default_state(now, c, status_dir);
};

export function has_meaningful_text(s) {
	if (type(s) != "string") return false;
	for (let i = 0; i < length(s); i++)
		if (ord(substr(s, i, 1)) > 32) return true;
	return false;
};

export function adaptive_evidence(c, status_dir) {
	let file = core.env("CFIP_ADAPTIVE_EVIDENCE_FILE", status_dir + "/adaptive-measurement-evidence.json");
	let limit = core.env_int("CFIP_ADAPTIVE_EVIDENCE_LIMIT", 100);
	let max_bytes = core.env_int("CFIP_ADAPTIVE_EVIDENCE_MAX_BYTES", 524288);
	let st = fs.stat(file);
	if (st == null || st.type != "file" || st.size <= 0 || st.size > max_bytes)
		return [];
	let r = j.read(file, { type: "array" });
	if (r.ok && length(r.value) <= limit)
		return r.value;
	return [];
};

export function adaptive_window(evidence, ctx, now, c) {
	let age = core.env_int("CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS", core.to_num(c.CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS, 604800));
	let window = core.env_int("CFIP_ADAPTIVE_EVIDENCE_WINDOW", core.to_num(c.CFIP_ADAPTIVE_EVIDENCE_WINDOW, 100));
	let scheduler = core.to_num(c.CFIP_ADAPTIVE_SCHEDULER_VERSION, 3);
	let contract = core.to_num(c.CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION, 1);
	let out = [], seen = [];
	for (let e in evidence) {
		if (type(e) != "object") continue;
		if (!has_meaningful_text(ctx)) continue;
		if (type(e.runId) != "string" || !has_meaningful_text(e.runId)) continue;
		if (e.fullAudit != true || e.auditComplete != true || e.auditCensored != false) continue;
		if (e.contextFingerprint != ctx || e.schedulerVersion != scheduler || e.featureContractVersion != contract) continue;
		if (!j.is_num(e.at) || !(e.at > 0) || e.at > now || e.at < (now - age)) continue;
		let ok = true;
		for (let k in ["winnerRecall", "topNRecall", "severeMiss", "eligibleInsufficiencyRate", "probeSavings"])
			if (!j.is_num(e[k]) || e[k] < 0 || e[k] > 1) ok = false;
		if (!ok) continue;
		let dup = false;
		for (let s in seen) if (s == e.runId) dup = true;
		if (dup) continue;
		push(seen, e.runId);
		push(out, e);
	}
	// stable insertion sort by at
	for (let i = 1; i < length(out); i++) {
		let v = out[i], k = i - 1;
		while (k >= 0 && out[k].at > v.at) {
			out[k + 1] = out[k];
			k--;
		}
		out[k + 1] = v;
	}
	if (window > 0 && length(out) > window)
		out = slice(out, length(out) - window, length(out));
	return out;
};

export function adaptive_assessment(win, c) {
	let min = core.env_int("CFIP_ADAPTIVE_MIN_EVIDENCE", core.to_num(c.CFIP_ADAPTIVE_MIN_EVIDENCE, 50));
	let n = length(win);
	let reason = "insufficient_evidence";
	if (n > 0) {
		let sums = [0, 0, 0, 0, 0];
		let keys = ["winnerRecall", "topNRecall", "severeMiss", "eligibleInsufficiencyRate", "probeSavings"];
		for (let e in win) {
			for (let i = 0; i < 5; i++) sums[i] += e[keys[i]];
		}
		let means = [];
		for (let i = 0; i < 5; i++) push(means, (sums[i] * 1.0) / n);
		if (n >= min && means[0] >= 0.98 && means[1] >= 0.95 && means[2] <= 0.01 && means[3] <= 0.01 && means[4] >= 0.20)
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

export function adaptive_qualification_usable(c, status_dir, ctx, now) {
	let st = adaptive_persisted_state(now, c, status_dir);
	if (core.coalesce(st.qualificationState, "insufficient") != "qualified")
		return false;
	let fresh = core.coalesce(st.freshAt, 0);
	let max = core.env_int("CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS", core.to_num(c.CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS, 604800));
	if (!j.is_num(fresh) || !(fresh >= 0) || !(max > 0)) return false;
	if (!(fresh <= now && now - fresh <= max)) return false;
	if (ctx == "" || ctx != core.coalesce(st.contextFingerprint, "")) return false;
	if (st.schedulerVersion != core.to_num(c.CFIP_ADAPTIVE_SCHEDULER_VERSION, 3) || st.featureContractVersion != core.to_num(c.CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION, 1))
		return false;
	let ev = adaptive_evidence(c, status_dir);
	let win = adaptive_window(ev, ctx, now, c);
	let as = adaptive_assessment(win, c);
	return as.qualificationState == "qualified";
};

export function adaptive_effective_mode(c, status_dir, ctx, now, readonly) {
	if (c.CFIP_ADAPTIVE_MEASUREMENT_ENABLED != "true" || c.CFIP_ADAPTIVE_MEASUREMENT_MODE == "off")
		return "off";
	if (c.CFIP_ADAPTIVE_MEASUREMENT_MODE == "guarded") {
		if (adaptive_qualification_usable(c, status_dir, ctx, now))
			return "guarded";
		let st = adaptive_persisted_state(now, c, status_dir);
		let fresh = core.coalesce(st.freshAt, 0);
		let max = core.env_int("CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS", core.to_num(c.CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS, 604800));
		if (core.coalesce(st.qualificationState, "") == "qualified" && j.is_num(fresh) && fresh >= 0 && max > 0 && now - fresh > max) {
			// readonly status never persists this fallback; a later writer does.
		}
	}
	return "shadow";
};

export function adaptive_next_audit(count, c) {
	let interval = core.to_num(c.CFIP_ADAPTIVE_AUDIT_INTERVAL, 20);
	let quota = core.to_num(c.CFIP_ADAPTIVE_AUDITS_PER_INTERVAL, 1);
	if (!(interval > 0)) interval = 20;
	if (quota > interval) quota = interval;
	if (quota <= 1)
		return interval - (count % interval);
	for (let step = 1; step <= 2 * interval; step++) {
		let index = count + step - 1;
		let slot = ((index % interval) + int(index / interval)) % interval;
		if (int((slot + 1) * quota / interval) > int(slot * quota / interval))
			return step;
	}
	return null;
};

export function context_policy(c) {
	let pool = core.to_num(c.CFIP_PROBE_TOP_COUNT, 0);
	let bucket = pool <= 16 ? "small" : pool <= 64 ? "medium" : "large";
	return {
		schemaVersion: 1,
		policyId: core.env("CFIP_CONTEXT_POLICY_ID", "conservative-default"),
		supported: false,
		reason: "insufficient_context_evidence",
		context: { ipFamily: core.coalesce(c.CFIP_IP_TYPE, "ipv4"), poolBucket: bucket, ipCount: core.to_num(c.CFIP_IP_COUNT, 1) },
		targetRatioPercent: core.to_num(c.CFIP_ADAPTIVE_TARGET_RATIO_PERCENT, 25),
		minProbeCount: core.to_num(c.CFIP_ADAPTIVE_MIN_PROBE_COUNT, 8),
		auditInterval: core.to_num(c.CFIP_ADAPTIVE_AUDIT_INTERVAL, 20),
		explorationRatioPercent: core.to_num(c.CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT, 10),
		allowedAdjustments: ["targetRatioPercent", "minProbeCount", "auditInterval", "explorationRatioPercent"],
		protectedBoundaries: ["nativeEligibility", "transactionHealth", "rillSafeTopK", "rollbackPolicy"]
	};
};

export function adaptive_status(c, val, status_dir, now) {
	let ctx = adaptive_context_fingerprint(c, val);
	let persisted = adaptive_persisted_state(now, c, status_dir);
	let state = persisted;
	let lastctx = core.coalesce(persisted.lastContextFingerprint, core.coalesce(persisted.contextFingerprint, ""));
	if (ctx == "" || ctx != lastctx)
		state = adaptive_default_state(now, c, status_dir);
	let ev = adaptive_evidence(c, status_dir);
	let win = adaptive_window(ev, ctx, now, c);
	let effective = adaptive_effective_mode(c, status_dir, ctx, now, true);
	let assessment = adaptive_assessment(win, c);
	let min = core.env_int("CFIP_ADAPTIVE_MIN_EVIDENCE", core.to_num(c.CFIP_ADAPTIVE_MIN_EVIDENCE, 50));
	let age = core.env_int("CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS", core.to_num(c.CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS, 604800));
	let interval = core.to_num(c.CFIP_ADAPTIVE_AUDIT_INTERVAL, 20);
	let quota = core.to_num(c.CFIP_ADAPTIVE_AUDITS_PER_INTERVAL, 1);
	let q = interval < quota ? interval : quota;
	if (q <= 0) q = 1;
	let enriched = core.copy_obj(state);
	for (let k in keys(assessment)) enriched[k] = assessment[k];
	enriched.contextFingerprint = ctx == "" ? null : ctx;
	enriched.qualificationReason = ctx == "" ? "context_unavailable" : assessment.qualificationReason;
	enriched.samplingRequirements = {
		minimumAudits: min,
		windowSeconds: age,
		auditsPerInterval: q,
		interval: interval,
		scheduledRunsNeeded: int((min * interval + q - 1) / q),
		averageRunsPerDayNeeded: (min * interval * 86400.0) / (age * q)
	};
	let agg;
	if (length(win) == 0) {
		agg = { available: false, reason: "insufficient" };
	} else {
		let sums = [0, 0, 0, 0, 0];
		let keys = ["winnerRecall", "topNRecall", "eligibleInsufficiencyRate", "severeMiss", "probeSavings"];
		for (let e in win) for (let i = 0; i < 5; i++) sums[i] += e[keys[i]];
		agg = {
			available: true,
			winnerRecall: json_div(sums[0] * 1.0, length(win)),
			topNRecall: json_div(sums[1] * 1.0, length(win)),
			eligibleInsufficiencyRate: json_div(sums[2] * 1.0, length(win)),
			severeMissRate: json_div(sums[3] * 1.0, length(win)),
			estimatedProbeSavings: json_div(sums[4] * 1.0, length(win)),
			measurementWallClockSaving: null,
			sampleCount: length(win)
		};
	}
	let last = length(win) == 0 ? null : win[length(win) - 1];
	let fresh_at = null;
	for (let e in win)
		if (fresh_at == null || e.at > fresh_at) fresh_at = e.at;
	let run_count = core.to_num(core.coalesce(state.runCount, 0), 0);
	let next_due = adaptive_next_audit(run_count, c);
	let out = core.copy_obj(enriched);
	out.requestedMode = core.env("CFIP_ADAPTIVE_MEASUREMENT_MODE", "off");
	out.effectiveMode = effective;
	out.evidenceWindowSize = length(win);
	out.evidenceFreshAt = fresh_at;
	out.available = true;
	out.partition = "native-adaptive-measurement";
	out.aggregate = agg;
	out.contextPolicy = context_policy(c);
	out.lastFullAudit = last;
	out.nextAuditInRuns = next_due;
	return out;
};
