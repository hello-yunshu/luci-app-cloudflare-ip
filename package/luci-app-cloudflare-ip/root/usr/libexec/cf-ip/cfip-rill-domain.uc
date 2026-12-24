// Domain handlers for candidate-rill.sh (JSON mutations and projections that
// previously ran as legacy filters). All pure JSON transforms; I/O stays in shell.
import * as j from "./cfip-json.uc";
import * as r from "./cfip-rill-core.uc";
import * as ctx from "./cfip-rill-context.uc";

export function emit(v) { printf("%s\n", j.json_compact(v)); };

export function raw(v) {
	if (v == null) return "";
	if (j.is_bool(v)) return v ? "true" : "false";
	if (j.is_str(v)) return v;
	return j.json_compact(v);
};

export function arg_val(t, v) {
	if (t == "s") return v == null ? "" : v;
	if (t == "n") { let x = +v; return x; };
	if (t == "b") return v == "true";
	if (t == "now") return int(time());
	if (t == "null") return null;
	if (t == "j") { try { return json(v); } catch (e) { return null; } };
	return v;
};

// merge-obj <base|@stdin|{}> [key type value]...
export function merge_obj_args(args) {
	let base_arg = args[0] == null ? "{}" : args[0];
	let base;
	if (base_arg == "@stdin") base = r.read_input(null);
	else { try { base = json(base_arg); } catch (e) { base = null; } };
	if (!j.is_obj(base)) base = {};
	for (let i = 1; i + 2 < length(args) + 1 && i + 2 <= length(args); i += 3) {
		let k = args[i], t = args[i + 1], v = arg_val(t, args[i + 2]);
		base[k] = v;
	}
	return base;
};

export function arr_len(v) { return j.is_arr(v) ? length(v) : 0; };

export function cmp_scores(a, b) {
	let sa = a.score, sb = b.score;
	if (sa > sb) return -1;
	if (sa < sb) return 1;
	let ia = a.id == null ? "" : "" + a.id, ib = b.id == null ? "" : "" + b.id;
	return ia < ib ? -1 : ia > ib ? 1 : 0;
};

