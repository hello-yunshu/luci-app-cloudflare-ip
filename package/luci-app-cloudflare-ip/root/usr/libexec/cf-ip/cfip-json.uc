// Shared JSON/state primitives for Cloudflare IP runtime helpers.
// Kept dependency-free so it works with the ucode shipped by OpenWrt.

let fs = require("fs");

export const ERROR_CODES = {
	missing: "missing",
	empty: "empty",
	invalid_json: "invalid_json",
	type_error: "type_error",
	not_regular: "not_regular",
	io_error: "io_error",
	write_failed: "write_failed",
	quarantine_failed: "quarantine_failed",
};

export function jtype(v) {
	return v == null ? "null" : type(v);
};

export function is_num(v) {
	let t = type(v);
	return t == "int" || t == "double";
};

export function is_int(v) {
	return type(v) == "int";
};

export function is_obj(v) {
	return type(v) == "object";
};

export function is_arr(v) {
	return type(v) == "array";
};

export function is_str(v) {
	return type(v) == "string";
};

export function is_bool(v) {
	return type(v) == "bool";
};

export function make_error(code, message, path) {
	let e = { code: code, message: message };
	if (path != null)
		e.path = path;
	return { ok: false, error: e };
};

export function error_object(message) {
	return { success: false, error: message };
};

export function quote_string(s) {
	return sprintf("%J", s);
};

// Compact JSON matching legacy JSON tool -c (and legacy JSON tool -cS when sort_keys is true).
export function json_compact(v, sort_keys) {
	let t = jtype(v);
	if (t == "null")
		return "null";
	if (t == "bool")
		return v ? "true" : "false";
	if (t == "int")
		return sprintf("%d", v);
	if (t == "double") {
		// Shortest decimal that round-trips to the same double (legacy JSON tool dtoa style),
		// keeping an explicit .0 so JSON number typing matches the legacy filter's double output.
		let out = null;
		for (let p = 1; p <= 17; p++) {
			let f = sprintf("%." + p + "g", v);
			if (+f == v) { out = f; break; }
		}
		if (out == null)
			out = sprintf("%J", v);
		if (index(out, ".") < 0 && index(out, "e") < 0 && index(out, "E") < 0)
			out += ".0";
		return out;
	}
	if (t == "string")
		return quote_string(v);
	if (t == "array") {
		let out = [];
		for (let i = 0; i < length(v); i++)
			push(out, json_compact(v[i], sort_keys));
		return "[" + join(",", out) + "]";
	}
	if (t == "object") {
		let ks = keys(v);
		if (sort_keys)
			ks = sort(ks);
		let out = [];
		for (let k in ks)
			push(out, quote_string(k) + ":" + json_compact(v[k], sort_keys));
		return "{" + join(",", out) + "}";
	}
	return "null";
};

// --- SHA-256 (pure ucode; no digest module dependency) --------------------

const SHA256_K = [
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
];

export function rotr(x, n) {
	x = x & 0xffffffff;
	return (((x >> n) | (x << (32 - n))) & 0xffffffff) & 0xffffffff;
};

export function hex8(x) {
	let s = sprintf("%x", x & 0xffffffff);
	while (length(s) < 8)
		s = "0" + s;
	return s;
};

