// cfip-hosts.uc — ucode backend for hosts.sh JSON parsing, projection, status.
// Replaces runtime legacy JSON tool calls. Binding/domain selection, conflict filtering,
// plan projection, status merges and result snapshots keep the original
// fields, nulls, types and exit codes.

import * as j from "./cfip-json.uc";

let fs = require("fs");

function read_file(path) {
	if (path == null) return null;
	try { return fs.readfile(path); } catch (e) { return null; }
};

// Load an argument that is either a readable file path or a JSON value.
function load_arg(arg) {
	if (arg == null) return { ok: false, value: null };
	let raw = read_file(arg);
	if (raw == null) raw = arg;
	try { return { ok: true, value: json(raw) }; } catch (e) { return { ok: false, value: null }; }
};

function parse_value(s) {
	if (s == null) return { ok: false, value: null };
	try { return { ok: true, value: json(s) }; } catch (e) { return { ok: false, value: null }; }
};

function dot_get(v, path) {
	let parts = split(path, ".");
	let cur = v;
	for (let k in parts) {
		if (cur == null || type(cur) != "object" || !exists(cur, k)) return null;
		cur = cur[k];
	}
	return cur;
};

function scalar_text(v) {
	if (v == null) return "null";
	let t = type(v);
	if (t == "string") return v;
	if (t == "bool") return v ? "true" : "false";
	return j.json_compact(v);
};

function as_bool(s) { return s == "true"; };
function as_num(s) {
	let p = parse_value(s);
	if (p.ok && j.is_num(p.value)) return p.value;
	if (s != null && length(trim("" + s)) > 0) return +s;
	return 0;
};

function uniq(arr) {
	let seen = [], out = [];
	for (let x in arr) { if (index(seen, x) < 0) { push(seen, x); push(out, x); } }
	return out;
};

function utf8_codepoints(s) {
	let out = [], i = 0, n = length(s);
	while (i < n) {
		let b = ord(s, i);
		if (b < 0x80) { push(out, b); i++; }
		else if ((b & 0xE0) == 0xC0 && i + 1 < n) { push(out, ((b & 0x1F) << 6) | (ord(s, i+1) & 0x3F)); i += 2; }
		else if ((b & 0xF0) == 0xE0 && i + 2 < n) { push(out, ((b & 0x0F) << 12) | ((ord(s, i+1) & 0x3F) << 6) | (ord(s, i+2) & 0x3F)); i += 3; }
		else if ((b & 0xF8) == 0xF0 && i + 3 < n) { push(out, ((b & 0x07) << 18) | ((ord(s, i+1) & 0x3F) << 12) | ((ord(s, i+2) & 0x3F) << 6) | (ord(s, i+3) & 0x3F)); i += 4; }
		else { push(out, b); i++; }
	}
	return out;
};

// ---- predicates (exit 0 true, 1 false) ----

function cmd_is_object(argv) {
	let p = load_arg(argv[1]);
	return (p.ok && j.is_obj(p.value)) ? 0 : 1;
};

function cmd_is_array(argv) {
	let p = load_arg(argv[1]);
	return (p.ok && j.is_arr(p.value)) ? 0 : 1;
};

function cmd_valid_bindings(argv) {
	let p = load_arg(argv[1]);
	if (!p.ok || !j.is_arr(p.value)) return 1;
	let max = (argv[2] == null || argv[2] == "") ? null : as_num(argv[2]);
	if (max != null && length(p.value) > max) return 1;
	for (let b in p.value) {
		if (!j.is_obj(b) || !j.is_str(b.domain)) return 1;
		if (!j.is_str(b.count) && !j.is_num(b.count)) return 1;
	}
	return 0;
};

function cmd_selection_valid(argv) {
	let p = load_arg(argv[1]);
	if (!p.ok || !j.is_arr(p.value) || length(p.value) == 0) return 1;
	for (let s in p.value) {
		if (!j.is_obj(s) || !j.is_str(s.ip)) return 1;
		if (s.family != "ipv4" && s.family != "ipv6") return 1;
	}
	return 0;
};

