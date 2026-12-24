// Compatibility facade for the split CFIP report modules.
// Composes config/targets, adaptive, operational, reuse, mark and status
// modules inside one ucode process for cfip-report-cli.uc.
import * as j from "./cfip-json.uc";

let fs = require("fs");
import * as core from "./cfip-core.uc";
import * as adaptive from "./cfip-adaptive.uc";
import * as operational from "./cfip-operational.uc";
import * as reuse from "./cfip-reuse.uc";
import * as mark from "./cfip-mark.uc";
import * as status from "./cfip-status.uc";

export function apply_guardrails(...args) { return status.apply_guardrails(...args); };
export function coalesce(...args) { return core.coalesce(...args); };
export function combine_targets(...args) { return core.combine_targets(...args); };
export function copy_obj(...args) { return core.copy_obj(...args); };
export function env(...args) { return core.env(...args); };
export function env_int(...args) { return core.env_int(...args); };
export function github_mirror_ok(...args) { return core.github_mirror_ok(...args); };
export function is_ip_literal(...args) { return core.is_ip_literal(...args); };
export function is_ipv4_literal(...args) { return core.is_ipv4_literal(...args); };
export function is_ipv6_literal(...args) { return core.is_ipv6_literal(...args); };
export function is_space_all(...args) { return core.is_space_all(...args); };
export function is_valid_id(...args) { return core.is_valid_id(...args); };
export function legacy_targets(...args) { return core.legacy_targets(...args); };
export function load_cfg(...args) { return core.load_cfg(...args); };
export function lower(...args) { return core.lower(...args); };
export function normalize_domain_list(...args) { return core.normalize_domain_list(...args); };
export function normalize_targets(...args) { return core.normalize_targets(...args); };
export function redact_targets(...args) { return core.redact_targets(...args); };
export function remove_ws(...args) { return core.remove_ws(...args); };
export function replace_all(...args) { return core.replace_all(...args); };
export function split_literal(...args) { return core.split_literal(...args); };
export function split_ws(...args) { return core.split_ws(...args); };
export function targets_fingerprint(...args) { return core.targets_fingerprint(...args); };
export function to_num(...args) { return core.to_num(...args); };
export function to_str(...args) { return core.to_str(...args); };
export function trim_ws(...args) { return core.trim_ws(...args); };
export function truthy(...args) { return core.truthy(...args); };
export function unique_sorted(...args) { return core.unique_sorted(...args); };
export function upper(...args) { return core.upper(...args); };
export function validate_config(...args) { return core.validate_config(...args); };
export function validation_summary(...args) { return core.validation_summary(...args); };
export function adaptive_assessment(...args) { return adaptive.adaptive_assessment(...args); };
export function adaptive_context_fingerprint(...args) { return adaptive.adaptive_context_fingerprint(...args); };
export function adaptive_default_state(...args) { return adaptive.adaptive_default_state(...args); };
export function adaptive_effective_mode(...args) { return adaptive.adaptive_effective_mode(...args); };
export function adaptive_evidence(...args) { return adaptive.adaptive_evidence(...args); };
export function adaptive_next_audit(...args) { return adaptive.adaptive_next_audit(...args); };
export function adaptive_persisted_state(...args) { return adaptive.adaptive_persisted_state(...args); };
export function adaptive_status(...args) { return adaptive.adaptive_status(...args); };
export function adaptive_window(...args) { return adaptive.adaptive_window(...args); };
export function context_policy(...args) { return adaptive.context_policy(...args); };
export function operational_classify(...args) { return operational.operational_classify(...args); };
export function operational_default(...args) { return operational.operational_default(...args); };
export function operational_history(...args) { return operational.operational_history(...args); };
export function operational_rollup(...args) { return operational.operational_rollup(...args); };
export function operational_state(...args) { return operational.operational_state(...args); };
export function reuse_config_fingerprint(...args) { return reuse.reuse_config_fingerprint(...args); };
export function config_basis_matches(...args) { return mark.config_basis_matches(...args); };
export function current_hosts_health(...args) { return mark.current_hosts_health(...args); };
export function dp_legacy_mode(...args) { return mark.dp_legacy_mode(...args); };
export function dp_load_evidence(...args) { return mark.dp_load_evidence(...args); };
export function hosts_health_from_status(...args) { return mark.hosts_health_from_status(...args); };
export function hosts_mappings_fingerprint(...args) { return mark.hosts_mappings_fingerprint(...args); };
export function hosts_status(...args) { return mark.hosts_status(...args); };
export function mark_capability(...args) { return mark.mark_capability(...args); };
export function scope_select(...args) { return mark.scope_select(...args); };
export function status_report(...args) { return status.status_report(...args); };

