#!/usr/bin/env ucode
// Entry point for the cfip-adaptive-runtime module (ucode only allows exports in modules).
import * as mod from "./cfip-adaptive-runtime.uc";
import * as plan_mod from "./cfip-adaptive-runtime-plan.uc";
import * as j from "./cfip-json.uc";
import * as core from "./cfip-core.uc";

let fs = require("fs");

function read_stdin_json() {
	let raw = fs.stdin.read("all");
	if (raw == null || trim(raw) == "") return null;
	try { return json(raw); } catch (e) { return null; }
};

function json_arg(s) {
	if (s == null) return null;
	try { return json(s); } catch (e) { return null; }
};

function read_file_json(path) {
	let raw = fs.readfile(path);
	if (raw == null || trim(raw) == "") return null;
	try { return json(raw); } catch (e) { return null; }
};

function emit(v) { printf("%s\n", j.json_compact(v)); };

function arr_unique_ips_local(arr) {
	let out = [], seen = {};
	for (let i = 0; i < length(arr); i++) {
		let c = arr[i];
		if (type(c) != "object") continue;
		if (!exists(seen, c.ip)) { seen[c.ip] = true; push(out, c.ip); }
	}
	return out;
};

function raw_print(v, def) {
	if (v == null) { printf("%s\n", def == null ? "" : def); return; }
	let t = type(v);
	if (t == "string") { printf("%s\n", v); return; }
	if (t == "bool") { printf("%s\n", v ? "true" : "false"); return; }
	printf("%s\n", j.json_compact(v));
};

let argv = ARGV;
let cmd = argv[0];
let a = slice(argv, 1, length(argv));

