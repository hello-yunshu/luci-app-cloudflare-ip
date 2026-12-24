// cfip-install.uc — ucode backend for mark-install.sh JSON operations.
// Replaces runtime legacy JSON tool calls in the Mark install/repair path. Keeps the original
// token, signature, architecture/ABI, path-fingerprint, scope, concurrency and
// fail-closed semantics; field types, nulls, exit codes and compact output are
// kept aligned with the old legacy JSON tool implementation.

import * as j from "./cfip-json.uc";

let fs = require("fs");

function read_file(path) {
	if (path == null) return null;
	try { return fs.readfile(path); } catch (e) { return null; }
}

// An argument is either a readable file path or a JSON value.
function load_arg(arg) {
	if (arg == null) return { ok: false, value: null };
	let raw = null;
	if (arg == "-") raw = fs.stdin.read("all");
	else {
		raw = read_file(arg);
		if (raw == null) raw = arg;
	}
	try { return { ok: true, value: json(raw) }; } catch (e) { return { ok: false, value: null }; }
}

function parse_value(s) {
	if (s == null) return { ok: false, value: null };
	try { return { ok: true, value: json(s) }; } catch (e) { return { ok: false, value: null }; }
}

function dot_get(v, path) {
	let parts = split(path, ".");
	let cur = v;
	for (let k in parts) {
		if (cur == null || type(cur) != "object" || !exists(cur, k)) return null;
		cur = cur[k];
	}
	return cur;
}

function scalar_text(v) {
	if (v == null) return "null";
	let t = type(v);
	if (t == "string") return v;
	if (t == "bool") return v ? "true" : "false";
	return j.json_compact(v);
}

function as_bool(s) { return s == "true"; }
function as_num(s) {
	let p = parse_value(s);
	if (p.ok && j.is_num(p.value)) return p.value;
	if (s != null && length(trim("" + s)) > 0) return +s;
	return 0;
}

function str_or_null(v) { return v == null ? null : v; }

// ---- predicates ----

function cmd_is_object(argv) {
	let p = load_arg(argv[1]);
	return (p.ok && j.is_obj(p.value)) ? 0 : 1;
}

function cmd_task_valid(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok ? p.value : null;
	if (!j.is_obj(v)) return 1;
	if (!j.is_str(v.taskId)) return 1;
	return 0;
}

function cmd_is_true(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok ? dot_get(p.value, argv[2]) : null;
	return v === true ? 0 : 1;
}

function cmd_eq(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok ? dot_get(p.value, argv[2]) : null;
	return scalar_text(v) == argv[3] ? 0 : 1;
}

// ---- scalar reads ----

function cmd_get(argv) {
	let p = load_arg(argv[1]);
	let def = argv[3] == null ? "" : argv[3];
	let v = p.ok ? dot_get(p.value, argv[2]) : null;
	if (v == null) { printf("%s", def); return 0; }
	printf("%s", scalar_text(v));
	return 0;
}

function cmd_get_obj(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok ? dot_get(p.value, argv[2]) : null;
	j.emit(v == null ? null : v);
	return 0;
}

// Join a string/number array at a dotted path using a separator.
function cmd_join(argv) {
	let p = load_arg(argv[1]);
	let arr = p.ok ? dot_get(p.value, argv[2]) : null;
	let sep = argv[3] || ",";
	let out = [];
	if (j.is_arr(arr)) {
		for (let x in arr) push(out, scalar_text(x));
	}
	printf("%s", join(sep, out));
	return 0;
}

// ---- record transforms ----

function cmd_del(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok && j.is_obj(p.value) ? p.value : {};
	let out = {};
	for (let k in v) if (k != argv[2]) out[k] = v[k];
	j.emit(out);
	return 0;
}

