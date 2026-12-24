// Mark capability, task state, migration and measurement risk projections.
import * as j from "./cfip-json.uc";
import * as core from "./cfip-core.uc";
import { jqeq } from "./cfip-mark-dp.uc";

let fs = require("fs");

export function mark_capability(c, dp, scope_id, scope_checked_at, scope_stale, now) {
	let runtime_dir = core.env("CFIP_RUNTIME_DIR", "/tmp/cf_ip");
	let mark_rt = core.env("CFIP_MARK_RUNTIME_DIR", runtime_dir + "/mark-install");
	let libdir = core.env("CFIP_LIB_DIR", "/usr/libexec/cf-ip");
	let platform_ok = core.env("CFIP_SHELL_MARK_PLATFORM_OK", "false") == "true";
	// Installed component fields come from local package/binaries state, never
	// from online feed eligibility.
	let format = core.env("CFIP_SHELL_MARK_FORMAT", "");
	let arch = core.env("CFIP_SHELL_MARK_ARCH", "");
	let release = core.env("CFIP_SHELL_MARK_RELEASE", "");
	let version = core.env("CFIP_SHELL_MARK_VERSION", "");
	let manifest = libdir + "/mark-exec-compat.json";
	let curl_bin = core.env("CFIP_MARK_CURL_BIN", libdir + "/cfip-mark-curl");
	let cfst_bin = core.env("CFIP_MARK_CFST_BIN", libdir + "/cfst-mark");
	let managed = fs.stat(curl_bin) != null || fs.stat(cfst_bin) != null;
	let comp_state = "absent", abi = "", cfst = "";
	if (version != "") {
		let curl_ok = core.env("CFIP_SHELL_MARK_CURL_OK", "false") == "true";
		let cfst_ok = core.env("CFIP_SHELL_MARK_CFST_OK", "false") == "true";
		let mst = fs.stat(manifest);
		let mr = (mst != null && mst.type == "file") ? j.read(manifest, { type: "object" }) : { ok: false };
		if (!curl_ok || !cfst_ok || !mr.ok) {
			comp_state = "incomplete";
		} else {
			abi = core.to_str(core.coalesce(mr.value.executorAbi, ""));
			cfst = core.to_str(core.coalesce(mr.value.cfstVersion, ""));
			if (abi != core.env("CFIP_MARK_ABI", "1") || cfst != core.env("CFIP_MARK_CFST_VERSION", "v2.3.5-cfi-mark"))
				comp_state = "incompatible";
			else
				comp_state = "installed";
		}
	} else if (managed) {
		comp_state = "unknown";
	}
	if (comp_state == "installed" && dp.reason == "mark_execution_not_proven")
		comp_state = "preflight_failed";
	let component = {
		state: comp_state,
		installedVersion: version == "" ? null : version,
		executorAbi: abi == "" ? null : abi,
		cfstVersion: cfst == "" ? null : cfst
	};
	// cached feed info
	let info = null;
	let info_file = mark_rt + "/info.json";
	let ist = fs.stat(info_file);
	if (ist != null && ist.type == "file" && ist.size > 0) {
		let ir = j.read(info_file);
		if (ir.ok) {
			let o = ir.value;
			let age_raw = core.coalesce(o.checkedAt, 0);
			let age = null;
			if (j.is_num(age_raw) && core.is_intlike_num(age_raw) && age_raw >= 0) age = age_raw;
			else if (type(age_raw) == "string" && core.all_digits(age_raw)) age = int(age_raw);
			let ttl = core.env_int("CFIP_MARK_INFO_TTL", 3600);
			if (age != null && !(now - age > ttl)) {
				let ok = true;
				if (dp.fingerprint != "" && !jqeq(o.pathFingerprint, dp.fingerprint)) ok = false;
				if (scope_id != "" && !jqeq(core.coalesce(o.scopeId, ""), scope_id)) ok = false;
				if (ok) info = o;
			}
		}
	}
	let availability = "unknown";
	let infoObj = type(info) == "object";
	if (info != null && infoObj)
		availability = core.coalesce(info.packageAvailability, "unknown");
	let applicability;
	if (c.CFIP_BYPASS_PROXY == "0" || dp.mode == "disabled") applicability = "not_needed";
	else if (dp.proven == true && (dp.mode == "native" || dp.mode == "identity")) applicability = "not_needed";
	else applicability = core.coalesce(dp.mark_analysis.applicability, "unknown");
	let analysis = dp.mark_analysis;
	let reason_code = core.coalesce(analysis.reasonCode, "");
	if (reason_code == "") reason_code = dp.reason == "" ? "candidate_scope_pending" : dp.reason;
	let checked = core.coalesce(analysis.checkedCount, 0);
	let total = core.coalesce(analysis.totalCount, 0);
	let complete = analysis.scopeComplete == true;
	let eligible = false;
	if (applicability == "candidate_verified" && availability == "available" && scope_id != "" && scope_stale != true && infoObj
		&& info.trusted == true && info.compatible == true && type(info.package) == "object"
		&& type(info.package.version) == "string"
		&& info.package.format == (format == "" ? info.package.format : format)
		&& ((info.package.format == "ipk" && type(info.package.sha256) == "string") || info.package.format == "apk")) {
		eligible = comp_state == "absent";
	}
	if (applicability == "candidate_verified" && scope_stale == true)
		reason_code = "scope_stale";
	let mv = core.coalesce(analysis.value, null);
	let mm = core.coalesce(analysis.mask, null);
	let mark_obj = mv == null ? null : { value: mv, mask: mm };
	return {
		schemaVersion: 1,
		applicability: applicability,
		component: component.state,
		componentDetail: component,
		packageAvailability: availability,
		reasonCode: reason_code,
		checkedScope: {
			checkedCount: checked,
			totalCount: total,
			scopeComplete: complete,
			addresses: dp.scope_json_array != null ? dp.scope_json_array : [],
			scopeId: scope_id == "" ? null : scope_id,
			stale: scope_stale == true,
			checkedAt: scope_checked_at > 0 ? scope_checked_at : null
		},
		installedVersion: component.installedVersion,
		compatibleVersion: infoObj ? core.coalesce(info.package.version, null) : null,
		packageFormat: format == "" ? null : format,
		architecture: arch == "" ? null : arch,
		openwrtRelease: release == "" ? null : release,
		platformSupported: platform_ok,
		installEligible: eligible,
		package: infoObj ? core.coalesce(info.package, null) : null,
		manualInstructions: infoObj ? core.coalesce(info.manualInstructions, null) : null,
		mark: mark_obj,
		checkedAt: scope_checked_at > 0 ? scope_checked_at : int(now)
	};
};
export function read_mark_task() {
	let runtime_dir = core.env("CFIP_RUNTIME_DIR", "/tmp/cf_ip");
	let mark_rt = core.env("CFIP_MARK_RUNTIME_DIR", runtime_dir + "/mark-install");
	let file = mark_rt + "/task.json";
	let st = fs.stat(file);
	if (st == null || st.type != "file" || st.size <= 0)
		return null;
	let r = j.read(file, { type: "object" });
	if (!r.ok || type(r.value.taskId) != "string")
		return null;
	let t = core.copy_obj(r.value);
	delete t.tokenHash;
	return t;
};
export function migration_status(status_dir) {
	let file = core.env("CFIP_MIGRATION_STATE_FILE", status_dir + "/migration.json");
	let st = fs.lstat(file);
	if (st == null || st.type != "file") return null;
	let r = j.read(file, { type: "object" });
	if (!r.ok || r.value.state != "paused") return null;
	let out = core.copy_obj(r.value);
	out.visible = true;
	return out;
};
export function measurement_risk() {
	let file = core.env("CFIP_TXN_RESULT_FILE", "");
	if (file == "") return null;
	let st = fs.stat(file);
	if (st == null || st.type != "file") return null;
	let r = j.read(file, { type: "object" });
	if (!r.ok) return null;
	if (r.value.reason == "measurement_path_intervention" || r.value.reason == "measurement_path_rule_intervention")
		return { state: "suspected", reason: r.value.reason, directPathProven: false };
	return null;
};
