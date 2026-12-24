// cfip-cfst.uc — ucode backend for cfst.sh JSON contracts.
// Replaces the runtime legacy JSON tool calls in cfst.sh while keeping every field name,
// null/boolean/number semantics and the installed/version contract unchanged.

import * as j from "./cfip-json.uc";

let fs = require("fs");

function read_stdin() {
	let raw = fs.stdin.read("all");
	return raw == null ? "" : raw;
};

function parse_argjson(s) {
	if (s == null)
		return { ok: false, value: null };
	try {
		return { ok: true, value: json(s) };
	} catch (e) {
		return { ok: false, value: null };
	}
};

function as_bool(s) {
	return s == "true";
};

function as_int(s) {
	let p = parse_argjson(s);
	if (p.ok && j.is_num(p.value))
		return p.value;
	if (s != null && length(trim("" + s)) > 0)
		return +s;
	return 0;
};

// cfip_cfst_executor_json: build the executor descriptor.
// args: kind path binary version required installed compatible
function cmd_executor(argv) {
	let kind = argv[1] || "", path = argv[2] || "", binary = argv[3] || "";
	let version = argv[4] || "", required = argv[5] || "";
	let installed = as_bool(argv[6] || "false"), compatible = as_bool(argv[7] || "false");
	j.emit({
		schemaVersion: 1,
		kind: kind,
		path: path,
		binary: binary,
		installed: installed,
		version: version == "" ? null : version,
		requiredVersion: required == "" ? null : required,
		compatible: compatible
	});
	return 0;
};

// cfip_cfst_run_record_json: echo the last run JSON only when it is an object;
// otherwise emit null (matching legacy JSON tool -ce 'type=="object"').
function cmd_last_run() {
	let raw = trim(read_stdin());
	if (length(raw) == 0) {
		printf("null");
		return 0;
	}
	let p = parse_argjson(raw);
	if (p.ok && j.is_obj(p.value)) {
		j.emit(p.value);
	} else {
		printf("null");
	}
	return 0;
};

// cfip_cfst_record_run: build the persisted run record.
// args: rc reason partialCsv candidateCount executorJson
function cmd_record(argv) {
	let rc = as_int(argv[1]);
	let reason = argv[2] || "";
	let partial = as_bool(argv[3] || "false");
	let candidate_count = as_int(argv[4]);
	let exec_p = parse_argjson(argv[5]);
	let executor = exec_p.ok ? exec_p.value : null;
	j.emit({
		schemaVersion: 1,
		rc: rc,
		reasonCode: reason,
		partialCsvPresent: partial,
		accepted: rc == 0 && reason == "",
		candidateCount: candidate_count,
		executor: executor
	});
	return 0;
};

export function cli(argv) {
	let cmd = argv[0];
	if (cmd == "executor") return cmd_executor(argv);
	if (cmd == "last-run") return cmd_last_run();
	if (cmd == "record") return cmd_record(argv);
	printf("cfip-cfst: unknown command: %s\n", cmd || "");
	return 2;
};