// Optional fast path: hash through the system sha256sum/shasum utility when
// available (matches the shell implementation and avoids interpreter-bound
// bitwise loops). Falls back to the pure-ucode implementation below.
let SHA_TOOL_CACHE = null;
function sha256_tool() {
	let override_v = getenv("CFIP_SHA256_TOOL");
	let override = override_v == null ? "" : override_v;
	if (override != "") {
		let st = fs.stat(split(override, " ")[0]);
		if (st != null && st.type == "file") {
			SHA_TOOL_CACHE = override;
			return SHA_TOOL_CACHE;
		}
		return null;
	}
	let candidates = ["/usr/bin/sha256sum", "/bin/sha256sum", "/usr/bin/shasum -a 256", "/bin/shasum -a 256"];
	for (let cmd in candidates) {
		let bin = split(cmd, " ")[0];
		let st = fs.stat(bin);
		if (st != null && st.type == "file")
			SHA_TOOL_CACHE = cmd;
		if (SHA_TOOL_CACHE != "")
			break;
	}
	return SHA_TOOL_CACHE == "" ? null : SHA_TOOL_CACHE;
};
function sha256_via_tool(msg) {
	let cmd = sha256_tool();
	if (cmd == null) return null;
	// Feed the payload through a private file and read stdout via popen().
	// Avoid duplicating stdout and writing into a pipe: a tool that exits
	// early must not raise SIGPIPE or leak descriptors in the ucode process.
	let tmp = null, f = null, child = null;
	function cleanup() {
		if (child != null) {
			try { child.close(); } catch (e) {}
			child = null;
		}
		if (f != null) {
			try { f.close(); } catch (e) {}
			f = null;
		}
		if (tmp != null) {
			try { fs.unlink(tmp); } catch (e) {}
			tmp = null;
		}
	}
	try {
		let base = "/tmp/cfip-sha-" + sprintf("%d", time());
		for (let n = 0; n < 10000; n++) {
			let candidate = base + "." + sprintf("%d", n);
			if (fs.stat(candidate) != null) continue;
			f = fs.open(candidate, "wx");
			if (f != null) { tmp = candidate; break; }
		}
		if (f == null || tmp == null) { cleanup(); return null; }
		fs.chmod(tmp, 0600);
		let wrote = f.write(msg);
		let cerr = f.close();
		f = null;
		if (wrote != length(msg) || cerr == null) { cleanup(); return null; }
		child = fs.popen(cmd + " < " + tmp, "r");
		if (child == null) { cleanup(); return null; }
		let out = child.read(128);
		let rc = child.close();
		child = null;
		cleanup();
		if (rc != 0 && rc != null) return null;
		if (type(out) != "string" || length(out) < 64) return null;
		out = substr(out, 0, 64);
		for (let i = 0; i < 64; i++) {
			let c = ord(out, i);
			let ok = (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102);
			if (!ok) return null;
		}
		return out;
	} catch (e) {
		cleanup();
		return null;
	}
};