// Shallow merge: argv[1] = base object; remaining args are key=json RHS.
function cmd_merge(argv) {
	let bp = load_arg(argv[1]);
	let out = bp.ok && j.is_obj(bp.value) ? bp.value : {};
	for (let i = 2; i < length(argv); i++) {
		let kv = argv[i];
		let at = index(kv, "=");
		if (at < 0) continue;
		let key = substr(kv, 0, at);
		let rhs = substr(kv, at + 1);
		let pv = parse_value(rhs);
		out[key] = pv.ok ? pv.value : rhs;
	}
	j.emit(out);
	return 0;
}

// ---- component ----

function cmd_component(argv) {
	let state = argv[1] || "absent";
	let version = argv[2] || "";
	let abi = argv[3] || "";
	let cfst = argv[4] || "";
	j.emit({
		state: state,
		installedVersion: version == "" ? null : version,
		executorAbi: abi == "" ? null : abi,
		cfstVersion: cfst == "" ? null : cfst
	});
	return 0;
}

// ---- apk info ----

function cmd_apk_info(argv) {
	let p = load_arg(argv[1]);
	let pkg = argv[2];
	let arr = p.ok && j.is_arr(p.value) ? p.value : null;
	if (arr == null) { printf("invalid apk info"); return 1; }
	let matched = [];
	for (let x in arr) if (j.is_obj(x) && x.name == pkg) push(matched, x);
	if (length(matched) != 1) { printf("package_count"); return 1; }
	let e = matched[0];
	if (!j.is_str(e.version) || length(e.version) == 0) return 1;
	let size = e[" installed-size"] || e["installed-size"] || 0;
	let provides = e.provides;
	let prov = j.is_arr(provides) ? join(",", provides) : "";
	printf("%s\t%s\t%s", e.version, scalar_text(size), prov);
	return 0;
}

// ---- token ----

function cmd_token_object(argv) {
	let hash = argv[1];
	let expires = as_num(argv[2]);
	let ip = parse_value(argv[3]);
	let info = ip.ok && j.is_obj(ip.value) ? ip.value : {};
	let pk = j.is_obj(info.package) ? info.package : {};
	j.emit({
		schemaVersion: 1,
		tokenHash: hash,
		expiresAt: expires,
		package: info.package,
		pathFingerprint: info.pathFingerprint,
		architecture: pk.architecture,
		format: pk.format,
		version: pk.version,
		sha256: pk.sha256,
		filename: pk.filename,
		sourceBase: pk.sourceBase,
		scopeId: info.scopeId == null ? "" : info.scopeId,
		scopeCheckedAt: info.scopeCheckedAt == null ? 0 : as_num(info.scopeCheckedAt)
	});
	return 0;
}

// L378: trusted, compatible, package.version string, format match, ipk sha256.
function cmd_info_valid(argv) {
	let p = load_arg(argv[1]);
	let format = argv[2] || "";
	let v = p.ok ? p.value : null;
	if (!j.is_obj(v) || v.trusted !== true || v.compatible !== true) return 1;
	let pk = j.is_obj(v.package) ? v.package : {};
	if (!j.is_str(pk.version)) return 1;
	let want = format == "" ? pk.format : format;
	if (pk.format != want) return 1;
	if (pk.format == "ipk" && !j.is_str(pk.sha256)) return 1;
	return 0;
}

// ---- capability object (L393) ----

