// Operational health history, rolling statistics, classification and updates.
import * as j from "./cfip-json.uc";
import * as core from "./cfip-core.uc";
import * as adaptive from "./cfip-adaptive.uc";

let fs = require("fs");

export function operational_history(path) {
	let st = fs.stat(path);
	let nonempty = st != null && st.type == "file" && st.size > 0;
	let r = j.read(path, { type: "object" });
	if (r.ok && r.value.schemaVersion == 1 && j.is_arr(r.value.records))
		return r.value;
	if (nonempty)
		j.quarantine(path, { stamp: core.env("CFIP_QUARANTINE_STAMP", j.stamp_now()) });
	return { schemaVersion: 1, records: [] };
};

export function mean_of(vals) {
	let sum = 0, n = 0;
	for (let v in vals) {
		if (j.is_num(v)) {
			sum += v;
			n++;
		}
	}
	if (n == 0) return null;
	let v = (sum * 1.0) / n;
	return v == int(v) ? int(v) : v;
};

export function rate_of(vals) {
	let n = 0, t = 0;
	for (let v in vals) {
		if (v != null) {
			n++;
			if (v == true) t++;
		}
	}
	if (n == 0) return null;
	let v = (t * 1.0) / n;
	return v == int(v) ? int(v) : v;
};

export function operational_rollup(history, window, minimum, scheduler) {
	let records = j.is_arr(history.records) ? history.records : [];
	let completed = [];
	for (let r in records) {
		if (type(r) == "object" && r.completed == true) push(completed, r);
	}
	// Match the legacy filter's `[-$window:]`: window=0 keeps the whole array, positive
	// windows keep the last N entries, and negative windows drop the first N.
	let completed_len = length(completed);
	if (window > 0) {
		if (completed_len > window)
			completed = slice(completed, completed_len - window, completed_len);
	} else if (window < 0) {
		let drop = -window;
		completed = drop >= completed_len ? [] : slice(completed, drop, completed_len);
	}
	let adaptiveRuns = [], audits = [], reuse = [];
	let runOutcomeVals = [], fallbackVals = [], expansionVals = [], reuseVals = [];
	for (let r in completed) {
		if (r.schedulerVersion == scheduler) {
			push(adaptiveRuns, r);
			if (r.auditRun == true && r.auditComplete == true && r.auditCensored == false && j.is_num(r.winnerRecall) && j.is_num(r.topNRecall) && j.is_num(r.severeMiss))
				push(audits, r);
		}
		if (r.reuseAttempted == true) push(reuse, r);
		if (r.result == "success") push(runOutcomeVals, false);
		else if (r.result == null) push(runOutcomeVals, null);
		else push(runOutcomeVals, true);
		push(fallbackVals, r.fallbackUsed);
		if (j.is_num(r.expansionCount)) push(expansionVals, r.expansionCount > 0);
		else push(expansionVals, null);
	}
	for (let r in reuse) {
		if (r.reuseResult == "validation_failure") push(reuseVals, true);
		else if (r.reuseResult == "success") push(reuseVals, false);
		else push(reuseVals, null);
	}
	function comp(vals) { let out = []; for (let v in vals) if (v != null) push(out, v); return out; }
	let ro = comp(runOutcomeVals), fb = comp(fallbackVals), ex = comp(expansionVals), ru = comp(reuseVals);
	let wr = [], tn = [], sm = [];
	for (let a in audits) { push(wr, a.winnerRecall); push(tn, a.topNRecall); push(sm, a.severeMiss); }
	let adaptiveRegression = false, candidateRegression = false;
	for (let r in adaptiveRuns) {
		let s = core.lower(core.to_str(core.coalesce(r.adaptiveQualificationState, "")));
		if (index(s, "negative") >= 0 || index(s, "regress") >= 0 || index(s, "degrad") >= 0) adaptiveRegression = true;
	}
	for (let r in completed) {
		let s = core.lower(core.to_str(core.coalesce(r.candidateQualificationState, "")));
		if (index(s, "negative") >= 0 || index(s, "regress") >= 0 || index(s, "degrad") >= 0) candidateRegression = true;
	}
	return {
		sampleCounts: { runOutcome: length(ro), fallback: length(fb), expansion: length(ex), reuse: length(ru), audit: length(audits) },
		meaningfulByMetric: { runOutcome: length(ro) >= minimum, fallback: length(fb) >= minimum, expansion: length(ex) >= minimum, reuse: length(ru) >= minimum, audit: length(audits) >= minimum },
		windowSize: length(completed),
		minimumMeaningfulSamples: minimum,
		meaningful: length(completed) >= minimum,
		runFailureMeaningful: length(ro) >= minimum,
		fallbackMeaningful: length(fb) >= minimum,
		expansionMeaningful: length(ex) >= minimum,
		reuseMeaningful: length(ru) >= minimum,
		auditMeaningful: length(audits) >= minimum,
		runFailureRate: rate_of(runOutcomeVals),
		fallbackRate: rate_of(fallbackVals),
		expansionRunRate: rate_of(expansionVals),
		reuseValidationFailureRate: rate_of(reuseVals),
		comparableAuditCount: length(audits),
		winnerRecallMean: mean_of(wr),
		topNRecallMean: mean_of(tn),
		severeMissRate: mean_of(sm),
		adaptiveRegression: adaptiveRegression,
		candidateRegression: candidateRegression
	};
};

