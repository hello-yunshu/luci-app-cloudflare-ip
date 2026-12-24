// Direct-path nftables ruleset compiler, ported from the legacy JSON tool program that used
// to live in direct-path.sh (`cfip_dp_compile_program`). The legacy JSON tool semantics are
// kept field-for-field: see tests/measurement-direct-path.sh for the contract
// and tests/fixtures/measurement-direct-path for real `nft -j list ruleset`
// snapshots.
//
// The walker consumes the flat TSV this module emits:
//   C <family> <table> <chain> <output?> <prio> <policy>
//   R <fam> <family> <table> <chain> <appl> <conds> <verdict> <marks>
import * as j from "./cfip-json.uc";

function is_num(v) { return j.is_num(v); };

function lower_ascii(s) {
	let out = "";
	for (let i = 0; i < length(s); i++) {
		let c = ord(substr(s, i, 1));
		out += (c >= 65 && c <= 90) ? chr(c + 32) : substr(s, i, 1);
	}
	return out;
};

function digits(s) {
	if (!j.is_str(s)) return false;
	if (length(s) == 0) return false;
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		if (c < 48 || c > 57) return false;
	}
	return true;
};

function all_true(arr) {
	if (!j.is_arr(arr)) return false;
	for (let x in arr) if (x != true) return false;
	return true;
};

function any_true(arr) {
	if (!j.is_arr(arr)) return false;
	for (let x in arr) if (x == true) return true;
	return false;
};

function num_or_null(v) {
	if (is_num(v)) return v;
	if (j.is_str(v) && digits(v)) return int(v);
	return null;
};

function equality_op(op) { return op == "==" || op == "!="; };

// ---- Port matching ---------------------------------------------------------

function port_has(rt, target) {
	if (is_num(rt)) return rt == target;
	if (j.is_str(rt)) {
		if (digits(rt)) return int(rt) == target;
		let named = {
			"https": 443, "http": 80, "domain": 53, "dns": 53, "ssh": 22, "smtp": 25
		};
		if (exists(named, rt)) return named[rt] == target;
		return null;
	}
	if (j.is_obj(rt) && j.is_arr(rt.set)) {
		let known = true, hit = false;
		for (let p in rt.set) {
			let v = port_has(p, target);
			if (v == null) known = false;
			else if (v) hit = true;
		}
		return known ? hit : null;
	}
	if (j.is_obj(rt) && j.is_arr(rt.range) && length(rt.range) == 2
		&& is_num(rt.range[0]) && is_num(rt.range[1])) {
		return rt.range[0] <= target && target <= rt.range[1];
	}
	return null;
};

// ---- IPv4 parsing ----------------------------------------------------------

function v4num(addr) {
	if (!j.is_str(addr)) return null;
	let p = split(addr, ".");
	if (length(p) != 4) return null;
	for (let x in p) if (!digits(x)) return null;
	return int(p[0]) * 16777216 + int(p[1]) * 65536 + int(p[2]) * 256 + int(p[3]);
};

function pow2(n) {
	let r = 1;
	for (let i = 0; i < n; i++) r = r * 2;
	return r;
};

function v4_in(ip, cidr) {
	if (!j.is_str(cidr)) return false;
	let c = split(cidr, "/");
	let bits = length(c) > 1 ? int(c[1]) : 32;
	let net = v4num(c[0]);
	if (net == null || ip == null || bits < 0 || bits > 32) return false;
	let block = bits == 0 ? 4294967296 : pow2(32 - bits);
	return int(net / block) == int(ip / block);
};

function v4spec(v) {
	let raw = "";
	if (j.is_str(v)) raw = v;
	else if (j.is_obj(v) && j.is_obj(v.prefix))
		raw = "" + v.prefix.addr + "/" + v.prefix.len;
	else return null;
	let parts = split(raw, "/");
	if (length(parts) < 1 || length(parts) > 2) return null;
	let oct = split(parts[0], ".");
	if (length(oct) != 4) return null;
	for (let x in oct) {
		if (!digits(x)) return null;
		if (int(x) > 255) return null;
	}
	if (length(parts) == 2 && (!digits(parts[1]) || int(parts[1]) > 32)) return null;
	return raw;
};

