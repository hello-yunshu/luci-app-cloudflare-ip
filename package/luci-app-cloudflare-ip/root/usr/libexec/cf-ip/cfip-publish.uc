// Publisher state/JSON projections migrated off the legacy JSON tool executable.
// Mirrors the original legacy filters one-to-one: object shapes, key order,
// null/number semantics and exit codes match the published status contract.
import * as j from "./cfip-json.uc";

let fs = require("fs");

function arg(argv, i) {
	return i < length(argv) ? argv[i] : null;
};

function now_epoch() {
	return time();
};

// Read either a file or stdin (path == "-") as raw text.
function read_raw(path) {
	if (path == "-")
		return fs.stdin.read("all");
	return fs.readfile(path);
};

// Parse JSON text; returns { ok, value }.
function parse(raw) {
	try {
		return { ok: true, value: json(raw) };
	} catch (e) {
		return { ok: false, value: null };
	}
};

// Parse a JSON file/stdin, returning the parsed value or null on any fault.
function load_value(path) {
	let raw = read_raw(path);
	if (raw == null)
		return null;
	let r = parse(raw);
	return r.ok ? r.value : null;
};

// Strict parse: { ok: false } on missing/unreadable/invalid JSON, mirroring a
// legacy JSON tool invocation that aborts with a non-zero exit code on the same input.
function load_parsed(path) {
	let raw = read_raw(path);
	if (raw == null)
		return { ok: false, value: null };
	let r = parse(raw);
	return r.ok ? { ok: true, value: r.value } : { ok: false, value: null };
};

// An `--argjson`-style argument: parse the inline JSON first, then fall back to
// reading it as a file/stdin path. Mirrors legacy JSON tool `--argjson` failing on bad input
// (here: { ok: false }) rather than coercing to an empty object.
function load_arg_json(s) {
	if (s == null)
		return { ok: false, value: null };
	let inline = parse(s);
	if (inline.ok)
		return inline;
	let raw = read_raw(s);
	if (raw == null)
		return { ok: false, value: null };
	let r = parse(raw);
	return r.ok ? { ok: true, value: r.value } : { ok: false, value: null };
};

// Replicate legacy JSON tool `tonumber? // null`: numeric strings/numbers survive, anything
// else becomes null.
function opt_number(v) {
	let t = type(v);
	if (t == "int" || t == "double")
		return v;
	if (t == "string") {
		let m = match(v, /^-?[0-9]+(\.[0-9]+)?$/);
		if (m != null)
			return +v;
	}
	return null;
};

function as_object(v) {
	return j.is_obj(v) ? v : {};
};

function shallow_copy(v) {
	let out = {};
	for (let k in keys(v))
		out[k] = v[k];
	return out;
};

// --- LAN status resolution (cfip_publisher_resolve_bind) --------------------

export function lan_up(status) {
	return j.is_obj(status) && status.up === true;
};

export function lan_addresses(status) {
	let out = [];
	if (j.is_obj(status) && j.is_arr(status["ipv4-address"])) {
		for (let i = 0; i < length(status["ipv4-address"]); i++) {
			let entry = status["ipv4-address"][i];
			if (j.is_obj(entry) && j.is_str(entry.address))
				push(out, entry.address);
		}
	}
	return out;
};

// --- wait_ready expected snapshot checks -----------------------------------

export function expected_valid(value) {
	if (!j.is_obj(value))
		return false;
	return value.schemaVersion == 1 && j.is_arr(value.ips) && j.is_arr(value.selected);
};

export function expected_generation(value) {
	if (!j.is_obj(value) || !j.is_str(value.generation))
		return null;
	return value.generation;
};

export function selected_length(value) {
	if (j.is_obj(value) && j.is_arr(value.selected))
		return length(value.selected);
	return 0;
};

// --- persisted status file reads ------------------------------------------

export function status_bind(value) {
	if (j.is_obj(value) && j.is_str(value.bind))
		return value.bind;
	return null;
};

export function status_port(value) {
	if (j.is_obj(value) && exists(value, "port") && value.port != null)
		return value.port;
	return 12345;
};

// --- status projections written to the persisted status file ---------------

function transient_error(error, bind, port) {
	return {
		success: false, state: "error", listenerReady: false, error: error,
		bind: bind == null ? "" : bind, port: opt_number(port), observedAt: now_epoch()
	};
};

export function status_stop_failed(bind, port) {
	return transient_error("publisher_stop_failed", bind, port);
};

export function status_still_responding(bind, port) {
	return transient_error("publisher_still_responding", bind, port);
};

export function status_disabled(bind, port) {
	return {
		success: false, state: "disabled", listenerReady: false, count: 0, paths: [],
		bind: bind == null ? "" : bind, port: opt_number(port),
		stopAcknowledged: true, observedAt: now_epoch()
	};
};

export function status_publish_error(error) {
	return {
		success: false, state: "error", listenerReady: false,
		error: error == null ? "" : error, observedAt: now_epoch()
	};
};