function cmd_result_current(argv) {
	let p = load_arg(argv[1]);
	let schema = as_num(argv[2]);
	let v = p.ok ? p.value : null;
	if (!j.is_obj(v)) return 1;
	if (v.schemaVersion != schema) return 1;
	if (!j.is_str(v.runId)) return 1;
	if (!j.is_arr(v.ips) || length(v.ips) == 0) return 1;
	if (!j.is_str(v.contextFingerprint)) return 1;
	if (!j.is_num(v.createdAt)) return 1;
	if (!j.is_arr(v.targetDomains) || length(v.targetDomains) == 0) return 1;
	if (v.verified != true) return 1;
	return 0;
};

function cmd_domains_printable(argv) {
	let p = load_arg(argv[1]);
	if (!p.ok || !j.is_arr(p.value)) return 1;
	for (let b in p.value) {
		if (!j.is_obj(b) || !j.is_str(b.domain)) return 1;
		for (let c in utf8_codepoints(b.domain)) {
			if (!(c >= 32 && (c < 127 || c > 159))) return 1;
		}
	}
	return 0;
};

function cmd_strings_array(argv) {
	let p = load_arg(argv[1]);
	if (!p.ok || !j.is_arr(p.value)) return 1;
	for (let x in p.value) { if (!j.is_str(x)) return 1; }
	return 0;
};

function cmd_conflict_contains(argv) {
	let p = load_arg(argv[1]);
	let domain = argv[2] || "";
	if (!p.ok || !j.is_arr(p.value)) return 1;
	return (index(p.value, domain) >= 0) ? 0 : 1;
};

// ---- length / scalar reads ----

function cmd_length(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok ? p.value : [];
	printf("%d", j.is_arr(v) ? length(v) : 0);
	return 0;
};

function cmd_get_str(argv) {
	let p = load_arg(argv[1]);
	let def = argv[3] == null ? "" : argv[3];
	let v = null;
	if (p.ok) v = dot_get(p.value, argv[2]);
	if (v == null) { printf("%s", def); return 0; }
	printf("%s", scalar_text(v));
	return 0;
};

// ---- TSV / row serialization ----

function cmd_bindings_seps(argv) {
	let p = load_arg(argv[1]);
	if (!p.ok || !j.is_arr(p.value)) return 0;
	for (let b in p.value) {
		if (j.is_obj(b)) printf("%s\001%s\n", scalar_text(b.domain), scalar_text(b.count));
	}
	return 0;
};

function cmd_selection_tsv(argv) {
	let p = load_arg(argv[1]);
	if (!p.ok || !j.is_arr(p.value)) return 0;
	for (let s in p.value) {
		if (j.is_obj(s)) printf("%s\t%s\n", scalar_text(s.family), scalar_text(s.ip));
	}
	return 0;
};

function cmd_render_pairs(argv) {
	let p = load_arg(argv[1]);
	if (!p.ok || !j.is_arr(p.value)) return 0;
	for (let x in p.value) {
		if (j.is_obj(x)) printf("%s\t%s\n", scalar_text(x.ip), scalar_text(x.domain));
	}
	return 0;
};

function cmd_render_block(argv) {
	let p = load_arg(argv[1]);
	if (!p.ok || !j.is_arr(p.value)) return 0;
	for (let x in p.value) {
		if (j.is_obj(x)) printf("%s %s\n", scalar_text(x.ip), scalar_text(x.domain));
	}
	return 0;
};

// Parse TSV stdin into objects; field = arg 1 (key1), field = arg 2 (key2).
function cmd_parse_rows(argv) {
	let fs = require("fs");
	let raw = fs.stdin.read("all");
	let lines = raw == null ? [] : split(raw, "\n");
	let k1 = argv[1], k2 = argv[2];
	let out = [];
	for (let line in lines) {
		if (length(line) == 0) continue;
		let parts = split(line, "\t");
		if (length(parts) < 2) continue;
		let o = {};
		o[k1] = parts[0];
		o[k2] = parts[1];
		push(out, o);
	}
	j.emit(out);
	return 0;
};

// Parse TSV stdin, require exactly two fields, validate ip/domain strings.
function cmd_parse_mapping_rows() {
	let fs = require("fs");
	let raw = fs.stdin.read("all");
	let lines = raw == null ? [] : split(raw, "\n");
	let out = [];
	for (let line in lines) {
		if (length(line) == 0) continue;
		let parts = split(line, "\t");
		if (length(parts) != 2) { return 1; }
		if (!j.is_str(parts[0]) || !j.is_str(parts[1])) return 1;
		push(out, { ip: parts[0], domain: parts[1] });
	}
	j.emit(out);
	return 0;
};