export function cli(argv) {
	let cmd = length(argv) > 0 ? argv[0] : "";
	let status_dir = core.env("CFIP_STATUS_DIR", "/etc/cf_ip");
	let scheduler = core.env_int("CFIP_ADAPTIVE_SCHEDULER_VERSION", 3);
	if (cmd == "status") {
		let rc = status.status_report();
		return rc == null ? 0 : rc;
	}
	if (cmd == "scope-select") {
		let sf = length(argv) > 1 ? argv[1] : "";
		let mf = length(argv) > 2 ? argv[2] : "";
		let it = length(argv) > 3 ? argv[3] : "ipv4";
		let budget = length(argv) > 4 ? argv[4] : "128";
		let bypass = length(argv) > 5 ? argv[5] : "1";
		j.emit(mark.scope_select(sf, mf, it, budget, bypass, null, int(time())));
		return 0;
	}
	if (cmd == "vt-normalize-targets") {
		let raw = fs.stdin.read("all");
		let r = core.normalize_targets(raw);
		if (!r.ok) {
			printf("%s", r.error);
			return 1;
		}
		j.emit(r.targets);
		return 0;
	}
	if (cmd == "vt-legacy-targets") {
		let raw = fs.stdin.read("all");
		raw = replace(raw, "\n", "");
		j.emit(core.legacy_targets(raw));
		return 0;
	}
	if (cmd == "vt-combine-targets") {
		let raw = fs.stdin.read("all");
		let req;
		try { req = json(raw); } catch (e) { return 1; }
		if (type(req) != "object") return 1;
		let domains = type(req.domains) == "string" ? req.domains : "";
		let generic = type(req.generic) == "array" ? req.generic : [];
		j.emit(core.combine_targets(domains, generic));
		return 0;
	}
	if (cmd == "vt-redact-targets") {
		let raw = fs.stdin.read("all");
		let targets;
		try { targets = json(raw); } catch (e) { return 1; }
		if (type(targets) != "array") return 1;
		j.emit(core.redact_targets(targets));
		return 0;
	}
	if (cmd == "vt-fingerprint") {
		let raw = fs.stdin.read("all");
		let req;
		try { req = json(raw); } catch (e) { return 1; }
		if (type(req) != "object") return 1;
		let targets = type(req.targets) == "array" ? req.targets : [];
		let resolver = type(req.resolver) == "string" ? req.resolver : "";
		printf("%s", core.targets_fingerprint(targets, resolver));
		return 0;
	}
	if (cmd == "config-basis-matches") {
		let it = length(argv) > 1 ? argv[1] : "ipv4";
		let budget = length(argv) > 2 ? argv[2] : "0";
		let bypass = length(argv) > 3 ? argv[3] : "1";
		let raw = fs.stdin.read("all");
		let rec = null;
		try { rec = json(raw); } catch (e) { return 1; }
		if (type(rec) != "object") return 1;
		return mark.config_basis_matches(rec, it, budget, bypass) ? 0 : 1;
	}
	if (cmd == "write-status")
		return status.cli_write_status();
	if (cmd == "history-append")
		return status.cli_history_append();
	if (cmd == "operational-history") {
		let hp = core.env("CFIP_OPERATIONAL_HISTORY_FILE", status_dir + "/operational-history.json");
		j.emit(operational.operational_history(hp));
		return 0;
	}
	if (cmd == "operational-state") {
		j.emit(operational.operational_state(status_dir, scheduler));
		return 0;
	}
	if (cmd == "operational-state-name") {
		let st = operational.operational_state(status_dir, scheduler);
		printf("%s", core.coalesce(st.state, "healthy"));
		return 0;
	}
	if (cmd == "operational-default") {
		j.emit(operational.operational_default(status_dir, scheduler));
		return 0;
	}
	if (cmd == "operational-rollup") {
		let hist;
		if (core.env("CFIP_OP_ROLLUP_STDIN", "false") == "true") {
			let raw = fs.stdin.read("all");
			try { hist = json(raw); } catch (e) { return 1; }
		} else {
			let hp = core.env("CFIP_OPERATIONAL_HISTORY_FILE", status_dir + "/operational-history.json");
			hist = operational.operational_history(hp);
		}
		let window = core.env_int("CFIP_OPERATIONAL_ROLLING_WINDOW", 20);
		let minimum = core.env_int("CFIP_OPERATIONAL_MIN_SAMPLES", 5);
		j.emit(operational.operational_rollup(hist, window, minimum, scheduler));
		return 0;
	}
	if (cmd == "operational-classify") {
		let raw = fs.stdin.read("all");
		let envobj;
		try { envobj = json(raw); } catch (e) { return 1; }
		let cls = operational.operational_classify(envobj.rolling || {}, j.is_arr(envobj.reasons) ? envobj.reasons : []);
		printf("%s %s\n", cls.severity, cls.recommended);
		return 0;
	}
	if (cmd == "operational-record-item") {
		let inp = operational.op_collect_inputs();
		let completed = core.env("CFIP_OP_COMPLETED", "true") == "true";
		let result = core.env("CFIP_OP_RESULT", "");
		let reuse_result = core.env("CFIP_OP_REUSE_RESULT", "");
		j.emit(operational.op_item_from_inputs(inp, completed, result, reuse_result, int(time())));
		return 0;
	}
	if (cmd == "operational-upsert") {
		let raw = fs.stdin.read("all");
		let item;
		try { item = json(raw); } catch (e) { return 1; }
		if (type(item) != "object") return 1;
		let hp = operational.op_get_hist_file(status_dir);
		let hist = operational.operational_history(hp);
		let limit = core.env_int("CFIP_OPERATIONAL_HISTORY_LIMIT", 100);
		let next = operational.op_upsert_history(hist, item, limit);
		let w = j.write_atomic(hp, next, { type: "object" });
		return w.ok ? 0 : 1;
	}
	if (cmd == "operational-record-event") {
		if (core.env("CFIP_RUN_ID", "") == "") return 0;
		let inp = operational.op_collect_inputs();
		let event = core.env("CFIP_OP_EVENT", "");
		let result = core.env("CFIP_OP_RESULT", "");
		let reuse_result = core.env("CFIP_OP_REUSE_RESULT", "");
		let item = operational.op_item_from_inputs(inp, false, result, reuse_result, int(time()));
		let hp = operational.op_get_hist_file(status_dir);
		let hist = operational.operational_history(hp);
		let next = operational.op_upsert_history(hist, item, core.env_int("CFIP_OPERATIONAL_HISTORY_LIMIT", 100));
		let w = j.write_atomic(hp, next, { type: "object" });
		if (!w.ok) return 1;
		if (length(event) >= 12 && substr(event, 0, 12) == "reuse-failure")
			operational.op_apply_update("reuse-failure", result, inp, status_dir, scheduler, null);
		return 0;
	}
	if (cmd == "operational-record-run") {
		let inp = operational.op_collect_inputs();
		let event = core.env("CFIP_OP_EVENT", "completed-run");
		let reason = core.env("CFIP_OP_REASON", core.env("CFIP_LAST_RESULT", ""));
		let ok = operational.op_record_run_core(inp, event, reason, status_dir);
		return ok ? 0 : 1;
	}
	if (cmd == "operational-reason-codes") {
		let inp = operational.op_collect_inputs();
		j.emit(operational.op_reason_codes(core.env("CFIP_OP_EVENT", ""), inp.adaptive, inp.qualification, inp.meta, inp.metrics));
		return 0;
	}
	if (cmd == "operational-update")
		return operational.cli_operational_update();
	if (cmd == "operational-why") {
		let audit_due = core.env("CFIP_ADAPTIVE_AUDIT_DUE", "false") == "true";
		let reuse_attempted = core.env("CFIP_REUSE_ATTEMPTED", "false") == "true";
		let reuse_reason = core.env("CFIP_REUSE_FALLBACK_REASON", "");
		let adaptive_eff = core.env("CFIP_ADAPTIVE_EFFECTIVE_MODE", "off");
		let rill_mode = core.env("CFIP_RILL_MODE", "off");
		let out = "";
		if (audit_due) out = "Periodic audit due";
		else if (reuse_attempted && reuse_reason != "") out = "Full measurement: " + reuse_reason;
		else if (adaptive_eff == "guarded") {
			let plan_file = core.env("CFIP_ADAPTIVE_PLAN_FILE", "");
			let plan = core.read_obj_file(plan_file, {});
			let selected = core.coalesce(plan.selectedK, 0);
			let cid = core.env("CFIP_CONTEXT_POLICY_ID", "conservative-default");
			if (cid == "") cid = "conservative-default";
			out = "Guarded K=" + core.to_str(selected) + ": Context policy " + cid;
		} else if (adaptive_eff == "shadow") out = "Adaptive Shadow: Insufficient fresh evidence";
		else if (rill_mode == "assisted") out = "Candidate Assisted: qualification-gated Native Safe Top-K";
		else out = "Native measurement: Rill Shadow or disabled";
		printf("%s", out);
		return 0;
	}
	if (cmd == "reuse-config-fingerprint") {
		printf("%s\n", reuse.reuse_fp_from_env());
		return 0;
	}
	if (cmd == "reuse-state") {
		let path = core.env("CFIP_REUSE_STATE_FILE", status_dir + "/reuse-policy.json");
		j.emit(reuse.reuse_state_load(path));
		return 0;
	}
	if (cmd == "reuse-write-event") {
		let event = core.env("CFIP_OP_EVENT", "");
		let reason = core.env("CFIP_OP_REASON", "");
		let vp = core.json_num_arg(core.env("CFIP_OP_VALIDATION_PROBES", "0"), 0);
		let vr = core.json_num_arg(core.env("CFIP_OP_VALIDATION_RUNTIME", "0"), 0);
		let cf = core.env("CFIP_OP_CANDIDATES_FILE", "");
		return reuse.reuse_write_event_core(event, reason, vp, vr, cf) ? 0 : 1;
	}
	if (cmd == "reuse-hard-gate-reason") {
		let reason = reuse.reuse_hard_gate_reason();
		if (reason == "") return 1;
		printf("%s", reason);
		return 0;
	}
	if (cmd == "reuse-record-decision") {
		let actual = length(argv) > 1 ? argv[1] : "";
		let forced = length(argv) > 2 && argv[2] == "true";
		let reason = length(argv) > 3 ? argv[3] : "";
		let output = length(argv) > 4 ? argv[4] : core.env("CFIP_REUSE_DECISION_FILE", core.env("CFIP_RUNTIME_DIR", "/tmp/cf_ip") + "/reuse-decision.json");
		let out = {
			schemaVersion: 1, decisionKind: "native-reuse", actualPolicy: actual, forced: forced,
			reason: reason == "" ? null : reason, authority: "native-hard-gate", at: int(time())
		};
		let w = j.write_atomic(output, out, { type: "object" });
		return w.ok ? 0 : 1;
	}
	if (cmd == "reuse-current-candidates") {
		if (length(argv) < 3) return 2;
		return reuse.cli_reuse_current_candidates(argv[1], argv[2]);
	}
	if (cmd == "reuse-executor-reason") {
		if (length(argv) < 2) return 2;
		printf("%s\n", reuse.cli_reuse_executor_reason(argv[1]));
		return 0;
	}
	if (cmd == "reuse-quality-ok") {
		if (length(argv) < 2) return 2;
		return reuse.cli_reuse_quality_ok(argv[1]);
	}
	if (cmd == "reuse-saved-probes") {
		if (length(argv) < 2) return 2;
		printf("%d\n", reuse.cli_reuse_saved_probes(argv[1]));
		return 0;
	}
	return 2;
};