// --- generation owner evidence --------------------------------------------

export function owner_json(generation) {
	return { application: "cf-ip-publisher", generation: generation };
};

export function owner_matches(owner, id) {
	return j.is_obj(owner) && owner.application == "cf-ip-publisher" && owner.generation == id;
};

// --- selected pool validation and rendering --------------------------------

export function validate_selected(selected) {
	if (!j.is_arr(selected))
		return false;
	let n = length(selected);
	if (n == 0 || n > 20)
		return false;
	let seen = {};
	for (let i = 0; i < n; i++) {
		let row = selected[i];
		if (!j.is_obj(row) || !j.is_str(row.ip) ||
			(row.family != "ipv4" && row.family != "ipv6"))
			return false;
		if (exists(seen, row.ip))
			return false;
		seen[row.ip] = true;
	}
	return true;
};

export function selected_rows(selected) {
	let out = [];
	if (!j.is_arr(selected))
		return out;
	for (let i = 0; i < length(selected); i++) {
		let row = selected[i];
		push(out, j.is_obj(row) ? row : {});
	}
	return out;
};

export function selected_ips(selected) {
	let out = [];
	for (let row in selected_rows(selected)) {
		if (j.is_str(row.ip))
			push(out, row.ip);
		else
			push(out, "null");
	}
	return out;
};

export function selected_family_ips(selected, family) {
	let out = [];
	for (let row in selected_rows(selected)) {
		if (row.family == family && j.is_str(row.ip))
			push(out, row.ip);
	}
	return out;
};

export function artifacts_add(previous, name, hash, size) {
	let out = j.is_obj(previous) ? shallow_copy(previous) : {};
	out[name] = { sha256: hash, sizeBytes: +size };
	return out;
};

export function render_result(selected, run_id, generation, artifacts) {
	let ips = [];
	if (j.is_arr(selected)) {
		for (let i = 0; i < length(selected); i++) {
			let row = selected[i];
			if (j.is_obj(row) && j.is_str(row.ip))
				push(ips, row.ip);
		}
	}
	return {
		schemaVersion: 1, runId: run_id, generation: generation,
		generationPath: "/generations/" + generation, generatedAt: now_epoch(),
		ips: ips, selected: selected, artifacts: j.is_obj(artifacts) ? artifacts : {}
	};
};

// --- committed ready projection -------------------------------------------

export function status_success(generation, bind, requested_bind, port, count) {
	return {
		success: true, state: "ready", listenerReady: true, generation: generation,
		generationPath: "/generations/" + generation, bind: bind,
		requestedBind: requested_bind, port: opt_number(port), count: +count,
		paths: ["/ip.txt", "/best-ipv4.txt", "/best-ipv6.txt", "/result.json"],
		observedAt: now_epoch()
	};
};

// --- snapshot predicates (read-only status path) ---------------------------

export function snapshot_valid(snapshot) {
	return j.is_obj(snapshot) && j.is_bool(snapshot.success);
};

export function snapshot_is_error(snapshot) {
	return j.is_obj(snapshot) && snapshot.state == "error";
};

export function snapshot_is_success(snapshot) {
	return j.is_obj(snapshot) && snapshot.success === true;
};

export function status_responding_volatile() {
	return {
		success: false, state: "error", error: "publisher_still_responding",
		listenerReady: false, observedAt: now_epoch()
	};
};

export function status_disabled_volatile() {
	return {
		success: false, state: "disabled", listenerReady: false, observedAt: now_epoch()
	};
};

export function merge_ready(snapshot, effective_bind, port, generation, count) {
	let out = j.is_obj(snapshot) ? shallow_copy(snapshot) : {};
	out.state = "ready";
	out.listenerReady = true;
	out.bind = effective_bind;
	out.port = opt_number(port);
	out.count = +count;
	out.lastCheckedAt = now_epoch();
	if (generation != null && generation != "") {
		out.generation = generation;
		out.generationPath = "/generations/" + generation;
	} else {
		delete out.generation;
		delete out.generationPath;
	}
	return out;
};

export function merge_unavailable(snapshot) {
	let out = j.is_obj(snapshot) ? shallow_copy(snapshot) : {};
	out.success = false;
	out.state = "unavailable";
	out.listenerReady = false;
	out.error = "publisher_http_readback_failed";
	out.lastCheckedAt = now_epoch();
	return out;
};

// --- CLI dispatch ----------------------------------------------------------