function specs(v) {
	let list = j.is_obj(v) && j.is_arr(v.set) ? v.set : [v];
	let out = [];
	for (let x in list) {
		let s = v4spec(x);
		if (s == null) return [];
		push(out, s);
	}
	return out;
};

// ---- IPv6 parsing -----------------------------------------------------------

function ishexgrp(s) {
	if (!j.is_str(s) || length(s) < 1 || length(s) > 4) return false;
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		let ok = (c >= 48 && c <= 57) || (c >= 97 && c <= 102);
		if (!ok) return false;
	}
	return true;
};

function pad4(g) {
	let p = "0000" + g;
	return substr(p, length(p) - 4, 4);
};

function v6hex(addr) {
	if (!j.is_str(addr)) return null;
	let s = lower_ascii(addr);
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		let ok = (c >= 48 && c <= 57) || (c >= 97 && c <= 102) || c == 58;
		if (!ok) return null;
	}
	let dc = split(s, "::");
	if (length(dc) == 1) {
		let g = split(s, ":");
		if (length(g) != 8) return null;
		for (let x in g) if (!ishexgrp(x)) return null;
		let out = [];
		for (let x in g) push(out, pad4(x));
		return join("", out);
	}
	if (length(dc) == 2) {
		let l = dc[0] == "" ? [] : split(dc[0], ":");
		let r = dc[1] == "" ? [] : split(dc[1], ":");
		if (length(l) + length(r) >= 8) return null;
		let g = [];
		for (let x in l) push(g, x);
		for (let i = 0; i < 8 - length(l) - length(r); i++) push(g, "0");
		for (let x in r) push(g, x);
		for (let x in g) if (!ishexgrp(x)) return null;
		let out = [];
		for (let x in g) push(out, pad4(x));
		return join("", out);
	}
	return null;
};

const HEX_BITS = {
	"0": "0000", "1": "0001", "2": "0010", "3": "0011", "4": "0100", "5": "0101",
	"6": "0110", "7": "0111", "8": "1000", "9": "1001", "a": "1010", "b": "1011",
	"c": "1100", "d": "1101", "e": "1110", "f": "1111"
};

function hexbits(hex) {
	let out = [];
	for (let i = 0; i < length(hex); i++) push(out, HEX_BITS[substr(hex, i, 1)]);
	return join("", out);
};

function v6spec(v) {
	let raw = "";
	if (j.is_str(v)) raw = v;
	else if (j.is_obj(v) && j.is_obj(v.prefix))
		raw = "" + v.prefix.addr + "/" + v.prefix.len;
	else return null;
	let parts = split(raw, "/");
	if (length(parts) < 1 || length(parts) > 2) return null;
	let h = v6hex(parts[0]);
	let ps = length(parts) > 1 ? parts[1] : "128";
	if (h == null || !digits(ps) || int(ps) > 128) return null;
	return { bits: h, len: int(ps) };
};

function v6specs(v) {
	let list = j.is_obj(v) && j.is_arr(v.set) ? v.set : [v];
	let out = [];
	for (let x in list) {
		let s = v6spec(x);
		if (s == null) return [];
		push(out, s);
	}
	return out;
};

function v6_in(h, spec) {
	return substr(hexbits(h), 0, spec.len) == substr(hexbits(spec.bits), 0, spec.len);
};

// ---- Condition tokens --------------------------------------------------------

function numset(v) {
	if (is_num(v)) return [v];
	if (j.is_str(v)) return digits(v) ? [int(v)] : [];
	if (j.is_obj(v) && j.is_arr(v.set) && length(v.set) > 0) {
		let ok = true;
		for (let x in v.set) {
			if (!(is_num(x) || (j.is_str(x) && digits(x)))) { ok = false; break; }
		}
		if (!ok) return [];
		let out = [];
		for (let x in v.set) push(out, num_or_null(x));
		return out;
	}
	return [];
};

