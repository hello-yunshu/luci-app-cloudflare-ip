// Status report assembly, write-status and run-history append operations.
import * as j from "./cfip-json.uc";
import * as core from "./cfip-core.uc";
import * as adaptive from "./cfip-adaptive.uc";
import * as operational from "./cfip-operational.uc";
import * as reuse from "./cfip-reuse.uc";
import * as mark from "./cfip-mark.uc";

let fs = require("fs");

export function apply_guardrails(c, status_dir) {
	let st = operational.operational_state(status_dir, core.to_num(c.CFIP_ADAPTIVE_SCHEDULER_VERSION, 3));
	let state = st.state;
	let applied = false;
	if (state == "warning") {
		let v = core.to_num(c.CFIP_ADAPTIVE_AUDIT_INTERVAL, 20);
		if (v > 10) c.CFIP_ADAPTIVE_AUDIT_INTERVAL = "10";
		c.CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL = "3600";
		applied = true;
	} else if (state == "degraded") {
		c.CFIP_ADAPTIVE_MEASUREMENT_MODE = "shadow";
		c.CFIP_ADAPTIVE_AUDIT_INTERVAL = "1";
		c.CFIP_RILL_MODE = "shadow";
		c.CFIP_REUSE_ENABLED = "false";
		c.CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL = "300";
		applied = true;
	}
	return applied;
};

