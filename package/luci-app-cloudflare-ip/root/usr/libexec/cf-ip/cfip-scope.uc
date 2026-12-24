// Candidate-scope evidence projections migrated off the legacy JSON tool executable.
// The normalization, run-pool merge and read-side fragment filters mirror the
// original legacy JSON tool semantics: counts, nulls, booleans, reason codes and key order.
import * as j from "./cfip-json.uc";

let fs = require("fs");

function arg(argv, i) {
	return i < length(argv) ? argv[i] : null;
};

function read_raw(path) {
	if (path == "-")
		return fs.stdin.read("all");
	return fs.readfile(path);
};

function load_value(path) {
	let raw = read_raw(path);
	if (raw == null)
		return null;
	try {
		return json(raw);
	} catch (e) {
		return null;
	}
};

// Strict parse: { ok: false } on missing/unreadable/invalid JSON, mirroring a
// legacy JSON tool invocation that aborts with a non-zero exit code on the same input.
function load_parsed(path) {
	let raw = read_raw(path);
	if (raw == null)
		return { ok: false, value: null };
	try {
		return { ok: true, value: json(raw) };
	} catch (e) {
		return { ok: false, value: null };
	}
};

// legacy JSON tool `length` semantics across JSON types.
function json_length(v) {
	let t = j.jtype(v);
	if (t == "array" || t == "object")
		return length(v);
	if (t == "string")
		return length(v);
	if (t == "int" || t == "double")
		return v;
	return 0;
};

function as_int(v, def) {
	if (j.is_num(v))
		return int(v);
	if (j.is_str(v) && match(v, /^[0-9]+$/))
		return +v;
	return def;
};

function shallow_copy(v) {
	let out = {};
	for (let k in keys(v))
		out[k] = v[k];
	return out;
};

// Structural equality for arrays/objects (mirrors legacy JSON tool == on JSON values).
function JSON_equal(a, b) {
	if (j.is_arr(a) && j.is_arr(b)) {
		if (length(a) != length(b))
			return false;
		for (let i = 0; i < length(a); i++)
			if (!JSON_equal(a[i], b[i]))
				return false;
		return true;
	}
	if (j.is_obj(a) && j.is_obj(b)) {
		let ka = keys(a), kb = keys(b);
		if (length(ka) != length(kb))
			return false;
		for (let k in ka)
			if (!JSON_equal(a[ka[k]], b[ka[k]]))
				return false;
		return true;
	}
	return a == b;
};

// --- normalize (cfip_candidate_scope_normalize) -----------------------------

export function build_normalized(raw_count, valid_count, invalid_count, total,
	ip_type, budget, mode, unique) {
	let duplicates = valid_count - total;
	let overflow = total > 512 || total > budget;
	let pool_shape_ok = total >= 1 && total <= 512 && total <= budget &&
		invalid_count == 0 && overflow == false;
	return {
		schemaVersion: 1, source: mode, rawCount: raw_count, validCount: valid_count,
		invalidCount: invalid_count, duplicateCount: duplicates, totalCount: total,
		reportedTotalCount: raw_count, overflow: overflow, poolComplete: pool_shape_ok,
		scopeComplete: false, historyOnly: false, checkedCount: 0,
		normalizedIps: j.is_arr(unique) ? unique : [], authoritativeIps: [],
		config: { ipType: ip_type, budget: budget }, reasonCode: null
	};
};

export function invalid_pool(ip_type, budget) {
	return {
		schemaVersion: 1, source: "run_pool",
		rawCount: null, validCount: 0, invalidCount: null, duplicateCount: null,
		totalCount: null, reportedTotalCount: null, overflow: null,
		poolComplete: false, scopeComplete: false, historyOnly: false, checkedCount: 0,
		authoritativeIps: [], config: { ipType: ip_type, budget: budget },
		reasonCode: "invalid_pool"
	};
};

// --- run-pool merge (cfip_candidate_scope_run_json) -------------------------