function cmd_capability(argv) {
	// 1 platformOk 2 format 3 arch 4 release 5 componentJson 6 availability
	// 7 applicability 8 reasonCode 9 eligible 10 infoJson 11 checked 12 total
	// 13 complete 14 scopeJson 15 analysisJson 16 scopeId 17 scopeStale
	// 18 scopeCheckedAt
	let platform_ok = as_bool(argv[1]);
	let format = argv[2] || "";
	let arch = argv[3] || "";
	let release = argv[4] || "";
	let cp = parse_value(argv[5]);
	let component = cp.ok && j.is_obj(cp.value) ? cp.value : {};
	let availability = argv[6] || "unknown";
	let applicability = argv[7] || "";
	let reason_code = argv[8] || "";
	let eligible = as_bool(argv[9]);
	let ip = parse_value(argv[10]);
	let info = ip.ok ? ip.value : null;
	let checked = as_num(argv[11]);
	let total = as_num(argv[12]);
	let complete = as_bool(argv[13]);
	let sp = parse_value(argv[14]);
	let scope = sp.ok && j.is_arr(sp.value) ? sp.value : [];
	let ap = parse_value(argv[15]);
	let analysis = ap.ok && j.is_obj(ap.value) ? ap.value : {};
	let scope_id = argv[16] || "";
	let scope_stale = as_bool(argv[17]);
	let scope_checked_at = as_num(argv[18]);

	let info_obj = j.is_obj(info) ? info : null;
	let analysis_value = exists(analysis, "value") ? analysis.value : null;
	let out = {
		schemaVersion: 1,
		applicability: applicability,
		component: component.state == null ? null : component.state,
		componentDetail: component,
		packageAvailability: availability,
		reasonCode: reason_code,
		checkedScope: {
			checkedCount: checked,
			totalCount: total,
			scopeComplete: complete,
			addresses: scope,
			scopeId: scope_id == "" ? null : scope_id,
			stale: scope_stale,
			checkedAt: scope_checked_at > 0 ? scope_checked_at : null
		},
		installedVersion: component.installedVersion,
		compatibleVersion: info_obj != null && j.is_obj(info_obj.package) ? info_obj.package.version : null,
		packageFormat: format == "" ? null : format,
		architecture: arch == "" ? null : arch,
		openwrtRelease: release == "" ? null : release,
		platformSupported: platform_ok,
		installEligible: eligible,
		package: info_obj != null && j.is_obj(info_obj.package) ? info_obj.package : null,
		manualInstructions: info_obj != null ? info_obj.manualInstructions : null,
		mark: analysis_value == null ? null : { value: analysis_value, mask: exists(analysis, "mask") ? analysis.mask : null },
		checkedAt: scope_checked_at > 0 ? scope_checked_at : time()
	};
	j.emit(out);
	return 0;
}

// ---- info object (L596) ----

function cmd_info_object(argv) {
	// 1 checkedAt 2 format 3 arch 4 release 5 version 6 filename 7 sha 8 size
	// 9 provides 10 depends 11 sourceBase 12 pathFingerprint 13 scopeId
	// 14 scopeCheckedAt 15 feedHost
	let checked_at = as_num(argv[1]);
	let format = argv[2] || "";
	let arch = argv[3] || "";
	let release = argv[4] || "";
	let version = argv[5] || "";
	let filename = argv[6] || "";
	let sha = argv[7] || "";
	let size = as_num(argv[8]);
	let source_base = argv[11] || "";
	let fp = argv[12] || "";
	let scope_id = argv[13] || "";
	let scope_checked_at = as_num(argv[14]);
	let out = {
		schemaVersion: 1,
		checkedAt: checked_at,
		packageAvailability: "available",
		trusted: true,
		compatible: true,
		scopeId: scope_id,
		scopeCheckedAt: scope_checked_at,
		package: {
			name: "cloudflare-ip-mark-exec",
			version: version,
			format: format,
			architecture: arch,
			release: release,
			filename: filename == "" ? null : filename,
			sha256: sha == "" ? null : sha,
			sizeBytes: size > 0 ? size : null,
			source: "yun-signed-feed",
			sourceBase: source_base
		},
		pathFingerprint: fp,
		manualInstructions: { package: "cloudflare-ip-mark-exec", feedBase: source_base, format: format }
	};
	j.emit(out);
	return 0;
}

// ---- task transforms ----

function cmd_task_select(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok && j.is_obj(p.value) ? p.value : {};
	let id = argv[2] || "";
	if (id != "" && v.taskId != id) { j.emit(null); return 0; }
	let out = {};
	for (let k in v) out[k] = v[k];
	out.updatedAt = time();
	j.emit(out);
	return 0;
}