function cond_token(c) {
	if (c.k == "g" || c.k == "u") {
		let s = numset(c.v);
		if (length(s) == 0) return "?";
		let vals = [];
		for (let x in s) push(vals, "" + x);
		return c.k + ":" + (c.op == "!=" ? "!=" : "=") + ":" + join("|", vals);
	}
	if (c.k == "m") {
		if (is_num(c.mask) && is_num(c.v))
			return "mm:" + (c.op == "!=" ? "!=" : "=") + ":" + c.mask + "/" + c.v;
		let s = numset(c.v);
		if (length(s) == 0) return "?";
		let vals = [];
		for (let x in s) push(vals, "" + x);
		return "m:" + (c.op == "!=" ? "!=" : "=") + ":" + join("|", vals);
	}
	return "?";
};

function cand_in_group(c, g) {
	if (g.fam == "6") {
		let h = v6hex(c);
		if (h == null) return false;
		let hit = false;
		for (let spec in g.specs) if (v6_in(h, spec)) { hit = true; break; }
		return g.neg ? !hit : hit;
	}
	let ip = v4num(c);
	if (ip == null) return false;
	let hit = false;
	for (let cidr in g.specs) if (v4_in(ip, cidr)) { hit = true; break; }
	return g.neg ? !hit : hit;
};

// ---- Rule scanning -----------------------------------------------------------

function push_cond(st, k, op, rt, mask) {
	st.conds[length(st.conds)] = { k: k, op: op, v: rt, mask: mask };
};

function push_mark(st, rt, mask) {
	if (is_num(rt)) st.marks[length(st.marks)] = { value: rt, mask: mask };
};

function scan_match(st, m, proto, port) {
	let l = exists(m, "left") && m.left != null ? m.left : {};
	let rt = exists(m, "right") ? m.right : null;
	let op = m.op;

	if (j.is_obj(l) && j.is_obj(l.meta)) {
		let k = l.meta.key;
		if (k == "skgid" || k == "skuid" || k == "mark") {
			if (!equality_op(op)) { st.unknown = true; return; }
			let kk = k == "skgid" ? "g" : (k == "skuid" ? "u" : "m");
			push_cond(st, kk, op, rt, null);
			if (k == "mark" && op == "==") push_mark(st, rt, 4294967295);
			return;
		}
		if (k == "skgid" || k == "skuid" || k == "mark") { st.unknown = true; return; }
		if (k == "l4proto") {
			if (!equality_op(op) || !j.is_str(rt)) { st.unknown = true; return; }
			let down = lower_ascii(rt);
			if ((down == proto && op == "==") || (down != proto && op == "!=")) return;
			if ((down == proto && op == "!=") || (down != proto && op == "==")) { st.appl = "no"; return; }
			st.unknown = true; return;
		}
		if (k == "nfproto") {
			if (!equality_op(op)) { st.unknown = true; return; }
			let s = "" + rt;
			if (s == "ipv4" || s == "2") { st.fam = op == "==" ? "4" : "6"; return; }
			if (s == "ipv6" || s == "10") { st.fam = op == "==" ? "6" : "4"; return; }
			st.unknown = true; return;
		}
		st.unknown = true; return;
	}

	if (j.is_obj(l) && j.is_obj(l.ct) && l.ct.key == "state") {
		if ((op == "==" || op == "in") && rt == "invalid") st.appl = "no";
		else st.unknown = true;
		return;
	}

	if (j.is_arr(l["&"]) && length(l["&"]) >= 2
		&& j.is_obj(l["&"][0]) && j.is_obj(l["&"][0].meta)
		&& l["&"][0].meta.key == "mark" && is_num(l["&"][1])) {
		if (!equality_op(op)) { st.unknown = true; return; }
		push_cond(st, "m", op, rt, l["&"][1]);
		if (op == "==") push_mark(st, rt, l["&"][1]);
		return;
	}

	if (j.is_obj(l) && j.is_obj(l.payload)) {
		let p = l.payload;
		if (!equality_op(op)) { st.unknown = true; return; }
		if (exists(p, "protocol") && (p.protocol == "tcp" || p.protocol == "udp"
			|| p.protocol == "sctp" || p.protocol == "dccp") && lower_ascii(p.protocol) != proto) {
			if (op == "==") st.appl = "no"; else st.unknown = true;
			return;
		}
		if (p.protocol == "ip" && p.field == "daddr") {
			st.fam = "4";
			let s = specs(rt);
			if (length(s) > 0)
				st.daddr_groups[length(st.daddr_groups)] = { fam: "4", specs: s, neg: op == "!=" };
			else st.unknown = true;
			return;
		}
		if (p.protocol == "ip6" && p.field == "daddr") {
			st.fam = "6";
			let s = v6specs(rt);
			if (length(s) > 0)
				st.daddr_groups[length(st.daddr_groups)] = { fam: "6", specs: s, neg: op == "!=" };
			else st.unknown = true;
			return;
		}
		if (p.field == "sport") { st.unknown = true; return; }
		if (p.field == "dport") {
			let hit = port_has(rt, port);
			if (hit == null) { st.unknown = true; return; }
			if (op == "==" && hit) return;
			if (op == "==") { st.appl = "no"; return; }
			if (hit) { st.appl = "no"; return; }
			return;
		}
		st.unknown = true; return;
	}

	st.unknown = true;
};

