// cfip-probes.uc — ucode backend for validation-probes.sh JSON parsing/aggregation.
// Replaces the runtime legacy JSON tool calls: record shape, status matching, target field
// projection, header/ALPN serialization, retry predicates and multi-target
// aggregate keep the original fields, null semantics and exit codes.

import * as j from "./cfip-json.uc";

function parse_value(s) {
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

function as_bool(s) {
	return s == "true";
};

function as_int(s) {
	let p = parse_value(s);
	if (p.ok && j.is_num(p.value))
		return p.value;
	if (s != null && length(trim("" + s)) > 0)
		return +s;
	return 0;
};

function max_num(arr) {
	let m = 0;
	for (let x in arr) {
		if (j.is_num(x) && x > m)
			m = x;
	}
	return m;
};

function uniq_sorted(arr) {
	let seen = [], out = [];
	for (let x in arr) {
		if (index(seen, x) < 0) { push(seen, x); push(out, x); }
	}
	return sort(out);
};

// cfip_vp_status_matches: code number, expectedJson array.
function cmd_status_match(argv) {
	let code = +(argv[1] || "0");
	let exp_p = parse_value(argv[2]);
	let expected = exp_p.ok && j.is_arr(exp_p.value) ? exp_p.value : [];
	let matched = false;
	for (let e in expected) {
		if (matched) break;
		if (j.is_num(e)) {
			matched = (e == code);
		} else if (type(e) == "string") {
			if (e == "1xx") matched = (code >= 100 && code < 200);
			else if (e == "2xx") matched = (code >= 200 && code < 300);
			else if (e == "3xx") matched = (code >= 300 && code < 400);
			else if (e == "4xx") matched = (code >= 400 && code < 500);
			else if (e == "5xx") matched = (code >= 500 && code < 600);
			else {
				let p = split(e, "-");
				if (length(p) == 2) {
					let lo = +p[0], hi = +p[1];
					matched = (j.is_num(lo) && j.is_num(hi) && lo >= 100 && hi <= 599 && code >= lo && code <= hi);
				}
			}
		}
	}
	printf("%s", matched ? "true" : "false");
	return 0;
};

// cfip_vp_record_json: 24 positional args, mirroring the original record object.
function cmd_record(argv) {
	j.emit({
		schemaVersion: 1,
		ip: argv[1] || "",
		family: argv[2] || "",
		domain: argv[3] || "",
		targetId: argv[4] || "",
		targetName: argv[5] || "",
		adapter: argv[6] || "",
		host: argv[7] || "",
		port: as_int(argv[8]),
		success: as_bool(argv[9]),
		errorClass: argv[10] || "none",
		curlExit: as_int(argv[11]),
		httpCode: as_int(argv[12]),
		connectMs: as_int(argv[13]),
		tlsMs: as_int(argv[14]),
		ttfbMs: as_int(argv[15]),
		totalMs: as_int(argv[16]),
		remoteIp: argv[17] || "",
		expectedIp: argv[18] || argv[1] || "",
		pathEvidence: argv[19] || "unavailable",
		pathInterventionSuspected: as_bool(argv[20]),
		executorFailure: as_bool(argv[21]),
		detail: argv[22] || "",
		httpVersion: argv[23] || "",
		validationLevel: argv[24] || ""
	});
	return 0;
};

// Generic dotted field projection. argv[1]=json, argv[2]=path, argv[3]=default.
function cmd_get_str(argv) {
	let p = parse_value(argv[1]);
	if (!p.ok) { printf("%s", argv[3] || ""); return 0; }
	let v = dot_get(p.value, argv[2]);
	if (v == null) { printf("%s", argv[3] || ""); return 0; }
	printf("%s", scalar_text(v));
	return 0;
};

function cmd_get_num(argv) {
	let p = parse_value(argv[1]);
	let v = null;
	if (p.ok) v = dot_get(p.value, argv[2]);
	let def = argv[3] == null ? 0 : +argv[3];
	if (v == null) { printf("%d", def); return 0; }
	if (j.is_num(v)) { printf("%J", v); return 0; }
	printf("%d", +v);
	return 0;
};

// `.expectedStatus // []` serialized compact.
function cmd_get_json(argv) {
	let p = parse_value(argv[1]);
	let v = null;
	if (p.ok) v = dot_get(p.value, argv[2]);
	if (v == null) { printf("%s", argv[3] || "[]"); return 0; }
	j.emit(v);
	return 0;
};

// `.name // .host`
function cmd_get_name(argv) {
	let p = parse_value(argv[1]);
	if (!p.ok) { printf("%s", argv[3] || ""); return 0; }
	let v = dot_get(p.value, "name");
	if (v == null) v = dot_get(p.value, "host");
	if (v == null) { printf("%s", argv[3] || ""); return 0; }
	printf("%s", scalar_text(v));
	return 0;
};

// Custom headers as TSV lines: key \t tostring(value).
function cmd_headers_tsv(argv) {
	let p = parse_value(argv[1]);
	if (!p.ok) return 0;
	let h = dot_get(p.value, "headers");
	if (!j.is_obj(h)) return 0;
	for (let k in h) {
		let val = h[k];
		printf("%s\t%s\n", k, scalar_text(val));
	}
	return 0;
};

// ALPN array joined by commas.
function cmd_alpn_csv(argv) {
	let p = parse_value(argv[1]);
	if (!p.ok) return 0;
	let a = dot_get(p.value, "alpn");
	if (!j.is_arr(a)) return 0;
	let out = [];
	for (let x in a) push(out, scalar_text(x));
	printf("%s", join(",", out));
	return 0;
};

// Merge colo onto a record: empty colo serializes to null.
function cmd_add_colo(argv) {
	let rec_p = parse_value(argv[1]);
	let colo = argv[2] || "";
	let rec = rec_p.ok ? rec_p.value : {};
	rec.colo = colo == "" ? null : colo;
	j.emit(rec);
	return 0;
};

// Capture headers from TSV stdin into an object.
function cmd_capture_headers() {
	let fs = require("fs");
	let raw = fs.stdin.read("all");
	let lines = raw == null ? [] : split(raw, "\n");
	let out = {};
	for (let line in lines) {
		if (length(line) == 0) continue;
		let parts = split(line, "\t");
		if (length(parts) < 2) continue;
		out[parts[0]] = parts[1];
	}
	j.emit(out);
	return 0;
};

function cmd_add_headers(argv) {
	let rec_p = parse_value(argv[1]);
	let h_p = parse_value(argv[2]);
	let rec = rec_p.ok ? rec_p.value : {};
	let h = h_p.ok ? h_p.value : {};
	rec.responseHeaders = h;
	j.emit(rec);
	return 0;
};

// Count enabled targets (non-array wraps to one element).
function cmd_count_enabled(argv) {
	let p = parse_value(argv[1]);
	let arr = p.ok && j.is_arr(p.value) ? p.value : [p.value];
	let n = 0;
	for (let t in arr) {
		if (j.is_obj(t) && t.enabled != false) n++;
	}
	printf("%d", n);
	return 0;
};

// Retry predicate: success != true and errorClass in timeout/http_or_transport.
function cmd_is_retry(argv) {
	let p = parse_value(argv[1]);
	if (!p.ok) return 1;
	let r = p.value;
	let bad = r.success != true;
	let cls = r.errorClass == "timeout" || r.errorClass == "http_or_transport";
	return (bad && cls) ? 0 : 1;
};

function cmd_append(argv) {
	let a_p = parse_value(argv[1]);
	let p_p = parse_value(argv[2]);
	let a = a_p.ok && j.is_arr(a_p.value) ? a_p.value : [];
	let p = p_p.ok ? p_p.value : {};
	push(a, p);
	j.emit(a);
	return 0;
};

function cmd_is_success(argv) {
	let p = parse_value(argv[1]);
	if (!p.ok) return 1;
	return p.value.success == true ? 0 : 1;
};

// Order enabled targets by probe cost, then id/host. Emits one JSON line each.
function cost_of(adapter) {
	if (adapter == "tcp") return 1;
	if (adapter == "tls") return 2;
	if (adapter == "http" || adapter == "https") return 3;
	if (adapter == "ws" || adapter == "wss") return 4;
	if (adapter == "grpc" || adapter == "grpcs") return 5;
	return 9;
};

function target_key(t) {
	return (t.id != null ? t.id : (t.host != null ? t.host : ""));
};

function cmd_order_targets(argv) {
	let p = parse_value(argv[1]);
	let arr = p.ok && j.is_arr(p.value) ? p.value : [p.value];
	let pool = [];
	for (let t in arr) {
		if (j.is_obj(t) && t.enabled != false) {
			let copy = {};
			for (let k in t) copy[k] = t[k];
			copy.__cost = cost_of(t.adapter);
			push(pool, copy);
		}
	}
	// Insertion sort by __cost, then id/host (legacy JSON tool sort_by cost, id).
	for (let i = 1; i < length(pool); i++) {
		let cur = pool[i], k = i - 1;
		while (k >= 0 && (pool[k].__cost > cur.__cost ||
			(pool[k].__cost == cur.__cost && target_key(pool[k]) > target_key(cur)))) {
			pool[k + 1] = pool[k]; k--;
		}
		pool[k + 1] = cur;
	}
	let lines = [];
	for (let t in pool) push(lines, j.json_compact(t));
	for (let l in lines) printf("%s\n", l);
	return 0;
};

// Aggregate record when there are no enabled targets.
function cmd_empty_record(argv) {
	j.emit({
		schemaVersion: 1,
		ip: argv[1] || "",
		family: argv[2] || "",
		domain: "",
		success: false,
		errorClass: "no_enabled_targets",
		curlExit: 0,
		httpCode: 0,
		connectMs: 0,
		tlsMs: 0,
		ttfbMs: 0,
		totalMs: 0,
		remoteIp: "",
		expectedIp: argv[1] || "",
		pathEvidence: "unavailable",
		pathInterventionSuspected: false,
		executorFailure: false,
		probeCount: 0,
		successCount: 0,
		targetResults: []
	});
	return 0;
};

// Multi-target aggregate. argv[1]=resultsJson, argv[2]=ip, argv[3]=family, argv[4]=total.
function cmd_aggregate(argv) {
	let r_p = parse_value(argv[1]);
	let r = r_p.ok && j.is_arr(r_p.value) ? r_p.value : [];
	let total = as_int(argv[4]);
	let ip = argv[2] || "", family = argv[3] || "";
	let ok = [], bad = [];
	for (let rec in r) {
		if (rec.success == true) push(ok, rec); else push(bad, rec);
	}
	let first_bad = length(bad) > 0 ? bad[0] : {};
	let ok_empty = length(bad) == 0;
	let all_run = length(r) == total;
	let remotes = [], colos = [];
	let connect_ms = [], tls_ms = [], ttfb_ms = [], total_ms = [];
	let any_path_blocked = false, any_exec_fail = false;
	let ev_connected = false, ev_pinned = false;
	for (let rec in r) {
		push(connect_ms, as_int(rec.connectMs));
		push(tls_ms, as_int(rec.tlsMs));
		push(ttfb_ms, as_int(rec.ttfbMs));
		push(total_ms, as_int(rec.totalMs));
		if (rec.remoteIp != null && rec.remoteIp != "") push(remotes, rec.remoteIp);
		if (rec.colo != null && rec.colo != "") push(colos, rec.colo);
		if (rec.pathInterventionSuspected == true) any_path_blocked = true;
		if (rec.executorFailure == true) any_exec_fail = true;
		if (rec.pathEvidence == "connected-address") ev_connected = true;
		if (rec.pathEvidence == "pinned-endpoint") ev_pinned = true;
	}
	let not_run = total - length(r);
	if (not_run < 0) not_run = 0;
	let path_evidence = ev_connected ? "connected-address"
		: (ev_pinned ? "pinned-endpoint" : "unavailable");
	j.emit({
		schemaVersion: 1,
		ip: ip,
		family: family,
		domain: "targets:" + length(r),
		adapter: "multi",
		targetCount: total,
		successCount: length(ok),
		probeCount: length(r),
		notRunTargetCount: not_run,
		success: ok_empty && all_run,
		errorClass: (ok_empty && all_run) ? "none" : (first_bad.errorClass || "multi_target_failed"),
		failingTargetId: ok_empty ? null : (first_bad.targetId == null ? null : first_bad.targetId),
		curlExit: ok_empty ? 0 : as_int(first_bad.curlExit),
		httpCode: ok_empty ? 0 : as_int(first_bad.httpCode),
		connectMs: length(r) > 0 ? max_num(connect_ms) : 0,
		tlsMs: length(r) > 0 ? max_num(tls_ms) : 0,
		ttfbMs: length(r) > 0 ? max_num(ttfb_ms) : 0,
		totalMs: length(r) > 0 ? max_num(total_ms) : 0,
		remoteIp: length(remotes) > 0 ? remotes[0] : "",
		colo: length(colos) > 0 ? colos[0] : null,
		colos: uniq_sorted(colos),
		expectedIp: ip,
		pathEvidence: path_evidence,
		pathInterventionSuspected: any_path_blocked,
		executorFailure: any_exec_fail,
		targetResults: r
	});
	return 0;
};

export function cli(argv) {
	let cmd = argv[0];
	if (cmd == "status-match") return cmd_status_match(argv);
	if (cmd == "record") return cmd_record(argv);
	if (cmd == "get-str") return cmd_get_str(argv);
	if (cmd == "get-num") return cmd_get_num(argv);
	if (cmd == "get-json") return cmd_get_json(argv);
	if (cmd == "get-name") return cmd_get_name(argv);
	if (cmd == "headers-tsv") return cmd_headers_tsv(argv);
	if (cmd == "alpn-csv") return cmd_alpn_csv(argv);
	if (cmd == "add-colo") return cmd_add_colo(argv);
	if (cmd == "capture-headers") return cmd_capture_headers();
	if (cmd == "add-headers") return cmd_add_headers(argv);
	if (cmd == "count-enabled") return cmd_count_enabled(argv);
	if (cmd == "is-retry") return cmd_is_retry(argv);
	if (cmd == "append") return cmd_append(argv);
	if (cmd == "is-success") return cmd_is_success(argv);
	if (cmd == "order-targets") return cmd_order_targets(argv);
	if (cmd == "empty-record") return cmd_empty_record(argv);
	if (cmd == "aggregate") return cmd_aggregate(argv);
	printf("cfip-probes: unknown command: %s\n", cmd || "");
	return 2;
};