export function merge_run(snapshot, checked) {
	let s = j.is_obj(snapshot) ? snapshot : {};
	let normalized = j.is_arr(s.normalizedIps) ? s.normalizedIps : [];
	let total_count = j.is_num(s.totalCount) ? s.totalCount : 0;
	let raw_count = j.is_num(s.rawCount) ? s.rawCount : 0;
	let invalid_count = j.is_num(s.invalidCount) ? s.invalidCount : 0;
	// legacy JSON tool evaluates sibling expressions in an `. + {...}` against the original
	// snapshot, so the old poolComplete is what guards scope/checked/authoritative
	// fields; only the emitted poolComplete field uses the recomputed value.
	let old_pool_complete = s.poolComplete === true;
	let new_pool_complete = raw_count == 0 ||
		(old_pool_complete && total_count >= 1 && total_count <= 512);
	let scope_complete = checked && old_pool_complete && total_count >= 1 && total_count <= 512;
	let checked_count = (checked && old_pool_complete) ? total_count : 0;
	let authoritative = (checked && old_pool_complete) ? normalized : [];

	let reason;
	if (raw_count == 0)
		reason = "empty_pool";
	else if (j.is_num(s.totalCount) && s.totalCount > 512)
		reason = "pool_over_512";
	else if (s.overflow === true)
		reason = "pool_over_budget";
	else if (invalid_count > 0)
		reason = "invalid_address";
	else if (!old_pool_complete)
		reason = "incomplete_pool";
	else if (!checked)
		reason = "authority_not_checked";
	else
		reason = null;

	let out = shallow_copy(s);
	out.poolComplete = new_pool_complete;
	out.scopeComplete = scope_complete;
	out.checkedCount = checked_count;
	out.normalizedIps = slice(normalized, 0, 512);
	out.authoritativeIps = authoritative;
	out.reasonCode = reason;
	return out;
};

// --- read-side fragment (cfip_status_candidate_scope_fragment) ------------

function pick_scope_array(status) {
	if (j.is_obj(status) && j.is_arr(status.measurementScope) && length(status.measurementScope) > 0)
		return status.measurementScope;
	if (j.is_obj(status) && j.is_arr(status.best_ips))
		return status.best_ips;
	if (j.is_obj(status) && j.is_arr(status.measurementScope))
		return status.measurementScope;
	return [];
};

function non_null(...vals) {
	for (let i = 0; i < length(vals); i++)
		if (vals[i] != null)
			return vals[i];
	return null;
};

export function fragment(status, ip_type, budget) {
	let s = j.is_obj(status) ? status : {};
	let ips = pick_scope_array(s);
	let has_scope = j.is_arr(s.measurementScope) && length(s.measurementScope) > 0;
	let prior = j.is_obj(s.candidateScope) ? s.candidateScope : null;

	let prior_obj = prior != null && j.is_obj(prior);
	let prior_config = prior_obj && j.is_obj(prior.config) ? prior.config : {};

	let has_proof = s.measurementScopeComplete === true && prior_obj &&
		prior.scopeComplete === true && prior.poolComplete === true &&
		prior.source == "run_pool" &&
		prior.totalCount == (s.measurementScopeTotal != null ? s.measurementScopeTotal : -1) &&
		prior.validCount == prior.rawCount && prior.invalidCount == 0 &&
		((prior.totalCount + (j.is_num(prior.duplicateCount) ? prior.duplicateCount : 0)) == prior.validCount) &&
		prior_config.ipType == s.ip_type && prior_config.budget == s.candidate_budget;

	let config_matches = s.ip_type == ip_type && s.candidate_budget == budget;

	let complete = has_proof && config_matches &&
		s.measurementScopeTotal == length(ips) &&
		s.measurementScopeCheckedCount == length(ips) &&
		prior.totalCount == length(ips) &&
		prior.checkedCount == length(ips) &&
		prior.validCount == prior.rawCount && prior.invalidCount == 0 &&
		JSON_equal(prior.authoritativeIps, ips);

	let measurement_scope_total = complete ? s.measurementScopeTotal : null;
	let measurement_checked_count = complete ? length(ips) : 0;
	let pool_complete = complete && s.measurementScopePoolComplete != false;

	let candidate;
	if (complete) {
		candidate = shallow_copy(prior);
		candidate.checkedCount = length(ips);
		candidate.totalCount = length(ips);
		candidate.authoritativeIps = ips;
		candidate.config = { ipType: ip_type, budget: budget };
		candidate.configMatches = true;
		candidate.historyOnly = false;
		candidate.reasonCode = null;
	} else {
		let base = prior_obj ? shallow_copy(prior) : {};
		let source;
		if (prior_obj && prior.source == "run_pool")
			source = "run_pool";
		else if (has_scope)
			source = "legacy_status";
		else
			source = "selected_best_ips";

		let raw_count = prior_obj ? prior.rawCount : length(ips);
		let valid_count = prior_obj ? prior.validCount : null;
		let invalid_count = prior_obj ? prior.invalidCount : null;
		let duplicate_count = prior_obj ? prior.duplicateCount : null;
		let reported_total = prior_obj
			? non_null(prior.reportedTotalCount, s.measurement_input_count, null)
			: non_null(s.measurement_input_count, null);
		let overflow = prior_obj ? prior.overflow : null;

		let reason;
		if (!config_matches)
			reason = "config_changed";
		else if (prior_obj && prior.reasonCode != null)
			reason = prior.reasonCode;
		else if (length(ips) == 0)
			reason = "empty_history";
		else
			reason = "legacy_incomplete_scope";

		candidate = base;
		candidate.schemaVersion = 1;
		candidate.source = source;
		candidate.rawCount = raw_count;
		candidate.validCount = valid_count;
		candidate.invalidCount = invalid_count;
		candidate.duplicateCount = duplicate_count;
		candidate.reportedTotalCount = reported_total;
		candidate.overflow = overflow;
		candidate.totalCount = null;
		candidate.checkedCount = 0;
		candidate.poolComplete = false;
		candidate.scopeComplete = false;
		candidate.historyOnly = true;
		candidate.authoritativeIps = [];
		candidate.config = { ipType: ip_type, budget: budget };
		candidate.configMatches = config_matches;
		candidate.reasonCode = reason;
	}

	return {
		measurementScope: ips,
		measurementScopeTotal: measurement_scope_total,
		measurementScopeCheckedCount: measurement_checked_count,
		measurementScopeComplete: complete,
		measurementScopePoolComplete: pool_complete,
		measurementScopeLimitedHistory: !complete,
		measurementScopeConfigMatches: config_matches,
		measurementScopeCheckedAt: non_null(s.measurementScopeCheckedAt, s.last_run, s.ts, s.updatedAt, null),
		candidateScope: candidate
	};
};

