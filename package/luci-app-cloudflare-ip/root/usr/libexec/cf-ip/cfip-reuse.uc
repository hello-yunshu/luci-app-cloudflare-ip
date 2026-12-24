// Reuse policy state, fingerprint and validation decision helpers.
import * as j from "./cfip-json.uc";
import * as core from "./cfip-core.uc";

let fs = require("fs");

export function reuse_config_fingerprint(c, val) {
	let payload;
	if (val.mode == "generic" && val.fingerprint != "") {
		payload = { mode: "generic", targetsFingerprint: val.fingerprint, domains: val.target_domains, ipType: c.CFIP_IP_TYPE, protocol: c.CFIP_SPEEDTEST_PROTOCOL, sourcePolicy: c.CFIP_SOURCE_POLICY };
	} else {
		payload = { domains: val.target_domains, ipType: c.CFIP_IP_TYPE, protocol: c.CFIP_SPEEDTEST_PROTOCOL, sourcePolicy: c.CFIP_SOURCE_POLICY };
	}
	return j.sha256_hex(j.json_compact(payload) + "\n");
};

export function reuse_default_state() {
	return {
		schemaVersion: 1, lastFullOptimizeAt: 0, lastValidationAt: 0, validationSuccess: false,
		configFingerprint: null, reuseCount: 0, fullOptimizeCount: 0, savedProbes: null,
		savedRuntimeSeconds: null, validationProbeCount: 0, validationRuntimeSeconds: 0,
		fullOptimizeCandidates: [], recent: []
	};
};

export function reuse_state_load(path) {
	let st = fs.stat(path);
	let nonempty = st != null && st.type == "file" && st.size > 0;
	let r = j.read(path, { type: "object" });
	if (r.ok && r.value.schemaVersion == 1)
		return r.value;
	if (nonempty)
		j.quarantine(path, { stamp: core.env("CFIP_QUARANTINE_STAMP", j.stamp_now()) });
	return reuse_default_state();
};

export function reuse_fp_from_env() {
	let mode = core.env("CFIP_VALIDATION_MODE", "legacy");
	let fp = core.env("CFIP_VALIDATION_TARGETS_FINGERPRINT", "");
	let policy = core.env("CFIP_SOURCE_POLICY", "");
	if (policy == "") policy = "balanced";
	let payload;
	if (mode == "generic" && fp != "") {
		payload = {
			mode: "generic", targetsFingerprint: fp,
			domains: core.env("CFIP_TARGET_DOMAINS", ""), ipType: core.env("CFIP_IP_TYPE", ""),
			protocol: core.env("CFIP_SPEEDTEST_PROTOCOL", ""), sourcePolicy: policy
		};
	} else {
		payload = {
			domains: core.env("CFIP_TARGET_DOMAINS", ""), ipType: core.env("CFIP_IP_TYPE", ""),
			protocol: core.env("CFIP_SPEEDTEST_PROTOCOL", ""), sourcePolicy: policy
		};
	}
	return j.sha256_hex(j.json_compact(payload) + "\n");
};

