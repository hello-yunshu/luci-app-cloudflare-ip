// Direct-path specific runtime commands (migrated from direct-path.sh).
// Facade: the ruleset compiler lives in cfip-runtime-dp-compile.uc; this module
// dispatches the shell-side JSON extraction, object construction and predicates
// that used to spawn legacy JSON tool.
import * as j from "./cfip-json.uc";
import * as c from "./cfip-runtime-common.uc";
import * as compiler from "./cfip-runtime-dp-compile.uc";

let fs = require("fs");

function load(arg) { return c.load_input(arg); };

function truthy(s) { return s == "true" || s == "1"; };

function parse_json_or(value, fallback) {
	if (value == null || value == "") return fallback;
	try { return json(value); } catch (e) { return fallback; }
};

function num_or_null(s) {
	if (s == null || s == "") return null;
	try { return int(s); } catch (e) { return null; }
};

function is_ipv6(s) { return j.is_str(s) && index(s, ":") >= 0; };

function family_match(ip, fam) {
	if (fam == "6") return is_ipv6(ip);
	return !is_ipv6(ip);
};

function env(name, def) {
	let v = getenv(name);
	return v == null ? def : v;
};

export function cli(argv) {
	let cmd = length(argv) > 0 ? argv[0] : "";
	let rest = slice(argv, 1, length(argv));

	// Compile an nftables JSON snapshot into the walker's flat TSV.
	if (cmd == "dp-compile") {
		let cands = parse_json_or(rest[0], []);
		let known = rest[1] == "true";
		let proto = rest[2] == null || rest[2] == "" ? "tcp" : rest[2];
		let port = rest[3] == null || rest[3] == "" ? 443 : int(rest[3]);
		let prog = load(null);
		let lines = compiler.compile(prog, cands, known, proto, port);
		printf("%s\n", join("\n", lines));
		exit(0);
	}

	if (cmd == "dp-wrap-array") {
		j.emit([rest[0] == null ? "" : rest[0]]);
		exit(0);
	}

	// Family-filtered IPs, one per line (legacy JSON tool -r .[] | select(...)).
	if (cmd == "dp-family-ips") {
		let fam = rest[0];
		let v = load(rest[1]);
		if (!j.is_arr(v)) exit(0);
		let out = [];
		for (let x in v) if (x != null && family_match("" + x, fam)) push(out, "" + x);
		printf("%s\n", join("\n", out));
		exit(0);
	}

	if (cmd == "dp-family-count") {
		let fam = rest[0];
		let v = load(rest[1]);
		let n = 0;
		if (j.is_arr(v)) for (let x in v) if (x != null && family_match("" + x, fam)) n++;
		printf("%d", n);
		exit(0);
	}

	// Set one key on an object read from stdin.
	if (cmd == "dp-obj-set") {
		let obj = load(null);
		if (!j.is_obj(obj)) obj = {};
		let key = rest[0];
		let value = rest[1];
		if (value == null || value == "") obj[key] = "";
		else obj[key] = parse_json_or(value, value);
		j.emit(obj);
		exit(0);
	}

	// Extract candidate IPs from a stored candidates file.
	if (cmd == "dp-scope-ips-file") {
		let v = load(rest[0]);
		let list = null;
		if (j.is_arr(v)) list = v;
		else if (j.is_obj(v) && j.is_arr(v.candidates)) list = v.candidates;
		if (list == null) exit(1);
		let out = [];
		for (let x in list) {
			if (j.is_str(x)) push(out, x);
			else if (j.is_obj(x) && j.is_str(x.ip)) push(out, x.ip);
			else exit(1);
		}
		printf("%s\n", join("\n", out));
		exit(0);
	}

	// Extract candidate IPs from an in-memory JSON array (strict).
	if (cmd == "dp-scope-ips-json") {
		let v = load(null);
		if (!j.is_arr(v)) exit(1);
		if (length(v) == 0) exit(1);
		let out = [];
		for (let x in v) {
			if (j.is_str(x)) push(out, x);
			else if (j.is_obj(x) && j.is_str(x.ip)) push(out, x.ip);
			else exit(1);
		}
		printf("%s\n", join("\n", out));
		exit(0);
	}

	// Normalize raw candidate text: drop embedded ASCII whitespace, drop empty,
	// unique (sorted), mirroring the old explode/select/unique pipeline.
	if (cmd == "dp-normalize-ips") {
		let raw = fs.stdin.read("all");
		if (raw == null) raw = "";
		let seen = {}, out = [];
		for (let line in split(raw, "\n")) {
			let clean = "";
			for (let i = 0; i < length(line); i++) {
				let c = ord(substr(line, i, 1));
				if (c == 32 || c == 9 || c == 10 || c == 13) continue;
				clean += substr(line, i, 1);
			}
			if (clean == "") continue;
			if (exists(seen, clean)) continue;
			seen[clean] = true;
			push(out, clean);
		}
		sort(out);
		j.emit(out);
		exit(0);
	}

	// Slurp newline-delimited JSON records into one array (legacy JSON tool -s '.').
	if (cmd == "dp-ndjson-array") {
		let raw = fs.stdin.read("all");
		if (raw == null) raw = "";
		let out = [];
		for (let line in split(raw, "\n")) {
			line = trim(line);
			if (line == "") continue;
			try { push(out, json(line)); } catch (e) {}
		}
		j.emit(out);
		exit(0);
	}

	// checkedAt number floor, else 0.
	if (cmd == "dp-checked-at") {
		let v = load(rest[0]);
		let r = c.get_path(v, "checkedAt");
		if (!r.found || !j.is_num(r.v)) { printf("0"); exit(0); }
		printf("%d", int(r.v));
		exit(0);
	}

	// Boolean path: true only when the path equals true.
	if (cmd == "dp-bool") {
		let v = load(rest[1]);
		let r = c.get_path(v, rest[0]);
		printf("%s", r.found && r.v == true ? "true" : "false");
		exit(0);
	}

	// addresses array length, else -1.
	if (cmd == "dp-addr-count") {
		let v = load(rest[0]);
		if (!j.is_obj(v) || !j.is_arr(v.addresses)) { printf("-1"); exit(0); }
		printf("%d", length(v.addresses));
		exit(0);
	}

	// addresses array or [].
	if (cmd == "dp-emit-addr-array") {
		let v = load(rest[0]);
		if (!j.is_obj(v) || !j.is_arr(v.addresses)) { j.emit([]); exit(0); }
		j.emit(v.addresses);
		exit(0);
	}

	// proxy.analysis object or {}.
	if (cmd == "dp-emit-analysis") {
		let v = load(rest[0]);
		if (!j.is_obj(v) || !j.is_obj(v.proxy) || !j.is_obj(v.proxy.analysis)) { j.emit({}); exit(0); }
		j.emit(v.proxy.analysis);
		exit(0);
	}

	// families object or {}.
	if (cmd == "dp-emit-families") {
		let v = load(rest[0]);
		if (!j.is_obj(v) || !j.is_obj(v.families)) { j.emit({}); exit(0); }
		j.emit(v.families);
		exit(0);
	}

	// Predicate: object with schemaVersion 1.
	if (cmd == "dp-pred-schema1") {
		let v = load(rest[0]);
		exit(j.is_obj(v) && v.schemaVersion == 1 ? 0 : 1);
	}

	if (cmd == "dp-pred-record-ok") {
		let v = load(rest[0]);
		let ok = j.is_obj(v) && j.is_str(v.state) && j.is_obj(v.path)
			&& j.is_str(v.path.mode) && j.is_num(v.checkedAt) && j.is_bool(v.scopeComplete)
			&& j.is_arr(v.addresses) && j.is_obj(v.config);
		exit(ok ? 0 : 1);
	}

	if (cmd == "dp-pred-identity") {
		let v = load(rest[0]);
		let id = j.is_obj(v) ? v.identity : null;
		let ok = j.is_obj(v) && j.is_obj(id) && (j.is_num(id.uid) || j.is_num(id.gid));
		exit(ok ? 0 : 1);
	}

	if (cmd == "dp-pred-mark") {
		let v = load(rest[0]);
		let ok = j.is_obj(v) && j.is_obj(v.mark) && j.is_num(v.mark.value)
			&& j.is_obj(v.path) && j.is_str(v.path.fingerprint) && length(v.path.fingerprint) > 0;
		exit(ok ? 0 : 1);
	}

	if (cmd == "dp-pred-path-reason") {
		let v = load(rest[1]);
		exit(j.is_obj(v) && j.is_obj(v.path) && v.path.reason == rest[0] ? 0 : 1);
	}

	if (cmd == "dp-pred-detected") {
		let v = load(rest[0]);
		exit(j.is_obj(v) && j.is_obj(v.proxy) && v.proxy.detected == true ? 0 : 1);
	}

	if (cmd == "dp-pred-addr-array") {
		let v = load(rest[0]);
		exit(j.is_obj(v) && j.is_arr(v.addresses) ? 0 : 1);
	}

	// Pick a fixed field set from a record.
	if (cmd == "dp-pick-fields") {
		let v = load(rest[1]);
		let fields = split(rest[0], ",");
		let out = {};
		if (j.is_obj(v)) for (let f in fields) if (exists(v, f)) out[f] = v[f];
		j.emit(out);
		exit(0);
	}

	if (cmd == "dp-merge-source") {
		let v = load(rest[0]);
		if (!j.is_obj(v)) { printf("null"); exit(0); }
		v.source = "last_run";
		j.emit(v);
		exit(0);
	}

	// Static Mark analysis: incomplete/pending scope.
	if (cmd == "dp-analysis-pending") {
		let app = rest[0], reason = rest[1], total = int(rest[2] == null ? "0" : rest[2]);
		j.emit({ applicability: app, reasonCode: reason, value: null, mask: null,
			candidates: [], checkedCount: 0, totalCount: total, familyCounts: {}, scopeComplete: false });
		exit(0);
	}

	if (cmd == "dp-analysis-not-needed") {
		let total = int(rest[0] == null ? "0" : rest[0]);
		j.emit({ applicability: "not_needed", reasonCode: "direct_path_without_socket_mark",
			value: null, mask: null, candidates: [], checkedCount: 0, totalCount: total,
			scopeComplete: true });
		exit(0);
	}

	if (cmd == "dp-mark-candidate") {
		let value = num_or_null(rest[0]), mask = num_or_null(rest[1]);
		let status = rest[2], reason = rest[3];
		let checked = int(rest[4]), total = int(rest[5]);
		j.emit({ value: value, mask: mask, applicability: status,
			reasonCode: reason == "" ? null : reason, checkedCount: checked, totalCount: total });
		exit(0);
	}

	if (cmd == "dp-analysis-final") {
		let app = rest[0], reason = rest[1];
		let bestValue = num_or_null(rest[2]), bestMask = num_or_null(rest[3]);
		let checked = int(rest[4]), total = int(rest[5]);
		let candidates = parse_json_or(rest[6], []);
		let families = parse_json_or(rest[7], {});
		j.emit({ applicability: app, reasonCode: reason, value: bestValue, mask: bestMask,
			candidates: candidates, checkedCount: checked, totalCount: total,
			familyCounts: families, scopeComplete: true, countUnit: "address-family-queries" });
		exit(0);
	}

	// Rebuild the stored Mark analysis from a persisted diagnostic record.
	if (cmd == "dp-analysis-from-stored") {
		let app = rest[0], reason = rest[1], value = num_or_null(rest[2]);
		let mask = num_or_null(rest[3]), complete = truthy(rest[4]), detected = truthy(rest[5]);
		let stored = load(null);
		if (!j.is_obj(stored)) stored = {};
		j.emit({ applicability: app, reasonCode: reason == "" ? null : reason,
			value: value, mask: mask, detected: detected,
			candidates: j.is_arr(stored.candidates) ? stored.candidates : [],
			checkedCount: j.is_num(stored.checkedCount) ? stored.checkedCount : 0,
			totalCount: j.is_num(stored.totalCount) ? stored.totalCount : 0,
			scopeComplete: complete });
		exit(0);
	}

	if (cmd == "dp-identity-reuse") {
		let checked = int(rest[0]), fp = rest[1], kind = rest[2], evidence = rest[3];
		j.emit({ rc: 0, checked: checked, fp: fp, kind: kind, evidence: evidence });
		exit(0);
	}

	// Fingerprint input: drop handles and empty counters.
	if (cmd == "dp-fingerprint-normalize") {
		let v = load(null);
		function clean(x) {
			if (j.is_obj(x)) {
				let out = {};
				for (let k in keys(x)) {
					if (k == "handle") continue;
					if (k == "counter" && j.is_obj(x[k])) { out[k] = {}; continue; }
					out[k] = clean(x[k]);
				}
				return out;
			}
			if (j.is_arr(x)) {
				let out = [];
				for (let y in x) push(out, clean(y));
				return out;
			}
			return x;
		}
		j.emit(clean(v));
		exit(0);
	}

	// Recompute the serialized resolver result from CFIP_DP_* globals.
	if (cmd == "dp-status-json") {
		let mode = env("CFIP_DP_MODE", "");
		let reason = env("CFIP_DP_REASON", "");
		let proven = truthy(env("CFIP_DP_PROVEN", "false"));
		let families = null, markAnalysis = null;
		if (rest[1] != null && rest[1] != "") {
			let v = load(rest[1]);
			if (j.is_obj(v)) families = v;
		}
		if (rest[2] != null && rest[2] != "") {
			let v = load(rest[2]);
			if (j.is_obj(v)) markAnalysis = v;
		}
		if (families == null) families = parse_json_or(env("CFIP_DP_FAMILIES_JSON", "{}"), {});
		let uid = env("CFIP_DP_UID", "");
		let gid = env("CFIP_DP_GID", "");
		let identityKind = env("CFIP_DP_IDENTITY_KIND", "");
		let identityDetail = env("CFIP_DP_IDENTITY_DETAIL", "");
		if (markAnalysis == null) markAnalysis = parse_json_or(env("CFIP_DP_MARK_ANALYSIS_JSON", "{}"), {});
		let markValue = env("CFIP_DP_MARK", "");
		let maskValue = env("CFIP_DP_MASK", "");
		let markDetected = truthy(env("CFIP_DP_MARK_DETECTED", "false"));
		let fingerprint = env("CFIP_DP_FINGERPRINT", "");
		let evidenceAt = env("CFIP_DP_CHECKED_AT", "");
		let evidence = env("CFIP_DP_EVIDENCE", "live");
		let scopeId = env("CFIP_DP_SCOPE_ID", "");
		let ipType = rest[0] != null && rest[0] != "" ? rest[0] : "ipv4";
		let bypass = env("CFIP_BYPASS_PROXY", "1");
		let now = int(time());

		let identity = null, socketMark = null;
		if (gid != "") identity = { uid: num_or_null(uid), gid: num_or_null(gid),
			kind: identityKind == "" ? null : identityKind,
			role: identityDetail == "" ? null : identityDetail };
		if (markValue != "") socketMark = { value: num_or_null(markValue),
			mask: maskValue == "" ? null : num_or_null(maskValue) };

		let detectedMechanism = markDetected ? "mark" : (mode == "identity" ? "identity" : null);
		j.emit({ schemaVersion: 1, mode: mode, reason: reason == "" ? null : reason,
			proven: proven, detectedMechanism: detectedMechanism, identity: identity,
			socketMark: socketMark, markAnalysis: markAnalysis, families: families,
			fingerprint: fingerprint == "" ? null : fingerprint, evidence: evidence,
			evidenceAt: evidenceAt == "" ? null : num_or_null(evidenceAt),
			scopeId: scopeId == "" ? null : scopeId, ipType: ipType,
			bypassEnabled: bypass != "0", checkedAt: evidenceAt == "" ? now : num_or_null(evidenceAt) });
		exit(0);
	}

	// Serialize one protocol/transport proof record.
	if (cmd == "dp-protocol-proof") {
		let proto = rest[0], port = num_or_null(rest[1]), daddr = rest[2], family = rest[3];
		let mode = env("CFIP_DP_TARGET_MODE", "unsupported");
		let reason = env("CFIP_DP_TARGET_REASON", "unknown");
		let proven = truthy(env("CFIP_DP_TARGET_PROVEN", "false"));
		let uid = env("CFIP_DP_TARGET_UID", "");
		let gid = env("CFIP_DP_TARGET_GID", "");
		let mark = env("CFIP_DP_TARGET_MARK", "");
		let mask = env("CFIP_DP_TARGET_MASK", "");
		let identity = null, markObj = null;
		if (uid != "") identity = { uid: num_or_null(uid), gid: num_or_null(gid) };
		if (mark != "") markObj = { value: num_or_null(mark), mask: num_or_null(mask) };
		j.emit({ schemaVersion: 1, protocol: proto, port: port, destination: daddr,
			family: family, mode: mode, reason: reason, proven: proven,
			identity: identity, mark: markObj });
		exit(0);
	}

	return null;
};
