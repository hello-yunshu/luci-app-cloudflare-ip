// Validation target list normalization, legacy/combine/redact and fingerprint helpers.
import * as j from "./cfip-json.uc";
import { norm_program } from "./cfip-core-program.uc";
import { coalesce, copy_obj, env, env_int, is_ipv4_literal, is_ipv6_literal, is_valid_id, lower, split_literal, split_ws } from "./cfip-core-text.uc";

export function host_is_cfi_alias(host, aliases) {
	let h = lower(host);
	if (length(h) > 0 && substr(h, length(h) - 1, 1) == ".")
		h = substr(h, 0, length(h) - 1);
	if (length(h) > length(".home.arpa") && substr(h, 0, 3) == "cf-" && substr(h, length(h) - 10, 10) == ".home.arpa")
		return true;
	// Public hostnames stay valid validation targets even when they also have a
	// Hosts binding: validation resolves through the upstream DNS path and pins
	// candidates with --resolve, independent of /etc/hosts. Only local/reserved
	// names bound as Hosts aliases keep the dedicated error.
	let local = index(h, ".") < 0;
	if (!local) {
		let suffixes = [ ".arpa", ".local", ".localhost", ".lan", ".internal", ".home", ".invalid", ".onion", ".test", ".example" ];
		for (let s in suffixes) {
			let suffix = suffixes[s];
			if (length(h) > length(suffix) && substr(h, length(h) - length(suffix), length(suffix)) == suffix)
				local = true;
		}
	}
	if (!local)
		return false;
	for (let a in split_ws(aliases))
		if (lower(a) == h)
			return true;
	return false;
};
export function normalize_targets(raw_str) {
	if (raw_str == "" || raw_str == "null")
		raw_str = "[]";
	let raw;
	try {
		raw = json(raw_str);
	} catch (e) {
		return { ok: false, error: "validation_targets must be a JSON array" };
	}
	if (type(raw) != "array")
		return { ok: false, error: "validation_targets must be a JSON array" };
	let max_targets = env_int("CFIP_VT_MAX_TARGETS", 32);
	if (max_targets < 1) max_targets = 32;
	if (length(raw) > max_targets)
		return { ok: false, error: "validation_targets supports at most " + max_targets + " targets" };
	let out = [];
	let seen = [];
	let aliases = env("CFIP_HOSTS_MANAGED_ALIASES", "");
	for (let idx = 0; idx < length(raw); idx++) {
		let item = raw[idx];
		let norm = norm_program(item);
		if (!norm.ok)
			return { ok: false, error: "target #" + (idx + 1) + ": " + norm.error };
		let t = norm.target;
		let host = t.host;
		if (index(host, ":") >= 0) {
			if (!is_ipv6_literal(host))
				return { ok: false, error: "target #" + (idx + 1) + ": host is not a valid IPv6 literal" };
		} else if (!is_ipv4_literal(host)) {
			if (host_is_cfi_alias(host, aliases))
				return { ok: false, error: "target #" + (idx + 1) + ": host must not be a CFI Hosts alias" };
			let reserved = (host == "localhost") || (length(host) > 10 && substr(host, length(host) - 10, 10) == ".localhost")
				|| (length(host) > 6 && substr(host, length(host) - 6, 6) == ".local")
				|| (length(host) > 8 && substr(host, length(host) - 8, 8) == ".invalid")
				|| (length(host) > 6 && substr(host, length(host) - 6, 6) == ".onion")
				|| (length(host) > 5 && substr(host, length(host) - 5, 5) == ".arpa");
			if (reserved)
				return { ok: false, error: "target #" + (idx + 1) + ": reserved local domain is not a valid remote validation host" };
		}
		if (t.sni != null && index(t.sni, ":") >= 0)
			return { ok: false, error: "target #" + (idx + 1) + ": sni must be a DNS hostname" };
		let id = t.id;
		if (id == "") {
			let keyobj = { host: t.host, port: t.port, adapter: t.adapter, path: t.path, ipFamily: t.ipFamily };
			id = "t-" + substr(j.sha256_hex(j.json_compact(keyobj) + "\n"), 0, 8);
		}
		if (!is_valid_id(id))
			return { ok: false, error: "target #" + (idx + 1) + ": id must match [a-z0-9][a-z0-9-]{0,31}" };
		let base = id, suffix = 2;
		while (true) {
			let dup = false;
			for (let s in seen) if (s == id) dup = true;
			if (!dup) break;
			id = base + "-" + sprintf("%d", suffix);
			suffix++;
		}
		push(seen, id);
		// id is already first; update in place and append origin
		t.id = id;
		t.origin = "generic";
		push(out, t);
	}
	return { ok: true, targets: out };
};
export function legacy_targets(domains_csv) {
	let out = [];
	if (domains_csv == "")
		return out;
	for (let d in split_literal(domains_csv, ",")) {
		if (d == "")
			continue;
		let rec = {
			name: d + ":443",
			enabled: true,
			host: d,
			port: 443,
			adapter: "https",
			ipFamily: "auto",
			path: "/",
			method: "GET",
			httpVersion: "auto",
			expectedStatus: ["200-499"],
			expectContentTypePrefix: null,
			expectHeader: null,
			headers: {},
			sni: d,
			alpn: [],
			timeoutSec: null,
			dnsAnchor: false,
			subprotocol: null,
			auth: { mode: "none" },
			validationLevel: "http-status"
		};
		rec.id = "legacy-" + substr(j.sha256_hex("https://" + d + ":443/"), 0, 8);
		rec.origin = "legacy";
		push(out, rec);
	}
	return out;
};
export function combine_targets(domains_csv, generic) {
	let legacy = legacy_targets(domains_csv);
	let used = [];
	for (let g in generic) push(used, g.id);
	let out = [];
	for (let item in legacy) {
		let base = item.id, id = base, suffix = 2;
		while (true) {
			let hit = false;
			for (let u in used) if (u == id) hit = true;
			if (!hit) break;
			id = base + "-" + sprintf("%d", suffix);
			suffix++;
		}
		push(used, id);
		item.id = id;
		push(out, item);
	}
	for (let g in generic) push(out, g);
	return out;
};
export function redact_targets(targets) {
	let out = [];
	for (let t in targets) {
		let c = copy_obj(t);
		let auth = type(t.auth) == "object" ? t.auth : { mode: "none" };
		let hp = length(coalesce(auth.password, "")) > 0;
		let na = {};
		for (let k in keys(auth)) {
			if (k == "password" || k == "username") continue;
			na[k] = auth[k];
		}
		na.hasPassword = hp;
		c.auth = na;
		push(out, c);
	}
	return out;
};
export function targets_fingerprint(targets, resolver) {
	let list = [];
	for (let t in targets) {
		if (t.enabled == false) continue;
		push(list, {
			host: t.host,
			port: t.port,
			adapter: t.adapter,
			ipFamily: t.ipFamily,
			path: t.path,
			method: t.method,
			httpVersion: t.httpVersion,
			expectedStatus: t.expectedStatus,
			expectContentTypePrefix: t.expectContentTypePrefix,
			expectHeader: t.expectHeader,
			headers: t.headers,
			sni: t.sni,
			alpn: t.alpn,
			timeoutSec: t.timeoutSec,
			dnsAnchor: t.dnsAnchor,
			subprotocol: t.subprotocol,
			auth: t.auth,
			validationLevel: t.validationLevel
		});
	}
	let payload = { version: 1, rulesVersion: 1, dnsResolver: resolver == "" ? null : resolver, targets: list };
	return j.sha256_hex(j.json_compact(payload, true));
};
