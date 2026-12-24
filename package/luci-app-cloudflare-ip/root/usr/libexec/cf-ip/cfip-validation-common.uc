// Shared JSON primitives for the validation-targets ucode migration.
// Mirrors the old inline legacy JSON tool semantics used by validation-targets.sh:
// null/false coalescing, null-safe path reads, raw scalar rendering, array
// accumulators and sensitive header filtering. Dependency-free.
import * as j from "./cfip-json.uc";

let fs = require("fs");

// Shallow object copy (matches cfip-core.uc copy_obj).
export function copy_obj(o) {
	let out = {};
	if (type(o) == "object")
		for (let k in keys(o)) out[k] = o[k];
	return out;
};

export function lower(s) {
	let out = "";
	for (let i = 0; i < length("" + s); i++) {
		let c = ord(substr("" + s, i, 1));
		out += (c >= 65 && c <= 90) ? chr(c + 32) : substr("" + s, i, 1);
	}
	return out;
};

export function upper(s) {
	let out = "";
	for (let i = 0; i < length("" + s); i++) {
		let c = ord(substr("" + s, i, 1));
		out += (c >= 97 && c <= 122) ? chr(c - 32) : substr("" + s, i, 1);
	}
	return out;
};

// Parse stdin as JSON; returns null on missing/empty/invalid input (legacy JSON tool on an
// empty or invalid document fails the filter, and the shell guards the same
// call sites with fallbacks).
export function read_stdin() {
	let raw = fs.stdin.read("all");
	if (raw == null || length(trim(raw)) == 0)
		return null;
	try {
		return json(raw);
	} catch (e) {
		return null;
	}
};

export function read_json(raw) {
	if (raw == null || length(trim("" + raw)) == 0)
		return null;
	try {
		return json(raw);
	} catch (e) {
		return null;
	}
};

// legacy JSON tool `//` nullish test: null and false are nullish; empty string is not.
export function is_nullish(v) {
	return v == null || (type(v) == "bool" && v == false);
};

// Parse a legacy JSON tool-style path such as `a.b.c` or `responseHeaders["content-type"]`
// into an ordered list of key segments.
export function parse_path(p) {
	let segs = [];
	let i = 0, n = length(p);
	while (i < n) {
		if (substr(p, i, 1) == "[") {
			let close = index(substr(p, i + 1), "]");
			if (close > 0) {
				let q = substr(p, i + 1, close);
				if (length(q) > 0 && (substr(q, 0, 1) == "\"" || substr(q, 0, 1) == "'"))
					q = substr(q, 1, length(q) - 2);
				push(segs, q);
				i = i + 1 + close + 1;
				continue;
			}
		}
		let dot = index(substr(p, i), ".");
		if (dot < 0) {
			push(segs, substr(p, i));
			break;
		}
		if (dot == 0) { i++; continue; }
		push(segs, substr(p, i, dot));
		i += dot;
	}
	return segs;
};

// Null-safe nested read. Returns null when any segment is missing/non-object.
export function get_path(v, p) {
	let cur = v;
	for (let s in parse_path(p)) {
		if (cur == null || type(cur) != "object" || !exists(cur, s))
			return null;
		cur = cur[s];
	}
	return cur;
};

// legacy JSON tool `.path // default` coalescing.
export function coalesce_get(v, p, def) {
	let got = get_path(v, p);
	return is_nullish(got) ? def : got;
};

// Render a scalar the way `legacy JSON tool -r` does: null renders as an empty string.
export function raw_scalar(v) {
	let t = j.jtype(v);
	if (t == "null") return "";
	if (t == "bool") return v ? "true" : "false";
	if (t == "string") return v;
	return j.json_compact(v);
};

// legacy JSON tool -r `.path // default` rendered raw.
export function get_raw(v, p, def) {
	return raw_scalar(coalesce_get(v, p, def == null ? "" : def));
};

export function emit(v) {
	printf("%s\n", j.json_compact(v));
};

export function emit_raw(v) {
	printf("%s", raw_scalar(v));
};

// Append a parsed JSON item to an array (legacy JSON tool `$a + [$x]`).
export function arr_push(arr, item) {
	let out = type(arr) == "array" ? slice(arr, 0, length(arr)) : [];
	push(out, item);
	return out;
};