function cmd_recover_observed(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok && j.is_obj(p.value) ? p.value : {};
	let id = argv[2];
	let now = as_num(argv[3]);
	if (v.taskId != id) { j.emit(null); return 0; }
	let w = j.is_obj(v.worker) ? v.worker : {};
	w.alive = false;
	w.transactionObserved = true;
	let out = {};
	for (let k in v) out[k] = v[k];
	out.worker = w;
	out.updatedAt = now;
	j.emit(out);
	return 0;
}

function cmd_recover_failed(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok && j.is_obj(p.value) ? p.value : {};
	let reason = argv[2];
	let version = argv[3] || "";
	let now = as_num(argv[4]);
	let w = j.is_obj(v.worker) ? v.worker : {};
	w.alive = false;
	let out = {};
	for (let k in v) out[k] = v[k];
	out.phase = "failed";
	out.state = "failed";
	out.errorCode = reason;
	out.retryable = true;
	out.recoveredAt = now;
	out.finishedAt = now;
	out.installed = version != "";
	out.installedVersion = version == "" ? null : version;
	out.worker = w;
	j.emit(out);
	return 0;
}

function cmd_phase_update(argv) {
	// 1 taskJson 2 phase 3 error 4 now 5 extraJson
	let p = load_arg(argv[1]);
	let v = p.ok && j.is_obj(p.value) ? p.value : {};
	let phase = argv[2];
	let error = argv[3] || "";
	let now = as_num(argv[4]);
	let ep = parse_value(argv[5]);
	let extra = ep.ok && j.is_obj(ep.value) ? ep.value : {};
	let state;
	if (phase == "complete" || phase == "done") state = "done";
	else if (phase == "recheck_failed") state = "recheck_failed";
	else if (phase == "canceled") state = "canceled";
	else if (phase == "failed") state = "failed";
	else state = "running";
	let out = {};
	for (let k in v) out[k] = v[k];
	out.phase = phase;
	out.state = state;
	out.errorCode = error == "" ? null : error;
	if (phase == "complete" || phase == "done" || phase == "recheck_failed" || phase == "canceled" || error != "") {
		out.finishedAt = now;
	}
	out.updatedAt = now;
	for (let k in extra) out[k] = extra[k];
	j.emit(out);
	return 0;
}

function cmd_cancel_update(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok && j.is_obj(p.value) ? p.value : {};
	let now = as_num(argv[2]);
	if (v.phase != "queued" && v.phase != "waiting_lock") { j.emit(v); return 0; }
	let out = {};
	for (let k in v) out[k] = v[k];
	out.phase = "canceled";
	out.state = "canceled";
	out.cancelRequested = true;
	out.canceledAt = now;
	out.finishedAt = now;
	out.updatedAt = now;
	out.errorCode = null;
	j.emit(out);
	return 0;
}

// ---- confirmation validation ----

function cmd_confirm_valid(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok ? p.value : null;
	if (!j.is_obj(v)) return 1;
	if (v.confirmed !== true) return 1;
	if (!j.is_str(v.confirmationToken)) return 1;
	if (length(v.confirmationToken) != 48) return 1;
	let ks = keys(v);
	let rest = [];
	for (let k in ks) if (k != "ubus_rpc_session") push(rest, k);
	rest = sort(rest);
	if (length(rest) != 2) return 1;
	if (rest[0] != "confirmationToken" || rest[1] != "confirmed") return 1;
	return 0;
}

function cmd_token_valid(argv) {
	// 1 tokenJson 2 hash 3 now 4 fp 5 arch 6 format 7 scopeId
	let p = load_arg(argv[1]);
	let v = p.ok && j.is_obj(p.value) ? p.value : {};
	if (v.tokenHash != argv[2]) return 1;
	if (!j.is_num(v.expiresAt)) return 1;
	if (v.expiresAt < as_num(argv[3])) return 1;
	if (v.used === true) return 1;
	if (v.pathFingerprint != argv[4]) return 1;
	if (v.architecture != argv[5]) return 1;
	if (v.format != argv[6]) return 1;
	let sid = v.scopeId == null ? "" : v.scopeId;
	if (sid != argv[7]) return 1;
	if (!j.is_str(v.version) || length(v.version) == 0) return 1;
	return 0;
}

