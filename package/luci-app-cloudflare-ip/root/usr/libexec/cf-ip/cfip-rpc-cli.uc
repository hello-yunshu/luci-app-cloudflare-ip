#!/usr/bin/env ucode
// JSON operations used by the /bin/sh RPC and init entry points.
//
// Those entry points cannot source the Bash runtime helpers, so they invoke
// this ucode CLI with data on stdin instead of passing JSON through argv or
// the environment. The operations mirror the former inline legacy filters exactly
// (exit codes, fallback strings and compact JSON output).
import * as j from "./cfip-json.uc";

let fs = require("fs");

function read_stdin_raw() {
	let raw = fs.stdin.read("all");
	return raw == null ? "" : raw;
};

function parse_one(raw) {
	try {
		return { ok: true, value: json(raw) };
	} catch (e) {
		return { ok: false };
	}
};

function is_true(v) {
	return type(v) == "bool" && v == true;
};

function is_false(v) {
	return type(v) == "bool" && v == false;
};

function is_nullish(v) {
	return v == null || is_false(v);
};

function copy_obj(v) {
	let out = {};
	for (let k in keys(v))
		out[k] = v[k];
	return out;
};

function raw_scalar(v) {
	let t = type(v);
	if (t == "null") return "";
	if (t == "bool") return v ? "true" : "false";
	if (t == "string") return v;
	return j.json_compact(v);
};

function emit(v) {
	printf("%s\n", j.json_compact(v));
};

function usage() {
	emit({ success: false, error: "usage: cfip-rpc-cli.uc <command> ..." });
	exit(2);
};

function parse_object_arg(raw) {
	let r = parse_one(raw);
	if (!r.ok || !j.is_obj(r.value))
		return null;
	return r.value;
};

function normalize_result(argv) {
	let rc = int(argv[1] == null ? "0" : argv[1]);
	let mark = argv[2] == "mark";
	let raw = read_stdin_raw();
	let r = parse_one(raw);
	if (!r.ok || !j.is_obj(r.value)) {
		if (rc == 0) rc = 1;
		if (mark)
			emit({ success: false, errorCode: "backend_invalid_result", rc: rc });
		else
			emit({ success: false, error: "cf-ip-auto returned no valid result", rc: rc });
		return;
	}
	if (rc == 0) {
		emit(r.value);
		return;
	}
	let out = copy_obj(r.value);
	out.success = false;
	let key = mark ? "errorCode" : "error";
	let fallback = mark ? "mark_install_failed" : "cf-ip-auto command failed";
	out[key] = is_nullish(r.value[key]) ? fallback : r.value[key];
	out.rc = rc;
	emit(out);
};

function rill_check_read(argv) {
	let file = argv[1];
	let record = null;
	let r = file == null ? { ok: false } : j.read(file, { type: "object" });
	if (r.ok) {
		let v = r.value;
		if (j.is_num(v.at) && v.at > 0 && j.is_bool(v.hasUpdate))
			record = { at: int(v.at), hasUpdate: v.hasUpdate };
	}
	emit({ success: true, record: record });
};

function rill_check_save(argv) {
	let file = argv[1];
	if (file == null)
		usage();
	let input = parse_object_arg(read_stdin_raw());
	if (input == null) {
		emit({ success: false, error: "invalid_request" });
		return;
	}
	if (j.is_obj(input.record) && input.record.clear === true) {
		let st = fs.stat(file);
		if (st == null || fs.unlink(file) == true) {
			emit({ success: true, record: null });
		} else {
			emit({ success: false, error: "cache_clear_failed" });
		}
		return;
	}
	let r = input.record;
	if (!j.is_obj(r) || !j.is_bool(r.hasUpdate)) {
		emit({ success: false, error: "invalid_record" });
		return;
	}
	let now = int(time());
	let at = now;
	if (j.is_num(r.at) && r.at > 0) {
		at = int(r.at);
		if (at > now + 300)
			at = now;
	}
	let record = { at: at, hasUpdate: r.hasUpdate };
	let w = j.write_atomic(file, record, { type: "object" });
	if (!w.ok) {
		emit({ success: false, error: "cache_write_failed" });
		return;
	}
	fs.chmod(file, 0644);
	emit({ success: true, record: record });
};

function status_running() {
	let v = parse_object_arg(read_stdin_raw());
	if (v == null)
		exit(1);
	let active = is_true(v.enabled) &&
		(is_true(v.active_run) || is_true(v.jobRunning) ||
		 (is_true(v.schedulingHealthy) && type(v.scheduleState) == "string" && v.scheduleState == "scheduled"));
	exit(active ? 0 : 1);
};

function status_stopped() {
	let v = parse_object_arg(read_stdin_raw());
	if (v == null)
		exit(1);
	let stopped = is_false(v.enabled) && type(v.scheduleState) == "string" && v.scheduleState == "disabled";
	exit(stopped ? 0 : 1);
};