export function reuse_write_event_core(event, reason, validation_probes, validation_runtime, candidates_file) {
	let path = core.env("CFIP_REUSE_STATE_FILE", core.env("CFIP_STATUS_DIR", "/etc/cf_ip") + "/reuse-policy.json");
	let state = reuse_state_load(path);
	let fp = reuse_fp_from_env();
	let now = int(time());
	let candidates = [];
	if (event == "full-optimize-success" && candidates_file != "") {
		let st = fs.stat(candidates_file);
		if (st != null && st.type == "file" && st.size > 0) {
			let r = core.read_file_value(candidates_file);
			if (!r.ok || !j.is_arr(r.value)) return false;
			for (let x in r.value) {
				if (type(x) != "object" || !j.is_str(x.ip)) continue;
				let family = core.coalesce(x.family, null);
				let loss = null;
				if (j.is_num(x.lossRate) && x.lossRate >= 0 && x.lossRate <= 1) loss = x.lossRate;
				push(candidates, { ip: x.ip, family: family, lossRate: loss });
			}
		}
	}
	let recent = j.is_arr(state.recent) ? core.copy_arr(state.recent) : [];
	push(recent, { event: event, reason: reason == "" ? null : reason, at: now });
	if (length(recent) > 32) recent = slice(recent, length(recent) - 32, length(recent));
	let out = core.copy_obj(state);
	out.schemaVersion = 1;
	out.configFingerprint = fp;
	out.recent = recent;
	if (event == "full-optimize-success") {
		out.probeGuard = core.env("CFIP_PROBE_GUARD", "standard");
		out.lastFullOptimizeAt = now;
		out.lastValidationAt = now;
		out.validationSuccess = true;
		out.fullOptimizeCount = core.to_num(core.coalesce(state.fullOptimizeCount, 0), 0) + 1;
		out.fullOptimizeCandidates = candidates;
	} else if (event == "reuse-success") {
		out.lastValidationAt = now;
		out.validationSuccess = true;
		out.reuseCount = core.to_num(core.coalesce(state.reuseCount, 0), 0) + 1;
		out.savedProbes = null;
		out.savedRuntimeSeconds = null;
		out.validationProbeCount = core.to_num(core.coalesce(state.validationProbeCount, 0), 0) + validation_probes;
		out.validationRuntimeSeconds = core.to_num(core.coalesce(state.validationRuntimeSeconds, 0), 0) + validation_runtime;
	} else if (event == "reuse-failure") {
		out.lastValidationAt = now;
		out.validationSuccess = false;
	}
	let w = j.write_atomic(path, out, { type: "object" });
	return w.ok;
};

export function reuse_hard_gate_reason() {
	if (core.env("CFIP_REUSE_ENABLED", "true") != "true") return "reuse_disabled";
	let status_file = core.env("CFIP_STATUS_FILE", "");
	let sf = status_file == "" ? { ok: false } : core.read_file_value(status_file);
	if (!sf.ok || type(sf.value) != "object") return "current_ip_missing";
	let status = sf.value;
	if (!(j.is_arr(status.best_ips) && length(status.best_ips) > 0)) return "current_ip_missing";
	let state_path = core.env("CFIP_REUSE_STATE_FILE", core.env("CFIP_STATUS_DIR", "/etc/cf_ip") + "/reuse-policy.json");
	let state = reuse_state_load(state_path);
	let fp = reuse_fp_from_env();
	let state_fp = core.str_or_empty(core.coalesce(state.configFingerprint, ""));
	if (state_fp != fp) return "configuration_changed";
	let guard = core.env("CFIP_PROBE_GUARD", "");
	if (guard == "") guard = "standard";
	let state_guard = core.str_or_empty(core.coalesce(state.probeGuard, "standard"));
	if (state_guard != guard) return "configuration_changed";
	let last_full = state.lastFullOptimizeAt;
	let lfs = (type(last_full) == "string") ? last_full : (j.is_num(last_full) ? sprintf("%d", int(last_full)) : "");
	if (!(length(lfs) > 0 && int(core.to_num(lfs, 0)) > 0 && core.to_num(lfs, null) != null && lfs == sprintf("%d", int(core.to_num(lfs, 0)))))
		return "no_completed_full_optimize";
	let now = int(time());
	let max_interval = core.to_num(core.env("CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL", "0"), 0);
	if (max_interval == null) max_interval = 0;
	if (now - int(last_full) > max_interval) return "full_optimize_interval_expired";
	let last_validation = state.lastValidationAt;
	let lvs = (type(last_validation) == "string") ? last_validation : (j.is_num(last_validation) ? sprintf("%d", int(last_validation)) : "");
	let lvn = core.to_num(lvs, null);
	if (!(length(lvs) > 0 && lvn != null && lvs == sprintf("%d", int(lvn)) && lvn > 0 && core.is_true_bool(state.validationSuccess)))
		return "previous_validation_failed";
	let lr = core.coalesce(status.last_result, "unknown");
	if (!(lr == "success" || lr == "warning")) return "recent_run_failed";
	return "";
};