function cmd_request_object(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok && j.is_obj(p.value) ? p.value : {};
	let pick = ["version", "sha256", "filename", "sourceBase", "pathFingerprint", "architecture", "format", "scopeId"];
	let confirmed = {};
	for (let k in pick) if (exists(v, k)) confirmed[k] = v[k];
	j.emit({ requestHash: argv[2], confirmed: confirmed });
	return 0;
}

// ---- task assembly ----

function cmd_task_assemble(argv) {
	// 1 id 2 hash 3 now 4 boot 5 confirmedJson
	let id = argv[1];
	let hash = argv[2];
	let now = as_num(argv[3]);
	let boot = argv[4] || "";
	let cp = parse_value(argv[5]);
	let confirmed = cp.ok ? cp.value : {};
	j.emit({
		schemaVersion: 1,
		taskId: id,
		tokenHash: hash,
		phase: "queued",
		state: "running",
		startedAt: now,
		updatedAt: now,
		finishedAt: null,
		installed: false,
		pathProven: false,
		errorCode: null,
		cancelRequested: false,
		worker: { pid: null, bootId: boot, alive: false },
		confirmed: confirmed
	});
	return 0;
}

function cmd_token_consume(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok && j.is_obj(p.value) ? p.value : {};
	let out = {};
	for (let k in v) out[k] = v[k];
	if (v.tokenHash == argv[2]) out.used = true;
	j.emit(out);
	return 0;
}

function cmd_confirmed_valid(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok && j.is_obj(p.value) ? p.value : {};
	if (!j.is_str(v.version) || length(v.version) == 0) return 1;
	if (!j.is_str(v.architecture)) return 1;
	if (!j.is_str(v.format)) return 1;
	if (!j.is_str(v.pathFingerprint)) return 1;
	let sid = v.scopeId == null ? "" : v.scopeId;
	if (length(sid) == 0) return 1;
	return 0;
}

function cmd_worker_init(argv) {
	// 1 requestJson 2 id 3 pid 4 boot 5 ticks 6 now
	let p = load_arg(argv[1]);
	let v = p.ok && j.is_obj(p.value) ? p.value : {};
	let id = argv[2];
	if (v.taskId != id) { j.emit(null); return 0; }
	let w = j.is_obj(v.worker) ? v.worker : {};
	w.pid = argv[3] == "" ? null : as_num(argv[3]);
	w.bootId = argv[4] || "";
	w.alive = true;
	if (argv[5] != "") w.startTicks = as_num(argv[5]);
	let out = {};
	for (let k in v) out[k] = v[k];
	out.worker = w;
	out.updatedAt = as_num(argv[6]);
	j.emit(out);
	return 0;
}

// ---- status envelope ----

function cmd_status_envelope(argv) {
	let tp = parse_value(argv[1]);
	let task = tp.ok ? tp.value : null;
	let cap_p = parse_value(argv[2]);
	let capability = argv[2] == "null" ? null : (cap_p.ok ? cap_p.value : null);
	j.emit({ success: true, task: task, markCapability: capability });
	return 0;
}

// ---- phase extras ----

function cmd_extra_installed(argv) {
	// 1 version 2 alreadyInstalled(bool) 3 pathProven(bool)
	let version = argv[1] || "";
	let out = { installed: true };
	if (version != "") out.installedVersion = version;
	if (argv[2] == "true") out.alreadyInstalled = true;
	if (argv[3] == "true") out.pathProven = true;
	else if (argv[3] == "false") out.pathProven = false;
	j.emit(out);
	return 0;
}

