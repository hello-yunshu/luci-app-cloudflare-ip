// Resolver discovery, DNS query records, transport-path proofs and DNS Anchor
// collection JSON operations. Ports the inline legacy filters from
// validation-targets.sh one-to-one; shell keeps all process orchestration.
import * as j from "./cfip-json.uc";
import * as c from "./cfip-validation-common.uc";

// --- Resolver discovery ----------------------------------------------------

// {resolvers:[{ip,server,family,source:"configured"}],fallback:false}
export function resolver_configured(args) {
	let ip = args[0] || "", fam = args[1] || "ipv4";
	return { emit: { resolvers: [{ ip: ip, server: ip, family: fam, source: "configured" }], fallback: false } };
};

// Lines of `.["dns-server"] // []` from a ubus interface status document.
export function resolver_dns_servers(stdin) {
	let list = stdin == null ? [] : c.coalesce_get(stdin, "dns-server", []);
	let lines = [];
	for (let s in type(list) == "array" ? list : [])
		push(lines, "" + s);
	return { lines: lines };
};

// Dedupe by ip then append one resolver entry (legacy JSON tool `select(.ip!=$ip)`).
export function resolver_add(stdin, args) {
	let arr = type(stdin) == "array" ? stdin : [];
	let ip = args[0] || "", fam = args[1] || "ipv4", source = args[2] || "wan";
	let kept = [];
	for (let r in arr)
		if (type(r) != "object" || r.ip != ip)
			push(kept, r);
	push(kept, { ip: ip, server: ip, family: fam, source: source });
	return { emit: kept };
};

// {resolvers:$a,fallback:$fb}
export function resolver_wrap(stdin, args) {
	let arr = type(stdin) == "array" ? stdin : [];
	let fb = args[1] == "true";
	return { emit: { resolvers: arr, fallback: fb } };
};

// --- DNS query records -----------------------------------------------------

// {domain,resolver,family,state:"unavailable",error:"nslookup_unavailable",addresses:[]}
export function dns_unavailable(args) {
	let domain = args[0] || "", resolver = args[1] || "", family = args[2] || "ipv4";
	return { emit: { domain: domain, resolver: resolver, family: family, state: "unavailable", error: "nslookup_unavailable", addresses: [] } };
};

// Raw lines -> JSON string array, unique and sorted (legacy JSON tool -R . | legacy JSON tool -s unique).
export function lines_unique_array(raw) {
	let set = [];
	for (let line in split(raw == null ? "" : raw, "\n")) {
		if (length(trim(line)) == 0) continue;
		push(set, line);
	}
	return { emit: c.unique_sorted(set) };
};

// Full nslookup result record.
export function dns_result(stdin, args) {
	let domain = args[0] || "", resolver = args[1] || "", family = args[2] || "ipv4";
	let state = args[3] || "negative", transport = args[4] || "native";
	let rc = args[5] == null ? 0 : +args[5];
	let addresses = type(stdin) == "array" ? stdin : [];
	return { emit: {
		domain: domain, resolver: resolver, family: family, state: state,
		addresses: addresses, queryTransport: "udp+tcp", queryExecutor: "nslookup",
		transportVerified: ["udp", "tcp"],
		transportProof: "udp53_direct+tcp53_direct_same_mode",
		resolverMode: transport, exitCode: rc
	} };
};

// --- Transport-path proofs -------------------------------------------------

// {resolver,family,proven:false,mode:"unsupported",reason:"direct_path_resolver_unavailable",transports:{}}
export function prove_unsupported(args) {
	let resolver = args[0] || "", family = args[1] || "ipv4";
	return { emit: { resolver: resolver, family: family, proven: false, mode: "unsupported", reason: "direct_path_resolver_unavailable", transports: {} } };
};

