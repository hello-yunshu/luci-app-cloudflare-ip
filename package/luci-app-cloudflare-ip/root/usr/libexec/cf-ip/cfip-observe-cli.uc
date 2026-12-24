#!/usr/bin/env ucode
// Entry point for the cfip-observe module (ucode only allows exports in modules).
import * as mod from "./cfip-observe.uc";
import * as j from "./cfip-json.uc";

let fs = require("fs");

function read_stdin_json() {
	let raw = fs.stdin.read("all");
	if (raw == null || trim(raw) == "")
		return null;
	try { return json(raw); } catch (e) { return null; }
};

function raw_print(v, def) {
	if (v == null) { printf("%s\n", def == null ? "" : def); return; }
	let t = type(v);
	if (t == "string") { printf("%s\n", v); return; }
	if (t == "bool") { printf("%s\n", v ? "true" : "false"); return; }
	printf("%s\n", j.json_compact(v));
};

function json_arg(s) {
	if (s == null) return null;
	try { return json(s); } catch (e) { return null; }
};

function read_file_json(path) {
	let raw = fs.readfile(path);
	if (raw == null || trim(raw) == "")
		return null;
	try { return json(raw); } catch (e) { return null; }
};

function emit(v) {
	printf("%s\n", j.json_compact(v));
};

let argv = ARGV;
let cmd = argv[0];
let a = slice(argv, 1, length(argv));

