// Shared helpers and generic JSON query commands for the CFI runtime legacy JSON tool
// migration. This module is owned exclusively by the runtime migration and
// must not be imported by other packages.
import * as j from "./cfip-json.uc";

let fs = require("fs");

// Load JSON from a path argument when it exists, otherwise from stdin.
export function load_input(arg) {
	if (arg != null && arg != "-" && fs.stat(arg) != null) {
		let raw = fs.readfile(arg);
		if (raw == null || length(raw) == 0) return null;
		try { return json(raw); } catch (e) { return null; }
	}
	let raw = fs.stdin.read("all");
	if (raw == null || length(raw) == 0) return null;
	try { return json(raw); } catch (e) { return null; }
};

// Dotted path lookup; returns { v, found }. Missing intermediate => absent.
export function get_path(obj, path) {
	let cur = obj;
	let parts = split(path, ".");
	for (let i = 0; i < length(parts); i++) {
		let p = parts[i];
		if (p == "" || cur == null || j.jtype(cur) != "object" || !exists(cur, p))
			return { v: null, found: false };
		cur = cur[p];
	}
	return { v: cur, found: true };
};

export function to_bool(s) {
	return s == "true" || s == "1";
};

// Parse an argv-encoded scalar: s=string, n=number, b=bool, j=raw json,
// e=string coerced to null when empty.
function parse_scalar(spec, value) {
	let tag = substr(spec, 0, 1);
	let body = substr(spec, 2, length(spec) - 2);
	if (tag == "n") {
		if (value == null || value == "") return null;
		return int(value);
	}
	if (tag == "b") {
		return to_bool(value);
	}
	if (tag == "j") {
		if (value == null || value == "") return null;
		try { return json(value); } catch (e) { return null; }
	}
	if (tag == "e") {
		if (value == null || value == "") return null;
		return value;
	}
	return value == null ? "" : value;
};

// Build a JSON object from argv entries "key=spec:value". Entries appear in
// argv order. spec: s string (default), n number, b bool, j json, e null-if-empty.
export function build_obj(args, start) {
	let out = {};
	for (let i = start; i < length(args); i++) {
		let entry = args[i];
		let eq = index(entry, "=");
		if (eq < 0) continue;
		let key = substr(entry, 0, eq);
		let rest = substr(entry, eq + 1, length(entry) - eq - 1);
		let colon = index(rest, ":");
		if (colon > 0 && colon <= 2) {
			let spec = substr(rest, 0, colon);
			let value = substr(rest, colon + 1, length(rest) - colon - 1);
			out[key] = parse_scalar(spec, value);
		} else {
			out[key] = rest;
		}
	}
	return out;
};

// Stable comparator sort (ucode builtin sort has no comparator).
export function sort_cmp(arr, cmp) {
	let a = [];
	for (let x in arr) push(a, x);
	for (let i = 1; i < length(a); i++) {
		let v = a[i], k = i - 1;
		while (k >= 0 && cmp(a[k], v) > 0) {
			a[k + 1] = a[k];
			k--;
		}
		a[k + 1] = v;
	}
	return a;
};

export function unique_by_ip(arr) {
	let seen = {}, out = [];
	for (let x in arr) {
		let k = x.ip;
		if (k == null || exists(seen, k)) continue;
		seen[k] = true;
		push(out, x);
	}
	return out;
};

// Resolve (file, path, args offset): rest[0] is a path over stdin unless a
// first argument names an existing readable file.
function split_io(rest) {
	if (rest[0] == "-")
		return { file: "-", path: rest[1], off: 2 };
	if (length(rest) >= 2 && rest[0] != null && fs.stat(rest[0]) != null)
		return { file: rest[0], path: rest[1], off: 2 };
	return { file: null, path: rest[0], off: 1 };
};