// Placeholder transports entry when the UDP mode cannot run TCP.
export function prove_tcp_placeholder(args) {
	let proto = args[0] || "tcp", port = +(args[1] == null ? 53 : args[1]);
	let daddr = args[2] || "", family = +(args[3] == null ? 4 : args[3]);
	let mode = args[4] || "unsupported", reason = args[5] || "";
	return { emit: { protocol: proto, port: port, destination: daddr, family: family, mode: mode, reason: reason, proven: false } };
};

// Final proof envelope {resolver,family,proven,mode,reason,transports:{udp,tcp}}.
export function prove_result(args, udp_json, tcp_json) {
	let resolver = args[0] || "", family = args[1] || "ipv4";
	let proven = args[2] == "true", mode = args[3] || "", reason = args[4] || "";
	let udp = c.argv_json(udp_json), tcp = c.argv_json(tcp_json);
	return { emit: {
		resolver: resolver, family: family, proven: proven, mode: mode, reason: reason,
		transports: { udp: udp, tcp: tcp }
	} };
};

// --- DNS Anchor collection -------------------------------------------------

// Single anchor candidate record.
export function anchor_expand(args) {
	let ip = args[0] || "", family = args[1] || "ipv4", domain = args[2] || "", resolver = args[3] || "";
	return { emit: [{
		ip: ip, family: family, origin: "dns-anchor", protected: true, dnsAnchor: true,
		anchorDomain: domain, anchorResolver: resolver
	}] };
};

// Does the target list contain an enabled, anchor-capable hostname target?
// Exit 0 yes, exit 1 no (legacy JSON tool -e semantics).
export function anchor_has_targets(stdin) {
	let list = type(stdin) == "array" ? stdin : [];
	for (let t in list) {
		if (type(t) != "object") continue;
		if (t.enabled == false) continue;
		if (t.dnsAnchor != true) continue;
		let host = type(t.host) == "string" ? t.host : "";
		if (index(host, ":") >= 0) continue;
		return { rc: 0 };
	}
	return { rc: 1 };
};

// Skipped envelope when there are no DNS anchor targets.
export function anchor_skipped() {
	return { emit: {
		anchors: [],
		dnsAnchor: { state: "skipped", reason: "no_dns_anchor_targets", count: 0, fallbackResolvers: false, resolvers: [], domains: [], proofs: [] }
	} };
};

// `.resolvers // []`
export function anchor_resolvers(stdin) {
	return { emit: c.coalesce_get(stdin, "resolvers", []) };
};

// Summary entry for a resolver excluded by ip_type.
export function summary_resolver_excluded(stdin, args) {
	let arr = type(stdin) == "array" ? stdin : [];
	let ip = args[0] || "", fam = args[1] || "ipv4";
	return { emit: c.arr_push(arr, { ip: ip, family: fam, state: "skipped", reason: "family_excluded_by_ip_type" }) };
};

// Summary entry for a proven/failed proof that was skipped.
export function summary_resolver_skipped(stdin, proof_json) {
	let arr = type(stdin) == "array" ? stdin : [];
	let p = c.argv_json(proof_json) || {};
	return { emit: c.arr_push(arr, {
		ip: p.resolver, family: p.family, state: "skipped", mode: p.mode, reason: p.reason, transports: p.transports
	}) };
};

// Attach the DNS path proof to a query result record.
export function anchor_result_merge(stdin, args) {
	let r = stdin == null ? {} : stdin;
	let proof = c.argv_json(args[1]) || {};
	let domain = args[2] || "";
	let udp = c.coalesce_get(proof, "transports.udp", {});
	let tcp = c.coalesce_get(proof, "transports.tcp", {});
	let merged = c.copy_obj(r);
	merged.domain = domain;
	merged.dnsPathProof = {
		mode: proof.mode, reason: proof.reason,
		transports: {
			udp: { mode: c.coalesce_get(udp, "mode", null), reason: c.coalesce_get(udp, "reason", null) },
			tcp: { mode: c.coalesce_get(tcp, "mode", null), reason: c.coalesce_get(tcp, "reason", null) }
		}
	};
	return { emit: merged };
};

