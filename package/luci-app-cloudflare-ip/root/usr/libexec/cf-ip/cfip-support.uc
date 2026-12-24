// cfip-support.uc — ucode backend for support.sh JSON/qualification logic.
// Replaces the runtime legacy JSON tool calls while keeping the CFST metadata qualification
// rules, release feed parsing and diagnostic field semantics unchanged.

import * as j from "./cfip-json.uc";

let fs = require("fs");

function read_stdin() {
	let raw = fs.stdin.read("all");
	return raw == null ? "" : raw;
};

function parse_json(s) {
	if (s == null)
		return { ok: false, value: null };
	try {
		return { ok: true, value: json(s) };
	} catch (e) {
		return { ok: false, value: null };
	}
};

function dot_get(v, path) {
	let parts = split(path, ".");
	let cur = v;
	for (let k in parts) {
		if (cur == null || type(cur) != "object" || !exists(cur, k))
			return null;
		cur = cur[k];
	}
	return cur;
};

function scalar_text(v) {
	if (v == null)
		return "null";
	let t = type(v);
	if (t == "string")
		return v;
	if (t == "bool")
		return v ? "true" : "false";
	return j.json_compact(v);
};

function lower_ascii(s) {
	let out = "";
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		if (c >= 65 && c <= 90)
			out += sprintf("%c", c + 32);
		else
			out += substr(s, i, 1);
	}
	return out;
};

// Decode UTF-8 bytes to an array of Unicode codepoints (legacy JSON tool explode semantics).
function utf8_codepoints(s) {
	let out = [], i = 0, n = length(s);
	while (i < n) {
		let b = ord(s, i);
		if (b < 0x80) { push(out, b); i++; }
		else if ((b & 0xE0) == 0xC0 && i + 1 < n) {
			push(out, ((b & 0x1F) << 6) | (ord(s, i + 1) & 0x3F)); i += 2;
		} else if ((b & 0xF0) == 0xE0 && i + 2 < n) {
			push(out, ((b & 0x0F) << 12) | ((ord(s, i + 1) & 0x3F) << 6) | (ord(s, i + 2) & 0x3F)); i += 3;
		} else if ((b & 0xF8) == 0xF0 && i + 3 < n) {
			push(out, ((b & 0x07) << 18) | ((ord(s, i + 1) & 0x3F) << 12) | ((ord(s, i + 2) & 0x3F) << 6) | (ord(s, i + 3) & 0x3F)); i += 4;
		} else { push(out, b); i++; }
	}
	return out;
};

// legacy JSON tool `token` predicate: non-empty string; every codepoint is a safe printable
// (excluding controls, C1 range, bidi/line separators and ideographic space).
function is_token(s) {
	if (type(s) != "string" || length(s) == 0)
		return false;
	let cps = utf8_codepoints(s);
	for (let c in cps) {
		if (c <= 32) return false;
		if (!(c < 127 || c > 160)) return false;
		if (c == 5760) return false;
		if (!((c < 8192) || (c > 8202))) return false;
		if (c == 8232 || c == 8233 || c == 8239 || c == 8287) return false;
		if (c == 12288) return false;
	}
	return true;
};

function is_hex64(s) {
	if (type(s) != "string" || length(s) != 64)
		return false;
	for (let i = 0; i < 64; i++) {
		let c = ord(s, i);
		let hex = (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102);
		if (!hex) return false;
	}
	return true;
};

function replace_all(s, find, repl) {
	let out = "", i = 0, n = length(s), fl = length(find);
	while (i < n) {
		if (fl > 0 && substr(s, i, fl) == find) { out += repl; i += fl; }
		else { out += substr(s, i, 1); i++; }
	}
	return out;
};

// install_speedtest_archive metadata record.
// args: version source sha256 installedAt
function cmd_metadata(argv) {
	let version = argv[1] || "", source = argv[2] || "", sha256 = argv[3] || "";
	let installed_at = +(argv[4] || "0");
	j.emit({
		schemaVersion: 1,
		version: version,
		source: source,
		sha256: sha256,
		installedAt: installed_at
	});
	return 0;
};

// install_cached_speedtest_archive qualification: emit the sole qualified
// object, or exit 1 with no output when the record is not usable.
function cmd_qualify() {
	let raw = read_stdin();
	let p = parse_json(trim(raw));
	if (!p.ok)
		return 1;
	// legacy JSON tool -s slurps a bare object into a one-element array; mirror that shape.
	let m = j.is_arr(p.value)
		? (length(p.value) == 1 ? p.value[0] : null)
		: p.value;
	if (!j.is_obj(m) || m.schemaVersion != 1)
		return 1;
	if (!is_token(m.version))
		return 1;
	if (!is_token(m.source) || length(m.source) <= 8 || index(lower_ascii(m.source), "https://") != 0)
		return 1;
	if (!is_hex64(m.sha256))
		return 1;
	j.emit(m);
	return 0;
};

function cmd_release_tag() {
	let p = parse_json(trim(read_stdin()));
	if (!p.ok)
		return 0;
	let tag = dot_get(p.value, "tag_name");
	if (tag == null)
		return 0;
	printf("%s", scalar_text(tag));
	return 0;
};

function cmd_asset(field, name) {
	let p = parse_json(trim(read_stdin()));
	if (!p.ok)
		return 0;
	let assets = dot_get(p.value, "assets");
	if (!j.is_arr(assets))
		return 0;
	for (let a in assets) {
		if (j.is_obj(a) && a.name == name) {
			let v = dot_get(a, field);
			if (v == null)
				return 0;
			printf("%s", scalar_text(v));
			return 0;
		}
	}
	return 0;
};

function cmd_asset_digest(name) {
	let p = parse_json(trim(read_stdin()));
	if (!p.ok)
		return 0;
	let assets = dot_get(p.value, "assets");
	if (!j.is_arr(assets))
		return 0;
	for (let a in assets) {
		if (j.is_obj(a) && a.name == name) {
			let v = dot_get(a, "digest");
			if (v == null)
				return 0;
			let text = replace_all(scalar_text(v), "sha256:", "");
			printf("%s", text);
			return 0;
		}
	}
	return 0;
};

function cmd_get_str(argv) {
	let key = argv[1] || "";
	let def = argv[2] || "";
	let p = parse_json(trim(read_stdin()));
	if (!p.ok) { printf("%s", def); return 0; }
	let v = dot_get(p.value, key);
	if (v == null) { printf("%s", def); return 0; }
	printf("%s", scalar_text(v));
	return 0;
};

export function cli(argv) {
	let cmd = argv[0];
	if (cmd == "metadata-json") return cmd_metadata(argv);
	if (cmd == "qualify") return cmd_qualify();
	if (cmd == "release-tag") return cmd_release_tag();
	if (cmd == "asset-url") return cmd_asset("browser_download_url", argv[1]);
	if (cmd == "asset-digest") return cmd_asset_digest(argv[1]);
	if (cmd == "get-str") return cmd_get_str(argv);
	printf("cfip-support: unknown command: %s\n", cmd || "");
	return 2;
};