// Parse a TSV file into objects; len>=2 fields kept.
function cmd_rows_file(argv) {
	let raw = read_file(argv[1]);
	let lines = raw == null ? [] : split(raw, "\n");
	let k1 = argv[2], k2 = argv[3], out = [];
	for (let line in lines) {
		if (length(line) == 0) continue;
		let parts = split(line, "\t");
		if (length(parts) < 2) continue;
		let o = {}; o[k1] = parts[0]; o[k2] = parts[1]; push(out, o);
	}
	j.emit(out);
	return 0;
};

// Parse a TSV file into objects; every row must have exactly two string fields.
function cmd_rows_file_strict(argv) {
	let raw = read_file(argv[1]);
	let lines = raw == null ? [] : split(raw, "\n");
	let k1 = argv[2], k2 = argv[3], out = [];
	for (let line in lines) {
		if (length(line) == 0) continue;
		let parts = split(line, "\t");
		if (length(parts) != 2 || !j.is_str(parts[0]) || !j.is_str(parts[1])) return 1;
		let o = {}; o[k1] = parts[0]; o[k2] = parts[1]; push(out, o);
	}
	j.emit(out);
	return 0;
};

// Non-empty lines in a file -> objects with a fixed key and a fixed count.
function cmd_lines_objects(argv) {
	let raw = read_file(argv[1]);
	let lines = raw == null ? [] : split(raw, "\n");
	let key = argv[2], count = argv[3] || "1", out = [];
	for (let line in lines) {
		if (length(line) > 0) push(out, { domain: line, count: count });
	}
	j.emit(out);
	return 0;
};

// ---- conflict / plan projections ----

function cmd_external_conflicts(argv) {
	let p = load_arg(argv[1]); // bindings
	let ext_raw = read_file(argv[2]);
	let ext = ext_raw == null ? [] : split(trim(ext_raw), "\n");
	let bindings = p.ok && j.is_arr(p.value) ? p.value : [];
	let out = [];
	for (let b in bindings) {
		if (j.is_obj(b) && index(ext, b.domain) >= 0) push(out, b);
	}
	j.emit(out);
	return 0;
};

function cmd_pool_slice(argv) {
	let p = load_arg(argv[1]);
	let n = as_num(argv[2]);
	let domain = argv[3] || "";
	let arr = p.ok && j.is_arr(p.value) ? p.value : [];
	let limit = n;
	if (limit > length(arr)) limit = length(arr);
	for (let i = 0; i < limit; i++) {
		if (j.is_obj(arr[i])) printf("%s\t%s\n", scalar_text(arr[i].ip), domain);
	}
	return 0;
};

function cmd_plan_from_block(argv) {
	let bp = load_arg(argv[1]); // bindings
	let rp = load_arg(argv[2]); // old pairs
	let bindings = bp.ok && j.is_arr(bp.value) ? bp.value : [];
	let rows = rp.ok && j.is_arr(rp.value) ? rp.value : [];
	let out = [];
	for (let b in bindings) {
		if (!j.is_obj(b)) continue;
		let matched = [];
		for (let r in rows) {
			if (j.is_obj(r) && r.domain == b.domain) push(matched, r);
		}
		let take = length(matched);
		if (b.count != "all") {
			let c = as_num(b.count);
			if (c < take) take = c;
		}
		for (let i = 0; i < take; i++) push(out, { ip: matched[i].ip, domain: b.domain });
	}
	j.emit(out);
	return 0;
};

function cmd_prune_selected(argv) {
	let p = load_arg(argv[1]);
	let plan = p.ok && j.is_arr(p.value) ? p.value : [];
	let seen = [], out = [];
	for (let x in plan) {
		if (!j.is_obj(x)) continue;
		let fam = index(x.ip, ":") >= 0 ? "ipv6" : "ipv4";
		if (index(seen, x.ip) < 0) { push(seen, x.ip); push(out, { ip: x.ip, family: fam }); }
	}
	j.emit(out);
	return 0;
};