function object_only() {
	let r = parse_one(read_stdin_raw());
	if (!r.ok || !j.is_obj(r.value))
		exit(1);
	emit(r.value);
};

function is_object() {
	let r = parse_one(read_stdin_raw());
	exit(r.ok && j.is_obj(r.value) ? 0 : 1);
};

function validation_ok() {
	let v = parse_object_arg(read_stdin_raw());
	exit(v != null && is_true(v.success) && is_true(v.valid) ? 0 : 1);
};

function error_field() {
	let v = parse_object_arg(read_stdin_raw());
	if (v == null)
		return;
	let e = v.error;
	if (is_nullish(e))
		return;
	printf("%s\n", raw_scalar(e));
};

function json_string() {
	let raw = read_stdin_raw();
	emit(raw);
};

function candidate() {
	let v = parse_object_arg(read_stdin_raw());
	if (v == null) {
		emit({});
		return;
	}
	let c = v.candidate;
	if (is_nullish(c))
		c = {};
	emit(c);
};

function dns_retry() {
	let v = parse_object_arg(read_stdin_raw());
	exit(v != null && is_true(v.dnsRetryRequired) ? 0 : 1);
};

function ack_normalize(argv) {
	let request = argv[1];
	if (request == null)
		usage();
	let v = parse_object_arg(read_stdin_raw());
	if (v == null)
		exit(2);
	let valid_ack = is_true(v.success) &&
		type(v.action) == "string" && v.action == "run" &&
		is_true(v.running) &&
		is_true(v.acknowledged) &&
		is_true(v.accepted) &&
		type(v.requestId) == "string" && v.requestId == request &&
		type(v.runId) == "string" && length(v.runId) > 0 &&
		j.is_num(v.pid) && v.pid > 1 && int(v.pid) == v.pid;
	if (valid_ack) {
		emit(v);
		return;
	}
	if (is_false(v.success)) {
		let out = copy_obj(v);
		out.action = "run";
		out.accepted = false;
		out.running = false;
		emit(out);
		return;
	}
	exit(2);
};

function merge_log() {
	let raw = read_stdin_raw();
	let lines = split(raw, "\n");
	let parts = [];
	for (let line in lines) {
		if (trim(line) != "")
			push(parts, trim(line));
	}
	if (length(parts) < 2)
		exit(2);
	let first = parse_one(parts[0]);
	let second = parse_one(parts[1]);
	if (!first.ok || !j.is_obj(first.value) || !second.ok)
		exit(2);
	let out = copy_obj(first.value);
	out.log_data = second.value;
	emit(out);
};

function status_write(argv) {
	let file = argv[1];
	let enabled = argv[2] == "1";
	let phase = argv[3] == null ? "" : argv[3];
	let result = argv[4] == null ? "" : argv[4];
	let error = argv[5] == null ? "" : argv[5];
	if (file == null)
		usage();
	let base = {};
	let st = fs.stat(file);
	if (st != null && st.type == "file" && st.size > 0) {
		let raw = fs.readfile(file);
		if (raw != null) {
			let parsed = parse_one(raw);
			if (parsed.ok && j.is_obj(parsed.value))
				base = parsed.value;
		}
	}
	let out = copy_obj(base);
	let t = gmtime(time());
	out.schemaVersion = 2;
	out.running = false;
	out.enabled = enabled;
	out.scheduled = false;
	out.disabled = !enabled;
	out.active_run = false;
	out.jobRunning = false;
	out.phase = phase;
	out.last_result = result;
	out.error = error == "" ? null : error;
	out.status_updated_at = sprintf("%04d-%02d-%02dT%02d:%02d:%02dZ",
		t.year, t.mon, t.mday, t.hour, t.min, t.sec);
	let w = j.write_atomic(file, out, { type: "object" });
	exit(w.ok ? 0 : 1);
};

let argv = ARGV;
let cmd = argv[0];
if (cmd == null)
	usage();

if (cmd == "normalize-result")
	normalize_result(argv);
else if (cmd == "rill-check-read")
	rill_check_read(argv);
else if (cmd == "rill-check-save")
	rill_check_save(argv);
else if (cmd == "status-running")
	status_running();
else if (cmd == "status-stopped")
	status_stopped();
else if (cmd == "object-only")
	object_only();
else if (cmd == "is-object")
	is_object();
else if (cmd == "validation-ok")
	validation_ok();
else if (cmd == "error-field")
	error_field();
else if (cmd == "json-string")
	json_string();
else if (cmd == "candidate")
	candidate();
else if (cmd == "dns-retry")
	dns_retry();
else if (cmd == "ack-normalize")
	ack_normalize(argv);
else if (cmd == "merge-log")
	merge_log();
else if (cmd == "status-write")
	status_write(argv);
else
	usage();