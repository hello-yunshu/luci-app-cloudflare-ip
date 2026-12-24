import * as j from "./cfip-json.uc";

let fs = require("fs");

function get_arg(args, i) {
	return i < length(args) ? args[i] : null;
}

function parse_json_arg(s) {
	try {
		return { ok: true, value: json(s) };
	} catch (e) {
		return { ok: false, error: "invalid JSON argument: " + e };
	}
}

function finish(res, code) {
	j.emit(res);
	exit(code || 0);
}

function usage() {
	j.emit({
		success: false,
		error: "usage: cfip-state.uc <read|validate|write|append|trim|quarantine|select|error> ..."
	});
	exit(2);
}

let argv = ARGV;
if (length(argv) < 1)
	usage();

let cmd = argv[0];

if (cmd == "read" || cmd == "validate") {
	let path = get_arg(argv, 1);
	if (!path)
		usage();
	let expected = null;
	let default_str = null;
	let soft = false;
	for (let i = 2; i < length(argv); i++) {
		if (argv[i] == "--type")
			expected = get_arg(argv, ++i);
		else if (argv[i] == "--default")
			default_str = get_arg(argv, ++i);
		else if (argv[i] == "--soft")
			soft = true;
	}
	let res = j.read(path, { type: expected });
	if (cmd == "validate") {
		if (res.ok)
			finish({ ok: true, type: j.jtype(res.value) }, 0);
		finish(res, 1);
	}
	if (res.ok) {
		j.emit(res.value);
		exit(0);
	}
	if (default_str != null) {
		let usable = soft || res.error.code == "missing" || res.error.code == "empty";
		if (usable) {
			let d = parse_json_arg(default_str);
			if (!d.ok)
				finish(j.make_error("invalid_json", d.error), 2);
			if (expected != null && j.jtype(d.value) != expected)
				finish(j.make_error("type_error", "default value does not match --type"), 2);
			j.emit(d.value);
			exit(0);
		}
	}
	finish(res, 1);
}
else if (cmd == "write") {
	let path = get_arg(argv, 1);
	if (!path)
		usage();
	let expected = null;
	let preserve_raw = false;
	for (let i = 2; i < length(argv); i++) {
		if (argv[i] == "--type")
			expected = get_arg(argv, ++i);
		else if (argv[i] == "--raw")
			preserve_raw = true;
	}
	let raw = fs.stdin.read("all");
	if (raw == null || length(raw) == 0)
		finish(j.make_error("empty", "no JSON supplied on stdin", path), 1);
	let res;
	if (preserve_raw) {
		res = j.write_atomic_raw(path, raw, { type: expected });
	} else {
		let value;
		try {
			value = json(raw);
		} catch (e) {
			finish(j.make_error("invalid_json", "" + e, path), 1);
		}
		res = j.write_atomic(path, value, { type: expected });
	}
	finish(res, res.ok ? 0 : 1);
}
else if (cmd == "append") {
	let path = get_arg(argv, 1);
	if (!path)
		usage();
	let limit = 0;
	let quarantine = false;
	for (let i = 2; i < length(argv); i++) {
		if (argv[i] == "--limit")
			limit = int(get_arg(argv, ++i));
		else if (argv[i] == "--quarantine")
			quarantine = true;
	}
	let raw = fs.stdin.read("all");
	if (raw == null || length(raw) == 0)
		finish(j.make_error("empty", "no JSON item supplied on stdin", path), 1);
	let item;
	try {
		item = json(raw);
	} catch (e) {
		finish(j.make_error("invalid_json", "" + e, path), 1);
	}
	let res = j.append_bounded(path, item, limit, { quarantine: quarantine });
	finish(res, res.ok ? 0 : 1);
}
else if (cmd == "trim") {
	let path = get_arg(argv, 1);
	if (!path)
		usage();
	let limit = 0;
	for (let i = 2; i < length(argv); i++)
		if (argv[i] == "--limit")
			limit = int(get_arg(argv, ++i));
	let r = j.read(path, { type: "array" });
	if (!r.ok)
		finish(r, 1);
	let arr = r.value;
	if (limit > 0 && length(arr) > limit)
		arr = slice(arr, length(arr) - limit, length(arr));
	let w = j.write_atomic(path, arr, { type: "array" });
	if (!w.ok)
		finish(w, 1);
	j.emit(arr);
	exit(0);
}
else if (cmd == "quarantine") {
	let path = get_arg(argv, 1);
	if (!path)
		usage();
	let stamp = null;
	for (let i = 2; i < length(argv); i++)
		if (argv[i] == "--stamp")
			stamp = get_arg(argv, ++i);
	let res = j.quarantine(path, { stamp: stamp });
	finish(res, res.ok ? 0 : 1);
}
else if (cmd == "select") {
	let path = get_arg(argv, 1);
	if (!path)
		usage();
	let expected = "object";
	let keys = [];
	for (let i = 2; i < length(argv); i++) {
		if (argv[i] == "--type")
			expected = get_arg(argv, ++i);
		else if (argv[i] == "--keys")
			keys = split(get_arg(argv, ++i) || "", ",");
	}
	let r = j.read(path, { type: expected });
	if (!r.ok)
		finish(r, 1);
	j.emit(j.pick(r.value, keys));
	exit(0);
}
else if (cmd == "error") {
	let msg = get_arg(argv, 1) || "error";
	j.emit(j.error_object(msg));
	exit(0);
}
else {
	usage();
}