function cmd_filter_allowed(argv) {
	let bp = load_arg(argv[1]);
	let cp = load_arg(argv[2]);
	let bindings = bp.ok && j.is_arr(bp.value) ? bp.value : [];
	let conflicts = cp.ok && j.is_arr(cp.value) ? cp.value : [];
	let cdom = [];
	for (let c in conflicts) if (j.is_obj(c)) push(cdom, c.domain);
	let out = [];
	for (let b in bindings) {
		if (j.is_obj(b) && index(cdom, b.domain) < 0) push(out, b);
	}
	j.emit(out);
	return 0;
};

function cmd_filter_plan(argv) {
	let pp = load_arg(argv[1]);
	let ap = load_arg(argv[2]);
	let plan = pp.ok && j.is_arr(pp.value) ? pp.value : [];
	let allowed = ap.ok && j.is_arr(ap.value) ? ap.value : [];
	let adom = [];
	for (let a in allowed) if (j.is_obj(a)) push(adom, a.domain);
	let out = [];
	for (let r in plan) {
		if (j.is_obj(r) && index(adom, r.domain) >= 0) push(out, r);
	}
	j.emit(out);
	return 0;
};

function cmd_conflict_domains(argv) {
	let p = load_arg(argv[1]);
	let arr = p.ok && j.is_arr(p.value) ? p.value : [];
	let out = [];
	for (let x in arr) if (j.is_obj(x)) push(out, x.domain);
	j.emit(out);
	return 0;
};

function cmd_ips_for_domain(argv) {
	let p = load_arg(argv[1]);
	let domain = argv[2] || "";
	let arr = p.ok && j.is_arr(p.value) ? p.value : [];
	let out = [];
	for (let x in arr) {
		if (j.is_obj(x) && x.domain == domain && index(out, x.ip) < 0) push(out, x.ip);
	}
	for (let ip in out) printf("%s\n", ip);
	return 0;
};

function cmd_binding_domains(argv) {
	let p = load_arg(argv[1]);
	let arr = p.ok && j.is_arr(p.value) ? p.value : [];
	for (let b in arr) if (j.is_obj(b)) printf("%s\n", scalar_text(b.domain));
	return 0;
};

function cmd_ips_unique(argv) {
	let p = load_arg(argv[1]);
	let arr = p.ok && j.is_arr(p.value) ? p.value : [];
	let out = [];
	for (let x in arr) if (j.is_obj(x)) push(out, x.ip);
	j.emit(uniq(out));
	return 0;
};

function cmd_domains_unique(argv) {
	let p = load_arg(argv[1]);
	let arr = p.ok && j.is_arr(p.value) ? p.value : [];
	let out = [];
	for (let x in arr) if (j.is_obj(x)) push(out, x.domain);
	j.emit(uniq(out));
	return 0;
};

function cmd_planned_domain_count(argv) {
	let p = load_arg(argv[1]);
	let arr = p.ok && j.is_arr(p.value) ? p.value : [];
	let out = [];
	for (let x in arr) if (j.is_obj(x)) push(out, x.domain);
	printf("%d", length(uniq(out)));
	return 0;
};

function cmd_read_ips(argv) {
	let p = load_arg(argv[1]);
	let v = p.ok ? p.value : null;
	j.emit(j.is_obj(v) && j.is_arr(v.ips) ? v.ips : []);
	return 0;
};

function cmd_selection_pairs(argv) {
	let p = load_arg(argv[1]);
	let arr = p.ok && j.is_arr(p.value) ? p.value : [];
	let out = [];
	for (let x in arr) {
		if (j.is_obj(x)) push(out, { ip: x.ip, family: x.family });
	}
	j.emit(out);
	return 0;
};

// UCI snapshot row: "domain=count" lines -> objects.
function cmd_uci_normalize(argv) {
	let fs = require("fs");
	let raw = read_file(argv[1]);
	let lines = raw == null ? [] : split(raw, "\n");
	let out = [];
	for (let line in lines) {
		if (length(line) == 0) continue;
		let at = index(line, "=");
		if (at > 0 && at < length(line) - 1) {
			push(out, { domain: substr(line, 0, at), count: substr(line, at + 1) });
		}
	}
	j.emit(out);
	return 0;
};

function cmd_legacy_bindings(argv) {
	let fs = require("fs");
	let raw = read_file(argv[1]);
	let count = argv[2] || "1";
	let lines = raw == null ? [] : split(raw, "\n");
	let out = [];
	for (let line in lines) {
		if (length(line) > 0) push(out, { domain: line, count: count });
	}
	j.emit(out);
	return 0;
};