export function status_report(now_in) {
	let now = now_in == null ? int(time()) : now_in;
	let status_dir = core.env("CFIP_STATUS_DIR", "/etc/cf_ip");
	let runtime_dir = core.env("CFIP_RUNTIME_DIR", "/tmp/cf_ip");
	let c = core.load_cfg();
	if (core.is_pos_int_str(c.CFIP_IP_COUNT) && core.is_pos_int_str(c.CFIP_PROBE_TOP_COUNT) && int(c.CFIP_PROBE_TOP_COUNT) < int(c.CFIP_IP_COUNT))
		c.CFIP_PROBE_TOP_COUNT = c.CFIP_IP_COUNT;
	apply_guardrails(c, status_dir);
	let status_file = core.env("CFIP_STATUS_FILE", status_dir + "/status.json");
	let sstat = fs.stat(status_file);
	let status_obj = null;
	let status_file_exists = sstat != null && sstat.type == "file";
	if (status_file_exists && sstat.size > 0) {
		// Preserve the legacy failure mode for damaged key state: a non-empty
		// cached status file that is invalid JSON or not an object must never be
		// silently accepted as a healthy/empty status.
		let sr = j.read(status_file, { type: "object" });
		if (!sr.ok) {
			j.emit({ success: false, error: "status file is empty or invalid" });
			return 1;
		}
		status_obj = sr.value;
	}
	let config_present = core.env("CFIP_SHELL_CONFIG_PRESENT", "false") == "true";
	let enabled = config_present ? core.env("CFIP_SHELL_ENABLED", "false") : "";
	let schedule = config_present ? core.env("CFIP_SHELL_SCHEDULE", "unknown") : "unknown";
	let config_valid = "", config_error = "";
	let live_adaptive = { available: false, effectiveMode: "off", qualificationState: "insufficient" };
	let validation_run = null;
	if (enabled == "true") {
		let load_error = core.env("CFIP_SHELL_LOAD_ERROR", "");
		if (load_error != "") {
			config_valid = "false";
			config_error = core.split_literal(load_error, "\n")[0];
		} else {
			let vr = core.validate_config(c, "run");
			if (!vr.ok) {
				config_valid = "false";
				config_error = vr.error;
			} else {
				let ad = adaptive.adaptive_status(c, vr, status_dir, now);
				live_adaptive = ad;
				config_valid = "true";
				validation_run = vr;
			}
		}
	}
	let load_error_global = core.env("CFIP_SHELL_LOAD_ERROR", "");
	// Run validation is a strict superset of aux validation: when it already
	// succeeded there is no need to normalize targets and fingerprint again.
	let val_aux = null;
	if (validation_run != null) val_aux = validation_run;
	else {
		val_aux = core.validate_config(c, "aux");
		if (load_error_global != "") val_aux = { ok: false, error: load_error_global };
	}
	let validation_summary_obj = {};
	if (val_aux.ok) {
		let fallback_fp = core.env("CFIP_TARGETS_FINGERPRINT", "");
		validation_summary_obj = core.validation_summary(val_aux, runtime_dir, val_aux.resolver, fallback_fp);
	}
	let ip_type = c.CFIP_IP_TYPE;
	if (!(ip_type == "ipv4" || ip_type == "ipv6" || ip_type == "both")) ip_type = "both";
	let budget_raw = c.CFIP_CANDIDATE_BUDGET;
	if (!core.all_digits(budget_raw)) budget_raw = "0";
	let bypass_raw = c.CFIP_BYPASS_PROXY == "" ? "1" : c.CFIP_BYPASS_PROXY;
	let mark_file = status_dir + "/mark-path.json";
	let scope_fragment = mark.scope_select(status_file, mark_file, ip_type, budget_raw, bypass_raw, status_obj, now);
	let dp = mark.dp_load_evidence(c, status_dir, now);
	let scope_complete = scope_fragment.measurementScopeComplete == true;
	let mark_scope_id = "", mark_scope_checked_at = 0, mark_scope_stale = true;
	if (scope_complete) {
		mark_scope_id = core.coalesce(scope_fragment.measurementScopeId, "");
		let ck = scope_fragment.measurementScopeCheckedAt;
		mark_scope_checked_at = (j.is_num(ck) && ck > 0) ? ck : 0;
		mark_scope_stale = scope_fragment.measurementScopeStale == true;
	}
	// Override the direct-path scope with the selected scope fragment.
	let dp_scope = [];
	if (scope_complete) {
		let auth = scope_fragment.candidateScope.authoritativeIps;
		let valid = true;
		if (j.is_arr(auth)) {
			for (let a in auth) {
				let ip = core.to_str(a);
				if (!(core.is_ipv4_literal(ip) || core.is_ipv6_literal(ip))) valid = false;
				push(dp_scope, ip);
			}
		} else valid = false;
		if (!valid || length(dp_scope) == 0) dp_scope = [];
		else dp_scope = core.unique_sorted(dp_scope);
	}
	if (length(dp_scope) > 0) {
		dp.scope_known = true;
		dp.scope_complete = true;
	} else {
		dp.scope_known = false;
		dp.scope_complete = false;
	}
	dp.scope_json_array = dp_scope;
	if (scope_complete) {
		dp.scope_id = mark_scope_id;
		dp.checked_at_raw = mark_scope_checked_at;
	} else {
		dp.scope_id = "";
	}
	let ma = core.copy_obj(dp.mark_analysis);
	let frag_checked = core.coalesce(scope_fragment.measurementScopeCheckedCount, 0);
	let frag_total = null;
	if (j.is_num(scope_fragment.measurementScopeTotal)) frag_total = scope_fragment.measurementScopeTotal;
	else frag_total = core.coalesce(scope_fragment.measurementScopeCheckedCount, 0);
	let frag_complete = scope_complete;
	let frag_reason = core.coalesce(scope_fragment.measurementScopeReason, "");
	ma.checkedCount = frag_checked;
	ma.totalCount = frag_total;
	ma.scopeComplete = frag_complete;
	if (frag_complete && ma.applicability == "candidate_verified") ma.reasonCode = null;
	else if (core.coalesce(ma.reasonCode, null) != null) { /* keep */ }
	else ma.reasonCode = frag_reason == "" ? null : frag_reason;
	dp.mark_analysis = ma;
	let mark_path_raw = null;
	let mpst = fs.stat(mark_file);
	if (mpst != null && mpst.type == "file" && mpst.size > 0) {
		let mpr = j.read(mark_file);
		if (mpr.ok) mark_path_raw = mpr.value;
	}
	let last_run_direct = mark.dp_last_run_json(c);
	let mark_cap = mark.mark_capability(c, dp, mark_scope_id, mark_scope_checked_at, mark_scope_stale, now);
	let mark_path = mark.reconcile_mark_path(mark_path_raw, mark_cap);
	let mark_task = mark.read_mark_task();
	let direct_path = mark.dp_direct_json(c, dp, now);
	let script_version = core.env("CFIP_SHELL_SCRIPT_VERSION", "");
	let package_release = core.env("CFIP_SHELL_PACKAGE_RELEASE", "1");
	let metadata = {
		adaptiveMeasurement: live_adaptive,
		probeGuard: mark.dp_legacy_mode(dp.mode, dp.reason),
		directPath: direct_path,
		script_version: script_version,
		package_version: script_version + "-r" + package_release,
		env: {
			tar: core.env("CFIP_SHELL_TAR_FOUND", "false") == "true",
			cfst_installed: core.env("CFIP_SHELL_CFST_INSTALLED", "false") == "true"
		}
	};
	let current_executor = mark.cfst_executor(c, dp);
	// Build $current = metadata (the merge/fresh scripts refer to current.*)
	let current = metadata;
	let risk = mark.measurement_risk();
	let migration = mark.migration_status(status_dir);
	let hosts_health = mark.current_hosts_health(c, val_aux.ok ? val_aux : { mode: "legacy", target_domains: "", fingerprint: "", resolver: "" }, status_dir, now);
	let cfst_version = core.env("CFIP_SHELL_CFST_VERSION", "");
	let cfst_installed = metadata.env.cfst_installed;
	if (status_file_exists) {
		let raw = fs.readfile(status_file);
		let old;
		if (raw == null || length(raw) == 0) {
			j.emit(j.error_object("status file is empty or invalid"));
			exit(2);
		}
		try {
			old = json(raw);
		} catch (e) {
			j.emit(j.error_object("status file is empty or invalid"));
			exit(2);
		}
		if (type(old) != "object") {
			j.emit(j.error_object("status file is empty or invalid"));
			exit(2);
		}
		// current minus env/directPath/cfstExecutor
		let cur_main = {};
		for (let k in keys(current)) {
			if (k == "env" || k == "directPath" || k == "cfstExecutor") continue;
			cur_main[k] = current[k];
		}
		let env_out = {};
		let old_env = type(old.env) == "object" ? old.env : {};
		let retired_env_key = "j" + "q";
		let prefix_bad = function(k) {
			let ps = ["passwall", "passwall2", "homeproxy", "openclash", "mihomo", "nikki", "ssr", "ssrplus"];
			for (let p in ps) if (length(k) >= length(p) && substr(k, 0, length(p)) == p) return true;
			return false;
		};
		for (let k in keys(old_env)) if (k != retired_env_key && !prefix_bad(k)) env_out[k] = old_env[k];
		for (let k in keys(current.env)) env_out[k] = current.env[k];
		let measurement_path;
		if (current.directPath.proven == true) measurement_path = current.directPath;
		else if (type(old.transaction) == "object" && (old.transaction.reason == "measurement_path_intervention" || old.transaction.reason == "measurement_path_rule_intervention" || old.transaction.reason == "measurement_path_changed"))
			measurement_path = { state: "suspected", reason: old.transaction.reason, detail: core.coalesce(old.transaction.detail, null), directPathProven: false };
		else measurement_path = current.directPath;
		let last_path;
		if (type(old.directPath) == "object" && old.active_run != true) {
			last_path = core.copy_obj(old.directPath);
			last_path.source = "last_run";
		} else if (last_run_direct != null) last_path = last_run_direct;
		else last_path = null;
		let out = core.copy_obj(old);
		delete out[retired_env_key];
		for (let k in keys(cur_main)) out[k] = cur_main[k];
		out.env = env_out;
		out.scheduleState = schedule;
		if (enabled == "true") out.enabled = true;
		else if (enabled == "false") out.enabled = false;
		out.migration = migration;
		out.hostsHealth = hosts_health;
		out.measurementPath = measurement_path;
		out.measurementPathCurrent = current.directPath;
		out.measurementPathLastRun = last_path;
		out.configValid = config_valid == "true" ? true : (config_valid == "false" ? false : null);
		out.configError = config_error == "" ? null : config_error;
		out.schedulingHealthy = (schedule == "scheduled" || schedule == "disabled" || schedule == "unknown") && config_valid != "false";
		out.cfst_version = cfst_version == "" ? null : cfst_version;
		out.cfst_executor = null;
		out.markCapability = mark_cap;
		out.markInstallTask = mark_task;
		out.markPath = type(mark_path) == "object" ? mark_path : null;
		out.validation = validation_summary_obj;
		for (let k in keys(scope_fragment)) out[k] = scope_fragment[k];
		j.emit(out);
		return 0;
	}
	// Fresh status object when no status file exists.
	let cur_fresh = {};
	for (let k in keys(current)) {
		if (k == "directPath") continue;
		cur_fresh[k] = current[k];
	}
	let out = cur_fresh;
	out.schemaVersion = 2;
	out.cfst_executor = null;
	out.running = false;
	out.enabled = enabled == "true";
	out.active_run = false;
	out.phase = "idle";
	out.last_result = "unknown";
	out.best_ips = [];
	out.scheduleState = schedule;
	out.configValid = config_valid == "true" ? true : (config_valid == "false" ? false : null);
	out.configError = config_error == "" ? null : config_error;
	out.schedulingHealthy = (schedule == "scheduled" || schedule == "disabled" || schedule == "unknown") && config_valid != "false";
	out.migration = migration;
	out.hostsHealth = hosts_health;
	out.measurementPath = type(current.directPath) == "object" ? current.directPath : risk;
	out.measurementPathCurrent = type(current.directPath) == "object" ? current.directPath : null;
	out.measurementPathLastRun = type(last_run_direct) == "object" ? last_run_direct : null;
	out.cfst_version = cfst_version == "" ? null : cfst_version;
	out.markCapability = mark_cap;
	out.markInstallTask = mark_task;
	out.markPath = type(mark_path) == "object" ? mark_path : null;
	out.validation = validation_summary_obj;
	out.intelligence = { available: false };
	for (let k in keys(scope_fragment)) out[k] = scope_fragment[k];
	j.emit(out);
	return 0;
};

