#!/usr/bin/env ucode
// Dispatcher for the cfip-rill backend. Modules hold the pure reductions; the
// shell keeps orchestration, temp files, atomic writes and quarantine.
import * as j from "./cfip-json.uc";
import * as r from "./cfip-rill-core.uc";
import * as hist from "./cfip-rill-history.uc";
import * as ctx from "./cfip-rill-context.uc";
import * as dom from "./cfip-rill-domain.uc";
import * as ops from "./cfip-rill-ops.uc";
import * as flow from "./cfip-rill-flow.uc";

let fs = require("fs");

function emit(v) { printf("%s\n", j.json_compact(v)); }

function json_type(v) { let t = j.jtype(v); return (t == "int" || t == "double") ? "number" : t; }

function raw_print(v, def) {
	if (v == null) { printf("%s\n", def == null ? "" : def); return; }
	let t = type(v);
	if (t == "string") { printf("%s\n", v); return; }
	if (t == "bool") { printf("%s\n", v ? "true" : "false"); return; }
	if (t == "int" || t == "double") { printf("%s\n", "" + v); return; }
	printf("%s\n", j.json_compact(v));
}

let argv = ARGV;
let cmd = argv[0];
let a = slice(argv, 1, length(argv));

// Resolve optional --arg style trailing flags: --def TEXT, --file PATH.
function take_flags(args) {
	let out = { def: null, file: null, jsonDef: null, rest: [] };
	for (let i = 0; i < length(args); i++) {
		if (args[i] == "--def") out.def = args[++i];
		else if (args[i] == "--file") out.file = args[++i];
		else if (args[i] == "--json-def") out.jsonDef = args[++i];
		else push(out.rest, args[i]);
	}
	return out;
}

function json_default(val, has_def, def) {
	// legacy JSON tool `//` replaces both null and false.
	if (!has_def) return { use: true, value: val };
	if (val == null || val == false) return { use: true, value: def };
	return { use: true, value: val };
}