// Immutable array concatenation (legacy JSON tool `$a + $b`).
export function arr_concat(x, y) {
	let out = type(x) == "array" ? slice(x, 0, length(x)) : [];
	for (let item in type(y) == "array" ? y : [])
		push(out, item);
	return out;
};

// Append a string item to an array.
export function arr_push_str(arr, str) {
	return arr_push(arr, str);
};

// legacy JSON tool `unique_by(.ip)`: keep the first occurrence for each ip.
export function unique_by_ip(arr) {
	let out = [], seen = {};
	for (let item in type(arr) == "array" ? arr : []) {
		let ip = type(item) == "object" ? item.ip : null;
		if (ip != null && exists(seen, ip)) continue;
		if (ip != null) seen[ip] = true;
		push(out, item);
	}
	return out;
};

// legacy JSON tool `unique` over an array of strings: sorted, de-duplicated.
export function unique_sorted(arr) {
	let seen = {}, out = [];
	for (let item in type(arr) == "array" ? arr : []) {
		if (item == null) continue;
		if (exists(seen, item)) continue;
		seen[item] = true;
		push(out, "" + item);
	}
	return sort(out);
};

const SENSITIVE_HEADERS = [
	"set-cookie", "cookie", "authorization", "proxy-authorization",
	"www-authenticate", "proxy-authenticate", "x-auth-token", "x-api-key", "api-key"
];

export function is_sensitive_header(k) {
	let l = lower(k);
	for (let s in SENSITIVE_HEADERS)
		if (l == s) return true;
	return false;
};

// legacy JSON tool safe_headers: drop sensitive keys from a headers object.
export function safe_headers(obj) {
	let out = {};
	if (type(obj) != "object") return out;
	for (let k in keys(obj))
		if (!is_sensitive_header(k))
			out[k] = obj[k];
	return out;
};

// Strip sensitive headers and the `.detail` diagnostic from one probe record.
export function safe_sample(rec) {
	if (type(rec) != "object") return rec;
	let c =  copy_obj(rec);
	if (exists(c, "responseHeaders"))
		c.responseHeaders = safe_headers(c.responseHeaders);
	if (exists(c, "detail"))
		delete c.detail;
	return c;
};

export function safe_record(rec) { return safe_sample(rec); };

// Load a JSONL samples file into an array (legacy JSON tool -s '.'), missing file -> [].
export function load_samples_file(path) {
	let st = fs.stat(path);
	if (st == null || st.type != "file")
		return [];
	let raw = fs.readfile(path);
	if (raw == null || length(trim(raw)) == 0)
		return [];
	let out = [];
	for (let line in split(raw, "\n")) {
		if (length(trim(line)) == 0) continue;
		try { push(out, json(line)); } catch (e) {}
	}
	return out;
};

// Median of a numeric field over an array of records (legacy JSON tool median()).
export function median_field(records, field) {
	let vals = [];
	for (let r in type(records) == "array" ? records : []) {
		let v = type(r) == "object" ? r[field] : null;
		if (v == null) v = 0;
		push(vals, v);
	}
	vals = sort(vals);
	let n = length(vals);
	if (n == 0) return null;
	if (n % 2 == 1) return vals[((n / 2) | 0)];
	return (vals[((n / 2) | 0) - 1] + vals[((n / 2) | 0)]) / 2.0;
};

export function max_field(records, field) {
	let best = null;
	for (let r in type(records) == "array" ? records : []) {
		let v = type(r) == "object" ? r[field] : null;
		if (v == null) v = 0;
		if (best == null || v > best) best = v;
	}
	return best == null ? 0 : best;
};

// Parse a possibly JSON-encoded argv string: JSON when it parses, else raw.
export function argv_json(s) {
	if (s == null) return null;
	return read_json(s);
};

// Read an optional JSON file the old shell read with `legacy JSON tool -c . file`, default null.
export function read_file_json(path) {
	let st = fs.stat(path);
	if (st == null || st.type != "file")
		return null;
	let raw = fs.readfile(path);
	if (raw == null || length(trim(raw)) == 0)
		return null;
	try { return json(raw); } catch (e) { return null; }
};