export function op_append_run_history(inp) {
	let metrics = inp.metrics;
	let adaptive = inp.adaptive;
	let decision = inp.decision;
	let transaction = inp.transaction;
	let audit = inp.audit;
	let qualification = inp.qualification;
	let selected_file = core.env("CFIP_SELECTED_FILE", "");
	let best = [];
	if (selected_file != "") {
		let sr = core.read_file_value(selected_file);
		if (sr.ok && j.is_arr(sr.value)) {
			for (let x in sr.value) {
				if (type(x) == "object") push(best, x.ip);
				else push(best, null);
			}
		}
	}
	let adaptive_effective = core.str_or_empty(core.coalesce(metrics.effectiveAdaptiveMode, ""));
	if (adaptive_effective == "") adaptive_effective = core.env("CFIP_ADAPTIVE_EFFECTIVE_MODE", "");
	let candidate_effective = core.str_or_empty(core.coalesce(decision.effectiveMode, ""));
	let context = core.env("CFIP_ADAPTIVE_CONTEXT_FINGERPRINT", "");
	if (context == "")
		context = core.str_or_empty(core.coalesce(adaptive.contextFingerprint, core.coalesce(adaptive.lastContextFingerprint, "")));
	let policy = core.env("CFIP_SOURCE_POLICY_EFFECTIVE", "");
	if (policy == "") policy = core.env("CFIP_SOURCE_POLICY", "");
	if (policy == "") policy = "balanced";
	let adaptive_qual_v = core.coalesce(adaptive.qualificationState, null);
	let candidate_qual_v = core.coalesce(qualification.state, core.coalesce(qualification.qualificationState, null));
	let row = {
		schemaVersion: 1,
		time: time(),
		runId: core.env("CFIP_RUN_ID", ""),
		result: core.env("CFIP_LAST_RESULT", ""),
		sourcePolicy: policy,
		bestIps: best,
		adaptiveMode: adaptive_effective == "" ? null : adaptive_effective,
		candidateMode: candidate_effective == "" ? null : candidate_effective,
		adaptiveRequestedMode: core.str_or_null(core.env("CFIP_ADAPTIVE_MEASUREMENT_MODE", "")),
		candidateRequestedMode: core.str_or_null(core.env("CFIP_RILL_MODE", "")),
		adaptiveQualificationState: adaptive_qual_v == null ? null : core.to_str(adaptive_qual_v),
		candidateQualificationState: candidate_qual_v == null ? null : core.to_str(candidate_qual_v),
		contextFingerprint: context == "" ? null : context,
		fullCandidateCount: core.json_num_arg(core.coalesce(metrics.fullCandidateCount, null), null),
		plannedK: core.json_num_arg(core.coalesce(metrics.plannedK, core.coalesce(metrics.selectedK, null)), null),
		actualUniqueProbeCount: core.json_num_arg(core.coalesce(metrics.actualUniqueProbeCount, null), null),
		fallbackUsed: exists(metrics, "fallbackUsed") ? metrics.fallbackUsed : null,
		expansionCount: core.json_num_arg(core.coalesce(metrics.expansionCount, null), null),
		measurementDurationMs: core.json_num_arg(core.coalesce(metrics.measurementDurationMs, null), null),
		transactionApplied: exists(transaction, "success") ? core.is_true_bool(transaction.success) : null,
		auditRun: core.coalesce(metrics.auditRun, false) == true,
		winnerRecall: core.coalesce(audit.winnerRecall, null),
		topNRecall: core.coalesce(audit.topNRecall, null),
		severeMiss: core.coalesce(audit.severeMiss, null)
	};
	let path = core.env("CFIP_RUN_HISTORY", core.env("CFIP_STATUS_DIR", "/etc/cf_ip") + "/run-history.ndjson");
	let dir = fs.dirname(path);
	if (dir) j.ensure_dir(dir);
	let res = j.append_ndjson_bounded(path, row, 100);
	return res.ok;
};