export function operational_classify(rolling, reasons) {
	let degraded = false, warning = false;
	let hasReason = function(code) { for (let r in reasons) if (r == code) return true; return false; };
	if (hasReason("adaptive_regression") || hasReason("candidate_regression") || rolling.adaptiveRegression == true || rolling.candidateRegression == true)
		degraded = true;
	if (rolling.runFailureMeaningful == true && core.coalesce(rolling.runFailureRate, 0) >= 0.40) degraded = true;
	if (rolling.reuseMeaningful == true && core.coalesce(rolling.reuseValidationFailureRate, 0) >= 0.50) degraded = true;
	if (rolling.auditMeaningful == true && core.coalesce(rolling.severeMissRate, 0) >= 0.20) degraded = true;
	if (degraded)
		return { severity: "degraded", recommended: "force_full_optimize_and_shadow" };
	if (rolling.runFailureMeaningful == true && core.coalesce(rolling.runFailureRate, 0) >= 0.20) warning = true;
	if (rolling.fallbackMeaningful == true && core.coalesce(rolling.fallbackRate, 0) >= 0.30) warning = true;
	if (rolling.expansionMeaningful == true && core.coalesce(rolling.expansionRunRate, 0) >= 0.50) warning = true;
	if (rolling.reuseMeaningful == true && core.coalesce(rolling.reuseValidationFailureRate, 0) >= 0.25) warning = true;
	if (rolling.meaningful == false && core.coalesce(rolling.windowSize, 0) > 0) warning = true;
	if (length(reasons) > 0) warning = true;
	if (warning)
		return { severity: "warning", recommended: "increase_audit_frequency_and_validate_reuse" };
	return { severity: "healthy", recommended: "continue_current_policy" };
};

export function operational_default(status_dir, scheduler) {
	let hp = core.env("CFIP_OPERATIONAL_HISTORY_FILE", status_dir + "/operational-history.json");
	let hist = operational_history(hp);
	let window = core.env_int("CFIP_OPERATIONAL_ROLLING_WINDOW", 20);
	let minimum = core.env_int("CFIP_OPERATIONAL_MIN_SAMPLES", 5);
	let rolling = operational_rollup(hist, window, minimum, scheduler);
	return {
		schemaVersion: 1, state: "healthy", reasonCodes: [], adaptiveState: "unknown",
		candidateState: "unknown", reuseState: "unknown", rolling: rolling,
		lastFullOptimizeAt: null, lastAuditAt: null, lastFallbackAt: null,
		recommendedAction: "continue_current_policy", updatedAt: int(time()), lastEvent: null
	};
};