function sha256_pure(msg) {
	let len = length(msg);
	let bitlen = len * 8;
	let bytes = [];
	for (let i = 0; i < len; i++)
		push(bytes, ord(substr(msg, i, 1)) & 0xff);
	push(bytes, 0x80);
	while ((length(bytes) % 64) != 56)
		push(bytes, 0);
	// 64-bit big-endian length; inputs here are far below 2^32 bits.
	push(bytes, 0); push(bytes, 0); push(bytes, 0); push(bytes, 0);
	push(bytes, (bitlen >> 24) & 0xff);
	push(bytes, (bitlen >> 16) & 0xff);
	push(bytes, (bitlen >> 8) & 0xff);
	push(bytes, bitlen & 0xff);

	let h0 = 0x6a09e667, h1 = 0xbb67ae85, h2 = 0x3c6ef372, h3 = 0xa54ff53a;
	let h4 = 0x510e527f, h5 = 0x9b05688c, h6 = 0x1f83d9ab, h7 = 0x5be0cd19;

	for (let off = 0; off < length(bytes); off += 64) {
		let w = [];
		for (let i = 0; i < 16; i++) {
			let j = off + i * 4;
			push(w, ((bytes[j] << 24) | (bytes[j + 1] << 16) | (bytes[j + 2] << 8) | bytes[j + 3]) & 0xffffffff);
		}
		for (let i = 16; i < 64; i++) {
			let x = w[i - 15], y = w[i - 2];
			let s0 = (rotr(x, 7) ^ rotr(x, 18) ^ (x >> 3)) & 0xffffffff;
			let s1 = (rotr(y, 17) ^ rotr(y, 19) ^ (y >> 10)) & 0xffffffff;
			push(w, (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff);
		}
		let a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
		for (let i = 0; i < 64; i++) {
			let S1 = (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) & 0xffffffff;
			let ch = ((e & f) ^ ((~e) & g)) & 0xffffffff;
			let t1 = (h + S1 + ch + SHA256_K[i] + w[i]) & 0xffffffff;
			let S0 = (rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) & 0xffffffff;
			let maj = ((a & b) ^ (a & c) ^ (b & c)) & 0xffffffff;
			let t2 = (S0 + maj) & 0xffffffff;
			h = g; g = f; f = e; e = (d + t1) & 0xffffffff;
			d = c; c = b; b = a; a = (t1 + t2) & 0xffffffff;
		}
		h0 = (h0 + a) & 0xffffffff; h1 = (h1 + b) & 0xffffffff;
		h2 = (h2 + c) & 0xffffffff; h3 = (h3 + d) & 0xffffffff;
		h4 = (h4 + e) & 0xffffffff; h5 = (h5 + f) & 0xffffffff;
		h6 = (h6 + g) & 0xffffffff; h7 = (h7 + h) & 0xffffffff;
	}
	return hex8(h0) + hex8(h1) + hex8(h2) + hex8(h3) + hex8(h4) + hex8(h5) + hex8(h6) + hex8(h7);
};

export function sha256_hex(input) {
	let msg = is_str(input) ? input : "" + input;
	let via_tool = sha256_via_tool(msg);
	if (via_tool != null) return via_tool;
	return sha256_pure(msg);
};

// --- Filesystem ------------------------------------------------------------

export function ensure_dir(path) {
	if (!path || path == "/" || path == ".")
		return { ok: true };
	let st = fs.stat(path);
	if (st != null) {
		if (st.type == "directory")
			return { ok: true };
		return make_error("type_error", "path exists and is not a directory", path);
	}
	let parent = fs.dirname(path);
	if (parent && parent != path) {
		let r = ensure_dir(parent);
		if (!r.ok)
			return r;
	}
	let rc = fs.mkdir(path, 0755);
	if (rc == null && fs.stat(path) == null)
		return make_error("write_failed", "unable to create directory: " + (fs.error() || "unknown"), path);
	return { ok: true };
};

// Read and classify a JSON file:
//   missing | empty | invalid_json | type_error | not_regular | io_error
export function read(path, opts) {
	opts = opts || {};
	let st = fs.stat(path);
	if (st == null)
		return make_error("missing", "file does not exist", path);
	if (st.type != "file")
		return make_error("not_regular", "path is not a regular file", path);
	let raw = fs.readfile(path);
	if (raw == null)
		return make_error("io_error", "unable to read file: " + (fs.error() || "unknown"), path);
	if (length(raw) == 0)
		return make_error("empty", "file is empty", path);
	let value;
	try {
		value = json(raw);
	} catch (e) {
		return make_error("invalid_json", "" + e, path);
	}
	if (opts.type != null && jtype(value) != opts.type) {
		let r = make_error("type_error", "expected " + opts.type + " but found " + jtype(value), path);
		r.error.expected = opts.type;
		r.error.actual = jtype(value);
		return r;
	}
	return { ok: true, value: value, raw: opts.keep_raw ? raw : null };
};

export function read_or(path, expected_type, default_value) {
	let r = read(path, { type: expected_type });
	if (r.ok)
		return r.value;
	return default_value;
};



export function temp_path_choice(path) {
	// Prefer mktemp-style random suffixes when available; fall back to counter.
	let base = path + ".tmp." + sprintf("%d", time());
	for (let n = 0; n < 100000; n++) {
		let candidate = base + "." + sprintf("%d", n);
		if (fs.lstat(candidate) == null)
			return candidate;
	}
	return null;
};

function write_atomic_payload(path, payload, opts) {
	opts = opts || {};
	if (opts.mkdir !== false) {
		let parent = fs.dirname(path);
		if (parent) {
			let dir = ensure_dir(parent);
			if (!dir.ok)
				return dir;
		}
	}
	let tmp = temp_path_choice(path);
	if (tmp == null)
		return make_error("write_failed", "unable to allocate temporary file", path);
	let f = fs.open(tmp, "wx");
	if (f == null)
		return make_error("write_failed", "unable to create temporary file: " + (fs.error() || "unknown"), path);
	let closed = false;
	let cleanup = function() {
		if (!closed) {
			try { f.close(); } catch (e) {}
		}
		fs.unlink(tmp);
	};
	if (fs.chmod(tmp, 0600) == null) {
		cleanup();
		return make_error("write_failed", "unable to set temporary file permissions: " + (fs.error() || "unknown"), path);
	}
	let wrote = f.write(payload);
	let cerr = f.close();
	closed = true;
	if (wrote != length(payload) || cerr == null) {
		fs.unlink(tmp);
		return make_error("write_failed", "short write to temporary file", path);
	}
	// Validate the serialized payload before exposing it at the destination.
	if (opts.verify !== false) {
		let chk = read(tmp, { type: opts.type });
		if (!chk.ok) {
			fs.unlink(tmp);
			return make_error("write_failed", "temporary file failed validation: " + chk.error.code, path);
		}
	}
	let st = fs.stat(tmp);
	if (st == null || st.size != length(payload)) {
		fs.unlink(tmp);
		return make_error("write_failed", "temporary file size mismatch", path);
	}
	if (fs.rename(tmp, path) != true) {
		let msg = fs.error() || "unknown";
		fs.unlink(tmp);
		return make_error("write_failed", "unable to rename temporary file: " + msg, path);
	}
	return { ok: true, path: path, bytes: length(payload) };
};

export function write_atomic(path, value, opts) {
	opts = opts || {};
	if (opts.type != null && jtype(value) != opts.type)
		return make_error("type_error", "refusing to write " + jtype(value) + " where " + opts.type + " is required", path);
	let payload;
	try {
		payload = json_compact(value) + "\n";
	} catch (e) {
		return make_error("invalid_json", "value is not serializable: " + e, path);
	}
	return write_atomic_payload(path, payload, opts);
};

export function write_atomic_raw(path, raw, opts) {
	opts = opts || {};
	let value;
	try {
		value = json(raw);
	} catch (e) {
		return make_error("invalid_json", "" + e, path);
	}
	if (opts.type != null && jtype(value) != opts.type)
		return make_error("type_error", "refusing to write " + jtype(value) + " where " + opts.type + " is required", path);
	return write_atomic_payload(path, raw, opts);
};

export function stamp_now() {
	// Match the shell `date +%Y%m%d%H%M%S` quarantine stamps (local time).
	let t = localtime(time());
	function p2(n) { return sprintf("%02d", n); }
	return sprintf("%04d%s%s%s%s%s", t.year, p2(t.mon), p2(t.mday), p2(t.hour), p2(t.min), p2(t.sec));
};

export function quarantine(path, opts) {
	opts = opts || {};
	let st = fs.lstat(path);
	if (st == null)
		return make_error("missing", "file does not exist", path);
	let stamp = opts.stamp || stamp_now();
	let base = path + ".quarantine." + stamp;
	let target = base;
	let n = 1;
	while (fs.lstat(target) != null) {
		target = base + "." + sprintf("%d", n);
		n++;
	}
	if (fs.rename(path, target) != true)
		return make_error("quarantine_failed", "unable to quarantine file: " + (fs.error() || "unknown"), path);
	return { ok: true, path: target };
};

export function append_bounded(path, item, limit, opts) {
	opts = opts || {};
	let r = read(path, { type: "array" });
	let arr;
	if (r.ok) {
		arr = r.value;
	} else if (r.error.code == "missing" || r.error.code == "empty") {
		arr = [];
	} else if (opts.quarantine === true) {
		let q = quarantine(path, opts);
		if (!q.ok)
			return q;
		arr = [];
	} else {
		return r;
	}
	push(arr, item);
	if (limit > 0 && length(arr) > limit)
		arr = slice(arr, length(arr) - limit, length(arr));
	let w = write_atomic(path, arr, { type: "array" });
	if (!w.ok)
		return w;
	return { ok: true, value: arr, path: path };
};

export function append_ndjson_bounded(path, item, limit) {
	let lines = [];
	let st = fs.lstat(path);
	if (st != null) {
		if (st.type != "file")
			return make_error("not_regular", "path is not a regular file", path);
		let raw = fs.readfile(path);
		if (raw == null)
			return make_error("io_error", "unable to read file: " + (fs.error() || "unknown"), path);
		let parts = split(raw, "\n");
		for (let line in parts)
			if (length(trim(line)) > 0)
				push(lines, line);
	}
	push(lines, json_compact(item));
	if (limit > 0 && length(lines) > limit)
		lines = slice(lines, length(lines) - limit, length(lines));
	let payload = join("\n", lines) + "\n";
	let tmp = temp_path_choice(path);
	if (tmp == null)
		return make_error("write_failed", "unable to allocate temporary file", path);
	let f = fs.open(tmp, "wx");
	if (f == null)
		return make_error("write_failed", "unable to create temporary file: " + (fs.error() || "unknown"), path);
	fs.chmod(tmp, 0600);
	let wrote = f.write(payload);
	let cerr = f.close();
	if (wrote != length(payload) || cerr == null) {
		fs.unlink(tmp);
		return make_error("write_failed", "short write to temporary file", path);
	}
	if (fs.rename(tmp, path) != true) {
		fs.unlink(tmp);
		return make_error("write_failed", "unable to rename temporary file", path);
	}
	return { ok: true, path: path, lines: length(lines) };
};

export function pick(obj, names) {
	let out = {};
	if (!is_obj(obj))
		return out;
	for (let k in names)
		if (exists(obj, k))
			out[k] = obj[k];
	return out;
};

export function emit(value) {
	printf("%s\n", json_compact(value));
};