// Hostnames of enabled anchor targets, one per line (IP filtering stays shell).
export function anchor_target_hosts(stdin) {
	let list = type(stdin) == "array" ? stdin : [];
	let lines = [];
	for (let t in list) {
		if (type(t) != "object") continue;
		if (t.enabled == false || t.dnsAnchor != true) continue;
		if (type(t.host) == "string") push(lines, t.host);
	}
	return { lines: lines };
};

// Summary entry for the resolver that produced anchors.
export function summary_resolver_used(stdin, args) {
	let arr = type(stdin) == "array" ? stdin : [];
	let p = c.argv_json(args[1]) || {};
	return { emit: c.arr_push(arr, {
		ip: p.resolver, family: p.family, state: "used", mode: p.mode, reason: p.reason, transports: p.transports
	}) };
};

// Truncate an anchor array to the configured maximum.
export function anchor_truncate(stdin, args) {
	let max = +(args[0] == null ? 32 : args[0]);
	let arr = type(stdin) == "array" ? stdin : [];
	return { emit: slice(arr, 0, max) };
};

// Exit 0 when any domain record has one of the given states (comma list).
export function anchor_any_state(stdin, args) {
	let states = split(args[0] || "", ",");
	let list = type(stdin) == "array" ? stdin : [];
	for (let r in list) {
		let st = type(r) == "object" ? r.state : "";
		for (let s in states)
			if (st == s) return { rc: 0 };
	}
	return { rc: 1 };
};

// Merge two anchor arrays, dedupe by ip (legacy JSON tool `$a + $b | unique_by(.ip)`).
export function anchor_merge(stdin, args) {
	let a = type(stdin) == "array" ? stdin : [];
	let b = c.argv_json(args[0]) || [];
	return { emit: c.unique_by_ip(c.arr_concat(a, b)) };
};

// Final DNS anchor envelope.
export function anchor_final(args) {	let anchors = c.argv_json(args[0]) || [];
	let domains = c.argv_json(args[1]) || [];
	let resolvers = c.argv_json(args[2]) || [];
	let fallback = args[3] == "true";
	let state = args[4] || "positive";
	let skipReason = args[5] || "";
	let count = args[6] == null ? length(anchors) : +args[6];
	let proofs = c.argv_json(args[7]) || [];
	let dnsAnchor = {
		state: state, count: count, fallbackResolvers: fallback,
		resolvers: resolvers, domains: domains, proofs: proofs
	};
	if (skipReason != "") dnsAnchor.reason = skipReason;
	return { emit: { anchors: anchors, dnsAnchor: dnsAnchor } };
};

// --- Transport path verification -------------------------------------------

// Unique enabled target ports.
export function verify_ports(stdin) {
	let list = type(stdin) == "array" ? stdin : [];
	let seen = {}, out = [];
	for (let t in list) {
		if (type(t) != "object" || t.enabled == false) continue;
		let p = t.port;
		if (p == null || exists(seen, p)) continue;
		seen[p] = true;
		push(out, p);
	}
	return { emit: out };
};

// Unique candidate IPs, sorted (legacy JSON tool `.[].ip` | sort -u).
export function verify_ips(stdin) {
	let list = type(stdin) == "array" ? stdin : [];
	let out = [];
	for (let cnd in list)
		if (type(cnd) == "object" && type(cnd.ip) == "string")
			push(out, cnd.ip);
	return { lines: sort(out) };
};

// Failure envelope when a target/IP transport path is not proven.
export function verify_failure(args) {
	let result = c.argv_json(args[0]) || [];
	let port = args[1] || null;
	let targetMode = args[2] || "unsupported", targetReason = args[3] || "unknown";
	let globalMode = args[4] || "native";
	return { emit: {
		success: false, checked: length(result), transports: result,
		failure: { port: port, expectedMode: globalMode, provenMode: targetMode, reason: targetReason }
	} };
};

// Success envelope after every checked transport passed.
export function verify_success(args) {
	let result = c.argv_json(args[0]) || [];
	return { emit: { success: true, checked: length(result), transports: result } };
};
