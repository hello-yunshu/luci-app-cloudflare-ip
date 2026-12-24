// Auto-detection JSON operations: parse grammar records, probe samples, DNS
// summaries, derived targets and the final success envelope. Ports the inline
// legacy filters from validation-targets.sh faithfully; shell keeps probing.
import * as j from "./cfip-json.uc";
import * as c from "./cfip-validation-common.uc";

// --- parse grammar ----------------------------------------------------------

// Passthrough a parse failure into the autodetect failure envelope shape.
export function parse_error_passthrough(stdin) {
	let ec = c.coalesce_get(stdin, "errorCode", "invalid_input");
	let em = c.coalesce_get(stdin, "error", "invalid input");
	return { emit: { success: false, errorCode: ec, error: em } };
};

// {ok:false,errorCode,error}
export function parse_fail(args) {	return { emit: { ok: false, errorCode: args[0] || "invalid_input", error: args[1] || "" } };
};

// {ok:true,host,port,path,adapter,scheme,forced,label}
export function parse_result(args) {
	let host = args[0] || "", port = +args[1], path = args[2] || "/", adapter = args[3] || "";
	let scheme = args[4] || "", label = args[5] || "";
	let schemeOut = (scheme == "http" || scheme == "https") ? scheme : null;
	return { emit: {
		ok: true, host: host, port: port, path: path, adapter: adapter,
		scheme: schemeOut, forced: adapter, label: label
	} };
};

// --- probe samples ----------------------------------------------------------

// Record + {phase} for the JSONL samples file.
export function auto_sample_add(stdin, args) {
	let rec = stdin == null ? {} : stdin;
	let out = c.copy_obj(rec);
	out.phase = args[0] || "";
	return { emit: out };
};

// Strip sensitive responseHeaders from one record (record may keep other keys).
export function auto_safe_record(stdin) {
	return { emit: c.safe_record(stdin) };
};

// Suggestion object attached to failure envelopes.
export function auto_suggestion(args) {
	let host = args[0] || "", port = +args[1], path = args[2] || "/", scheme = args[3] || "", fam = args[4] || "auto";
	return { emit: {
		host: host, port: port, path: path,
		scheme: scheme == "" ? null : scheme, ipFamily: fam
	} };
};

// Map safe_sample over an array of samples.
export function auto_safe_samples(stdin) {
	let arr = type(stdin) == "array" ? stdin : [];
	let out = [];
	for (let s in arr) push(out, c.safe_sample(s));
	return { emit: out };
};

// Failure envelope.
export function auto_fail(args) {
	let code = args[0] || "", msg = args[1] || "";
	let tls = args[2] == "true", uncertain = args[3] == "true";
	let host = args[4] || "", port = args[5] == null ? 0 : +args[5], path = args[6] || "";
	let dns = c.argv_json(args[7]);
	let suggestion = c.argv_json(args[8]);
	let probes = c.argv_json(args[9]) || [];
	let notes = c.argv_json(args[10]) || [];
	return { emit: {
		success: false, errorCode: code, error: msg, uncertain: uncertain,
		tlsAvailable: tls, host: host, port: port, path: path,
		suggestion: suggestion, dns: dns, notes: notes, probes: probes
	} };
};

// --- DNS summaries ----------------------------------------------------------

// Literal address candidates.
export function auto_literal_addresses(args) {
	let ip = args[0] || "", fam = args[1] || "ipv4";
	return { emit: [{ ip: ip, family: fam, origin: "literal" }] };
};

// Literal resolved DNS summary.
export function auto_literal_summary(stdin, args) {
	let addresses = type(stdin) == "array" ? stdin : [];
	return { emit: {
		literal: true, host: args[0] || "", addresses: addresses,
		resolver: null, source: "literal", state: "resolved"
	} };
};

// Configured resolver candidates.
export function auto_configured_candidates(args) {
	let ip = args[0] || "", fam = args[1] || "ipv4";
	return { emit: [{ ip: ip, family: fam, source: "configured" }] };
};

// Explicit resolver path-unsupported summary.
export function auto_proof_failed_summary(stdin) {
	let proof = stdin == null ? {} : stdin;
	return { emit: {
		literal: false, state: "dns_path_unsupported",
		error: c.coalesce_get(proof, "reason", "dns_path_unsupported"),
		resolver: null, queries: [], proofs: [proof]
	} };
};

