// Source-engine specific runtime commands (migrated from source.sh).
import * as j from "./cfip-json.uc";
import * as c from "./cfip-runtime-common.uc";

let fs = require("fs");

function load(arg) { return c.load_input(arg); }

function champion_record(r) {
	return { ip: r.ip, family: r.family, origin: "history", sources: ["local-history"], sourceClass: "history", sourceCount: 0, stale: false };
}

function find_by_id(arr, id) {
	if (j.jtype(arr) != "array") return null;
	for (let x in arr) if (x != null && "" + x.id == id) return x;
	return null;
};

function rank_of(sourceClass, p) {
	if (sourceClass == "official") return p.official;
	if (sourceClass == "carrier") return p.carrier;
	if (sourceClass == "measured") return p.measured;
	return p.community;
};

export function cli(argv) {
	let cmd = length(argv) > 0 ? argv[0] : "";
	let rest = slice(argv, 1, length(argv));

	if (cmd == "policy-valid") {
		let id = rest[0];
		let reg = load(null);
		exit(find_by_id(reg, id) != null ? 0 : 1);
	}

	if (cmd == "policy-json") {
		let reg = load(null);
		let requested = getenv("CFIP_SOURCE_POLICY");
		let effective = getenv("CFIP_SOURCE_POLICY_EFFECTIVE");
		if (effective == null) effective = requested;
		j.emit({ requested: requested == null ? "" : requested, effective: effective == null ? "" : effective, registry: reg == null ? [] : reg, deterministic: true });
		exit(0);
	}

	if (cmd == "policy-order") {
		let ids_arg = rest[0] == null ? "" : rest[0];
		let sources_raw = rest[1];
		let reg = load(null);
		let sources;
		try { sources = json(sources_raw); } catch (e) { sources = []; }
		let policy = getenv("CFIP_SOURCE_POLICY_EFFECTIVE");
		if (policy == null || policy == "") policy = getenv("CFIP_SOURCE_POLICY");
		if (policy == null) policy = "balanced";
		let p = find_by_id(reg, policy);
		if (p == null) p = reg != null && length(reg) > 0 ? reg[0] : { official: 0.5, community: 0.3, carrier: 0.1, measured: 0.1 };
		let id_list = [];
		for (let x in split(ids_arg, " ")) if (length(x) > 0) push(id_list, x);
		let ranked = [];
		for (let i = 0; i < length(id_list); i++) {
			let id = id_list[i];
			let src = find_by_id(sources, id);
			let sc = src == null ? "community" : (src.sourceClass == null ? "community" : src.sourceClass);
			push(ranked, { id: id, index: i, sourceClass: sc, rank: rank_of(sc, p) });
		}
		ranked = c.sort_cmp(ranked, function(a, b) {
			if (a.rank != b.rank) return a.rank < b.rank ? 1 : -1;
			return a.index - b.index;
		});
		let out = [];
		for (let x in ranked) push(out, x.id);
		printf("%s", join(" ", out));
		exit(0);
	}

	if (cmd == "builtin-source") {
		let id = rest[0];
		let reg = load(null);
		let m = find_by_id(reg, id);
		if (m == null) exit(0);
		j.emit(m);
		exit(0);
	}

	if (cmd == "parse-final") {
		let parsed = int(rest[0]);
		let rejected = int(rest[1]);
		let records = [];
		for (let i = 2; i < length(rest); i++) {
			let f = split(rest[i], "|");
			push(records, {
				kind: f[0],
				value: f[1],
				family: f[2],
				sourceId: f[3],
				sourceClass: f[4],
				stale: f[5] == "true"
			});
		}
		j.emit({ records: records, parsedCount: parsed, rejectedCount: rejected });
		exit(0);
	}

	if (cmd == "meta-write") {
		let now = time();
		let interval_raw = getenv("CFIP_MW_INTERVAL");
		let interval = interval_raw == null || interval_raw == "" ? null : json(interval_raw);
		let last_raw = getenv("CFIP_MW_LASTSUCCESS");
		let last_success = last_raw == null || last_raw == "" ? null : json(last_raw);
		let success = c.to_bool(getenv("CFIP_MW_SUCCESS"));
		let stale = c.to_bool(getenv("CFIP_MW_STALE"));
		let from_cache = c.to_bool(getenv("CFIP_MW_FROMCACHE"));
		let parsed = int(getenv("CFIP_MW_PARSED") || "0");
		let rejected = int(getenv("CFIP_MW_REJECTED") || "0");
		let error = getenv("CFIP_MW_ERROR");
		let hash = getenv("CFIP_MW_HASH");
		let cache_error = getenv("CFIP_MW_CACHEERROR");
		let id = getenv("CFIP_MW_ID");
		let last_at;
		if (last_success != null) last_at = last_success;
		else if (success && hash != null && hash != "") last_at = int(now);
		else last_at = null;
		let due;
		if (interval == null) due = null;
		else if (stale || !success) due = now + 3600;
		else due = (last_at == null ? now : last_at) + interval;
		j.emit({
			schemaVersion: 1,
			id: id == null ? "" : id,
			success: success,
			stale: stale,
			fromCache: from_cache,
			parsedCount: parsed,
			rejectedCount: rejected,
			lastError: error == null || error == "" ? null : error,
			cacheError: cache_error == null || cache_error == "" ? null : cache_error,
			contentHash: hash == null || hash == "" ? null : hash,
			lastSuccessAt: last_at,
			observedAt: int(now),
			refreshInterval: interval,
			refreshDueAt: due
		});
		exit(0);
	}

	// Predicate: cached bundle still matches the expected source identity and age.
	if (cmd == "cache-valid") {
		let marker = rest[0];
		let id = rest[1], url = rest[2], parser = rest[3], family = rest[4];
		let sc = rest[5], hash = rest[6], age = int(rest[7]);
		let v = load(marker);
		let now = time();
		if (v == null || v.schemaVersion != 2) exit(1);
		if ("" + v.id != id || "" + v.url != url || "" + v.parser != parser || "" + v.family != family || "" + v.sourceClass != sc || "" + v.contentHash != hash) exit(1);
		if (!j.is_num(v.lastSuccessAt)) exit(1);
		if (v.lastSuccessAt > now + 60 || v.lastSuccessAt < now - age) exit(1);
		exit(0);
	}

	if (cmd == "cache-publish") {
		let content_file = rest[0], id = rest[1], hash = rest[2], url = rest[3];
		let parser = rest[4], family = rest[5], sc = rest[6], parsed = int(rest[7]), rejected = int(rest[8]);
		let content = fs.readfile(content_file);
		if (content == null) content = "";
		j.emit({ schemaVersion: 2, id: id, url: url, parser: parser, family: family, sourceClass: sc, contentHash: hash, parsedCount: parsed, rejectedCount: rejected, lastSuccessAt: int(time()), content: content });
		exit(0);
	}

	if (cmd == "content") {
		let v = load(rest[0]);
		printf("%s", v == null || v.content == null ? "" : v.content);
		exit(0);
	}

	if (cmd == "strip-content") {
		let v = load(rest[0]);
		if (v != null) delete(v.content);
		j.emit(v == null ? {} : v);
		exit(0);
	}

	if (cmd == "refresh-due") {
		let v = load(rest[0]);
		let now = time();
		if (v == null || !j.is_num(v.refreshDueAt)) exit(1);
		exit(v.refreshDueAt > now && v.refreshDueAt <= now + 43260 ? 0 : 1);
	}

	if (cmd == "fresh") {
		let ttl = int(rest[1]);
		let v = load(rest[0]);
		if (v == null || !j.is_num(v.lastSuccessAt)) exit(1);
		exit(time() - v.lastSuccessAt < ttl ? 0 : 1);
	}

	if (cmd == "tsv") {
		let v = load(rest[0]);
		if (j.jtype(v) != "array" || length(v) == 0) exit(0);
		let lines = [];
		for (let x in v) if (x != null && x.ip != null) push(lines, x.ip + "\t" + (x.family == null ? "" : x.family));
		printf("%s\n", join("\n", lines));
		exit(0);
	}

	if (cmd == "history-pool") {
		let cutoff = int(rest[0]);
		let raw = rest[1] != null && fs.stat(rest[1]) != null ? fs.readfile(rest[1]) : fs.stdin.read("all");
		if (raw == null) raw = "";
		let by_ip = {};
		let names = [];
		for (let line in split(raw, "\n")) {
			line = line == null ? "" : trim(line);
			if (line == "") continue;
			let r;
			try { r = json(line); } catch (e) { continue; }
			if (r == null || r.result != "success") continue;
			let t = j.is_num(r.time) ? r.time : 0;
			let ips = r.bestIps;
			if (j.jtype(ips) != "array") continue;
			for (let ip in ips) {
				if (!j.is_num(t) || t < cutoff) continue;
				if (!exists(by_ip, ip)) { by_ip[ip] = { wins: 0, lastSeen: t }; push(names, ip); }
				by_ip[ip].wins++;
				if (t > by_ip[ip].lastSeen) by_ip[ip].lastSeen = t;
			}
		}
		let out = [];
		for (let ip in names) {
			let g = by_ip[ip];
			push(out, { ip: ip, wins: g.wins, lastSeen: g.lastSeen, family: index(ip, ":") >= 0 ? "ipv6" : "ipv4" });
		}
		out = c.sort_cmp(out, function(a, b) {
			if (b.wins != a.wins) return b.wins > a.wins ? -1 : 1;
			if (b.lastSeen != a.lastSeen) return b.lastSeen > a.lastSeen ? -1 : 1;
			return a.ip < b.ip ? -1 : a.ip > b.ip ? 1 : 0;
		});
		j.emit(out);
		exit(0);
	}

	if (cmd == "community-pool") {
		let recs = load(rest[0]); let fam = rest[1];
		let matched = [];
		if (j.jtype(recs) == "array") for (let r in recs)
			if (r != null && r.kind == "ip" && "" + r.family == fam && r.sourceClass != "official") push(matched, r);
		let groups = {}, order = [];
		for (let r in matched) {
			let k = "" + r.value;
			if (!exists(groups, k)) { groups[k] = []; push(order, k); }
			push(groups[k], r);
		}
		let out = [];
		for (let k in order) {
			let g = groups[k];
			let srcIds = [], seenId = {}, classes = [], seenCls = {}, allStale = true;
			for (let r in g) {
				if (!exists(seenId, r.sourceId)) { seenId[r.sourceId] = true; push(srcIds, r.sourceId); }
				if (!exists(seenCls, r.sourceClass)) { seenCls[r.sourceClass] = true; push(classes, r.sourceClass); }
				if (r.stale != true) allStale = false;
			}
			push(out, { ip: g[0].value, family: g[0].family, origin: "community", sources: srcIds, sourceClass: join(",", classes), sourceCount: length(srcIds), stale: allStale });
		}
		out = c.sort_cmp(out, function(a, b) {
			if (a.stale != b.stale) return a.stale ? 1 : -1;
			if (a.sourceCount != b.sourceCount) return b.sourceCount - a.sourceCount;
			return a.ip < b.ip ? -1 : a.ip > b.ip ? 1 : 0;
		});
		j.emit(out); exit(0);
	}

	if (cmd == "cidr-ranges") {
		let recs = load(rest[0]); let fam = rest[1]; let seen = {}, out = [];
		if (j.jtype(recs) == "array") for (let r in recs)
			if (r != null && r.kind == "cidr" && "" + r.family == fam && !exists(seen, r.value)) { seen[r.value] = true; push(out, r); }
		j.emit(out); exit(0);
	}

	if (cmd == "history-champions") {
		let v = load(rest[0]); let n = int(rest[1] == null ? 0 : rest[1]); let out = [];
		if (j.jtype(v) == "array") for (let x in v) push(out, champion_record(x));
		j.emit(slice(out, 0, n)); exit(0);
	}

	if (cmd == "history-records") {
		let v = load(rest[0]); let fam = rest[1]; let out = [];
		if (j.jtype(v) == "array") for (let x in v) if (x != null && "" + x.family == fam) push(out, champion_record(x));
		j.emit(out); exit(0);
	}

	if (cmd == "cidr-class") {
		let recs = load(rest[0]); let cidr = rest[1]; let cls = "unknown";
		if (j.jtype(recs) == "array") for (let r in recs)
			if (r != null && r.kind == "cidr" && "" + r.value == cidr) { cls = "" + r.sourceClass; break; }
		printf("%s", cls); exit(0);
	}

	if (cmd == "has-official-cidr") {
		let recs = load(rest[0]); let fam = rest[1]; let ok = false;
		if (j.jtype(recs) == "array") for (let r in recs)
			if (r != null && r.kind == "cidr" && "" + r.family == fam && r.sourceClass == "official") { ok = true; break; }
		exit(ok ? 0 : 1);
	}

	if (cmd == "push-range") {
		let sel = load(rest[0]); let ip = rest[1], fam = rest[2], cidr = rest[3], cls = rest[4];
		if (j.jtype(sel) != "array") sel = [];
		push(sel, { ip: ip, family: fam, origin: "range-explore", sources: ["cidr:" + cidr], sourceClass: cls, sourceCount: 0, stale: false });
		j.emit(sel); exit(0);
	}

	if (cmd == "content-string") {
		let v = load(rest[0]);
		exit(v != null && j.is_str(v.content) ? 0 : 1);
	}

	return null;
};