export function cli_reuse_current_candidates(status_file, output_file) {
	let state_path = core.env("CFIP_REUSE_STATE_FILE", core.env("CFIP_STATUS_DIR", "/etc/cf_ip") + "/reuse-policy.json");
	let state = reuse_state_load(state_path);
	let sf = core.read_file_value(status_file);
	if (!sf.ok || type(sf.value) != "object") return 1;
	let best = j.is_arr(sf.value.best_ips) ? sf.value.best_ips : [];
	let all = j.is_arr(state.fullOptimizeCandidates) ? state.fullOptimizeCandidates : [];
	let n = core.json_num_arg(core.env("CFIP_IP_COUNT", ""), null);
	if (n == null) return 1;
	n = int(n);
	let out = [];
	for (let raw_ip in best) {
		let ip = type(raw_ip) == "string" ? raw_ip : core.to_str(raw_ip);
		let family = index(ip, ":") >= 0 ? "ipv6" : "ipv4";
		let loss = null;
		for (let cand in all) {
			if (type(cand) == "object" && cand.ip == ip && cand.family == family && j.is_num(cand.lossRate)) {
				loss = cand.lossRate;
				break;
			}
		}
		push(out, {
			ip: ip, family: family, origin: "reuse-current", sources: ["current"],
			sourceClass: "current", sourceCount: 0, stale: false, lossRate: loss
		});
	}
	if (n < 0) n = 0;
	if (length(out) > n) out = slice(out, 0, n);
	let w = j.write_atomic(output_file, out, { type: "array" });
	if (!w.ok) return 1;
	return length(out) == n ? 0 : 2;
};

export function cli_reuse_quality_ok(probe_file) {
	let r = core.read_file_value(probe_file);
	if (!r.ok || type(r.value) != "object") return 1;
	let probes = r.value.probes;
	if (!j.is_arr(probes)) return 1;
	let loss_limit = core.to_num(core.env("CFIP_REUSE_LOSS_LIMIT", ""), null);
	let ttfb_limit = core.to_num(core.env("CFIP_REUSE_TTFB_LIMIT", ""), null);
	let total_limit = core.to_num(core.env("CFIP_REUSE_TOTAL_LIMIT", ""), null);
	if (loss_limit == null || ttfb_limit == null || total_limit == null) return 1;
	for (let p in probes) {
		if (type(p) != "object") return 1;
		if (!core.is_true_bool(p.success)) return 1;
		if (!(j.is_num(p.lossRate) && p.lossRate <= loss_limit)) return 1;
		let ttfb = p.ttfbMs;
		if (ttfb == null || ttfb == false) ttfb = 999999;
		let total = p.totalMs;
		if (total == null || total == false) total = 999999;
		if (!(j.is_num(ttfb) && ttfb <= ttfb_limit)) return 1;
		if (!(j.is_num(total) && total <= total_limit)) return 1;
	}
	return 0;
};

export function cli_reuse_executor_reason(probe_file) {
	let r = core.read_file_value(probe_file);
	if (r.ok && type(r.value) == "object" && j.is_arr(r.value.probes)) {
		for (let p in r.value.probes) {
			if (type(p) != "object") continue;
			if (p.executorFailure == true || p.errorClass == "protocol_unsupported_in_mode" || p.errorClass == "http2_unsupported") {
				let ec = p.errorClass;
				if (ec == null || ec == false) return "measurement_executor_failed";
				return core.to_str(ec);
			}
		}
	}
	return "measurement_executor_failed";
};

export function cli_reuse_saved_probes(probe_file) {
	let r = core.read_file_value(probe_file);
	if (r.ok && type(r.value) == "object" && j.is_arr(r.value.probes))
		return length(r.value.probes);
	return 0;
};