export function operational_state(status_dir, scheduler) {
	let file = core.env("CFIP_OPERATIONAL_STATE_FILE", status_dir + "/operational-health.json");
	let r = j.read(file, { type: "object" });
	if (r.ok && r.value.schemaVersion == 1 && (r.value.state == "healthy" || r.value.state == "warning" || r.value.state == "degraded")) {
		let st = r.value;
		let rolling = type(st.rolling) == "object" ? st.rolling : {};
		let reasons = j.is_arr(st.reasonCodes) ? st.reasonCodes : [];
		let needs = st.schedulerVersion != scheduler && (core.coalesce(rolling.comparableAuditCount, 0) > 0 || rolling.adaptiveRegression == true || (function() { for (let x in reasons) if (x == "adaptive_regression" || x == "adaptive_stale") return true; return false; })());
		if (needs) {
			let nr = core.copy_obj(rolling);
			if (type(nr.sampleCounts) == "object") nr.sampleCounts.audit = 0;
			if (type(nr.meaningfulByMetric) == "object") nr.meaningfulByMetric.audit = false;
			nr.auditMeaningful = false;
			nr.comparableAuditCount = 0;
			nr.winnerRecallMean = null;
			nr.topNRecallMean = null;
			nr.severeMissRate = null;
			nr.adaptiveRegression = false;
			let nrs = [];
			for (let x in reasons) if (x != "adaptive_regression" && x != "adaptive_stale") push(nrs, x);
			let cls = operational_classify(nr, nrs);
			let out = core.copy_obj(st);
			out.schedulerVersion = scheduler;
			out.state = cls.severity;
			out.rolling = nr;
			out.reasonCodes = nrs;
			out.recommendedAction = cls.recommended;
			out.adaptiveState = "insufficient";
			out.lastAuditAt = null;
			return out;
		}
		return st;
	}
	return operational_default(status_dir, scheduler);
};

export function op_get_hist_file(status_dir) {
	return core.env("CFIP_OPERATIONAL_HISTORY_FILE", status_dir + "/operational-history.json");
};

export function op_get_state_file(status_dir) {
	return core.env("CFIP_OPERATIONAL_STATE_FILE", status_dir + "/operational-health.json");
};

export function op_item_from_inputs(inp, completed, result, reuse_result, now) {
	let metrics = inp.metrics;
	let adaptive = inp.adaptive;
	let qualification = inp.qualification;
	let decision = inp.decision;
	let transaction = inp.transaction;
	let audit = inp.audit;
	let scheduler = core.env_int("CFIP_ADAPTIVE_SCHEDULER_VERSION", 3);
	let run_id = core.env("CFIP_RUN_ID", "");
	let proxy = core.env("CFIP_MODE", "");
	let adaptive_requested = core.env("CFIP_ADAPTIVE_MEASUREMENT_MODE", "");
	let candidate_requested = core.env("CFIP_RILL_MODE", "");
	let adaptive_effective = core.str_or_empty(core.coalesce(metrics.effectiveAdaptiveMode, ""));
	let adaptive_qual = core.str_or_empty(core.coalesce(adaptive.qualificationState, ""));
	let candidate_effective = core.str_or_empty(core.coalesce(decision.effectiveMode, ""));
	let candidate_qual = core.str_or_empty(core.coalesce(qualification.state, core.coalesce(qualification.qualificationState, "")));
	let context = core.env("CFIP_ADAPTIVE_CONTEXT_FINGERPRINT", "");
	if (context == "")
		context = core.str_or_empty(core.coalesce(adaptive.contextFingerprint, core.coalesce(adaptive.lastContextFingerprint, "")));
	let fallback_used = exists(metrics, "fallbackUsed") ? metrics.fallbackUsed : null;
	let audit_run = exists(metrics, "auditRun") ? metrics.auditRun : core.coalesce(audit.fullAudit, false);
	let audit_complete = core.is_true_bool(audit.fullAudit) && core.is_true_bool(audit.auditComplete);
	let audit_censored = !core.is_false_bool(audit.auditCensored);
	let transaction_applied = exists(transaction, "success") ? core.is_true_bool(transaction.success) : null;
	return {
		schemaVersion: 1,
		schedulerVersion: core.coalesce(audit.schedulerVersion, scheduler),
		at: now,
		runId: run_id == "" ? null : run_id,
		completed: completed,
		result: result == "" ? null : result,
		proxyMode: proxy == "" ? null : proxy,
		adaptiveRequestedMode: adaptive_requested == "" ? null : adaptive_requested,
		adaptiveEffectiveMode: adaptive_effective == "" ? null : adaptive_effective,
		adaptiveQualificationState: adaptive_qual == "" ? null : adaptive_qual,
		candidateRequestedMode: candidate_requested == "" ? null : candidate_requested,
		candidateEffectiveMode: candidate_effective == "" ? null : candidate_effective,
		candidateQualificationState: candidate_qual == "" ? null : candidate_qual,
		fullCandidateCount: core.coalesce(metrics.fullCandidateCount, null),
		plannedK: core.coalesce(metrics.plannedK, null),
		actualUniqueProbeCount: core.coalesce(metrics.actualUniqueProbeCount, null),
		expansionCount: core.coalesce(metrics.expansionCount, null),
		fallbackUsed: fallback_used,
		auditRun: audit_run,
		auditComplete: audit_complete,
		auditCensored: audit_censored,
		winnerRecall: core.coalesce(audit.winnerRecall, null),
		topNRecall: core.coalesce(audit.topNRecall, null),
		severeMiss: core.coalesce(audit.severeMiss, null),
		reuseAttempted: reuse_result == "" ? false : true,
		reuseResult: reuse_result == "" ? null : reuse_result,
		transactionApplied: transaction_applied,
		measurementDurationMs: core.coalesce(metrics.measurementDurationMs, null),
		probeDurationMs: core.coalesce(metrics.probeDurationMs, null),
		contextFingerprint: context == "" ? null : context
	};
};