// Push one resolved address entry.
export function auto_addr_push(stdin, args) {
	let arr = type(stdin) == "array" ? stdin : [];
	let ip = args[0] || "", fam = args[1] || "ipv4";
	return { emit: c.arr_push(arr, { ip: ip, family: fam, origin: "resolved", protected: true }) };
};

// Per-domain DNS summary.
export function auto_domain_summary(stdin, args) {
	let queries = type(stdin) == "array" ? stdin : [];
	return { emit: {
		domain: args[0] || "", resolver: args[1] || "", state: args[2] || "negative", queries: queries
	} };
};

// Negative / filtered resolver summary.
export function auto_resolver_summary(stdin, args, state) {
	let queries = c.argv_json(args[1]) || [];
	let proofs = c.argv_json(args[2]) || [];
	return { emit: {
		literal: false, state: state, host: args[0] || "", resolver: args[3] || "",
		resolverMode: args[4] || "", queries: queries, proofs: proofs
	} };
};

// Unavailable resolver summary (no addresses).
export function auto_unavailable_summary(stdin, args) {
	let domains = c.argv_json(args[1]) || [];
	let proofs = c.argv_json(args[2]) || [];
	let resolver = args[3] || "";
	return { emit: {
		literal: false, state: "unavailable", host: args[0] || "",
		resolver: resolver == "" ? null : resolver, domains: domains, queries: [], proofs: proofs
	} };
};

// Final resolved DNS summary.
export function auto_resolved_summary(stdin, args) {
	// stdin: addresses; args[1]: domains; args[2]: proofs
	let addresses = type(stdin) == "array" ? stdin : [];
	let domains = c.argv_json(args[1]) || [];
	let proofs = c.argv_json(args[2]) || [];
	return { emit: {
		literal: false, state: "resolved", host: args[0] || "", addresses: addresses,
		resolver: args[3] || "", resolverSource: args[4] || "", resolverMode: args[5] || "",
		domains: domains, proofs: proofs
	} };
};

// Budget-timeout query record.
export function auto_budget_query(args) {
	return { emit: { domain: args[0] || "", state: "timeout", error: "measurement_budget", addresses: [] } };
};

// --- Derived targets --------------------------------------------------------

// Base target shared by every probe phase.
export function auto_mk_base(args) {
	let host = args[0] || "", sni = args[1] || "", port = +args[2], family = args[3] || "auto";
	let dnsAnchor = args[4] == "true";
	return { emit: {
		host: host, sni: sni == "" ? null : sni, port: port, ipFamily: family,
		headers: {}, alpn: [], timeoutSec: null, auth: { mode: "none" },
		dnsAnchor: dnsAnchor, id: "autodetect", name: host, validationLevel: "http-status"
	} };
};

// Generic target derived from a base record.
// args: adapter port path method httpv statusJson ctp level
export function auto_target(stdin, args) {
	let base = stdin == null ? {} : stdin;
	let out = c.copy_obj(base);
	out.adapter = args[0] || "";
	if (args[1] != "") out.port = +args[1];
	out.path = args[2] || "/";
	out.method = args[3] == "" ? null : args[3];
	out.httpVersion = args[4] == "" ? null : args[4];
	out.expectedStatus = c.argv_json(args[5]) || [];
	out.expectContentTypePrefix = args[6] == "" ? null : args[6];
	out.expectHeader = null;
	out.validationLevel = args[7] || "";
	return { emit: out };
};

// Persisted config record (httpVersion null for tcp/tls adapters).
// args: adapter, path, statusJson, ctp, method, httpv, level
export function auto_config(stdin, args) {
	let base = stdin == null ? {} : stdin;
	let out = c.copy_obj(base);
	let adapter = args[0] || "";
	let ctp = args[3] == "" ? null : args[3];
	let method = args[4] == "" ? null : args[4];
	let httpv = args[5] == "" ? null : args[5];
	out.adapter = adapter;
	out.path = args[1] || "/";
	out.method = method;
	out.httpVersion = (adapter == "tcp" || adapter == "tls") ? null : httpv;
	out.expectedStatus = c.argv_json(args[2]) || [];
	out.expectContentTypePrefix = ctp;
	out.expectHeader = null;
	out.validationLevel = args[6] || "";
	return { emit: out };
};

// Wrap one object into a single-element array.
export function auto_wrap_array(stdin) {
	return { emit: [stdin == null ? {} : stdin] };
};