if (cmd == "fingerprint-payload") {
	let out = mod.fingerprint_payload();
	if (out == "") exit(1);
	printf("%s\n", out);
} else if (cmd == "default-state") {
	let now = mod.num(core.env("CFIP_ADAPTIVE_NOW", "" + int(time())), int(time()));
	emit(mod.default_state(now));
} else if (cmd == "validate-state") {
	let v = read_file_json(a[0]);
	let scheduler = mod.num(core.env("CFIP_ADAPTIVE_SCHEDULER_VERSION", "3"), 3);
	exit(mod.valid_state(v, scheduler) ? 0 : 1);
} else if (cmd == "validate-evidence") {
	let v = read_file_json(a[0]);
	let limit = mod.num(core.env("CFIP_ADAPTIVE_EVIDENCE_LIMIT", "500"), 500);
	exit(mod.valid_evidence(v, limit) ? 0 : 1);
} else if (cmd == "contract") {
	emit(mod.contract());
} else if (cmd == "enrich") {
	let input = read_file_json(a[0]);
	if (type(input) != "array") input = [];
	let now = mod.num(a[4], 0);
	emit(mod.enrich(input, json_arg(a[1]), json_arg(a[2]), json_arg(a[3]), now));
} else if (cmd == "orders") {
	let input = read_file_json(a[0]);
	if (type(input) != "array") input = [];
	let now = mod.num(core.env("CFIP_ADAPTIVE_NOW", "" + int(time())), int(time()));
	emit(plan_mod.build_orders(input, now));
} else if (cmd == "build-plan") {
	let input = read_file_json(a[0]);
	if (type(input) != "array") input = [];
	let now = mod.num(core.env("CFIP_ADAPTIVE_NOW", "" + int(time())), int(time()));
	let orders = plan_mod.build_orders(input, now);
	emit(plan_mod.build_plan(orders, now));
} else if (cmd == "window") {
	let evidence = read_stdin_json();
	if (type(evidence) != "array") evidence = [];
	let ctx = core.env("CFIP_ADAPTIVE_CONTEXT_FINGERPRINT", "");
	let now = mod.num(core.env("CFIP_ADAPTIVE_NOW", "" + int(time())), int(time()));
	emit(mod.window(evidence, ctx, now));
} else if (cmd == "assessment") {
	emit(mod.assessment(read_stdin_json()));
} else if (cmd == "probe-rows") {
	let plan = read_file_json(a[0]);
	let rows = read_stdin_json();
	if (type(rows) != "array") rows = [];
	let out = mod.probe_rows(rows, plan);
	if (out == null) exit(1);
	emit(out);
} else if (cmd == "merge-protected") {
	let base = read_stdin_json();
	emit(mod.merge_protected(base, json_arg(a[0])));
} else if (cmd == "unique") {
	emit(mod.unique(read_stdin_json()));
} else if (cmd == "safe-count") {
	printf("%d\n", mod.safe_count(read_stdin_json()));
} else if (cmd == "note-run") {
	let state = read_stdin_json();
	emit(mod.note_run(state, mod.num(a[0], 0), a[1], a[2], a[3] == "true", mod.num(a[4], 0)));
} else if (cmd == "audit-record") {
	let plan = read_file_json(a[0]);
	let full = read_file_json(a[1]);
	let native = read_file_json(a[2]);
	let metrics = json_arg(a[3]);
	emit(mod.audit_record(plan, full, native, metrics, a[4], a[5] == "true", a[6] == "true"));
} else if (cmd == "runtime-patch") {
	let state = read_stdin_json();
	emit(mod.runtime_patch(state, a[0], mod.num(a[1], 0), mod.num(a[2], 0)));
} else if (cmd == "metrics-record") {
	let current = json_arg(a[2]);
	emit(mod.metrics_record(read_file_json(a[0]), read_file_json(a[1]), current,
		mod.num(a[3], 0), mod.num(a[4], 0), mod.num(a[5], 0), mod.num(a[6], 0), a[7] == "true"));
} else if (cmd == "patch-final") {
	let audit = read_stdin_json();
	emit(mod.patch_final(audit, json_arg(a[0]), a[1] == "true", a[2], a[3]));
} else if (cmd == "status") {
	let state = read_file_json(a[0]);
	let evidence = read_file_json(a[1]);
	if (type(evidence) != "array") evidence = [];
	let policy = json_arg(a[3]);
	emit(mod.status(state, evidence, a[2], policy));
} else if (cmd == "drop-first") {
	let arr = read_stdin_json();
	emit(type(arr) == "array" ? mod.drop_first(arr) : []);
} else if (cmd == "audit-has") {
	let current = read_stdin_json();
	let item = json_arg(a[0]);
	exit(mod.audit_has(current, item) ? 0 : 1);
} else if (cmd == "audit-append") {
	let current = read_stdin_json();
	let item = json_arg(a[0]);
	let limit = mod.num(a[1], 0);
	emit(mod.audit_append(type(current) == "array" ? current : [], item, limit));
} else if (cmd == "record-audit") {
	let state = read_stdin_json();
	let assessment = json_arg(a[0]);
	emit(mod.record_audit(state, assessment, a[1], mod.num(a[2], 0)));
} else if (cmd == "get") {
	let state = read_stdin_json();
	let v = type(state) == "object" && exists(state, a[0]) ? state[a[0]] : null;
	raw_print(v, a[1]);
} else if (cmd == "slice") {
	let arr = read_stdin_json();
	let start = mod.num(a[0], 0), take = mod.num(a[1], 0);
	emit(type(arr) == "array" ? slice(arr, start, start + take) : []);
} else if (cmd == "is-array") {
	let v = read_stdin_json();
	exit(type(v) == "array" ? 0 : 1);
} else if (cmd == "validate-full") {
	let v = read_stdin_json();
	let generic = getenv("CFIP_VALIDATION_MODE") == "generic";
	exit(mod.validate_full(v, generic) ? 0 : 1);
} else if (cmd == "first") {
	let arr = read_stdin_json();
	let out = type(arr) == "array" && length(arr) > 0 ? arr[0] : null;
	emit(out);
} else if (cmd == "record-item") {
	let raw = read_stdin_json();
	let arr = type(raw) == "array" ? raw : [raw];
	let ctx = core.env("CFIP_ADAPTIVE_CONTEXT_FINGERPRINT", "");
	let now = mod.num(core.env("CFIP_ADAPTIVE_NOW", "" + int(time())), int(time()));
	let w = mod.window(arr, ctx, now);
	if (length(w) == 0) exit(1);
	emit(w[0]);
} else if (cmd == "probe-metrics") {
	emit(mod.probe_metrics(mod.num(a[0], 0), mod.num(a[1], 0), mod.num(a[2], 0), a[3] == "true"));
} else if (cmd == "fallback-metrics") {
	emit(mod.fallback_metrics(a[0], mod.num(a[1], 0)));
} else if (cmd == "stale-patch") {
	emit(mod.stale_patch(read_stdin_json(), mod.num(a[0], 0)));
} else if (cmd == "candidate-ips") {
	let plan = read_file_json(a[0]);
	let arr = type(plan) == "object" && type(plan.candidates) == "array" ? plan.candidates : [];
	emit(sort(arr_unique_ips_local(arr)));
} else if (cmd == "probed-ips") {
	let full = read_stdin_json();
	emit(sort(arr_unique_ips_local(type(full) == "array" ? full : [])));
} else if (cmd == "length") {
	let v = read_stdin_json();
	printf("%d\n", type(v) == "array" ? length(v) : 0);
} else if (cmd == "aggregate-concat") {
	let cur = read_stdin_json();
	if (type(cur) != "array") cur = [];
	let next = read_file_json(a[0]);
	if (type(next) != "array") next = [];
	let out = [];
	push(out, ...cur);
	push(out, ...next);
	emit(mod.unique(out));
} else if (cmd == "next-audit") {
	let run_count = mod.num(a[0], 0);
	let interval = mod.num(core.env("CFIP_ADAPTIVE_AUDIT_INTERVAL", "20"), 20);
	let quota = mod.num(core.env("CFIP_ADAPTIVE_AUDITS_PER_INTERVAL", "1"), 1);
	let next = null;
	if (!(interval > 0)) interval = 20;
	if (quota > interval) quota = interval;
	if (quota <= 1) {
		next = interval - (run_count % interval);
	} else {
		for (let step = 1; step <= 2 * interval; step++) {
			let idx = run_count + step - 1;
			let slot = ((idx % interval) + int(idx / interval)) % interval;
			if (int((slot + 1) * quota / interval) > int(slot * quota / interval)) { next = step; break; }
		}
	}
	printf("%d\n", next == null ? 0 : next);
} else {
	printf("usage: cfip-adaptive-runtime-cli.uc <subcommand> ...\n");
	exit(2);
}