export function cli_write_status() {
	let input_dir = core.env("CFIP_REPORT_INPUT_DIR", "");
	let status_dir = core.env("CFIP_STATUS_DIR", "/etc/cf_ip");
	let status_file = core.env("CFIP_STATUS_FILE", status_dir + "/status.json");
	let active_run = core.env("CFIP_WS_ACTIVE_RUN", "false") == "true";
	let phase = core.env("CFIP_WS_PHASE", "");
	let result = core.env("CFIP_WS_RESULT", "");
	let error = core.env("CFIP_WS_ERROR", "");
	let enabled = core.env("CFIP_WS_ENABLED", "false") == "true";
	let speedtest_completed = core.env("CFIP_WS_SPEEDTEST_COMPLETED", "false") == "true";
	let run_id = core.env("CFIP_WS_RUN_ID", "");
	let request_id = core.env("CFIP_WS_REQUEST_ID", "");
	let ip_type = core.env("CFIP_WS_IP_TYPE", "");
	let protocol = core.env("CFIP_WS_PROTOCOL", "");
	let version = core.env("CFIP_WS_VERSION", "");
	let package_version = core.env("CFIP_WS_PACKAGE_VERSION", "");
	let cfst_version = core.env("CFIP_WS_CFST_VERSION", "");
	let requested = core.json_num_arg(core.env("CFIP_WS_REQUESTED", "0"), 0);
	let budget = core.json_num_arg(core.env("CFIP_WS_BUDGET", "0"), 0);
	let validation_domains_raw = core.env("CFIP_WS_TARGET_DOMAINS", "");
	let recovery_remaining = core.json_num_arg(core.env("CFIP_WS_RECOVERY_REMAINING", "0"), 0);
	let recovery_active = core.env("CFIP_WS_RECOVERY_ACTIVE", "false") == "true";
	let recovery_error = core.env("CFIP_WS_RECOVERY_ERROR", "");
	let status_updated_at = core.env("CFIP_WS_UPDATED_AT", "");
	let completed_at = core.env("CFIP_WS_COMPLETED_AT", "");
	let tar_ok = core.env("CFIP_WS_TAR_OK", "false") == "true";
	let cfst_ok = core.env("CFIP_WS_CFST_OK", "false") == "true";
	let why = core.env("CFIP_WS_WHY", "");
	let schema_version = core.json_num_arg(core.env("CFIP_WS_SCHEMA_VERSION", "2"), 2);
	let candidates = core.json_length_file(core.env("CFIP_CANDIDATES_FILE", ""));
	let input_count = core.json_length_file(core.env("CFIP_INPUT_POOL_FILE", ""));
	let eligible = core.json_length_file(core.env("CFIP_NATIVE_FILE", ""));
	let selected = core.json_length_file(core.env("CFIP_SELECTED_FILE", ""));
	let best = [];
	let sf = core.env("CFIP_SELECTED_FILE", "");
	if (sf != "") {
		let sr = core.read_file_value(sf);
		if (sr.ok && j.is_arr(sr.value)) {
			for (let x in sr.value) push(best, type(x) == "object" ? x.ip : null);
		}
	}
	let candidate_scope = core.input_any("candidate_scope.json", null);
	let cs = type(candidate_scope) == "object" ? candidate_scope : null;
	let scope_complete = cs != null && cs.scopeComplete == true;
	let scope_json = cs != null && j.is_arr(cs.normalizedIps) ? cs.normalizedIps : [];
	let scope_count = cs != null ? core.coalesce(cs.checkedCount, 0) : 0;
	let scope_total = (cs != null && cs.poolComplete == true) ? core.coalesce(cs.totalCount, null) : null;
	let scope_pool_complete = cs != null && cs.poolComplete == true;
	let rill = core.input_any("rill.json", { available: false, state: "error" });
	let adaptive = core.input_any("adaptive.json", { available: false, effectiveMode: "shadow", qualificationState: "insufficient" });
	let publisher = core.input_any("publisher.json", { success: false, state: "error" });
	let transaction = core.input_any("transaction.json", {});
	let decision = core.input_obj("decision.json");
	let probe_metrics = core.input_obj("probe_metrics.json");
	let source_policy = core.input_obj("source_policy.json");
	let context = core.input_obj("context.json");
	let evidence_aggregate = core.input_obj("evidence_aggregate.json");
	let operational = core.input_obj("operational.json");
	let sources = core.input_any("sources.json", []);
	let cfst_executor = core.input_any("cfst_executor.json", null);
	let cfst_last_run = core.input_any("cfst_last_run.json", null);
	let direct_path = core.input_any("direct_path.json", null);
	let previous = {};
	let pst = fs.stat(status_file);
	if (pst != null && pst.type == "file" && pst.size > 0) {
		let pr = core.read_file_value(status_file);
		if (pr.ok && type(pr.value) == "object") previous = pr.value;
	}
	let last_completed_v = core.coalesce(previous.last_completed_run_at, core.coalesce(previous.last_run, ""));
	let last_completed = last_completed_v == null || last_completed_v == false ? "" : core.to_str(last_completed_v);
	if (!(active_run == false && (phase == "done" || phase == "failed"))) {
		/* keep previous completion timestamp */
	} else if (completed_at == "") {
		completed_at = last_completed;
	}
	if (!(active_run == false && (phase == "done" || phase == "failed")))
		completed_at = last_completed;
	let domains = [];
	let dparts = core.split_literal(validation_domains_raw, ",");
	for (let d in dparts) if (length(d) > 0) push(domains, d);
	let out = {
		schemaVersion: schema_version,
		running: enabled,
		enabled: enabled,
		scheduled: enabled,
		disabled: !enabled,
		active_run: active_run,
		jobRunning: active_run,
		speedtestCompleted: speedtest_completed,
		runId: run_id,
		requestId: request_id == "" ? null : request_id,
		phase: phase,
		last_result: result,
		error: error,
		ip_type: ip_type,
		ip_count: selected,
		requested_ip_count: requested,
		speedtest_protocol: protocol,
		best_ips: best,
		script_version: version,
		package_version: package_version,
		cfst_version: cfst_version == "" ? null : cfst_version,
		candidate_budget: budget,
		measurement_input_count: input_count,
		candidate_count: candidates,
		eligible_count: eligible,
		degraded_candidate_count: selected < requested,
		probeMetrics: probe_metrics,
		efficiency: probe_metrics,
		sourcePolicy: source_policy,
		learningContext: context,
		evidenceAggregate: evidence_aggregate,
		adaptiveMeasurement: adaptive,
		operationalHealth: operational,
		whyThisRun: why == "" ? null : why,
		tar: tar_ok,
		cfst_installed: cfst_ok,
		env: { tar: tar_ok, cfst_installed: cfst_ok },
		validationDomains: domains,
		sources: sources,
		publisher: publisher,
		intelligence: rill,
		decision: decision,
		confidenceLevel: core.coalesce(decision.confidenceLevel, null),
		confidenceReasons: core.coalesce(decision.confidenceReasons, []),
		requestedMode: core.coalesce(decision.requestedMode, null),
		effectiveMode: core.coalesce(decision.effectiveMode, null),
		fallbackReason: core.coalesce(decision.fallbackReason, null),
		authorityActionId: core.coalesce(decision.authorityActionId, null),
		nativeRillTop1Agreement: core.coalesce(decision.nativeRillTop1Agreement, null),
		rillTop3Overlap: core.coalesce(decision.rillTop3Overlap, null),
		transaction: transaction,
		directPath: direct_path,
		measurementScope: scope_json,
		measurementScopeTotal: scope_total,
		measurementScopeComplete: scope_complete,
		measurementScopeCheckedCount: scope_count,
		measurementScopePoolComplete: scope_pool_complete,
		measurementScopeLimitedHistory: !scope_complete,
		measurementScopeConfigMatches: true,
		candidateScope: candidate_scope,
		cfst_executor: cfst_executor,
		cfst_last_run: cfst_last_run,
		recovery: { active: recovery_active, remaining: recovery_remaining, error: recovery_error == "" ? null : recovery_error },
		status_updated_at: status_updated_at,
		last_completed_run_at: completed_at == "" ? null : completed_at,
		last_run: completed_at == "" ? null : completed_at
	};
	if (core.env("CFIP_WS_REUSE_PRESENT", "false") == "true") {
		let rr = core.read_file_value(input_dir + "/reuse_policy.json");
		if (!rr.ok) return 1;
		out.reusePolicy = core.coalesce(rr.value, {});
	}
	if (core.env("CFIP_WS_VALIDATION_PRESENT", "false") == "true") {
		let vv = core.read_file_value(input_dir + "/validation_summary.json");
		out.validation = vv.ok ? vv.value : {};
	}
	if (core.env("CFIP_WS_STDOUT", "false") == "true") {
		j.emit(out);
		return 0;
	}
	let w = j.write_atomic(status_file, out, { type: "object" });
	return w.ok ? 0 : 1;
};

export function cli_history_append() {
	let run_id = core.env("CFIP_RUN_ID", "");
	if (run_id == "") return 0;
	let inp = operational.op_collect_inputs();
	if (!op_append_run_history(inp)) return 1;
	if (core.env("CFIP_HISTORY_OPERATIONAL", "false") == "true") {
		let event = core.env("CFIP_OPERATIONAL_FINAL_EVENT", "completed-run");
		let reason = core.env("CFIP_OPERATIONAL_FINAL_REASON", core.env("CFIP_LAST_RESULT", ""));
		let dir = core.env("CFIP_STATUS_DIR", "/etc/cf_ip");
		operational.op_record_run_core(inp, event, reason, dir);
	}
	return 0;
};