export function cli(argv) {
	let cmd = length(argv) > 0 ? argv[0] : "";

	if (cmd == "lan-up") {
		let r = load_parsed("-");
		if (!r.ok)
			return 1;
		return lan_up(r.value) ? 0 : 1;
	}
	if (cmd == "lan-addresses") {
		let r = load_parsed("-");
		if (!r.ok)
			return 1;
		let list = lan_addresses(r.value);
		for (let i = 0; i < length(list); i++)
			printf("%s\n", list[i]);
		return 0;
	}
	if (cmd == "expected-valid") {
		let r = load_parsed(arg(argv, 1));
		return r.ok && expected_valid(r.value) ? 0 : 1;
	}
	if (cmd == "expected-generation") {
		let r = load_parsed(arg(argv, 1));
		if (!r.ok)
			return 1;
		let g = expected_generation(r.value);
		if (g != null)
			printf("%s\n", g);
		return 0;
	}
	if (cmd == "selected-length") {
		let r = load_parsed(arg(argv, 1));
		if (!r.ok)
			return 1;
		printf("%d\n", selected_length(r.value));
		return 0;
	}
	if (cmd == "status-bind") {
		let value = load_value(arg(argv, 1));
		let b = status_bind(value);
		if (b != null)
			printf("%s\n", b);
		return 0;
	}
	if (cmd == "status-port") {
		let value = load_value(arg(argv, 1));
		let p = status_port(value);
		if (j.is_str(p))
			printf("%s\n", p);
		else
			printf("%J\n", p);
		return 0;
	}
	if (cmd == "status-stop-failed") {
		j.emit(status_stop_failed(arg(argv, 1), arg(argv, 2)));
		return 0;
	}
	if (cmd == "status-still-responding") {
		j.emit(status_still_responding(arg(argv, 1), arg(argv, 2)));
		return 0;
	}
	if (cmd == "status-disabled") {
		j.emit(status_disabled(arg(argv, 1), arg(argv, 2)));
		return 0;
	}
	if (cmd == "owner-json") {
		j.emit(owner_json(arg(argv, 1)));
		return 0;
	}
	if (cmd == "owner-matches") {
		let r = load_parsed("-");
		return r.ok && owner_matches(r.value, arg(argv, 1)) ? 0 : 1;
	}
	if (cmd == "validate-selected") {
		let r = load_parsed(arg(argv, 1));
		return r.ok && validate_selected(r.value) ? 0 : 1;
	}
	if (cmd == "selected-tsv") {
		let r = load_parsed(arg(argv, 1));
		if (!r.ok)
			return 1;
		for (let row in selected_rows(r.value))
			printf("%s\t%s\n", j.is_str(row.ip) ? row.ip : "null",
				j.is_str(row.family) ? row.family : "null");
		return 0;
	}
	if (cmd == "selected-ips") {
		let r = load_parsed(arg(argv, 1));
		if (!r.ok)
			return 1;
		let list = selected_ips(r.value);
		for (let i = 0; i < length(list); i++)
			printf("%s\n", list[i]);
		return 0;
	}
	if (cmd == "selected-family") {
		let r = load_parsed(arg(argv, 1));
		if (!r.ok)
			return 1;
		let list = selected_family_ips(r.value, arg(argv, 2));
		for (let i = 0; i < length(list); i++)
			printf("%s\n", list[i]);
		return 0;
	}
	if (cmd == "artifacts-add") {
		let r = load_arg_json(arg(argv, 1));
		let previous = r.ok ? r.value : null;
		j.emit(artifacts_add(previous, arg(argv, 2), arg(argv, 3), arg(argv, 4)));
		return 0;
	}
	if (cmd == "render-result") {
		let sel_r = load_parsed(arg(argv, 1));
		if (!sel_r.ok)
			return 1;
		let art_r = load_arg_json(arg(argv, 4));
		j.emit(render_result(sel_r.value, arg(argv, 2), arg(argv, 3), art_r.ok ? art_r.value : null));
		return 0;
	}
	if (cmd == "status-publish-error") {
		j.emit(status_publish_error(arg(argv, 1)));
		return 0;
	}
	if (cmd == "status-success") {
		j.emit(status_success(arg(argv, 1), arg(argv, 2), arg(argv, 3),
			arg(argv, 4), arg(argv, 5)));
		return 0;
	}
	if (cmd == "status-object-valid") {
		return snapshot_valid(load_value("-")) ? 0 : 1;
	}
	if (cmd == "status-is-error") {
		return snapshot_is_error(load_value("-")) ? 0 : 1;
	}
	if (cmd == "status-is-success") {
		return snapshot_is_success(load_value("-")) ? 0 : 1;
	}
	if (cmd == "status-responding-volatile") {
		j.emit(status_responding_volatile());
		return 0;
	}
	if (cmd == "status-disabled-volatile") {
		j.emit(status_disabled_volatile());
		return 0;
	}
	if (cmd == "merge-ready") {
		let r = load_parsed("-");
		if (!r.ok)
			return 1;
		j.emit(merge_ready(r.value, arg(argv, 1), arg(argv, 2), arg(argv, 3), arg(argv, 4)));
		return 0;
	}
	if (cmd == "merge-unavailable") {
		let r = load_parsed("-");
		if (!r.ok)
			return 1;
		j.emit(merge_unavailable(r.value));
		return 0;
	}
	printf("cfip-publish: unknown command: %s\n", cmd);
	return 2;
};