// --- CLI dispatch ----------------------------------------------------------

export function cli(argv) {
	let cmd = length(argv) > 0 ? argv[0] : "";

	if (cmd == "is-array") {
		let r = load_parsed(arg(argv, 1));
		if (!r.ok)
			return 1;
		return j.is_arr(r.value) ? 0 : 1;
	}
	if (cmd == "length") {
		let r = load_parsed(arg(argv, 1));
		if (!r.ok)
			return 1;
		printf("%d\n", json_length(r.value));
		return 0;
	}
	if (cmd == "extract-ips") {
		let r = load_parsed(arg(argv, 1));
		if (!r.ok)
			return 1;
		let v = r.value;
		if (j.is_arr(v)) {
			for (let i = 0; i < length(v); i++) {
				let row = v[i];
				let out = "";
				if (j.is_obj(row))
					out = j.is_str(row.ip) ? row.ip : "";
				else if (j.is_str(row))
					out = row;
				printf("%s\n", out);
			}
		}
		return 0;
	}
	if (cmd == "lines-array") {
		let raw = read_raw(arg(argv, 1));
		let lines = [];
		if (raw != null) {
			let parts = split(raw, "\n");
			for (let i = 0; i < length(parts); i++)
				if (length(parts[i]) > 0)
					push(lines, parts[i]);
		}
		j.emit(lines);
		return 0;
	}
	if (cmd == "build-normalized") {
		let raw_count = as_int(arg(argv, 1), 0);
		let valid_count = as_int(arg(argv, 2), 0);
		let invalid_count = as_int(arg(argv, 3), 0);
		let total = as_int(arg(argv, 4), 0);
		let budget = as_int(arg(argv, 6), 0);
		let unique_r = load_parsed(arg(argv, 8));
		if (!unique_r.ok)
			return 1;
		j.emit(build_normalized(raw_count, valid_count, invalid_count, total,
			arg(argv, 5), budget, arg(argv, 7), unique_r.value));
		return 0;
	}
	if (cmd == "invalid-pool") {
		let budget = as_int(arg(argv, 2), 0);
		j.emit(invalid_pool(arg(argv, 1), budget));
		return 0;
	}
	if (cmd == "merge-run") {
		let checked = arg(argv, 1) == "true";
		let r = load_parsed("-");
		if (!r.ok)
			return 1;
		j.emit(merge_run(r.value, checked));
		return 0;
	}
	if (cmd == "fragment") {
		let r = load_parsed(arg(argv, 1));
		if (!r.ok)
			return 1;
		let budget = as_int(arg(argv, 3), 0);
		j.emit(fragment(r.value, arg(argv, 2), budget));
		return 0;
	}
	printf("cfip-scope: unknown command: %s\n", cmd);
	return 2;
};
