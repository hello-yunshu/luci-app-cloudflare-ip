// Validation target program normalization (protocol adapter, ports, headers, auth and DNS anchor fields).
import * as j from "./cfip-json.uc";
import { all_digits, coalesce, is_intlike_num, is_ipv4_literal, lower, split_literal, to_str, unique_sorted, upper } from "./cfip-core-text.uc";

export function norm_program(inp) {
	if (type(inp) != "object")
		return { ok: false, error: "target must be an object" };
	let t = inp;
	let enabled = exists(t, "enabled") ? (t.enabled == true) : true;
	let adapter_raw = coalesce(t.adapter, "https");
	let adapter = type(adapter_raw) == "string" ? lower(adapter_raw) : "";
	let adapters = ["http", "https", "ws", "wss", "grpc", "grpcs", "tls", "tcp"];
	let adapter_ok = false;
	for (let x in adapters) if (x == adapter) adapter_ok = true;
	let def_port = (adapter == "http" || adapter == "ws" || adapter == "grpc") ? 80 : 443;
	let port_raw = coalesce(t.port, def_port);
	let port = port_raw;
	if (type(port_raw) == "string" && all_digits(port_raw))
		port = int(port_raw);
	let host_raw = coalesce(t.host, "");
	let host = "";
	if (type(host_raw) == "string") {
		host = lower(host_raw);
		if (length(host) > 0 && substr(host, length(host) - 1, 1) == ".")
			host = substr(host, 0, length(host) - 1);
	}
	let path_raw = to_str(coalesce(t.path, "/"));
	let path = path_raw == "" ? "/" : path_raw;
	if (adapter == "tcp" || adapter == "tls")
		path = "/";
	let method_def = (adapter == "grpc" || adapter == "grpcs") ? "POST" : "GET";
	let method_raw = upper(to_str(coalesce(t.method, method_def)));
	let method = (adapter == "tcp" || adapter == "tls") ? "" : method_raw;
	let family = lower(to_str(coalesce(t.ipFamily, "auto")));
	let httpv = lower(to_str(coalesce(t.httpVersion, "auto")));
	let expected_def;
	if (adapter == "http" || adapter == "https") expected_def = ["200-499"];
	else if (adapter == "ws" || adapter == "wss") expected_def = [101];
	else if (adapter == "grpc" || adapter == "grpcs") expected_def = [200];
	else expected_def = [];
	let expected = coalesce(t.expectedStatus, expected_def);
	let ctp_raw;
	if (exists(t, "expectContentTypePrefix")) {
		ctp_raw = t.expectContentTypePrefix == null ? "" : to_str(t.expectContentTypePrefix);
	} else {
		ctp_raw = (adapter == "grpc" || adapter == "grpcs") ? "application/grpc" : "";
	}
	let sni_raw = "";
	let sni_in = coalesce(t.sni, "");
	if (type(sni_in) == "string") {
		sni_raw = lower(sni_in);
		if (length(sni_raw) > 0 && substr(sni_raw, length(sni_raw) - 1, 1) == ".")
			sni_raw = substr(sni_raw, 0, length(sni_raw) - 1);
	}
	let timeout = (exists(t, "timeoutSec") && t.timeoutSec != null) ? t.timeoutSec : null;
	let auth_in = coalesce(t.auth, { mode: "none" });
	let auth = type(auth_in) == "object" ? auth_in : {};
	let auth_mode_raw = coalesce(auth.mode, "none");
	let auth_mode = lower(to_str(auth_mode_raw));
	let headers = null;
	let headers_in = coalesce(t.headers, {});
	if (type(headers_in) == "object") {
		headers = {};
		let hk = sort(keys(headers_in));
		for (let k in hk)
			headers[k] = to_str(headers_in[k]);
	}
	let eh = coalesce(t.expectHeader, null);
	let dns_anchor;
	if (exists(t, "dnsAnchor"))
		dns_anchor = (t.dnsAnchor == true);
	else
		dns_anchor = !is_ipv4_literal(host) && !(type(host) == "string" && length(host) >= 2 && length(host) <= 64 && index(host, ":") >= 0 && length(split_literal(host, "::")) <= 2);
	let alpn_in = coalesce(t.alpn, []);
	let alpn = [];
	if (type(alpn_in) == "array")
		for (let x in alpn_in) push(alpn, to_str(x));
	let subprotocol = type(t.subprotocol) == "string" ? t.subprotocol : "";
	let name_raw;
	if (exists(t, "name") && t.name != null && length(to_str(t.name)) > 0)
		name_raw = to_str(t.name);
	else
		name_raw = host + ":" + to_str(port);

	let errors = [];
	function err(cond, msg) { if (!cond) push(errors, msg); }

	// local validation helpers matching the legacy JSON tool program
	let digits = function(s) { return all_digits(s); };
	let token = function(s) {
		if (type(s) != "string" || length(s) < 1 || length(s) > 64) return false;
		for (let i = 0; i < length(s); i++) {
			let c = ord(substr(s, i, 1));
			if (!((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 45)) return false;
		}
		return true;
	};
	let printable = function(s) {
		if (type(s) != "string") return false;
		for (let i = 0; i < length(s); i++) {
			let c = ord(substr(s, i, 1));
			if (c < 32 || c == 127) return false;
		}
		return true;
	};
	let ipv4_ok = function(s) {
		if (type(s) != "string") return false;
		let p = split_literal(s, ".");
		if (length(p) != 4) return false;
		for (let x in p) {
			if (!all_digits(x) || length(x) > 3) return false;
			if (int(x) > 255) return false;
		}
		return true;
	};
	let ipv6_shape = function(s) {
		return type(s) == "string" && length(s) >= 2 && length(s) <= 64 && index(s, ":") >= 0 && length(split_literal(s, "::")) <= 2;
	};
	let hostname_ok = function(s) {
		if (type(s) != "string" || length(s) < 1 || length(s) > 253) return false;
		if (substr(s, length(s) - 1, 1) == ".") return false;
		for (let i = 0; i < length(s); i++) {
			let c = ord(substr(s, i, 1));
			if (!((c >= 48 && c <= 57) || (c >= 97 && c <= 122) || c == 45 || c == 46)) return false;
		}
		for (let p in split_literal(s, ".")) {
			if (length(p) < 1 || length(p) > 63) return false;
			if (substr(p, 0, 1) == "-" || substr(p, length(p) - 1, 1) == "-") return false;
		}
		return true;
	};
	let host_ok = function(s) {
		if (type(s) != "string") return false;
		let h = lower(s);
		if (length(h) < 1 || length(h) > 253) return false;
		for (let i = 0; i < length(h); i++) {
			let c = ord(substr(h, i, 1));
			if (!((c >= 48 && c <= 57) || (c >= 97 && c <= 122) || c == 45 || c == 46 || c == 58)) return false;
		}
		return ipv4_ok(h) || ipv6_shape(h) || hostname_ok(h);
	};
	let status_entry_ok = function(v) {
		if (j.is_num(v))
			return is_intlike_num(v) && v >= 100 && v <= 599;
		if (type(v) == "string") {
			if (v == "1xx" || v == "2xx" || v == "3xx" || v == "4xx" || v == "5xx") return true;
			if (length(v) == 3 && all_digits(v) && int(v) >= 100 && int(v) <= 599) return true;
			let p = split_literal(v, "-");
			return length(p) == 2 && all_digits(p[0]) && all_digits(p[1]) && length(p[0]) == 3 && length(p[1]) == 3 && int(p[0]) >= 100 && int(p[1]) <= 599 && int(p[0]) <= int(p[1]);
		}
		return false;
	};
	let oneof = function(v, arr) {
		for (let x in arr) if (x == v) return true;
		return false;
	};
	let forbidden_headers = ["host","connection","upgrade","content-length","transfer-encoding","authorization","proxy-authorization","cookie","set-cookie","x-api-key","api-key","x-auth-token","sec-websocket-key","sec-websocket-version","te"];
	let header_name_ok = function(s) {
		let n = lower(to_str(s));
		return token(s) && !oneof(n, forbidden_headers);
	};

	err(adapter_ok, "adapter must be one of http, https, ws, wss, grpc, grpcs, tls, tcp");
	err(host_ok(host), "host must be a valid hostname or IP literal");
	err(j.is_num(port) && is_intlike_num(port) && port >= 1 && port <= 65535, "port must be 1-65535");
	err(oneof(family, ["auto", "ipv4", "ipv6"]), "ipFamily must be auto, ipv4 or ipv6");
	let path_ok = length(path) >= 1 && length(path) <= 1024 && substr(path, 0, 1) == "/" && printable(path);
	if (path_ok) {
		for (let i = 0; i < length(path); i++)
			if (ord(substr(path, i, 1)) == 32) path_ok = false;
	}
	err(path_ok, "path must start with / and contain no spaces/control characters");
	let method_ok;
	if (adapter == "tcp" || adapter == "tls") method_ok = true;
	else if ((adapter == "ws" || adapter == "wss") && method == "GET") method_ok = true;
	else if ((adapter == "grpc" || adapter == "grpcs") && method == "POST") method_ok = true;
	else if ((adapter == "http" || adapter == "https") && oneof(method, ["GET", "HEAD", "POST", "PUT", "OPTIONS"])) method_ok = true;
	else method_ok = false;
	err(method_ok, "method is not supported for this adapter");
	err(oneof(httpv, ["auto", "1.1", "2"]), "httpVersion must be auto, 1.1 or 2");
	let expected_ok = true;
	if (type(expected) != "array" || length(expected) > 8) expected_ok = false;
	else for (let x in expected) if (!status_entry_ok(x)) expected_ok = false;
	if (!expected_ok) err(false, "expectedStatus contains an invalid status or range");
	else if (length(expected) == 0 && oneof(adapter, ["http", "https", "ws", "wss", "grpc", "grpcs"]))
		err(false, "expectedStatus must contain at least one status or range");
	err(length(ctp_raw) <= 64 && printable(ctp_raw), "expectContentTypePrefix is invalid");
	if (timeout != null)
		err(j.is_num(timeout) && is_intlike_num(timeout) && timeout >= 1 && timeout <= 30, "timeoutSec must be an integer between 1 and 30");
	if (sni_raw != "")
		err(hostname_ok(sni_raw) && !ipv4_ok(sni_raw), "sni must be a valid DNS hostname");
	if (type(headers) == "object") {
		let hok = length(keys(headers)) <= 16;
		if (hok) {
			for (let k in keys(headers)) {
				if (!header_name_ok(k)) hok = false;
				let val = headers[k];
				if (!printable(val) || length(val) > 512) hok = false;
			}
		}
		err(hok, "headers contain a forbidden name or invalid value");
	} else {
		err(false, "headers must be an object");
	}
	if (eh != null) {
		let eh_ok = type(eh) == "object";
		if (eh_ok) {
			let nm = to_str(coalesce(eh.name, ""));
			let ct = to_str(coalesce(eh.contains, ""));
			eh_ok = token(nm) && printable(ct);
		}
		err(eh_ok, "expectHeader requires a token name and printable contains");
	}
	let alpn_ok = true;
	for (let x in alpn) if (!oneof(x, ["h2", "http/1.1"])) alpn_ok = false;
	err(alpn_ok, "alpn may only contain h2 and http/1.1");
	err(subprotocol == "" || (length(subprotocol) <= 128 && printable(subprotocol)), "subprotocol is invalid");
	if (auth_mode == "none") {
		/* ok */
	} else if (auth_mode == "basic" || auth_mode == "digest") {
		let un = auth.username == null ? "" : auth.username;
		let pw = auth.password == null ? "" : auth.password;
		let aok = type(un) == "string" && length(un) >= 1 && length(un) <= 128 && printable(un) && index(un, ":") < 0 && type(pw) == "string" && printable(pw) && length(pw) <= 256;
		err(aok, "auth mode basic/digest requires username and printable password");
	} else {
		err(false, "auth mode basic/digest requires username and printable password");
	}
	err(length(name_raw) >= 1 && length(name_raw) <= 64 && printable(name_raw), "name is invalid");

	if (length(errors) > 0)
		return { ok: false, error: errors[0] };

	let expected_out = [];
	for (let x in expected) {
		if (type(x) == "string" && length(x) == 3 && all_digits(x))
			push(expected_out, int(x));
		else
			push(expected_out, x);
	}
	let eh_out = null;
	if (eh != null)
		eh_out = { name: to_str(eh.name), contains: to_str(coalesce(eh.contains, "")) };
	let sni_out = null;
	if (sni_raw != "")
		sni_out = sni_raw;
	else if (hostname_ok(host) && !ipv4_ok(host) && !ipv6_shape(host))
		sni_out = host;
	let alpn_out = unique_sorted(alpn);
	let sub_out = subprotocol == "" ? null : subprotocol;
	let auth_out;
	if (auth_mode == "none")
		auth_out = { mode: "none" };
	else
		auth_out = { mode: auth_mode, username: auth.username, password: auth.password == null ? "" : auth.password };
	let level;
	if (adapter == "tcp") level = "tcp";
	else if (adapter == "tls") level = "tls";
	else if (adapter == "ws" || adapter == "wss") level = "ws-upgrade";
	else if (adapter == "grpc" || adapter == "grpcs") level = "grpc-h2";
	else level = "http-status";
	let target = {
		id: type(t.id) == "string" ? t.id : "",
		name: name_raw,
		enabled: enabled,
		host: host,
		port: port,
		adapter: adapter,
		ipFamily: family,
		path: path,
		method: method == "" ? null : method,
		httpVersion: (adapter == "http" || adapter == "https") ? httpv : null,
		expectedStatus: expected_out,
		expectContentTypePrefix: ctp_raw == "" ? null : ctp_raw,
		expectHeader: eh_out,
		headers: headers,
		sni: sni_out,
		alpn: alpn_out,
		timeoutSec: timeout,
		dnsAnchor: dns_anchor,
		subprotocol: sub_out,
		auth: auth_out,
		validationLevel: level
	};
	return { ok: true, target: target };
};