export function run(cmd, a, flags) {
	if (cmd == "merge-obj") {
		// usage: merge-obj <base|@stdin> key type value ...
		let base = a[0] == null ? "{}" : a[0];
		let doc = null;
		if (base == "@stdin") doc = r.read_input(null);
		else { try { doc = json(base); } catch (e) { doc = null; } };
		if (!j.is_obj(doc)) doc = {};
		for (let i = 1; i + 2 <= length(a); i += 3) {
			doc[a[i]] = arg_val(a[i + 1], a[i + 2]);
		}
		emit(doc);
		return 0;
	}
	if (cmd == "obj-or-nothing") {
		let v = r.read_input(a[0] == null || a[0] == "" ? null : a[0]);
		if (j.is_obj(v)) emit(v);
		return 0;
	}
	if (cmd == "state-generation2") {
		// state-generation2 <state-file> <name> <partition>
		let state = r.read_input(a[0]);
		let name = a[1] == null ? "cloudflare-ip" : a[1];
		let partition = a[2];
		let gen = null;
		if (j.is_obj(state) && j.is_arr(state.partitions)) {
			for (let p in state.partitions) {
				if (j.is_obj(p) && p.clientIdentityName == name && p.partitionKey == partition) {
					gen = j.is_obj(p.handlerSnapshot) ? p.handlerSnapshot.stateGeneration : null;
					break;
				}
			}
		}
		printf("%s\n", raw(j.is_num(gen) ? gen : 0));
		return 0;
	}
	if (cmd == "holdout-reset") {
		// holdout-reset <fingerprint> <lineage>
		emit({ schemaVersion: 1, contextFingerprint: a[0] == null ? "" : a[0],
			stateLineage: a[1] == null ? "" : a[1], assistedDisagreementCount: 0,
			lastDecisionId: null, updatedAt: int(time()) });
		return 0;
	}
	if (cmd == "measurement-context2") {
		// measurement-context2 <bypass> <proven> <authority> <targetIp>
		let bypass = a[0] == "true", proven = a[1] == "true", authority = a[2] == "true";
		let target = a[3] == null ? "" : a[3];
		let g = function(name, d) { let v = getenv(name); return v == null ? d : v; };
		let empty_null = function(v) { return v == "" ? null : v; };
		emit({
			bypassEnabled: bypass,
			authorityAvailable: authority,
			trustedDirect: bypass && proven,
			measurementClass: bypass ? "authoritative-direct" : "ordinary-unverified",
			probeGuard: empty_null(g("CFIP_PROBE_GUARD", "")),
			mode: empty_null(g("CFIP_DP_MODE", "")),
			uid: empty_null(g("CFIP_DP_UID", "")),
			gid: empty_null(g("CFIP_DP_GID", "")),
			mark: empty_null(g("CFIP_DP_MARK", "")),
			mask: empty_null(g("CFIP_DP_MASK", "")),
			pathFingerprint: empty_null(g("CFIP_MEASUREMENT_PATH_FINGERPRINT", g("CFIP_DP_FINGERPRINT", ""))),
			targetIps: target == "" ? [] : [target]
		});
		return 0;
	}
	if (cmd == "comparable-json") {
		// comparable-json <storedJson> <currentJson>
		let x, y;
		try { x = json(a[0]); } catch (e) { exit(1); };
		try { y = json(a[1]); } catch (e) { exit(1); };
		let ok = ctx.comparable(x, y);
		exit(ok ? 0 : 1);
	}
	if (cmd == "legacy-equivalent-json") {
		let m, c;
		try { m = json(a[0]); } catch (e) { exit(1); };
		try { c = json(a[1]); } catch (e) { exit(1); };
		exit(ctx.legacy_equivalent(m, c) ? 0 : 1);
	}
	if (cmd == "scope-json") {
		emit([{ ip: a[0], family: a[1] }]);
		return 0;
	}
	if (cmd == "censor-observation") {
		emit({ schemaVersion: 2, performed: false, feedbackEligible: false,
			observationUnavailable: true, censored: true,
			reason: a[0], candidateOutcome: "unknown", hostOutcome: "unknown",
			comparison: "unavailable", holdoutFailure: false, evaluationSource: null,
			observationKind: a[1] == null ? "shadow" : a[1], reward: null, rewardDelta: null });
		return 0;
	}
	if (cmd == "probe-record-valid") {
		let rec = r.read_input(null);
		let ok = j.is_obj(rec) && j.is_bool(rec.success);
		if (ok) {
			let ec = rec.errorClass;
			if (ec == null) ec = "none";
			ok = j.is_str(ec);
		}
		exit(ok ? 0 : 1);
	}
	if (cmd == "context-scope") {
		// context-scope <previousJson> <currentJson> : measurement_path/ip_type/protocol/colo/domains
		let prev, cur;
		try { prev = json(a[0]); } catch (e) { prev = {}; };
		try { cur = json(a[1]); } catch (e) { cur = {}; };
		if (!j.is_obj(prev)) prev = {};
		if (!j.is_obj(cur)) cur = {};
		let bdef = function(v) { return v == null ? true : v; };
		let out = "domains";
		if (bdef(prev.bypassProxyEnabled) != bdef(cur.bypassProxyEnabled)) out = "measurement_path";
		else if ((prev.ipType == null ? "" : prev.ipType) != (cur.ipType == null ? "" : cur.ipType)) out = "ip_type";
		else if ((prev.speedtestProtocol == null ? "" : prev.speedtestProtocol) != (cur.speedtestProtocol == null ? "" : cur.speedtestProtocol)) out = "protocol";
		else if ((prev.cfColoRestriction == null ? "" : prev.cfColoRestriction) != (cur.cfColoRestriction == null ? "" : cur.cfColoRestriction)) out = "colo";
		printf("%s\n", out);
		return 0;
	}
	if (cmd == "pending-context-changed") {
		// pending-context-changed <file> <at>
		let arr = r.read_input(a[0]);
		let at = j.is_num(a[1]) ? a[1] : int(a[1]);
		let out = [];
		if (j.is_arr(arr)) for (let it in arr) {
			if (j.is_obj(it)) { it.dueAt = 0; it.rejectedReason = "context_changed"; it.rejectedAt = at; }
			push(out, it);
		}
		emit(out);
		return 0;
	}
	if (cmd == "text-trim") {
		let s = r.read_input(null);
		if (!j.is_str(s)) s = raw(s);
		printf("%s\n", r.trim(s));
		return 0;
	}
	if (cmd == "path-type") {
		// path-type <path> <type> : stdin JSON
		let doc = r.read_input(null);
		let v = r.walk(doc, a[0]);
		let __jt = j.jtype(v);
		if (__jt == "int" || __jt == "double") __jt = "number";
		exit(__jt == a[1] ? 0 : 1);
	}
	if (cmd == "qual-downgrade") {
		let q; try { q = json(a[0]); } catch (e) { q = {}; };
		if (!j.is_obj(q)) q = {};
		let at = int(a[1]);
		q.state = a[4];
		q.qualificationRevalidationRequired = true;
		q.revalidationBaselineAt = at;
		q.revalidationCompletedAt = null;
		q.contextMigratedAt = at;
		q.contextMigration = { fromFingerprint: a[3], toFingerprint: a[2], reason: "bypass_field_added", at: at, reverification: "shadow" };
		emit(q);
		return 0;
	}
	if (cmd == "meta-context-init") {
		let m; try { m = json(a[0]); } catch (e) { m = {}; };
		if (!j.is_obj(m)) m = {};
		let c; try { c = json(a[2]); } catch (e) { c = {}; };
		m.contextSchemaVersion = int(a[3]);
		m.contextFingerprint = a[1];
		m.currentContextFingerprint = a[1];
		m.contextSummary = c;
		m.contextChanged = false;
		m.contextChangeScope = null;
		m.contextTransitionPending = false;
		emit(m);
		return 0;
	}
	if (cmd == "meta-migrate-v2") {
		let m; try { m = json(a[0]); } catch (e) { m = {}; };
		if (!j.is_obj(m)) m = {};
		let fp = a[1], prev = a[2];
		let c; try { c = json(a[3]); } catch (e) { c = {}; };
		let schema = int(a[4]), at = int(a[5]);
		let fromSchema = (m.contextSchemaVersion == null ? 1 : m.contextSchemaVersion);
		m.contextSchemaVersion = schema;
		m.contextFingerprint = fp;
		m.currentContextFingerprint = fp;
		m.contextSummary = c;
		m.previousContextFingerprint = prev;
		m.contextChanged = false;
		m.contextChangeScope = null;
		m.contextTransitionPending = false;
		m.contextMigrated = true;
		m.contextMigratedAt = at;
		m.contextMigration = {
			fromSchema: fromSchema, toSchema: schema, reason: "bypass_field_added",
			fromFingerprint: prev, toFingerprint: fp, at: at,
			retained: ["model","state","training_window","evaluation_window","history","prefix_history","colo_history","evidence","pending_feedback"],
			invalidated: ["assisted_qualification","guarded_qualification"],
			reverification: "shadow",
			recoveryCondition: "accepted_samples_and_comparable_evaluations_after_baseline"
		};
		emit(m);
		return 0;
	}
	if (cmd == "meta-current-update") {
		let m; try { m = json(a[0]); } catch (e) { m = {}; };
		if (!j.is_obj(m)) m = {};
		m.currentContextFingerprint = a[1];
		m.contextTransitionPending = false;
		emit(m);
		return 0;
	}
	if (cmd == "meta-context-changed") {
		let m; try { m = json(a[0]); } catch (e) { m = {}; };
		if (!j.is_obj(m)) m = {};
		let fp = a[1], prev = a[2], scope = a[3];
		let c; try { c = json(a[4]); } catch (e) { c = {}; };
		let schema = int(a[5]), at = int(a[6]);
		m.contextSchemaVersion = schema;
		m.contextFingerprint = fp;
		m.currentContextFingerprint = fp;
		m.contextSummary = c;
		m.previousContextFingerprint = prev;
		m.contextChanged = true;
		m.contextChangedAt = at;
		m.contextChangeScope = scope;
		m.contextTransitionPending = false;
		m.resetRequired = false;
		m.resetReason = "context_changed";
		m.contextMigrated = false;
		m.contextMigratedAt = null;
		m.contextMigration = null;
		emit(m);
		return 0;
	}
	if (cmd == "meta-reset-quarantine") {
		emit({ resetRequired: true, resetReason: a[0], migratedFrom: a[1],
			quarantinedState: true, featureSchemaVersion: int(a[2]), at: int(time()) });
		return 0;
	}
	if (cmd == "state-width") {
		// state-width <state-file> <name> <partition>
		let state = r.read_input(a[0]);
		let name = a[1], partition = a[2];
		if (!j.is_obj(state) || !j.is_arr(state.partitions)) { printf("0\n"); return 0; }
		let part = null;
		for (let p in state.partitions) {
			if (j.is_obj(p) && p.clientIdentityName == name && p.partitionKey == partition) { part = p; break; }
		}
		let fc = 0;
		if (j.is_obj(part) && j.is_obj(part.handlerSnapshot)) {
			let st = part.handlerSnapshot.state, raw = null;
			if (j.is_arr(st)) {
				raw = "";
				for (let c in st) if (j.is_num(c)) raw += chr(int(c));
			} else if (j.is_str(st)) raw = st;
			if (raw != null) {
				let decoded = null;
				try { decoded = json(raw); } catch (e) { decoded = null; }
				if (j.is_obj(decoded) && j.is_num(decoded.featureCount)) fc = decoded.featureCount;
			}
		}
		printf("%d\n", fc);
		return 0;
	}
	if (cmd == "state-valid") {
		// state-valid <state-file> <candidate-partition-key>
		let state = r.read_input(a[0]);
		let cand = a[1];
		let ok = j.is_obj(state) && state.formatVersion == 1 && j.is_arr(state.partitions) && length(state.partitions) > 0;
		if (ok) {
			for (let p in state.partitions) {
				if (!j.is_obj(p)) continue;
				let name = p.clientIdentityName == null ? "" : p.clientIdentityName;
				if (name == "cloudflare-ip" && p.partitionKey != cand) ok = false;
			}
		}
		exit(ok ? 0 : 1);
	}
	return null;
};