function cmd_configure_entries(argv) {
	let p = load_arg(argv[1]);
	let arr = p.ok && j.is_arr(p.value) ? p.value : [];
	for (let b in arr) {
		if (j.is_obj(b)) printf("%s=%s\n", scalar_text(b.domain), scalar_text(b.count));
	}
	return 0;
};

// Sorted mappings serialized for fingerprint hashing.
function cmd_mappings_sorted(argv) {
	let p = load_arg(argv[1]);
	let arr = p.ok && j.is_arr(p.value) ? p.value : [];
	let out = [];
	for (let x in arr) if (j.is_obj(x)) push(out, x);
	for (let i = 1; i < length(out); i++) {
		let cur = out[i], k = i - 1;
		while (k >= 0 && (out[k].domain > cur.domain || (out[k].domain == cur.domain && out[k].ip > cur.ip))) {
			out[k + 1] = out[k]; k--;
		}
		out[k + 1] = cur;
	}
	j.emit(out);
	return 0;
};

// ---- status / snapshot assembly ----

function cmd_error_status(argv) {
	let op = parse_value(argv[1]);
	let old = op.ok && j.is_obj(op.value) ? op.value : {};
	let state = argv[2] || "failed";
	let error = argv[3] || "unknown";
	let recovery = argv[4] || "";
	let recovery_state;
	if (error == "rollback_failed" || error == "rollback_conflict" ||
		error == "transaction_recovery_failed" || error == "transaction_conflict") {
		recovery_state = "failed";
	} else if (recovery == "verified" || recovery == "failed" || recovery == "unknown") {
		recovery_state = recovery;
	} else if (old.recoveryState != null) {
		recovery_state = old.recoveryState;
	} else {
		recovery_state = "unknown";
	}
	let out = {};
	for (let k in old) out[k] = old[k];
	out.success = false;
	out.state = state;
	out.applyState = "failed";
	out.error = error;
	out.observedAt = time();
	out.recoveryState = recovery_state;
	j.emit(out);
	return 0;
};

// status-payload: fixed positional args documented in cli dispatch below.
function cmd_status_payload(argv) {
	let cp = load_arg(argv[3]);
	let bindings = cp.ok && j.is_arr(cp.value) ? cp.value : [];
	let mp = parse_value(argv[5]);
	let mappings = mp.ok && j.is_arr(mp.value) ? mp.value : [];
	let ips_p = parse_value(argv[8]);
	let ips = ips_p.ok && j.is_arr(ips_p.value) ? ips_p.value : [];
	let mapped_p = parse_value(argv[9]);
	let mapped = mapped_p.ok && j.is_arr(mapped_p.value) ? mapped_p.value : [];
	let state = argv[1] || "", error = argv[2] || "";
	let conflicts_p = parse_value(argv[4]);
	let checked_at = argv[15] || "", dns_fp = argv[16] || "", last_success = argv[17] || "";
	let bindings_domain = [];
	for (let b in bindings) if (j.is_obj(b)) push(bindings_domain, b.domain);
	let out = {
		success: state != "failed",
		state: state,
		applyState: argv[22] || "not_attempted",
		error: error == "" ? null : error,
		conflicts: conflicts_p.ok ? conflicts_p.value : [],
		recoveryState: argv[21] == "" ? "not_attempted" : argv[21],
		bindings: bindings,
		domains: bindings_domain,
		mappedDomains: mapped,
		ips: ips,
		mappings: mappings,
		actualIpCount: length(ips),
		mappedKnown: as_bool(argv[10]),
		fileChanged: as_bool(argv[6]),
		rolledBack: as_bool(argv[18]),
		dnsState: argv[7] || "unverified",
		dnsCheckedDomains: as_num(argv[11]),
		dnsCompletedDomains: as_num(argv[12]),
		dnsUnmappedDomains: as_num(argv[13]),
		dnsTotalDomains: as_num(argv[14]),
		dnsCheckedAt: checked_at == "" ? null : (+checked_at),
		dnsMappingFingerprint: dns_fp == "" ? null : dns_fp,
		mappingFingerprint: argv[20] || "",
		rollbackFailed: as_bool(argv[19]),
		lastSuccessAt: last_success == "" ? null : (+last_success),
		updatedAt: as_num(argv[23])
	};
	j.emit(out);
	return 0;
};