if (cmd == "meta-lookup") {
	let pool = read_file_json(a[0]);
	emit(mod.meta_lookup(pool, a[1]));
} else if (cmd == "append-candidate") {
	let arr = read_stdin_json();
	if (type(arr) != "array") arr = [];
	let row = mod.candidate_row(a[0], a[1], a[2], a[3], a[4], mod.num(a[5], 0),
		json_arg(a[6]), json_arg(a[7]), json_arg(a[8]), json_arg(a[9]), json_arg(a[10]),
		json_arg(a[11]));
	push(arr, row);
	emit(arr);
} else if (cmd == "budget-record") {
	emit(mod.budget_record(a[0], a[1], a[2]));
} else if (cmd == "probe-record") {
	let f = {
		ip: a[0], domain: a[1], family: a[2], err: a[3],
		remote_ip: a[4], expected_ip: a[5], path_evidence: a[6],
		path_blocked: a[7] == "true", executor_failure: a[8] == "true",
		success: a[9] == "true", rc: mod.num(a[10], 0), code: mod.num(a[11], 0),
		connect: mod.num(a[12], 0), tls: mod.num(a[13], 0),
		ttfb: mod.num(a[14], 0), total: mod.num(a[15], 0)
	};
	emit(mod.probe_record(f));
} else if (cmd == "executor-failed") {
	let v = read_stdin_json();
	let r = mod.executor_failed(v);
	if (r == null) exit(2);
	exit(r ? 0 : 1);
} else if (cmd == "record-path-blocked") {
	let v = read_stdin_json();
	let r = mod.record_path_blocked(v);
	if (r == null) exit(2);
	exit(r ? 0 : 1);
} else if (cmd == "records-path-blocked") {
	let v = read_stdin_json();
	let r = mod.records_path_blocked(v);
	if (r == null) exit(2);
	exit(r ? 0 : 1);
} else if (cmd == "candidate-context") {
	let v = read_file_json(a[0]);
	let ips = mod.candidate_ips(v);
	if (ips == null) exit(2);
	printf("%s\n", join("\n", ips));
} else if (cmd == "lookup") {
	let arr = read_stdin_json();
	let out = {};
	if (type(arr) == "array")
		for (let i = 0; i < length(arr); i++)
			if (type(arr[i]) == "object" && "" + arr[i].ip == a[0]) { out = arr[i]; break; }
	emit(out);
} else if (cmd == "loss-of") {
	let c = json_arg(a[0]);
	let lt = type(c != null ? c.lossRate : null);
	let loss = c != null && (lt == "int" || lt == "double") ? c.lossRate : null;
	emit(loss);
} else if (cmd == "throughput-of") {
	let c = json_arg(a[0]);
	emit(c != null && exists(c, "downloadMBps") ? c.downloadMBps : 0);
} else if (cmd == "probes-concat") {
	let probes = read_stdin_json();
	if (type(probes) != "array") probes = [];
	let p = json_arg(a[0]);
	let loss = json_arg(a[1]), thr = json_arg(a[2]);
	if (type(p) == "object") {
		if (loss != null) { p.lossRate = loss; p.candidateLossRate = loss; }
		if (thr != null) p.downloadMBps = thr;
	}
	push(probes, p);
	emit(probes);
} else if (cmd == "summary") {
	emit(mod.probes_summary(read_stdin_json()));
} else if (cmd == "candidate-record") {
	let c = read_stdin_json();
	let probes = json_arg(a[0]);
	let eligible = a[1] == "true";
	let summary = json_arg(a[2]);
	emit(mod.candidate_record(c, probes, eligible, summary));
} else if (cmd == "aggregate-files") {
	let all = [];
	for (let i = 0; i < length(a); i++) {
		let v = read_file_json(a[i]);
		if (type(v) == "array") push(all, ...v);
		else if (type(v) == "object") push(all, v);
	}
	emit(mod.dedup_by_ip(all));
} else if (cmd == "aggregate-concat") {
	let cur = read_stdin_json();
	if (type(cur) != "array") cur = [];
	let next = read_file_json(a[0]);
	if (type(next) != "array") next = [];
	emit(mod.aggregate_concat(cur, next));
} else if (cmd == "slice") {
	let arr = read_stdin_json();
	let start = mod.num(a[0], 0), take = mod.num(a[1], 0);
	emit(slice(arr, start, start + take));
} else if (cmd == "safe-count") {
	printf("%d\n", mod.safe_count_batch(read_stdin_json()));
} else if (cmd == "best-rank") {
	printf("%s\n", j.json_compact(mod.best_rank(read_stdin_json())));
} else if (cmd == "rank-within") {
	printf("%d\n", mod.rank_within(read_stdin_json(), mod.num(a[0], 0)));
} else if (cmd == "batch-metrics") {
	emit({
		schemaVersion: 1,
		candidatesConsidered: mod.num(a[0], 0),
		candidatesProbed: mod.num(a[1], 0),
		probeBatches: mod.num(a[2], 0),
		avoidedProbes: mod.num(a[3], 0),
		totalProbeTimeSeconds: mod.num(a[4], 0),
		earlyStopHit: a[5] == "true"
	});
} else if (cmd == "native-rank") {
	let cols = null;
	if (a[0] != null && a[0] != "") {
		let raw = read_file_json(a[0]);
		if (type(raw) == "array") cols = raw;
	}
	let mode_env = getenv("CFIP_VALIDATION_MODE");
	emit(mod.native_rank(read_stdin_json(), cols,
		getenv("CFIP_SPEEDTEST_CFCOLO"), mode_env == null ? "legacy" : mode_env));
} else if (cmd == "outcome") {
	let probes = read_stdin_json();
	if (type(probes) != "array") probes = [];
	emit(mod.outcome_record(a[0], a[1], a[2], a[3] == "true", mod.num(a[4], 0), probes));
} else if (cmd == "reward-patch") {
	let out = read_stdin_json();
	emit(mod.reward_patch(out, json_arg(a[0])));
} else if (cmd == "failure-summary") {
	printf("%s", mod.failure_summary(read_stdin_json()));
} else if (cmd == "rows") {
	let arr = read_stdin_json();
	if (type(arr) != "array") exit(0);
	for (let i = 0; i < length(arr); i++)
		printf("%s\n", j.json_compact(arr[i]));
} else if (cmd == "length") {
	let v = read_stdin_json();
	printf("%d\n", type(v) == "array" ? length(v) : 0);
} else if (cmd == "get") {
	let v = read_stdin_json();
	let out = type(v) == "object" && exists(v, a[0]) ? v[a[0]] : null;
	raw_print(out, a[1]);
} else if (cmd == "first-ip") {
	let arr = read_stdin_json();
	let out = (type(arr) == "array" && length(arr) > 0 && type(arr[0]) == "object") ? arr[0].ip : "";
	printf("%s\n", out == null ? "" : out);
} else if (cmd == "tsv-rows") {
	let arr = read_stdin_json();
	if (type(arr) != "array") exit(0);
	for (let i = 0; i < length(arr); i++) {
		let c = arr[i];
		printf("%s\t%s\n", type(c) == "object" && exists(c, "ip") ? c.ip : "",
			type(c) == "object" && exists(c, "family") ? c.family : "");
	}
} else {
	printf("usage: cfip-observe-cli.uc <subcommand> ...\n");
	exit(2);
}