export function op_default_adaptive(status_dir) {
	let c = {
		CFIP_ADAPTIVE_SCHEDULER_VERSION: core.to_str(core.env_int("CFIP_ADAPTIVE_SCHEDULER_VERSION", 3)),
		CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION: core.to_str(core.env_int("CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION", 1))
	};
	return adaptive.adaptive_default_state(time(), c, status_dir);
};

export function op_adaptive_input(status_dir) {
	let a = core.input_obj("adaptive.json");
	if (type(a) != "object" || length(a) == 0)
		return op_default_adaptive(status_dir);
	if (exists(a, "schemaVersion") && a.schemaVersion != 1)
		return op_default_adaptive(status_dir);
	if (exists(a, "schedulerVersion") && a.schedulerVersion != core.env_int("CFIP_ADAPTIVE_SCHEDULER_VERSION", 3))
		return op_default_adaptive(status_dir);
	return a;
};

export function op_collect_inputs() {
	let dir = core.env("CFIP_REPORT_INPUT_DIR", "");
	let status_dir = core.env("CFIP_STATUS_DIR", "/etc/cf_ip");
	let meta = {};
	let rmeta = dir == "" ? { ok: false } : core.read_file_value(dir + "/meta.json");
	if (rmeta.ok && type(rmeta.value) == "object") meta = rmeta.value;
	return {
		metrics: core.input_obj("metrics.json"),
		adaptive: op_adaptive_input(status_dir),
		qualification: core.input_obj("qualification.json"),
		decision: core.input_obj("decision.json"),
		transaction: core.input_obj("transaction.json"),
		audit: core.input_obj("audit.json"),
		meta: meta,
		reuse_decision: core.input_obj("reuse_decision.json")
	};
};

export function op_merge_record(old, item) {
	let merged = core.copy_obj(old);
	for (let k in keys(item)) merged[k] = item[k];
	if (item.reuseResult == "validation_failure")
		merged.reuseResult = "validation_failure";
	else
		merged.reuseResult = core.coalesce(merged.reuseResult, core.coalesce(item.reuseResult, null));
	merged.completed = item.completed == true ? true : core.coalesce(merged.completed, false);
	return merged;
};

export function op_upsert_history(history, item, limit) {
	let records = j.is_arr(history.records) ? history.records : [];
	let out = [];
	let found = false;
	for (let r in records) {
		if (type(r) == "object" && r.runId == item.runId) {
			push(out, op_merge_record(r, item));
			found = true;
		} else {
			push(out, r);
		}
	}
	if (!found) push(out, item);
	if (limit > 0 && length(out) > limit)
		out = slice(out, length(out) - limit, length(out));
	return { schemaVersion: 1, records: out };
};