function cmd_waiting_merge(argv) {
	let op = parse_value(argv[1]);
	let cp = parse_value(argv[2]);
	let old = op.ok ? op.value : {};
	let current = cp.ok ? cp.value : {};
	let stale = as_num(argv[3]);
	let out = {};
	for (let k in old) out[k] = old[k];
	for (let k in current) out[k] = current[k];
	out.mappingStale = stale > 0;
	out.canSync = false;
	j.emit(out);
	return 0;
};

function cmd_publish_result(argv) {
	let sp = load_arg(argv[1]);
	let selected = sp.ok && j.is_arr(sp.value) ? sp.value : [];
	let run_id = argv[2] || "", fp = argv[3] || "";
	let schema = as_num(argv[4]), targets = argv[5] || "";
	let target_list = [];
	for (let t in split(targets, ",")) { if (length(t) > 0) push(target_list, t); }
	let ips = [];
	for (let x in selected) if (j.is_obj(x)) push(ips, { ip: x.ip, family: x.family });
	j.emit({
		schemaVersion: schema,
		runId: run_id,
		contextFingerprint: fp,
		createdAt: time(),
		verified: true,
		targetDomains: target_list,
		ips: ips
	});
	return 0;
};

function cmd_status_merge(argv) {
	let sp = parse_value(argv[1]);
	let snapshot = sp.ok && j.is_obj(sp.value) ? sp.value : {};
	let can_sync = as_bool(argv[2]);
	let known = as_bool(argv[3]);
	let mp = parse_value(argv[4]);
	let mappings = mp.ok && j.is_arr(mp.value) ? mp.value : [];
	let dns = argv[5] || "unverified";
	let checked = as_num(argv[6]);
	let total = as_num(argv[7]);
	let checked_at = argv[8] || "";
	let mapping_fp = argv[9] || "";
	let dns_integration = argv[10] || "unavailable";
	let dns_projection = as_bool(argv[11]);
	let dns_dropin = as_bool(argv[12]);
	let dns_jail = argv[13] || "unknown";
	let dns_runtime = argv[14] || "inactive";
	let enabled_p = parse_value(argv[15]);
	let hosts_enabled = enabled_p.ok ? enabled_p.value : null;
	let hosts_enabled_known = as_bool(argv[16]);

	let ips = [];
	for (let x in mappings) if (j.is_obj(x)) push(ips, x.ip);
	ips = uniq(ips);
	let mapped_domains = [];
	for (let x in mappings) if (j.is_obj(x)) push(mapped_domains, x.domain);
	mapped_domains = uniq(mapped_domains);

	let mapping_current = known && snapshot.mappingFingerprint == mapping_fp;
	let dns_current = known && snapshot.dnsMappingFingerprint == mapping_fp;
	let runtime_bad = hosts_enabled == true && known && length(mappings) > 0 && dns_integration == "managed" &&
		(dns_runtime == "inactive" || dns_runtime == "missing" || dns_runtime == "stale");
	let dns_retry = dns_integration == "confdir_missing";
	let dns_cleanup;
	if (hosts_enabled != false || hosts_enabled_known != true) dns_cleanup = "not_requested";
	else if (dns_integration == "unmanaged") dns_cleanup = "not_applicable";
	else if (dns_integration != "managed") dns_cleanup = "unknown";
	else if (dns_dropin || dns_projection || dns_jail == "stale" || dns_runtime == "missing" || dns_runtime == "stale") dns_cleanup = "residual";
	else dns_cleanup = "clean";

	let out = {};
	for (let k in snapshot) out[k] = snapshot[k];
	out.canSync = can_sync;
	out.mappedKnown = known;
	out.managedMappingCount = known ? length(mappings) : null;
	out.hostsEnabled = hosts_enabled;
	out.hostsEnabledKnown = hosts_enabled_known;
	out.dnsCleanupState = dns_cleanup;
	out.mappingCurrent = mapping_current;
	out.dnsCurrent = dns_current;
	out.dnsRetryRequired = dns_retry;
	out.mappings = known ? mappings : [];
	out.ips = known ? ips : [];
	out.actualIpCount = known ? length(ips) : null;
	out.mappedDomains = known ? mapped_domains : [];
	out.statusSource = snapshot.updatedAt != null ? "last-operation" : "none";
	if (runtime_bad) {
		out.dnsState = dns_runtime == "stale" ? "mismatch" : (dns_runtime == "missing" ? "failed" : "unverified");
	} else if (dns_current) {
		out.dnsState = dns;
	} else {
		out.dnsState = "unverified";
	}
	let runtime_ok = dns_runtime != "missing" && dns_runtime != "stale";
	out.dnsCheckedDomains = (dns_current && runtime_ok) ? checked : 0;
	out.dnsCompletedDomains = (dns_current && runtime_ok) ? as_num(snapshot.dnsCompletedDomains) : 0;
	out.dnsUnmappedDomains = as_num(snapshot.dnsUnmappedDomains);
	out.dnsTotalDomains = (dns_current && runtime_ok) ? total : 0;
	out.dnsCheckedAt = (dns_current && runtime_ok && checked_at != "") ? (+checked_at) : null;
	out.dnsIntegration = dns_integration;
	out.dnsDropinPresent = dns_dropin;
	out.dnsProjectionPresent = dns_projection;
	out.dnsJailReadback = dns_jail;
	out.dnsRuntimeState = dns_runtime;
	out.mappingFingerprint = mapping_fp;
	j.emit(out);
	return 0;
};