function cmd_extra_flags(argv) {
	// 1 installed(bool) 2 pathProven(bool)
	j.emit({ installed: argv[1] == "true", pathProven: argv[2] == "true" });
	return 0;
}

// Generic failure object: 1 errorCode; optional 2 accepted, 3 retryable, 4 running.
function cmd_failure(argv) {
	let out = { success: false, errorCode: argv[1] };
	if (argv[2] != null) out.accepted = argv[2] == "true";
	if (argv[3] != null) out.retryable = argv[3] == "true";
	if (argv[4] != null) out.running = argv[4] == "true";
	j.emit(out);
	return 0;
}

function cmd_start_success(argv) {
	j.emit({ success: true, accepted: true, running: true, taskId: argv[1], phase: "queued" });
	return 0;
}

function cmd_manager_rc(argv) {
	j.emit({ managerRc: as_num(argv[1]), retryable: argv[2] == "true" });
	return 0;
}

// true only when taskId matches and cancelRequested is true.
function cmd_is_cancel(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok && j.is_obj(p.value) ? p.value : {};
	if (v.taskId != argv[2]) return 1;
	return v.cancelRequested === true ? 0 : 1;
}

function cmd_mark_cancel(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok && j.is_obj(p.value) ? p.value : {};
	let out = {};
	for (let k in v) out[k] = v[k];
	out.cancelRequested = true;
	j.emit(out);
	return 0;
}

export function cli(argv) {
	let cmd = argv[0];
	if (cmd == "is-object") return cmd_is_object(argv);
	if (cmd == "task-valid") return cmd_task_valid(argv);
	if (cmd == "is-true") return cmd_is_true(argv);
	if (cmd == "eq") return cmd_eq(argv);
	if (cmd == "get") return cmd_get(argv);
	if (cmd == "get-obj") return cmd_get_obj(argv);
	if (cmd == "join") return cmd_join(argv);
	if (cmd == "del") return cmd_del(argv);
	if (cmd == "merge") return cmd_merge(argv);
	if (cmd == "component") return cmd_component(argv);
	if (cmd == "apk-info") return cmd_apk_info(argv);
	if (cmd == "token-object") return cmd_token_object(argv);
	if (cmd == "info-valid") return cmd_info_valid(argv);
	if (cmd == "capability") return cmd_capability(argv);
	if (cmd == "info-object") return cmd_info_object(argv);
	if (cmd == "task-select") return cmd_task_select(argv);
	if (cmd == "recover-observed") return cmd_recover_observed(argv);
	if (cmd == "recover-failed") return cmd_recover_failed(argv);
	if (cmd == "phase-update") return cmd_phase_update(argv);
	if (cmd == "cancel-update") return cmd_cancel_update(argv);
	if (cmd == "confirm-valid") return cmd_confirm_valid(argv);
	if (cmd == "token-valid") return cmd_token_valid(argv);
	if (cmd == "request-object") return cmd_request_object(argv);
	if (cmd == "task-assemble") return cmd_task_assemble(argv);
	if (cmd == "token-consume") return cmd_token_consume(argv);
	if (cmd == "confirmed-valid") return cmd_confirmed_valid(argv);
	if (cmd == "worker-init") return cmd_worker_init(argv);
	if (cmd == "status-envelope") return cmd_status_envelope(argv);
	if (cmd == "extra-installed") return cmd_extra_installed(argv);
	if (cmd == "extra-flags") return cmd_extra_flags(argv);
	if (cmd == "failure") return cmd_failure(argv);
	if (cmd == "start-success") return cmd_start_success(argv);
	if (cmd == "manager-rc") return cmd_manager_rc(argv);
	if (cmd == "is-cancel") return cmd_is_cancel(argv);
	if (cmd == "mark-cancel") return cmd_mark_cancel(argv);
	printf("cfip-install: unknown command: %s\n", cmd || "");
	return 2;
};