function scan_vmap(st, e) {
	let entries = j.is_obj(e.vmap) && j.is_obj(e.vmap.data) && j.is_arr(e.vmap.data.set)
		? e.vmap.data.set : [];
	let key_is_ct_state = j.is_obj(e.vmap) && j.is_obj(e.vmap.key)
		&& j.is_obj(e.vmap.key.ct) && e.vmap.key.ct.key == "state";
	let vm = [];
	for (let ent in entries) {
		if (key_is_ct_state && j.is_arr(ent) && length(ent) == 2
			&& ent[0] == "invalid" && j.is_obj(ent[1]) && exists(ent[1], "drop"))
			continue;
		push(vm, ent[1]);
	}
	if (length(entries) == 0) { st.verdict = "bad"; return; }
	if (length(vm) == 0) return;
	let inter = false, drop = false, all_acc = true;
	for (let v in vm) {
		if (v == null) { all_acc = false; continue; }
		if (exists(v, "redirect") || exists(v, "dnat") || exists(v, "tproxy")
			|| exists(v, "masquerade") || exists(v, "dup") || exists(v, "fwd") || exists(v, "queue"))
			inter = true;
		if (exists(v, "drop") || exists(v, "reject")) drop = true;
		if (!exists(v, "accept")) all_acc = false;
	}
	if (inter) { st.verdict = "int"; return; }
	if (drop) { st.verdict = "drop"; return; }
	if (all_acc) return;
	st.verdict = "bad";
};