if (cmd == "get") {
	let f = take_flags(a);
	let file_arg = f.file;
	if (file_arg == null && length(f.rest) >= 2) {
		let cand = f.rest[length(f.rest) - 1];
		if (cand != null && length(cand) > 0 && fs.stat(cand) != null) file_arg = cand;
	}
	if (file_arg == null && length(f.rest) >= 3) {
		let cand = f.rest[2];
		if (cand != null && length(cand) > 0) file_arg = cand;
	}
	let v = r.read_input(file_arg);
	let val = length(f.rest) < 1 || f.rest[0] == "" ? v : r.walk(v, f.rest[0]);
	let has_def = length(f.rest) > 1;
	if (!has_def) { if (val == null) printf("null\n"); else raw_print(val, null); }
	else if (val == null || val == false) {
		let def = f.rest[1];
		if (def == "") { /* empty fallback prints nothing */ }
		else printf("%s\n", def);
	} else raw_print(val, null);
} else if (cmd == "get-json") {
	let f = take_flags(a);
	let file_arg = f.file;
	if (file_arg == null && length(f.rest) >= 2) {
		let cand = f.rest[length(f.rest) - 1];
		if (cand != null && length(cand) > 0 && fs.stat(cand) != null) file_arg = cand;
	}
	if (file_arg == null && length(f.rest) >= 3) {
		let cand = f.rest[2];
		if (cand != null && length(cand) > 0) file_arg = cand;
	}
	let v = r.read_input(file_arg);
	let val = length(f.rest) < 1 || f.rest[0] == "" ? v : r.walk(v, f.rest[0]);
	let has_def = length(f.rest) > 1;
	if (has_def && (val == null || val == false)) {
		if (f.rest[1] == "empty") { /* print nothing */ }
		else { try { emit(json(f.rest[1])); } catch (e) { emit(null); } }
	} else emit(val);
} else if (cmd == "getm") {
	// getm <mode raw|json> <fallback|empty> <path>... : first non-null/non-false
	let out = null, found = false;
	let doc = r.read_input(null);
	for (let i = 2; i < length(a); i++) {
		let val = r.walk(doc, a[i]);
		if (val != null && val != false) { out = val; found = true; break; }
	}
	let fb = a[1], mode = a[0];
	if (!found) {
		if (fb == "empty") return;
		if (mode == "raw") { printf("%s\n", fb); return; }
		try { emit(json(fb)); } catch (e) { emit(null); }
		return;
	}
	if (mode == "raw") raw_print(out, null);
	else emit(out);
} else if (cmd == "is-type") {
	let want = a[0];
	let file = a[1] != null && a[1] != "" ? a[1] : null;
	let v = r.read_input(file);
	exit(json_type(v) == want ? 0 : 1);
} else if (cmd == "is-array-max") {
	let limit = int(a[0]);
	let file = a[1] != null && a[1] != "" ? a[1] : null;
	let v = r.read_input(file);
	exit(r.is_arr(v) && length(v) <= limit ? 0 : 1);
} else if (cmd == "has-field") {
	let file = a[1] != null && a[1] != "" ? a[1] : null;
	let v = r.read_input(file);
	exit(r.is_obj(v) && exists(v, a[0]) ? 0 : 1);
} else if (cmd == "exists-path") {
	let file = a[1] != null && a[1] != "" ? a[1] : null;
	let v = r.read_input(file);
	let t = r.walk(v, a[0]);
	exit(t != null ? 0 : 1);
} else if (cmd == "length") {
	let v = r.read_input(a[0]);
	if (r.is_arr(v) || r.is_obj(v)) printf("%d\n", length(v)); else printf("0\n");
} else if (cmd == "type") {
	let v = r.read_input(a[0]);
	exit(json_type(v) == a[1] ? 0 : 1);
} else if (cmd == "has") {
	let v = r.read_input(a[0]);
	exit(r.is_obj(v) && exists(v, a[1]) ? 0 : 1);
} else if (cmd == "truthy") {
	let v = r.read_input(a[0]);
	let val = a[1] == null ? v : r.walk(v, a[1]);
	exit(r.truthy(val) ? 0 : 1);
} else if (cmd == "eq") {
	let v = r.read_input(a[0]);
	let val = a[1] == null ? v : r.walk(v, a[1]);
	let want = a[2];
	exit(j.json_compact(val) == j.json_compact(r.arg_json(want, want)) ? 0 : 1);
} else if (cmd == "context-json") {
	emit(ctx.context_json({
		domains: r.env("CFIP_TARGET_DOMAINS", ""),
		protocol: r.env("CFIP_SPEEDTEST_PROTOCOL", "tcp"),
		ipType: r.env("CFIP_IP_TYPE", "ipv4"),
		colo: r.env("CFIP_SPEEDTEST_CFCOLO", ""),
		bypass: r.env("CFIP_BYPASS_PROXY", "1") != "0",
		validationMode: r.env("CFIP_VALIDATION_MODE", "legacy"),
		targetsFingerprint: r.env("CFIP_VALIDATION_TARGETS_FINGERPRINT", ""),
		dnsResolver: r.env("CFIP_DNS_RESOLVER", "")
	}));
} else if (cmd == "measurement-context") {
	emit(ctx.measurement_context_json({
		targetIp: a[0],
		bypass: r.env("CFIP_BYPASS_PROXY", "1") != "0",
		proven: r.env("CFIP_DP_PROVEN", "false") == "true",
		authority: (function(){
			// Authority availability is determined in shell; pass via env flag.
			return r.env("CFIP_DP_AUTHORITY", "false") == "true";
		})(),
		guard: r.env("CFIP_PROBE_GUARD", ""),
		mode: r.env("CFIP_DP_MODE", ""),
		uid: r.env("CFIP_DP_UID", ""),
		gid: r.env("CFIP_DP_GID", ""),
		mark: r.env("CFIP_DP_MARK", ""),
		mask: r.env("CFIP_DP_MASK", ""),
		fp: r.env("CFIP_MEASUREMENT_PATH_FINGERPRINT", r.env("CFIP_DP_FINGERPRINT", ""))
	}));
} else if (cmd == "comparable") {
	let a_obj = r.read_input(a[0]);
	let b_obj = r.read_input(a[1]);
	exit(ctx.comparable(a_obj, b_obj) ? 0 : 1);
} else if (cmd == "legacy-equivalent") {
	let meta = r.read_input(a[0]);
	let cur = r.read_input(a[1]);
	exit(ctx.legacy_equivalent(meta, cur) ? 0 : 1);
} else if (cmd == "change-scope") {
	let prev = r.read_input(a[0]);
	let cur = r.read_input(a[1]);
	printf("%s\n", ctx.change_scope(prev, cur));
} else if (cmd == "state-generation") {
	let state = r.read_input(a[0]);
	let name = a[1] == null ? "cloudflare-ip" : a[1];
	let partition = a[2];
	let part = null;
	if (r.is_obj(state) && r.is_arr(state.partitions)) {
		for (let i = 0; i < length(state.partitions); i++) {
			let p = state.partitions[i];
			if (r.is_obj(p) && p.clientIdentityName == name && p.partitionKey == partition) { part = p; break; }
		}
	}
	let gen = part != null && r.is_obj(part.handlerSnapshot) ? part.handlerSnapshot.stateGeneration : null;
	printf("%d\n", r.num(gen, 0));
} else if (cmd == "partition-snapshot") {
	let state = r.read_input(a[0]);
	let name = a[1] == null ? "cloudflare-ip" : a[1];
	let partition = a[2];
	let snap = null;
	if (r.is_obj(state) && r.is_arr(state.partitions)) {
		for (let i = 0; i < length(state.partitions); i++) {
			let p = state.partitions[i];
			if (r.is_obj(p) && p.clientIdentityName == name && p.partitionKey == partition) { snap = p.handlerSnapshot; break; }
		}
	}
	emit(r.is_obj(snap) ? snap : {});
} else if (cmd == "obj-or-empty") {
	let v = r.read_input(a[0]);
	emit(r.is_obj(v) ? v : {});
} else if (cmd == "first-match-ip") {
	let arr = r.read_input(a[0]);
	let ip = a[1];
	let out = null;
	if (r.is_arr(arr)) for (let i = 0; i < length(arr); i++) {
		let c = arr[i];
		if (r.is_obj(c) && "" + c.ip == "" + ip) { out = c; break; }
	}
	if (out != null) emit(out); else emit(null);
} else if (cmd == "ips-sorted") {
	let arr = r.read_input(a[0]);
	let ips = [];
	if (r.is_arr(arr)) for (let i = 0; i < length(arr); i++) {
		if (r.is_obj(arr[i]) && arr[i].ip != null) push(ips, "" + arr[i].ip);
	}
	printf("%s\n", j.json_compact(sort(ips)));
} else {
	let rc = dom.run(cmd, a, null);
	if (rc != null) exit(rc);
	rc = ops.run(cmd, a, null);
	if (rc != null) exit(rc);
	rc = flow.run(cmd, a, null);
	if (rc != null) exit(rc);
	printf("usage: cfip-rill-cli.uc <subcommand> ...\n");
	exit(2);
}