export function op_reason_codes(event, adaptive, qualification, meta, metrics) {
	let reasons = [];
	function add(code) { push(reasons, code); }
	if (core.to_str(core.coalesce(adaptive.qualificationState, "")) == "stale") add("adaptive_stale");
	if (core.to_str(core.coalesce(adaptive.qualificationReason, "")) == "negative_evidence") add("adaptive_regression");
	let fallback = metrics.adaptiveFallback == true || index(event, "fallback") >= 0 || index(event, "failed") >= 0;
	if (fallback) add("measurement_budget_pressure");
	let qs = core.lower(core.to_str(core.coalesce(qualification.state, core.coalesce(qualification.qualificationState, ""))));
	if (index(qs, "regress") >= 0 || index(qs, "degrad") >= 0 || index(qs, "negative") >= 0) add("candidate_regression");
	if (meta.contextChanged == true) add("context_changed");
	if (length(event) >= 12 && substr(event, 0, 12) == "reuse-failure") add("reuse_validation_failures");
	return core.unique_sorted(reasons);
};

export function op_apply_update(event, reason, inp, status_dir, scheduler, adaptive_override) {
	let adaptive = adaptive_override == null ? inp.adaptive : adaptive_override;
	let state = operational_state(status_dir, scheduler);
	let reasons = op_reason_codes(event, adaptive, inp.qualification, inp.meta, inp.metrics);
	let hp = op_get_hist_file(status_dir);
	let hist = operational_history(hp);
	let window = core.env_int("CFIP_OPERATIONAL_ROLLING_WINDOW", 20);
	let minimum = core.env_int("CFIP_OPERATIONAL_MIN_SAMPLES", 5);
	let rolling = operational_rollup(hist, window, minimum, scheduler);
	let adaptive_state = core.coalesce(adaptive.qualificationState, core.coalesce(adaptive.effectiveMode, "unknown"));
	let candidate_state = core.coalesce(inp.decision.effectiveMode, "native");
	let reuse_state = core.coalesce(inp.reuse_decision.actualPolicy, "unknown");
	let cls = operational_classify(rolling, reasons);
	let now = int(time());
	let out = core.copy_obj(state);
	out.schemaVersion = 1;
	out.schedulerVersion = scheduler;
	out.state = cls.severity;
	out.reasonCodes = reasons;
	out.adaptiveState = adaptive_state;
	out.candidateState = candidate_state;
	out.reuseState = reuse_state;
	out.rolling = rolling;
	out.recommendedAction = cls.recommended;
	out.updatedAt = now;
	out.lastEvent = { name: event, reason: reason == "" ? null : reason, at: now };
	if (event == "full-optimize-success") out.lastFullOptimizeAt = now;
	else if (event == "adaptive-audit") out.lastAuditAt = now;
	else if (index(event, "fallback") >= 0 || index(event, "failed") >= 0) out.lastFallbackAt = now;
	let file = op_get_state_file(status_dir);
	let w = j.write_atomic(file, out, { type: "object" });
	return w.ok;
};

export function op_record_run_core(inp, event, reason, status_dir) {
	let reuse_result = "";
	if (core.env("CFIP_REUSE_ATTEMPTED", "false") == "true") {
		let rd = inp.reuse_decision;
		let actual = core.str_or_empty(core.coalesce(rd.actualPolicy, ""));
		let fb = core.env("CFIP_REUSE_FALLBACK_REASON", "");
		if (actual == "REUSE_CURRENT") reuse_result = "success";
		else if (fb == "current_validation_failed" || fb == "current_quality_regression") reuse_result = "validation_failure";
	}
	let result = core.env("CFIP_LAST_RESULT", "");
	let item = op_item_from_inputs(inp, true, result, reuse_result, int(time()));
	let hp = op_get_hist_file(status_dir);
	let hist = operational_history(hp);
	let next = op_upsert_history(hist, item, core.env_int("CFIP_OPERATIONAL_HISTORY_LIMIT", 100));
	let wh = j.write_atomic(hp, next, { type: "object" });
	if (!wh.ok) return false;
	let scheduler = core.env_int("CFIP_ADAPTIVE_SCHEDULER_VERSION", 3);
	return op_apply_update(event, reason, inp, status_dir, scheduler, null);
};

export function cli_operational_update() {
	let status_dir = core.env("CFIP_STATUS_DIR", "/etc/cf_ip");
	let scheduler = core.env_int("CFIP_ADAPTIVE_SCHEDULER_VERSION", 3);
	let inp = op_collect_inputs();
	let ok = op_apply_update(core.env("CFIP_OP_EVENT", "run"), core.env("CFIP_OP_REASON", ""), inp, status_dir, scheduler, null);
	return ok ? 0 : 1;
};