function rule_scan(expr, cands, known, proto, port) {
	let st = { fam: "", appl: "yes", conds: [], marks: [], unknown: false,
		verdict: "none", daddr_groups: [] };
	let es = j.is_arr(expr) ? expr : [];

	for (let e in es) {
		if (exists(e, "match")) { scan_match(st, e.match, proto, port); continue; }
		if (exists(e, "return")) { if (st.verdict == "none") st.verdict = "ret"; continue; }
		if (exists(e, "accept")) { if (st.verdict == "none") st.verdict = "acc"; continue; }
		if (exists(e, "drop") || exists(e, "reject")) { st.verdict = "drop"; continue; }
		if (exists(e, "jump")) { st.verdict = "jump:" + e.jump.target; continue; }
		if (exists(e, "goto")) { st.verdict = "goto:" + e.goto.target; continue; }
		if (exists(e, "redirect") || exists(e, "dnat") || exists(e, "tproxy")
			|| exists(e, "masquerade") || exists(e, "dup") || exists(e, "fwd") || exists(e, "queue")) {
			st.verdict = "int"; continue;
		}
		if (exists(e, "vmap")) { scan_vmap(st, e); continue; }
		if (exists(e, "meta")) {
			if (j.is_obj(e.meta) && e.meta.key == "mark" && is_num(e.meta.value))
				st.verdict = "mark:" + e.meta.value;
			else if (j.is_obj(e.meta) && e.meta.key == "mark") st.verdict = "bad";
			else st.unknown = true;
			continue;
		}
		if (exists(e, "mangle")) {
			if (j.is_obj(e.mangle) && j.is_obj(e.mangle.key) && j.is_obj(e.mangle.key.meta)
				&& e.mangle.key.meta.key == "mark" && is_num(e.mangle.value))
				st.verdict = "mark:" + e.mangle.value;
			else st.verdict = "bad";
			continue;
		}
		if (exists(e, "counter") || exists(e, "log")) continue;
		st.verdict = "bad";
	}

	let appl = st.appl;
	if (appl == "yes" && length(st.daddr_groups) > 0) {
		if (!known) {
			appl = "deferred";
		} else {
			if (length(cands) == 0) {
				appl = "yes";
			} else {
				let hits = 0;
				for (let c in cands) {
					let ok = true;
					for (let g in st.daddr_groups) if (!cand_in_group(c, g)) { ok = false; break; }
					if (ok) hits++;
				}
				if (hits == 0) appl = "no";
				else if (hits == length(cands)) appl = "yes";
				else appl = "partial";
			}
		}
	}

	let tokens = [];
	for (let c in st.conds) push(tokens, cond_token(c));
	if (st.unknown) push(tokens, "?");
	let jparts = [];
	for (let t in tokens) if (t != "") push(jparts, t);
	let conds = join(",", jparts);
	if (conds == "") conds = "-";

	let mark_seen = {}, mark_list = [];
	for (let m in st.marks) {
		let key = m.mask + "/" + m.value;
		if (exists(mark_seen, key)) continue;
		mark_seen[key] = true;
		push(mark_list, key);
	}
	let marks = join(",", mark_list);

	return [st.fam, appl, conds, st.verdict, marks];
};

// Compile one nftables JSON snapshot into the flat TSV the walker consumes.
export function compile(program, cands, known, proto, port) {
	let out = [];
	if (program == null || !j.is_obj(program) || !exists(program, "nftables")) return out;
	let all = j.is_arr(program.nftables) ? program.nftables : [];
	let chains = [];
	for (let obj in all) if (j.is_obj(obj) && exists(obj, "chain")) push(chains, obj.chain);

	for (let c in chains) {
		let ch = c;
		let hook = exists(ch, "hook") && ch.hook == "output" ? "1" : "0";
		let prio = exists(ch, "prio") && ch.prio != null ? "" + ch.prio : "0";
		let policy = exists(ch, "policy") && ch.policy != null ? ch.policy : "accept";
		push(out, join("\t", [
			"C",
			exists(ch, "family") ? "" + ch.family : "",
			exists(ch, "table") ? "" + ch.table : "",
			exists(ch, "name") ? "" + ch.name : "",
			hook, prio, policy
		]));
	}

	for (let obj in all) {
		if (!j.is_obj(obj) || !exists(obj, "rule")) continue;
		let rule = obj.rule;
		let fam = exists(rule, "family") ? "" + rule.family : "";
		let s = rule_scan(rule.expr, cands, known, proto, port);
		let out_fam = fam == "ip" ? "4" : (fam == "ip6" ? "6" : s[0]);
		push(out, join("\t", [
			"R", out_fam, fam,
			exists(rule, "table") ? "" + rule.table : "",
			exists(rule, "chain") ? "" + rule.chain : "",
			s[1], s[2], s[3], s[4]
		]));
	}

	return out;
};
