// Core primitives shared by CFIP ucode modules: env/type coercion, whitespace, literal and file/input helpers.
import * as j from "./cfip-json.uc";

let fs = require("fs");

export function env(name, def) {
	let v = getenv(name);
	return v == null ? def : v;
};
export function truthy(v) {
	return v != null && !(type(v) == "bool" && v == false);
};
export function coalesce(v, def) {
	return truthy(v) ? v : def;
};
export function copy_obj(o) {
	let out = {};
	if (type(o) == "object")
		for (let k in keys(o)) out[k] = o[k];
	return out;
};
export function to_str(v) {
	let t = j.jtype(v);
	if (t == "string")
		return v;
	if (t == "null")
		return "null";
	if (t == "bool")
		return v ? "true" : "false";
	if (t == "int" || t == "double")
		return j.json_compact(v);
	return j.json_compact(v);
};
export function to_num(v, def) {
	let t = type(v);
	if (t == "int" || t == "double")
		return v;
	if (t == "string") {
		let n = +v;
		if (to_str(n) == trim(v) || (length(v) > 0 && v == sprintf("%d", n)))
			return n;
	}
	return def;
};
export function env_int(name, def) {
	let v = env(name, null);
	if (v == null || v == "")
		return def;
	return to_num(v, def);
};
export function lower(s) {
	let out = "";
	for (let i = 0; i < length(s); i++) {
		let c = ord(substr(s, i, 1));
		out += (c >= 65 && c <= 90) ? chr(c + 32) : substr(s, i, 1);
	}
	return out;
};
export function upper(s) {
	let out = "";
	for (let i = 0; i < length(s); i++) {
		let c = ord(substr(s, i, 1));
		out += (c >= 97 && c <= 122) ? chr(c - 32) : substr(s, i, 1);
	}
	return out;
};
export function is_ws(c) {
	return c == 32 || (c >= 9 && c <= 13);
};
export function is_space_all(s) {
	for (let i = 0; i < length(s); i++)
		if (!is_ws(ord(substr(s, i, 1))))
			return false;
	return true;
};
export function trim_ws(s) {
	let a = 0, b = length(s);
	while (a < b && is_ws(ord(substr(s, a, 1))))
		a++;
	while (b > a && is_ws(ord(substr(s, b - 1, 1))))
		b--;
	return substr(s, a, b - a);
};
export function split_ws(s) {
	let out = [], cur = "";
	for (let i = 0; i < length(s); i++) {
		let ch = substr(s, i, 1);
		if (is_ws(ord(ch))) {
			if (length(cur) > 0) {
				push(out, cur);
				cur = "";
			}
		} else {
			cur += ch;
		}
	}
	if (length(cur) > 0)
		push(out, cur);
	return out;
};
export function split_literal(s, sep) {
	let out = [], cur = "", i = 0, sl = length(sep);
	if (sl == 0)
		return [s];
	while (i < length(s)) {
		if (substr(s, i, sl) == sep) {
			push(out, cur);
			cur = "";
			i += sl;
		} else {
			cur += substr(s, i, 1);
			i++;
		}
	}
	push(out, cur);
	return out;
};
export function all_digits(s) {
	if (type(s) != "string" || length(s) == 0)
		return false;
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		if (c < 48 || c > 57)
			return false;
	}
	return true;
};
export function is_uint_str(s) {
	return all_digits(s);
};
export function is_pos_int_str(s) {
	return all_digits(s) && substr(s, 0, 1) != "0";
};
export function is_intlike_num(v) {
	return j.is_num(v) && v == int(v);
};
export function is_ipv4_literal(ip) {
	if (type(ip) != "string")
		return false;
	let p = split(ip, ".");
	if (length(p) != 4)
		return false;
	for (let x in p) {
		if (length(x) == 0)
			return false;
		let n = 0;
		for (let i = 0; i < length(x); i++) {
			let c = ord(x, i);
			if (c < 48 || c > 57)
				return false;
			n = n * 10 + (c - 48);
			if (n > 255)
				return false;
		}
	}
	return true;
};
export function is_ipv6_literal(ip) {
	if (type(ip) != "string" || index(ip, ":") < 0)
		return false;
	for (let i = 0; i < length(ip); i++) {
		let c = ord(ip, i);
		let ok = (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102) || c == 58;
		if (!ok)
			return false;
	}
	if (index(ip, ":::") >= 0)
		return false;
	let parts = split(ip, "::");
	if (length(parts) > 2)
		return false;
	let left = [], right = [];
	if (length(parts) == 2) {
		if (parts[0] != "")
			left = split(parts[0], ":");
		if (parts[1] != "")
			right = split(parts[1], ":");
		let total = length(left) + length(right);
		if (total >= 8)
			return false;
	} else {
		left = split(ip, ":");
		if (length(left) != 8)
			return false;
	}
	for (let g in left)
		if (length(g) < 1 || length(g) > 4)
			return false;
	for (let g in right)
		if (length(g) < 1 || length(g) > 4)
			return false;
	return true;
};
export function is_ip_literal(s) {
	return is_ipv4_literal(s) || is_ipv6_literal(s);
};
export function replace_all(s, a, b) {
	return join(b, split_literal(s, a));
};
export function normalize_domain_list(input) {
	let raw = split_ws(replace_all(input, ",", " "));
	let out = [];
	for (let d in raw) {
		d = trim_ws(d);
		if (length(d) == 0 || length(d) > 253)
			continue;
		let ok = true;
		for (let i = 0; i < length(d); i++) {
			let c = ord(substr(d, i, 1));
			if (!((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 46 || c == 95 || c == 45)) {
				ok = false;
				break;
			}
		}
		if (!ok || index(d, ".") < 0)
			continue;
		push(out, d);
	}
	if (length(out) == 0)
		return "";
	return join(",", out);
};
export function remove_ws(s) {
	let out = "";
	for (let i = 0; i < length(s); i++) {
		let ch = substr(s, i, 1);
		if (!is_ws(ord(ch)))
			out += ch;
	}
	return out;
};
export function is_valid_id(id) {
	if (type(id) != "string" || length(id) < 1 || length(id) > 32)
		return false;
	for (let i = 0; i < length(id); i++) {
		let c = ord(substr(id, i, 1));
		if (i == 0) {
			if (!((c >= 48 && c <= 57) || (c >= 97 && c <= 122)))
				return false;
		} else if (!((c >= 48 && c <= 57) || (c >= 97 && c <= 122) || c == 45))
			return false;
	}
	return true;
};
export function unique_sorted(arr) {
	let copy = [];
	let all_str = true, all_num = true;
	for (let x in arr) {
		push(copy, x);
		if (type(x) != "string") all_str = false;
		if (!j.is_num(x)) all_num = false;
	}
	if (all_str || all_num) {
		// Builtin sort is the same lexicographic/numeric order legacy JSON tool uses for the
		// homogeneous string/number arrays the status path relies on.
		copy = sort(copy);
	} else {
		// insertion sort (stable enough for mixed types)
		for (let i = 1; i < length(copy); i++) {
			let v = copy[i], k = i - 1;
			while (k >= 0 && copy[k] > v) {
				copy[k + 1] = copy[k];
				k--;
			}
			copy[k + 1] = v;
		}
	}
	let out = [];
	for (let x in copy)
		if (length(out) == 0 || out[length(out) - 1] != x)
			push(out, x);
	return out;
};
export function copy_arr(a) {
	let out = [];
	for (let x in a) push(out, x);
	return out;
};
export function read_file_value(path) {
	if (path == null || path == "")
		return { ok: false };
	let st = fs.stat(path);
	if (st == null || st.type != "file")
		return { ok: false };
	let raw = fs.readfile(path);
	if (raw == null)
		return { ok: false };
	try {
		return { ok: true, value: json(raw) };
	} catch (e) {
		return { ok: false };
	}
};
export function read_obj_file(path, def) {
	let r = read_file_value(path);
	if (r.ok && type(r.value) == "object")
		return r.value;
	return def;
};
export function read_any_file(path, def) {
	let r = read_file_value(path);
	return r.ok ? r.value : def;
};
export function input_path(name) {
	let d = env("CFIP_REPORT_INPUT_DIR", "");
	return d == "" ? "" : d + "/" + name;
};
export function input_obj(name) {
	return read_obj_file(input_path(name), {});
};
export function input_any(name, def) {
	return read_any_file(input_path(name), def);
};
export function str_or_empty(v) {
	if (v == null || v == false)
		return "";
	if (type(v) == "string")
		return v;
	return to_str(v);
};
export function str_or_null(v) {
	let x = str_or_empty(v);
	return x == "" ? null : x;
};
export function is_true_bool(v) {
	return type(v) == "bool" && v == true;
};
export function is_false_bool(v) {
	return type(v) == "bool" && v == false;
};
export function json_len_value(v) {
	if (type(v) == "array" || type(v) == "object")
		return length(v);
	if (type(v) == "string")
		return length(v);
	if (type(v) == "null")
		return 0;
	if (type(v) == "int" || type(v) == "double") {
		let n = v < 0 ? -v : v;
		return int(n);
	}
	return 0;
};
export function json_length_file(path) {
	if (path == null || path == "")
		return 0;
	let st = fs.stat(path);
	if (st == null || st.type != "file")
		return 0;
	let r = read_file_value(path);
	if (!r.ok)
		return 0;
	return json_len_value(r.value);
};
export function json_num_arg(v, def) {
	if (type(v) == "int" || type(v) == "double")
		return v;
	if (type(v) == "string") {
		let n = to_num(v, null);
		if (n != null) return n;
	}
	return def;
};
export function snum(v) {
	return type(v) == "string" ? v : (type(v) == "null" ? "" : to_str(v));
};
