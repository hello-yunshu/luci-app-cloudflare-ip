// Rill measurement context and comparability. Ports the legacy JSON tool constructions in
// candidate-rill.sh. Pure functions; no network or state mutation.
import * as j from "./cfip-json.uc";
import * as r from "./cfip-rill-core.uc";

// Match the rill baseline: split on ",", trim + lowercase, drop empty, unique,
// sort (no charset/length validation).
function norm_domains(input) {
	let parts = split("" + (input == null ? "" : input), ",");
	let seen = {}, out = [];
	for (let i = 0; i < length(parts); i++) {
		let d = r.downcase(r.trim(parts[i]));
		if (length(d) == 0 || exists(seen, d)) continue;
		seen[d] = true;
		push(out, d);
	}
	return sort(out);
}

// cfip_rill_context_json(): normalized target/protocol/ip/colo context.
export function context_json(env) {
	let domains = env.domains == null ? "" : env.domains;
	let protocol = r.downcase(env.protocol == null ? "tcp" : env.protocol);
	let ipType = r.downcase(env.ipType == null ? "ipv4" : env.ipType);
	let colo = r.downcase(r.trim(env.colo == null ? "" : env.colo));
	let bypass = env.bypass == true;
	let out = {
		normalizedTargetDomains: norm_domains(domains),
		speedtestProtocol: protocol,
		ipType: ipType,
		cfColoRestriction: colo,
		bypassProxyEnabled: bypass
	};
	if (env.validationMode == "generic") {
		out.validationMode = env.validationMode;
		out.validationTargetsFingerprint = env.targetsFingerprint == null ? "" : env.targetsFingerprint;
		out.dnsResolver = env.dnsResolver == null ? "" : env.dnsResolver;
	}
	return out;
};

// cfip_rill_measurement_context_json(): execution/identity context.
export function measurement_context_json(env) {
	let bypass = env.bypass == true;
	let proven = env.proven == true;
	let authority = env.authority == true;
	let ips = [];
	if (env.targetIp != null && "" + env.targetIp != "") ips = [env.targetIp];
	let guard = env.guard == null ? "" : env.guard;
	let mode = env.mode == null ? "" : env.mode;
	let uid = env.uid == null ? "" : env.uid;
	let gid = env.gid == null ? "" : env.gid;
	let mark = env.mark == null ? "" : env.mark;
	let mask = env.mask == null ? "" : env.mask;
	let fp = env.fp == null ? "" : env.fp;
	let null_or = v => v == null || v == "" ? null : v;
	return {
		bypassEnabled: bypass,
		authorityAvailable: authority,
		trustedDirect: bypass && proven,
		measurementClass: bypass ? "authoritative-direct" : "ordinary-unverified",
		probeGuard: null_or(guard),
		mode: null_or(mode),
		uid: null_or(uid),
		gid: null_or(gid),
		mark: null_or(mark),
		mask: null_or(mask),
		pathFingerprint: null_or(fp),
		targetIps: ips
	};
};

function execution_tuple(c) {
	return {
		bypassEnabled: c == null ? null : c.bypassEnabled,
		probeGuard: c == null ? null : c.probeGuard,
		mode: c == null ? null : c.mode,
		uid: c == null ? null : c.uid,
		gid: c == null ? null : c.gid,
		mark: c == null ? null : c.mark,
		mask: c == null ? null : c.mask,
		pathFingerprint: c == null ? null : c.pathFingerprint
	};
}

// cfip_rill_measurement_contexts_comparable(a,b): exit-0 style boolean.
export function comparable(a, b) {
	if (!r.is_obj(a) || !r.is_obj(b)) return false;
	if (!r.is_bool(a.bypassEnabled)) return false;
	if (a.bypassEnabled != b.bypassEnabled) return false;
	if (a.bypassEnabled) {
		if (a.authorityAvailable != true) return true;
		if (a.trustedDirect != true || b.trustedDirect != true) return false;
		if (!r.is_str(a.pathFingerprint) || length(a.pathFingerprint) == 0) return false;
		if (a.pathFingerprint != b.pathFingerprint) return false;
	}
	return j.json_compact(execution_tuple(a)) == j.json_compact(execution_tuple(b));
};

function bypass_default(v) { return v == null ? true : v; };

function deep_eq(a, b) {
	let ta = j.jtype(a), tb = j.jtype(b);
	if (ta != tb) return false;
	if (ta == "array") {
		if (length(a) != length(b)) return false;
		for (let i = 0; i < length(a); i++) if (!deep_eq(a[i], b[i])) return false;
		return true;
	}
	if (ta == "object") {
		let keys = {}, na = 0, nb = 0;
		for (let k in a) { keys[k] = true; na++; }
		for (let k in b) { if (!exists(keys, k)) return false; nb++; }
		if (na != nb) return false;
		for (let k in a) if (!deep_eq(a[k], b[k])) return false;
		return true;
	}
	return a == b;
};

function without_bypass(obj) {
	let out = {};
	for (let f in obj) if (f != "bypassProxyEnabled") out[f] = obj[f];
	return out;
};

// cfip_rill_context_legacy_equivalent(meta,current): legacy v1 path match.
export function legacy_equivalent(meta, current) {
	if (!r.is_obj(meta) || !r.is_obj(current)) return false;
	let summary = r.is_obj(meta.contextSummary) ? meta.contextSummary : {};
	let version = r.num(meta.contextSchemaVersion, 0);
	if (version >= 2) return false;
	if (summary.bypassProxyEnabled != null) return false;
	if (!deep_eq(without_bypass(summary), without_bypass(current))) return false;
	if (bypass_default(summary.bypassProxyEnabled) != bypass_default(current.bypassProxyEnabled)) return false;
	return length(summary) > 0;
};

// cfip_rill context change scope: which priors are invalidated by a context change.
export function change_scope(prev, current) {
	if (!r.is_obj(prev)) prev = {};
	if (!r.is_obj(current)) current = {};
	let pb = bypass_default(prev.bypassProxyEnabled);
	let cb = bypass_default(current.bypassProxyEnabled);
	if (pb != cb) return "measurement_path";
	if (r.walk(prev, "ipType") != r.walk(current, "ipType")) return "ip_type";
	if (r.walk(prev, "speedtestProtocol") != r.walk(current, "speedtestProtocol")) return "protocol";
	if (r.walk(prev, "cfColoRestriction") != r.walk(current, "cfColoRestriction")) return "colo";
	return "domains";
};