// Drop id/origin from the first validated record.
export function auto_cfg_final(stdin) {
	let arr = type(stdin) == "array" ? stdin : [];
	let first = length(arr) > 0 ? arr[0] : {};
	let out = c.copy_obj(first);
	delete out.id;
	delete out.origin;
	return { emit: out };
};

// Sample statistics: successes for adapter, total count, median totalMs.
export function auto_sample_stats(stdin, args) {
	let arr = type(stdin) == "array" ? stdin : [];
	let adapter = args[0] || "";
	let successes = 0, totals = [];
	for (let s in arr) {
		if (type(s) != "object") continue;
		if (s.success == true && s.adapter == adapter) {
			successes++;
			if (exists(s, "totalMs") && s.totalMs != null) push(totals, s.totalMs);
		}
	}
	totals = sort(totals);
	let median = length(totals) > 0 ? totals[length(totals) / 2 | 0] : null;
	return { emit: { successes: successes, count: length(arr), median: median } };
};

// Safe responseHeaders object from the last record.
export function auto_safe_headers(stdin) {
	let headers = c.coalesce_get(stdin, "responseHeaders", {});
	return { emit: c.safe_headers(headers) };
};

// `httpCode|content-type` signature used for baseline distinctness.
export function auto_sig(stdin) {
	let code = c.coalesce_get(stdin, "httpCode", 0);
	let ctRaw = c.coalesce_get(stdin, "responseHeaders.content-type", "");
	let ct = c.lower("" + ctRaw);
	let semi = index(ct, ";");
	if (semi >= 0) ct = substr(ct, 0, semi);
	return { emit: "" + code + "|" + trim(ct) };
};

// Final success envelope.
export function auto_final(args) {
	let config = c.argv_json(args[0]) || {};
	let adapter = args[1] || "", level = args[2] || "";
	let samples = c.argv_json(args[3]) || [];
	let missing = c.argv_json(args[4]) || {};
	let notes = c.argv_json(args[5]) || [];
	let dns = c.argv_json(args[6]);
	let latency = c.argv_json(args[7]);
	let resolver = args[8] || "", resolverSource = args[9] || "";
	let sampleCount = +args[10], sampleSuccesses = +args[11];
	let chosenIp = args[12] || "", port = +args[13];
	let lastHeaders = c.argv_json(args[14]) || {};
	let elapsed = +args[15], tls = args[16] == "true";
	return { emit: {
		success: true, mode: "read-only", config: config,
		summary: {
			adapter: adapter, validationLevel: level, latencyMs: latency, port: port,
			samples: sampleCount, successfulSamples: sampleSuccesses, chosenIp: chosenIp, dns: dns,
			dnsResolver: resolver == "" ? null : resolver,
			dnsResolverSource: resolverSource == "" ? null : resolverSource,
			responseHeaders: lastHeaders,
			missingPath: {
				httpCode: c.coalesce_get(missing, "httpCode", 0),
				success: c.coalesce_get(missing, "success", false)
			},
			notes: notes, observedAt: int(time()), autodetectMs: elapsed * 1000, tlsAvailable: tls
		},
		probes: samples,
		message: "detected only; configuration was not saved"
	} };
};

// --- Status summary ---------------------------------------------------------

// {schemaVersion:1,mode,dnsResolver,fingerprint,targets,dnsAnchor,lastValidation}
export function status_summary(stdin, args) {
	let targets = type(stdin) == "array" ? stdin : [];
	let mode = args[0] || "legacy";
	let resolver = args[1] || "";
	let fingerprint = args[2] == "" ? null : args[2];
	let runtimeDir = getenv("CFIP_RUNTIME_DIR") || "/tmp/cf_ip";
	let dns = c.read_file_json(runtimeDir + "/dns-anchor-status.json");
	let val = c.read_file_json(runtimeDir + "/validation-targets-status.json");
	let lastValidation = null;
	if (val != null && fingerprint != null) {
		let valFp = c.coalesce_get(val, "fingerprint", null);
		if (valFp != null && valFp == fingerprint) lastValidation = val;
	}
	return { emit: {
		schemaVersion: 1, mode: mode,
		dnsResolver: resolver == "" ? null : resolver,
		fingerprint: fingerprint, targets: targets, dnsAnchor: dns,
		lastValidation: lastValidation
	} };
};
