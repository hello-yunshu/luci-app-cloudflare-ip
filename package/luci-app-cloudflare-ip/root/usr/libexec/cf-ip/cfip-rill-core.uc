// Shared primitives for the Rill legacy JSON tool -> ucode migration.
// Pure functions only; no network or system mutation. Mirrors the JSON
// semantics relied on by candidate-rill.sh (legacy JSON tool -r/-c/-ce, null, booleans,
// finite numbers, bounded tails, median/p95/mean/EWMA).
import * as j from "./cfip-json.uc";

let fs = require("fs");

export const is_num = j.is_num;
export const is_obj = j.is_obj;
export const is_arr = j.is_arr;
export const is_str = j.is_str;
export const is_bool = j.is_bool;
export const jtype = j.jtype;

// Parse a JSON string; returns null on any failure (matches a missing/invalid
// legacy JSON tool input that the shell wraps with a default).
export function parse_json(s) {
	if (s == null) return null;
	try { return json(s); } catch (e) { return null; }
};

// Read a JSON file; null when absent/empty/invalid.
export function load_file(path) {
	if (path == null || path == "") return null;
	let st = fs.stat(path);
	if (st == null || st.type != "file") return null;
	let raw = fs.readfile(path);
	if (raw == null || length(raw) == 0) return null;
	try { return json(raw); } catch (e) { return null; }
};

// Load JSON from a path argument when it exists, otherwise from stdin.
export function load_input(arg) {
	if (arg != null && arg != "-" && fs.stat(arg) != null) return load_file(arg);
	let raw = fs.stdin.read("all");
	if (raw == null || length(raw) == 0) return null;
	try { return json(raw); } catch (e) { return null; }
};

// legacy JSON tool -r scalar rendering: null -> empty, bool -> true/false, number -> its
// shortest decimal, string verbatim, object/array -> compact JSON.
export function raw_text(v) {
	if (v == null) return "";
	if (j.is_bool(v)) return v ? "true" : "false";
	if (j.is_num(v)) return "" + v;
	if (j.is_str(v)) return v;
	return j.json_compact(v);
};

export function to_int(v, def) {
	if (def == null) def = 0;
	if (j.is_num(v)) return int(v);
	if (j.is_str(v)) {
		let t = v;
		if (t == "") return def;
		try { return int(t); } catch (e) { return def; }
	}
	return def;
};

// legacy JSON tool `select(type=="number" and isfinite)`: JSON-parsed numbers are finite.
export function finite_num(v) {
	return j.is_num(v);
};

export function nums(a) {
	let out = [];
	if (!j.is_arr(a)) return out;
	for (let x in a) if (j.is_num(x)) push(out, x);
	return out;
};

export function mean(a, def) {
	let n = nums(a);
	if (length(n) == 0) return def;
	let s = 0;
	for (let x in n) s += x;
	return s / (length(n) * 1.0);
};

export function median(a) {
	let n = sort(nums(a));
	let len = length(n);
	if (len == 0) return null;
	if (len % 2 == 1) return n[(len - 1) / 2 | 0];
	return (n[len / 2 - 1] + n[len / 2]) / 2.0;
};

export function p95(a) {
	let n = sort(nums(a));
	let len = length(n);
	if (len == 0) return null;
	let idx = (len * 0.95) | 0;
	if (idx > len - 1) idx = len - 1;
	return n[idx];
};

// EWMA matching legacy JSON tool: if the new value is not a number keep the old; if the old
// is not a number use the new; otherwise a*old + b*new.
export function ewma(old_v, new_v, a, b) {
	if (!j.is_num(new_v)) return old_v;
	if (!j.is_num(old_v)) return new_v;
	return a * old_v + b * new_v;
};

export function clamp(v, lo, hi) {
	if (!j.is_num(v)) return lo;
	return v < lo ? lo : v > hi ? hi : v;
};

export function fabs(v) {
	return v < 0 ? -v : v;
};

// Keep the last `limit` entries (legacy JSON tool `[-limit:]`).
export function tail(arr, limit) {
	if (!j.is_arr(arr)) return [];
	if (limit > 0 && length(arr) > limit)
		return slice(arr, length(arr) - limit, length(arr));
	return arr;
};

// Broad whitespace set mirrored from the shell cfip_trim legacy JSON tool def.
function is_space_char(c) {
	return c == 32 || c == 9 || c == 10 || c == 11 || c == 12 || c == 13 ||
		c == 133 || c == 160 || c == 5760 ||
		(c >= 8192 && c <= 8202) || c == 8232 || c == 8233 || c == 8239 ||
		c == 8287 || c == 12288;
};

export function trim(s) {
	if (s == null) return "";
	s = "" + s;
	let a = 0, b = length(s);
	while (a < b && is_space_char(ord(substr(s, a, 1)))) a++;
	while (b > a && is_space_char(ord(substr(s, b - 1, 1)))) b--;
	return substr(s, a, b - a);
};