export function cli(argv) {
	let cmd = argv[0];
	if (cmd == "is-object") return cmd_is_object(argv);
	if (cmd == "is-array") return cmd_is_array(argv);
	if (cmd == "valid-bindings") return cmd_valid_bindings(argv);
	if (cmd == "selection-valid") return cmd_selection_valid(argv);
	if (cmd == "result-current") return cmd_result_current(argv);
	if (cmd == "domains-printable") return cmd_domains_printable(argv);
	if (cmd == "strings-array") return cmd_strings_array(argv);
	if (cmd == "conflict-contains") return cmd_conflict_contains(argv);
	if (cmd == "length") return cmd_length(argv);
	if (cmd == "get-str") return cmd_get_str(argv);
	if (cmd == "bindings-seps") return cmd_bindings_seps(argv);
	if (cmd == "selection-tsv") return cmd_selection_tsv(argv);
	if (cmd == "render-pairs") return cmd_render_pairs(argv);
	if (cmd == "render-block") return cmd_render_block(argv);
	if (cmd == "parse-rows") return cmd_parse_rows(argv);
	if (cmd == "parse-mapping-rows") return cmd_parse_mapping_rows();
	if (cmd == "rows-file") return cmd_rows_file(argv);
	if (cmd == "rows-file-strict") return cmd_rows_file_strict(argv);
	if (cmd == "lines-objects") return cmd_lines_objects(argv);
	if (cmd == "external-conflicts") return cmd_external_conflicts(argv);
	if (cmd == "pool-slice") return cmd_pool_slice(argv);
	if (cmd == "plan-from-block") return cmd_plan_from_block(argv);
	if (cmd == "prune-selected") return cmd_prune_selected(argv);
	if (cmd == "filter-allowed") return cmd_filter_allowed(argv);
	if (cmd == "filter-plan") return cmd_filter_plan(argv);
	if (cmd == "conflict-domains") return cmd_conflict_domains(argv);
	if (cmd == "ips-for-domain") return cmd_ips_for_domain(argv);
	if (cmd == "binding-domains") return cmd_binding_domains(argv);
	if (cmd == "ips-unique") return cmd_ips_unique(argv);
	if (cmd == "domains-unique") return cmd_domains_unique(argv);
	if (cmd == "planned-domain-count") return cmd_planned_domain_count(argv);
	if (cmd == "read-ips") return cmd_read_ips(argv);
	if (cmd == "selection-pairs") return cmd_selection_pairs(argv);
	if (cmd == "uci-normalize") return cmd_uci_normalize(argv);
	if (cmd == "legacy-bindings") return cmd_legacy_bindings(argv);
	if (cmd == "configure-entries") return cmd_configure_entries(argv);
	if (cmd == "mappings-sorted") return cmd_mappings_sorted(argv);
	if (cmd == "error-status") return cmd_error_status(argv);
	if (cmd == "status-payload") return cmd_status_payload(argv);
	if (cmd == "waiting-merge") return cmd_waiting_merge(argv);
	if (cmd == "publish-result") return cmd_publish_result(argv);
	if (cmd == "status-merge") return cmd_status_merge(argv);
	printf("cfip-hosts: unknown command: %s\n", cmd || "");
	return 2;
};