// Generic command dispatch; returns null when the command is unknown.
export function cli(argv) {
	let cmd = length(argv) > 0 ? argv[0] : "";
	let rest = slice(argv, 1, length(argv));

	if (cmd == "get") {
		let io = split_io(rest);
		let def = null, have_def = false;
		for (let i = io.off; i < length(rest); i++) {
			if (rest[i] == "--default") { def = rest[++i]; have_def = true; }
		}
		let v = load_input(io.file);
		let r = get_path(v, io.path);
		if (!r.found || r.v == null) {
			printf("%s", def == null ? "" : def);
			exit(0);
		}
		if (j.is_str(r.v)) { printf("%s", r.v); exit(0); }
		if (j.is_bool(r.v)) { printf("%s", r.v ? "true" : "false"); exit(0); }
		if (j.is_num(r.v)) { printf("%s", "" + r.v); exit(0); }
		printf("%s", j.json_compact(r.v));
		exit(0);
	}

	if (cmd == "len") {
		let v = load_input(rest[0]);
		if (v == null) { printf("0"); exit(0); }
		printf("%d", length(v));
		exit(0);
	}

	if (cmd == "pred") {
		let kind = rest[0];
		let v = load_input(rest[1]);
		if (kind == "object") exit(j.jtype(v) == "object" ? 0 : 1);
		if (kind == "array") exit(j.jtype(v) == "array" ? 0 : 1);
		if (kind == "nonnull") {
			let path = rest[2];
			let target = v;
			if (path != null) {
				let r = get_path(v, path);
				target = r.found ? r.v : null;
			}
			exit(target != null ? 0 : 1);
		}
		if (kind == "truthy") {
			let path = rest[2];
			let target = v;
			if (path != null) {
				let r = get_path(v, path);
				target = r.found ? r.v : null;
			}
			let ok = j.is_bool(target) ? target : (target == "true" || target == "1");
			exit(ok ? 0 : 1);
		}
		if (kind == "kind") {
			let want = rest[2];
			let path = length(rest) > 3 ? rest[3] : null;
			let target = v;
			if (path != null) {
				let r = get_path(v, path);
				target = r.found ? r.v : null;
			}
			exit(j.jtype(target) == want ? 0 : 1);
		}
		if (kind == "has") {
			let key = rest[2];
			exit(j.jtype(v) == "object" && exists(v, key) ? 0 : 1);
		}
		if (kind == "eq") {
			let path = rest[2], want = rest[3], want_type = rest[4];
			let r = get_path(v, path);
			if (!r.found || r.v == null) exit(1);
			let ok = false;
			if (want_type == "num") ok = j.is_num(r.v) && int(r.v) == int(want);
			else if (want_type == "bool") ok = j.is_bool(r.v) && r.v == to_bool(want);
			else ok = r.v == want;
			exit(ok ? 0 : 1);
		}
		if (kind == "any-ip") {
			let ip = rest[2];
			if (j.jtype(v) != "array") exit(1);
			for (let x in v) {
				if (x != null && x.ip != null && "" + x.ip == ip) exit(0);
			}
			exit(1);
		}
		exit(1);
	}

	if (cmd == "records") {
		let v = load_input(rest[0]);
		if (v == null) { printf("[]"); exit(0); }
		j.emit(v.records != null ? v.records : []);
		exit(0);
	}

	if (cmd == "map-ip") {
		let v = load_input(rest[0]);
		if (j.jtype(v) != "array") { printf("[]"); exit(0); }
		let out = [];
		for (let x in v) if (x != null && x.ip != null) push(out, x.ip);
		j.emit(out);
		exit(0);
	}

	if (cmd == "map-field") {
		let v = load_input(rest[0]);
		let field = rest[1];
		if (j.jtype(v) != "array") { printf("[]"); exit(0); }
		let out = [];
		for (let x in v) if (x != null && exists(x, field)) push(out, x[field]);
		j.emit(out);
		exit(0);
	}

	if (cmd == "filter-enabled") {
		let v = load_input(rest[0]);
		if (j.jtype(v) != "array") { j.emit(v == null ? [] : v); exit(0); }
		let out = [];
		for (let x in v) if (x == null || x.enabled != false) push(out, x);
		j.emit(out);
		exit(0);
	}

	if (cmd == "combine") {
		let out = [];
		for (let i = 0; i < length(rest); i++) {
			let v = load_input(rest[i]);
			if (j.jtype(v) == "array") for (let x in v) push(out, x);
		}
		j.emit(out);
		exit(0);
	}

	if (cmd == "merge") {
		let a = load_input(rest[0]);
		let b = load_input(rest[1]);
		let out = [];
		if (j.jtype(a) == "array") for (let x in a) push(out, x);
		if (j.jtype(b) == "array") for (let x in b) push(out, x);
		j.emit(out);
		exit(0);
	}

	if (cmd == "slice") {
		let v = load_input(rest[0]);
		if (j.jtype(v) != "array") { j.emit(v == null ? [] : v); exit(0); }
		let start = length(rest) > 1 ? int(rest[1]) : 0;
		let end = length(rest) > 2 ? int(rest[2]) : length(v);
		j.emit(slice(v, start, end));
		exit(0);
	}

	if (cmd == "filter-family") {
		let v = load_input(rest[0]);
		let fam = rest[1];
		if (j.jtype(v) != "array") { j.emit([]); exit(0); }
		let out = [];
		for (let x in v) if (x != null && "" + x.family == fam) push(out, x);
		j.emit(out);
		exit(0);
	}

	if (cmd == "unique-by") {
		let v = load_input(rest[0]);
		let field = rest[1];
		if (j.jtype(v) != "array") { j.emit([]); exit(0); }
		let seen = {}, out = [];
		for (let x in v) {
			let k = x == null ? null : x[field];
			if (k == null || exists(seen, k)) continue;
			seen[k] = true;
			push(out, x);
		}
		j.emit(out);
		exit(0);
	}

	if (cmd == "dedup-slice") {
		let budget = int(rest[0]);
		let all = [];
		for (let i = 1; i < length(rest); i++) {
			let v = load_input(rest[i]);
			if (j.jtype(v) == "array") for (let x in v) push(all, x);
		}
		let seen = {}, out = [];
		for (let x in all) {
			let k = x == null ? null : x.ip;
			if (k == null || exists(seen, k)) continue;
			seen[k] = true;
			push(out, x);
			if (length(out) >= budget) break;
		}
		j.emit(out);
		exit(0);
	}

	if (cmd == "sort-by-id") {
		let all = [];
		for (let i = 0; i < length(rest); i++) {
			let v = load_input(rest[i]);
			if (j.jtype(v) == "array") for (let x in v) push(all, x);
			else if (v != null) push(all, v);
		}
		all = sort_cmp(all, function(a, b) {
			let ai = a.id == null ? "" : "" + a.id;
			let bi = b.id == null ? "" : "" + b.id;
			return ai < bi ? -1 : ai > bi ? 1 : 0;
		});
		j.emit(all);
		exit(0);
	}

	if (cmd == "exclude-ips") {
		let src = load_input(rest[0]);
		let sel = load_input(rest[1]);
		let seen = {};
		if (j.jtype(sel) == "array") for (let x in sel) if (x != null && x.ip != null) seen[x.ip] = true;
		let out = [];
		if (j.jtype(src) == "array")
			for (let x in src) {
				if (x == null) { push(out, x); continue; }
				if (!exists(seen, x.ip)) push(out, x);
			}
		j.emit(out);
		exit(0);
	}

	if (cmd == "rotate-slice") {
		let v = load_input(rest[0]);
		let offset = int(rest[1] == null ? 0 : rest[1]);
		let n = int(rest[2] == null ? length(v) : rest[2]);
		if (j.jtype(v) != "array") { j.emit([]); exit(0); }
		let len = length(v);
		if (len == 0) { j.emit([]); exit(0); }
		offset = ((offset % len) + len) % len;
		let rotated = [];
		for (let x in slice(v, offset, len)) push(rotated, x);
		for (let x in slice(v, 0, offset)) push(rotated, x);
		j.emit(slice(rotated, 0, n));
		exit(0);
	}

	if (cmd == "at-field") {
		let v = load_input(rest[0]);
		let i = int(rest[1] == null ? 0 : rest[1]);
		let field = rest[2];
		if (j.jtype(v) != "array" || i < 0 || i >= length(v) || v[i] == null) { printf(""); exit(0); }
		let val = v[i][field];
		if (val == null) { printf(""); exit(0); }
		if (j.is_str(val)) printf("%s", val);
		else printf("%s", "" + val);
		exit(0);
	}

	if (cmd == "emit-obj") {
		j.emit(build_obj(rest, 0));
		exit(0);
	}

	// First present non-null dotted path among rest[1..]; rest[0] is input.
	if (cmd == "get-chain") {
		let v = load_input(rest[0]);
		for (let i = 1; i < length(rest); i++) {
			let r = get_path(v, rest[i]);
			if (r.found && r.v != null) {
				if (j.is_str(r.v)) printf("%s", r.v);
				else if (j.is_bool(r.v)) printf("%s", r.v ? "true" : "false");
				else if (j.is_num(r.v)) printf("%s", "" + r.v);
				else printf("%s", j.json_compact(r.v));
				exit(0);
			}
		}
		printf("");
		exit(0);
	}

	// Slurp all JSON lines (stdin or file rest[0]) into one array.
	if (cmd == "slurp") {
		let raw = null;
		if (rest[0] != null && fs.stat(rest[0]) != null) raw = fs.readfile(rest[0]);
		else raw = fs.stdin.read("all");
		let out = [];
		if (raw != null && length(raw) > 0) {
			for (let line in split(raw, "\n")) {
				line = trim(line);
				if (length(line) == 0) continue;
				try { push(out, json(line)); } catch (e) {}
			}
		}
		j.emit(out);
		exit(0);
	}

	// Count array entries where field equals want (omit want for non-null).
	if (cmd == "count-where") {
		let v = load_input(rest[0]);
		let field = rest[1];
		let want = rest[2];
		let n = 0;
		if (j.jtype(v) == "array")
			for (let x in v) {
				if (x == null) continue;
				let val = x[field];
				if (want == null ? val != null : "" + val == "" + want) n++;
			}
		printf("%d", n);
		exit(0);
	}

	// Shallow merge: stdin/file object overlaid with argv key=spec:value entries.
	if (cmd == "merge-argv") {
		let v = load_input(rest[0]);
		let base = j.is_obj(v) ? v : {};
		let overlay = build_obj(rest, 1);
		let out = {};
		for (let k in keys(base)) out[k] = base[k];
		for (let k in keys(overlay)) out[k] = overlay[k];
		j.emit(out);
		exit(0);
	}

	// First entry's ip as a bare string (legacy JSON tool '.[0].ip // empty').
	if (cmd == "first-ip") {
		let v = load_input(rest[0]);
		if (j.jtype(v) == "array" && length(v) > 0 && v[0] != null && v[0].ip != null)
			printf("%s", v[0].ip);
		exit(0);
	}

	if (cmd == "rill-disabled-status") {
		let mode = getenv("CFIP_RILL_MODE");
		j.emit({ available: false, state: "disabled", mode: mode == null ? "off" : mode });
		exit(0);
	}

	if (cmd == "migration-pause-state") {
		let reason = getenv("CFIP_MIG_REASON");
		let legacy = getenv("CFIP_MIG_LEGACY");
		let backup = getenv("CFIP_MIG_BACKUP");
		let carried = to_bool(getenv("CFIP_MIG_CARRIED"));
		j.emit({
			schemaVersion: 1,
			state: "paused",
			reason: reason == null ? "" : reason,
			legacyMode: legacy == null || legacy == "" ? null : legacy,
			targetsCarried: carried,
			backup: backup == null || backup == "" ? null : backup,
			architecture: "hosts-only",
			automaticResume: false,
			updatedAt: int(time())
		});
		exit(0);
	}

	return null;
};