export function downcase(s) {
	if (s == null) return "";
	let out = "";
	for (let i = 0; i < length(s); i++) {
		let c = ord(substr(s, i, 1));
		out += (c >= 65 && c <= 90) ? chr(c + 32) : substr(s, i, 1);
	}
	return out;
};

// Split a comma-separated domain list the way the context legacy JSON tool pipeline does:
// split(",") -> trim -> downcase -> drop empty -> unique -> sort.
export function normalize_domain_list(csv) {
	let seen = {}, out = [];
	let parts = csv == null ? [] : split("" + csv, ",");
	for (let p in parts) {
		let t = downcase(trim(p));
		if (length(t) == 0) continue;
		if (!exists(seen, t)) { seen[t] = true; push(out, t); }
	}
	return sort(out);
};

// Epoch seconds as an integer (legacy JSON tool `now | floor`).
export function now_floor() {
	return int(time());
};

// Coerce a legacy JSON tool-style "--argjson" shell value. Empty/undefined -> fallback.
export function arg_json(s, def) {
	if (s == null || s == "") return def;
	let v = parse_json(s);
	return v == null ? def : v;
};

// Comparable object key present + truthy number/string/bool.
export function truthy(v) {
	if (v == null) return false;
	if (j.is_bool(v)) return v;
	if (j.is_num(v)) return v != 0;
	if (j.is_str(v)) return v == "true" || v == "1";
	return true;
};

// Parse a CLI token stream. Supports:
//   --arg NAME VALUE        string
//   --argjson NAME JSON     parsed JSON (null on failure)
//   --file NAME PATH        file path (not parsed here)
//   positional              remaining argv in order
export function parse_args(argv) {
	let out = { pos: [], str: {}, json: {}, files: {} };
	let i = 0;
	while (i < length(argv)) {
		let a = argv[i];
		if (a == "--arg" || a == "--argjson" || a == "--file") {
			let name = argv[i + 1], val = argv[i + 2];
			if (name == null) break;
			if (a == "--arg") out.str[name] = val == null ? "" : val;
			else if (a == "--file") out.files[name] = val == null ? "" : val;
			else out.json[name] = val == null ? null : parse_json(val);
			i += 3;
		} else {
			push(out.pos, a);
			i++;
		}
	}
	return out;
};

// Environment string with default.
export function env(name, def) {
	let v = getenv(name);
	return v == null ? (def == null ? "" : def) : v;
};

// Walk a dotted path (segments split on "."). Returns null on a missing hop.
export function walk(obj, dotted) {
	if (obj == null) return null;
	let parts = split("" + dotted, ".");
	let cur = obj;
	for (let i = 0; i < length(parts); i++) {
		if (cur == null) return null;
		let seg = parts[i];
		if (type(cur) == "array") {
			let idx = int(seg);
			cur = cur[idx];
		} else if (type(cur) == "object") {
			cur = cur[seg];
		} else {
			return null;
		}
	}
	return cur;
};

// Coerce a value to a finite number; def otherwise.
export function num(v, def) {
	if (def == null) def = 0;
	return finite_num(v) ? v : def;
};

export function max_of(a, def) {
	let n = nums(a);
	if (length(n) == 0) return def;
	let m = n[0];
	for (let x in n) if (x > m) m = x;
	return m;
};

export function min_of(a, def) {
	let n = nums(a);
	if (length(n) == 0) return def;
	let m = n[0];
	for (let x in n) if (x < m) m = x;
	return m;
};

// Unique array by JSON identity (legacy JSON tool `unique_by` on whole object) preserving order.
export function unique_by_key(a, key) {
	let seen = {}, out = [];
	if (!is_arr(a)) return out;
	for (let i = 0; i < length(a); i++) {
		let v = a[i];
		let k = key == null ? j.json_compact(v) : j.json_compact(v[key]);
		if (!exists(seen, k)) { seen[k] = true; push(out, v); }
	}
	return out;
};

// JSON compact (delegates to shared module).
export function compact(v) { return j.json_compact(v); };

// Read a JSON payload from an optional path argument, else stdin. null on failure.
export function read_input(arg) {
	if (arg != null && arg != "-" && fs.stat(arg) != null) return load_file(arg);
	let raw = fs.stdin.read("all");
	if (raw == null || trim(raw) == "") return null;
	try { return json(raw); } catch (e) { return null; }
};

// True when the value carries an alphanumeric 64-char lineage id (legacy JSON tool explode all).
export function looks_like_lineage_id(v) {
	if (!is_str(v)) return false;
	if (length(v) != 64) return false;
	for (let i = 0; i < 64; i++) {
		let c = ord(substr(v, i, 1));
		let digit = c >= 48 && c <= 57;
		let lc = c >= 97 && c <= 102;
		if (!digit && !lc) return false;
	}
	return true;
};
