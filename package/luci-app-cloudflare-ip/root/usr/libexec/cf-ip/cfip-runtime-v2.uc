// v2 orchestrator specific runtime commands (migrated from cf-ip-auto-v2).
import * as j from "./cfip-json.uc";
import * as c from "./cfip-runtime-common.uc";

let fs = require("fs");

function load(arg) { return c.load_input(arg); }

function starts(a, b) { return j.is_str(a) && index(a, b) == 0; }

function slice_arr(a, start, end) {
	let out = [];
	if (!j.is_arr(a)) return out;
	for (let i = start; i < end && i < length(a); i++) push(out, a[i]);
	return out;
}

function as_num(v) {
	if (v == null) return null;
	if (j.is_num(v)) return v;
	let n = +("" + v);
	return (n != n) ? null : n;
}

function num_or_raw(v) {
	let n = as_num(v);
	return n != null ? n : v;
}

function null_or(v) { return v == null || v == "" ? null : v; }

function iso8601(epoch) {
	let t = localtime(epoch == null ? time() : epoch);
	function p2(n) { return sprintf("%02d", n); }
	return sprintf("%04d-%s-%sT%s:%s:%sZ", t.year, p2(t.mon), p2(t.mday),
		p2(t.hour), p2(t.min), p2(t.sec));
}

// Parse an argv entry encoded "spec:value"; falls back to a plain string.
function scalar(spec, value) {
	if (spec == "n") return value == null || value == "" ? null : +value;
	if (spec == "b") return c.to_bool(value);
	if (spec == "j") {
		if (value == null || value == "") return null;
		try { return json(value); } catch (e) { return null; }
	}
	if (spec == "e") return value == null || value == "" ? null : value;
	return value == null ? "" : value;
}

// argv entries "key=spec:value"; returns { key: parsed }.
function parse_args(args, start) {
	let out = {};
	for (let i = start; i < length(args); i++) {
		let entry = args[i];
		let eq = index(entry, "=");
		if (eq < 0) continue;
		let key = substr(entry, 0, eq);
		let rest = substr(entry, eq + 1, length(entry) - eq - 1);
		let colon = index(rest, ":");
		if (colon > 0 && colon <= 2) {
			let spec = substr(rest, 0, colon);
			out[key] = scalar(spec, substr(rest, colon + 1, length(rest) - colon - 1));
		} else {
			out[key] = rest;
		}
	}
	return out;
}

function json_or_null(s) {
	if (s == null || s == "") return null;
	try { return json(s); } catch (e) { return null; }
}

function prefix_of(x) {
	let ip = "" + x.ip;
	if (x.family == "ipv6" || index(ip, ":") >= 0) {
		let segs = split(ip, ":");
		return join(":", slice(segs, 0, 4));
	}
	let segs = split(ip, ".");
	return join(".", slice(segs, 0, 3));
}

function source_of(x) {
	return x.sourceClass != null ? x.sourceClass : (x.origin != null ? x.origin : "unknown");
}

function unseen_of(x, history) {
	let h = history["" + x.ip];
	if (h == null) return true;
	return (h.successCount || 0) + (h.failureCount || 0) == 0;
}

export function cli(argv) {
	let cmd = length(argv) > 0 ? argv[0] : "";
	let rest = slice(argv, 1, length(argv));

	// --- config validation -------------------------------------------------

	// uci_lookup: read one option out of the staged candidate JSON.
	// rest[0]=json stdin/file, rest[1]=key. Prints the value (array joined
	// with spaces); exits 1 when absent or not an object.
	if (cmd == "uci-lookup") {
		let v = load(rest[0]);
		let key = rest[1];
		if (!j.is_obj(v) || !exists(v, key)) exit(1);
		let val = v[key];
		if (val == null) { printf(""); exit(0); }
		if (j.is_arr(val)) { printf("%s", join(" ", val)); exit(0); }
		if (j.is_bool(val)) { printf("%s", val ? "true" : "false"); exit(0); }
		if (j.is_num(val)) { printf("%s", "" + val); exit(0); }
		printf("%s", "" + val);
		exit(0);
	}

	if (cmd == "valid-json") {
		let v = load(rest[0]);
		exit(v != null ? 0 : 1);
	}

	// --- rill ranking validity ---------------------------------------------

	// rest[0]=rill file/stdin, rest[1]=native file.
	if (cmd == "rill-ranking-valid") {
		let rill = load(rest[0]);
		let native = load(rest[1]);
		if (!j.is_obj(rill) || !j.is_arr(native)) exit(1);
		let candidates = rill.candidates;
		if (rill.success != true) exit(1);
		if (!j.is_str(rill.decisionId) || length(rill.decisionId) == 0) exit(1);
		let gen = rill.generation;
		if (!j.is_num(gen) || gen < 0 || gen != int(gen)) exit(1);
		if (!j.is_arr(candidates) || length(candidates) == 0) exit(1);
		let scope = j.is_arr(rill.scopeIps) ? rill.scopeIps : null;
		if (scope == null) {
			scope = [];
			for (let x in candidates) if (x != null && x.ip != null) push(scope, "" + x.ip);
		}
		if (length(scope) == 0) exit(1);
		let native_ips = [];
		for (let x in native) if (x != null && x.ip != null) push(native_ips, "" + x.ip);
		let cand_ips = [];
		for (let x in candidates) if (x != null && x.ip != null) push(cand_ips, "" + x.ip);
		if (j.json_compact(sort(cand_ips)) != j.json_compact(sort(native_ips))) exit(1);
		let native_set = {};
		for (let x in native_ips) native_set[x] = true;
		for (let x in scope) if (!exists(native_set, "" + x)) exit(1);
		let kind = rill.actionScope == null ? "native" : rill.actionScope;
		if (kind != "safe" && kind != "native") exit(1);
		if (kind == "native" && j.json_compact(sort(scope)) != j.json_compact(sort(native_ips))) exit(1);
		let ranked = [];
		for (let x in candidates)
			if (x != null && x.rillRank != null) push(ranked, "" + x.ip);
		if (j.json_compact(sort(ranked)) != j.json_compact(sort(scope))) exit(1);
		let ranks = [];
		for (let x in candidates)
			if (x != null && x.rillRank != null) push(ranks, x.rillRank);
		let s_ranks = sort(ranks);
		for (let i = 0; i < length(s_ranks); i++) if (s_ranks[i] != i + 1) exit(1);
		let id = rill.runtimeSelectedActionId != null ? rill.runtimeSelectedActionId : rill.selectedActionId;
		let id_set = {};
		for (let x in scope) id_set["" + x] = true;
		if (id == null || !exists(id_set, "" + id)) exit(1);
		exit(0);
	}

	// Top-3 overlap between two ip arrays.
	if (cmd == "top3-overlap") {
		let native = json_or_null(rest[0]);
		let rill = json_or_null(rest[1]);
		if (!j.is_arr(native)) native = [];
		if (!j.is_arr(rill)) rill = [];
		let n = {}, r = {};
		for (let x in slice(native, 0, 3)) if (x != null) n["" + x] = true;
		for (let x in slice(rill, 0, 3)) if (x != null) r["" + x] = true;
		let cnt = 0;
		for (let k in keys(n)) if (exists(r, k)) cnt++;
		printf("%d", cnt);
		exit(0);
	}

	// Assisted greedy selection.
	// rest[0]=rill file, rest[1]=history json, args: primary, ids=j, count=n, cap=n
	if (cmd == "assisted-select") {
		let rill = load(rest[0]);
		let history = load(rest[1]) || {};
		let a = parse_args(rest, 2);
		let primary = a.primary;
		let ids = j.is_arr(a.ids) ? a.ids : [];
		let count = int(a.count == null ? 1 : a.count);
		let cap = int(a.cap == null ? 1 : a.cap);
		let candidates = j.is_obj(rill) && j.is_arr(rill.candidates) ? rill.candidates : [];
		let id_set = {};
		for (let x in ids) id_set["" + x] = true;
		let pool = [];
		for (let x in candidates) if (x != null && exists(id_set, "" + x.ip)) push(pool, x);
		let primaryCand = null;
		for (let x in pool) if ("" + x.ip == "" + primary) { primaryCand = x; break; }
		if (primaryCand == null) { j.emit([]); exit(0); }
		let rest_pool = [];
		for (let x in pool) if ("" + x.ip != "" + primary) push(rest_pool, x);
		rest_pool = c.sort_cmp(rest_pool, function (x, y) {
			let rx = x.rillRank == null ? 99999 : x.rillRank;
			let ry = y.rillRank == null ? 99999 : y.rillRank;
			return rx < ry ? -1 : rx > ry ? 1 : 0;
		});
		let chosen = [primaryCand];
		let deferred = [];
		let unseen_n = unseen_of(primaryCand, history) ? 1 : 0;
		for (let cand in rest_pool) {
			if (length(chosen) >= count) break;
			let is_unseen = unseen_of(cand, history);
			if (is_unseen && unseen_n >= cap) { push(deferred, cand); continue; }
			let p = prefix_of(cand), src = source_of(cand);
			let chosen_prefixes = {}, chosen_families = {}, chosen_sources = {};
			for (let x in chosen) {
				chosen_prefixes[prefix_of(x)] = true;
				chosen_families["" + x.family] = true;
				chosen_sources[source_of(x)] = true;
			}
			let newPrefix = !exists(chosen_prefixes, p);
			let newFamily = !exists(chosen_families, "" + cand.family);
			let newSource = !exists(chosen_sources, src);
			if (newPrefix || newFamily || newSource) {
				push(chosen, cand);
				if (is_unseen) unseen_n++;
			} else {
				push(deferred, cand);
			}
		}
		let fill = slice(deferred, 0, count - length(chosen));
		for (let x in fill) push(chosen, x);
		j.emit(chosen);
		exit(0);
	}

	// Fill assisted selection shortfall from native, preserving native order.
	// rest[0]=native file, rest[1]=chosen json, args: count=n
	if (cmd == "assisted-fill") {
		let native = load(rest[0]);
		let chosen = load(rest[1]) || [];
		let a = parse_args(rest, 2);
		let count = int(a.count == null ? 1 : a.count);
		if (!j.is_arr(native)) native = [];
		let byIp = {};
		for (let x in native) if (x != null && x.ip != null) byIp["" + x.ip] = x;
		let out = [], seen = {};
		for (let x in chosen) {
			if (length(out) >= count) break;
			if (x == null) continue;
			let k = "" + x.ip;
			if (exists(seen, k)) continue;
			seen[k] = true;
			push(out, exists(byIp, k) ? byIp[k] : x);
		}
		for (let x in native) {
			if (length(out) >= count) break;
			if (x == null) continue;
			let k = "" + x.ip;
			if (exists(seen, k)) continue;
			seen[k] = true;
			push(out, x);
		}
		j.emit(out);
		exit(0);
	}

	// --- decision (schema v3) ----------------------------------------------

	if (cmd == "build-decision") {
		let a = parse_args(rest, 0);
		let confidenceReasons = j.is_arr(a.confidenceReasons) ? a.confidenceReasons : [];
		let nativeOrder = j.is_arr(a.nativeOrder) ? a.nativeOrder : [];
		let selectedOrder = j.is_arr(a.selectedOrder) ? a.selectedOrder : [];
		let rillOrder = j.is_arr(a.rillOrder) ? a.rillOrder : [];
		let shadowInvariant = a.effectiveMode != "shadow" ||
			j.json_compact(selectedOrder) == j.json_compact(slice(nativeOrder, 0, length(selectedOrder)));
		let obj = {
			schemaVersion: 3,
			runId: a.runId,
			decisionId: null_or(a.decisionId),
			runtimeDecisionId: null_or(a.decisionId),
			selectedActionId: null_or(a.selectedActionId),
			runtimeSelectedActionId: null_or(a.selectedActionId),
			rillSelectedActionId: null_or(a.rillSelectedActionId),
			runtimeTopScoredActionId: null_or(a.rillTopScoredId),
			authorityActionId: null_or(a.authorityId),
			cfiSelectedActionId: null_or(a.authorityId),
			feedbackEligible: a.feedbackEligible == true,
			actionScope: a.actionScope,
			requestedMode: a.requestedMode,
			effectiveMode: a.effectiveMode,
			fallbackReason: null_or(a.reason),
			generation: a.generation == null ? null : a.generation,
			rillOrder: rillOrder,
			nativeOrder: nativeOrder,
			selectedOrder: selectedOrder,
			safeEnvelopeSize: a.safeCount == null ? 0 : a.safeCount,
			nativeRillTop1Agreement: a.agreement == true,
			rillTop3Overlap: a.top3Overlap == null ? 0 : a.top3Overlap,
			confidenceLevel: a.confidenceLevel,
			confidenceReasons: confidenceReasons,
			shadowInvariant: shadowInvariant
		};
		j.emit(obj);
		exit(0);
	}

	// --- adaptive audit -----------------------------------------------------

	if (cmd == "audit-censor-full") {
		let v = load(rest[0]) || {};
		let reason = rest[1];
		j.emit({
			schemaVersion: 1, fullAudit: false, auditRun: true, auditComplete: false,
			auditCensored: true, censorReason: reason,
			runId: v.runId != null ? v.runId : null,
			at: v.at != null ? v.at : null,
			contextFingerprint: v.contextFingerprint != null ? v.contextFingerprint : null,
			schedulerVersion: v.schedulerVersion != null ? v.schedulerVersion : null,
			featureContractVersion: v.featureContractVersion != null ? v.featureContractVersion : null,
			transactionApplied: false, appliedCandidates: []
		});
		exit(0);
	}

	if (cmd == "audit-censor-merge") {
		let v = load(rest[0]) || {};
		let reason = rest[1];
		let out = {};
		for (let k in keys(v)) out[k] = v[k];
		out.auditComplete = false; out.auditCensored = true; out.censorReason = reason;
		out.transactionApplied = false; out.appliedCandidates = [];
		j.emit(out);
		exit(0);
	}

	if (cmd == "audit-annotate-hosts") {
		let v = load(rest[0]) || {};
		let hostsState = rest[1], recovery = rest[2];
		let out = {};
		for (let k in keys(v)) out[k] = v[k];
		out.hostsApplyState = hostsState; out.hostsRecoveryState = recovery;
		j.emit(out);
		exit(0);
	}

	if (cmd == "audit-path-censored") {
		let v = load(rest[0]) || {};
		let ok = v.auditCensored == true && j.is_str(v.censorReason) && starts(v.censorReason, "measurement_path_");
		exit(ok ? 0 : 1);
	}

	// --- mark path ----------------------------------------------------------

	if (cmd == "mark-path-state") {
		let a = parse_args(rest, 0);
		let scope = j.is_arr(a.scope) ? a.scope : [];
		let families = j.is_obj(a.families) ? a.families : {};
		let analysis = j.is_obj(a.analysisRaw) ? a.analysisRaw : (json_or_null(j.is_str(a.analysisRaw) ? a.analysisRaw : null));
		if (analysis == null) analysis = {};
		let mark = null;
		if (a.value != null && a.value != "") {
			mark = { value: num_or_raw(a.value), mask: (a.mask == null || a.mask == "") ? null : num_or_raw(a.mask) };
		}
		let identity = {
			uid: a.uid == null || a.uid == "" ? null : num_or_raw(a.uid),
			gid: a.gid == null || a.gid == "" ? null : num_or_raw(a.gid),
			kind: null_or(a.idKind), detail: null_or(a.idDetail)
		};
		let extra = j.is_obj(a.extra) ? a.extra : {};
		let component = j.is_obj(a.component) ? a.component : null;
		let obj = {
			schemaVersion: 1, state: a.state, reasonCode: a.reason,
			checkedAt: int(time()),
			proven: a.state == "ready" || a.state == "not_needed",
			scopeComplete: a.complete == true,
			totalCount: a.total == null ? 0 : a.total,
			checkedCount: a.checked == null ? 0 : a.checked,
			addresses: scope,
			config: { ipType: a.ipType, budget: a.budget == null ? 0 : a.budget, bypassEnabled: a.bypass != 0 },
			path: { mode: a.pathMode, reason: a.pathReason, fingerprint: null_or(a.fingerprint) },
			markApplicability: a.applicability,
			mark: mark,
			identity: identity,
			families: families,
			proxy: { detected: a.proxied == true, analysis: analysis },
			scopeId: null_or(a.scopeId),
			component: component,
			measured: false, learningCommitted: false, published: false
		};
		for (let k in keys(extra)) obj[k] = extra[k];
		j.emit(obj);
		exit(0);
	}

	if (cmd == "reconcile-mark-record") {
		let record = load(rest[0]);
		let capability = json_or_null(rest[1]);
		if (record == null) { printf("null"); exit(0); }
		let compState = "";
		if (j.is_obj(capability)) {
			let comp = capability.component;
			compState = j.is_obj(comp) ? ("" + (comp.state == null ? "" : comp.state)) : ("" + (comp == null ? "" : comp));
		}
		if (record.state == "ready" && compState != "installed") {
			record.state = "needs_component";
			record.reasonCode = "mark_static_applicable_component_absent";
			record.proven = false;
			record.componentGone = true;
		}
		j.emit(record);
		exit(0);
	}

	if (cmd == "mark-info-wrap") {
		let response = json_or_null(rest[0]) || {};
		let capability = json_or_null(rest[1]);
		let markCapability = null;
		if (j.is_obj(capability)) {
			let pkgAvail = exists(response, "packageAvailability") ? response.packageAvailability : capability.packageAvailability;
			let installEligible = exists(response, "installEligible") ? response.installEligible : capability.installEligible;
			markCapability = {};
			for (let k in keys(capability)) markCapability[k] = capability[k];
			markCapability.packageAvailability = pkgAvail;
			markCapability.installEligible = installEligible;
		}
		let out = {};
		for (let k in keys(response)) out[k] = response[k];
		out.markCapability = markCapability;
		j.emit(out);
		exit(0);
	}

	// --- generic probe pipeline --------------------------------------------

	if (cmd == "merge-observed-at") {
		let v = load(rest[0]) || {};
		let out = {};
		for (let k in keys(v)) out[k] = v[k];
		out.observedAt = int(rest[1]);
		j.emit(out);
		exit(0);
	}

	if (cmd == "annotate-anchors") {
		let v = load(rest[0]) || {};
		let anchors = j.is_arr(v.anchors) ? v.anchors : [];
		let out = [];
		for (let x in anchors) {
			let y = {};
			for (let k in keys(x)) y[k] = x[k];
			y.dnsAnchor = true; y.origin = "dns-anchor";
			push(out, y);
		}
		j.emit(out);
		exit(0);
	}

	if (cmd == "current-ips") {
		let v = load(rest[0]) || {};
		let best = j.is_arr(v.best_ips) ? v.best_ips : [];
		let out = [];
		for (let x in best) {
			if (!j.is_str(x)) continue;
			push(out, { ip: x, family: index(x, ":") >= 0 ? "ipv6" : "ipv4", origin: "current-selected" });
		}
		j.emit(out);
		exit(0);
	}

	if (cmd == "merge-protected") {
		let anchors = json_or_null(rest[0]) || [];
		let current = json_or_null(rest[1]) || [];
		let ipType = rest[2];
		if (!j.is_arr(anchors)) anchors = [];
		if (!j.is_arr(current)) current = [];
		let seen = {}, out = [];
		for (let x in anchors) {
			if (x == null || x.ip == null) continue;
			let fam = x.family == "ipv6" ? "ipv6" : "ipv4";
			if (ipType == "ipv6" && fam != "ipv6") continue;
			if (ipType != "ipv6" && fam != "ipv4") continue;
			if (exists(seen, "" + x.ip)) continue;
			seen["" + x.ip] = true;
			push(out, x);
		}
		for (let x in current) {
			if (x == null || x.ip == null) continue;
			let fam = x.family == "ipv6" ? "ipv6" : "ipv4";
			if (ipType == "ipv6" && fam != "ipv6") continue;
			if (ipType != "ipv6" && fam != "ipv4") continue;
			if (exists(seen, "" + x.ip)) continue;
			seen["" + x.ip] = true;
			push(out, x);
		}
		j.emit(out);
		exit(0);
	}

	if (cmd == "first-executor-error") {
		let v = load(rest[0]);
		if (!j.is_arr(v)) { printf("measurement_executor_failed"); exit(0); }
		for (let x in v) {
			if (x == null || !j.is_arr(x.probes)) continue;
			for (let p in x.probes) {
				if (p == null) continue;
				if (p.executorFailure == true || p.errorClass == "protocol_unsupported_in_mode" || p.errorClass == "http2_unsupported") {
					if (p.errorClass != null) { printf("%s", p.errorClass); exit(0); }
				}
			}
		}
		printf("measurement_executor_failed");
		exit(0);
	}

	// Entries carrying a rillRank: map to their ip array (legacy JSON tool select rillRank!=null | map ip).
	if (cmd == "map-ranked-ip") {
		let v = load(rest[0]);
		let out = [];
		if (j.is_arr(v)) for (let x in v) if (x != null && x.rillRank != null && x.ip != null) push(out, x.ip);
		j.emit(out);
		exit(0);
	}

	// First element of an array as a bare string (legacy JSON tool '.[0] // empty').
	if (cmd == "first-elem") {
		let v = load(rest[0]);
		if (j.is_arr(v) && length(v) > 0 && v[0] != null) printf("%s", "" + v[0]);
		exit(0);
	}

	// First entry's field as a bare string (legacy JSON tool '.[0].field // empty').
	if (cmd == "first-field") {
		let v = load(rest[0]);
		let field = rest[1];
		if (j.is_arr(v) && length(v) > 0 && v[0] != null && v[0][field] != null) printf("%s", "" + v[0][field]);
		exit(0);
	}

	// Shadow observation divergence: shadow mode, nonempty selectedActionId,
	// and it differs from the authorityActionId.
	if (cmd == "shadow-check") {
		let v = load(rest[0]) || {};
		let sel = v.selectedActionId != null ? "" + v.selectedActionId : "";
		let auth = v.authorityActionId != null ? "" + v.authorityActionId : "";
		exit(v.effectiveMode == "shadow" && length(sel) > 0 && sel != auth ? 0 : 1);
	}

	// Feedback blocked: censored, or ineligible.
	if (cmd == "feedback-blocked") {
		let v = load(rest[0]) || {};
		exit(v.censored == true || v.feedbackEligible == false ? 0 : 1);
	}

	// Holdout object censored by a measurement-path reason.
	if (cmd == "holdout-path-censored") {
		let v = load(rest[0]) || {};
		let ok = v.censored == true && j.is_str(v.reason) && starts(v.reason, "measurement_path_");
		exit(ok ? 0 : 1);
	}

	// Migration state file is a paused object.
	if (cmd == "migration-paused") {
		let v = load(rest[0]);
		exit(j.jtype(v) == "object" && v.state == "paused" ? 0 : 1);
	}

	// Hosts health projection from the raw hosts-status serializer.
	if (cmd == "hosts-health") {
		let v = load(rest[0]) || {};
		j.emit({
			current: v.mappingCurrent == true,
			dnsCurrent: v.dnsCurrent == true,
			writeState: v.applyState,
			dnsState: v.dnsState,
			lastOperationState: v.state,
			lastError: v.error,
			lastCheckedAt: v.dnsCheckedAt,
			checkedDomains: v.dnsCheckedDomains != null ? v.dnsCheckedDomains : 0,
			totalDomains: v.dnsTotalDomains != null ? v.dnsTotalDomains : 0,
			mappingFingerprint: v.mappingFingerprint,
			dnsIntegration: v.dnsIntegration,
			dnsDropinPresent: v.dnsDropinPresent == true,
			dnsProjectionPresent: v.dnsProjectionPresent == true,
			dnsJailReadback: v.dnsJailReadback != null ? v.dnsJailReadback : "unknown",
			dnsRuntimeState: v.dnsRuntimeState != null ? v.dnsRuntimeState : "unknown",
			dnsRetryRequired: v.dnsRetryRequired == true,
			recoveryState: v.recoveryState,
			fileChanged: v.fileChanged
		});
		exit(0);
	}

	// Protected-unplaced diagnostic object from the adaptive plan file.
	if (cmd == "unplaced-desc") {
		let v = load(rest[0]) || {};
		let unplaced = j.is_arr(v.protectedUnplaced) ? length(v.protectedUnplaced) : 0;
		j.emit({
			reason: "protected_candidates_unplaced",
			unplacedProtected: unplaced,
			protectedCount: v.protectedCount != null ? v.protectedCount : 0,
			effectiveMax: v.effectiveMax != null ? v.effectiveMax : 0,
			maxProbeCount: v.maxProbeCount != null ? v.maxProbeCount : 0
		});
		exit(0);
	}

	// Two-element string array [rest[0], rest[1]] (legacy JSON tool ["native_authority", $reason]).
	if (cmd == "emit-pair") {
		j.emit([rest[0], rest[1] == "" ? null : rest[1]]);
		exit(0);
	}

	// Status recorded a finished error run (active_run false, last_result error).
	if (cmd == "status-stale-error") {
		let v = load(rest[0]) || {};
		exit(v.active_run == false && v.last_result == "error" ? 0 : 1);
	}

	// Feedback pending file has an entry due now (dueAt number <= now).
	if (cmd == "feedback-due") {
		let v = load(rest[0]);
		if (!j.is_arr(v)) exit(1);
		let now = time();
		for (let x in v) {
			if (x != null && j.is_num(x.dueAt) && x.dueAt <= now) exit(0);
		}
		exit(1);
	}

	// Anchor result is an object carrying an anchors array.
	if (cmd == "anchor-valid") {
		let v = load(rest[0]);
		exit(j.is_obj(v) && j.is_arr(v.anchors) ? 0 : 1);
	}

	// Emit the `.failure` sub-object if present, else the whole object.
	if (cmd == "failure-or-self") {
		let v = load(rest[0]);
		if (j.is_obj(v) && v.failure != null) j.emit(v.failure);
		else j.emit(v);
		exit(0);
	}

	if (cmd == "probe-metrics") {
		let a = parse_args(rest, 0);
		j.emit({
			adaptiveSelectedK: a.selected == null ? 0 : a.selected,
			adaptiveProbed: a.probed == null ? 0 : a.probed,
			reviewedCount: a.reviewed == null ? 0 : a.reviewed,
			protectedCount: a.protected == null ? 0 : a.protected,
			anchorColos: j.is_arr(a.cols) ? a.cols : [],
			adaptiveFallback: false, expansionCount: 0, genericMode: true,
			dnsAnchorState: a.anchor, selectedProtection: true
		});
		exit(0);
	}

	// One enabled entry's field value per raw line (legacy JSON tool -r map over enabled).
	// rest[0]=input, rest[1]=field.
	if (cmd == "raw-enabled-field") {		let v = load(rest[0]);
		let field = rest[1];
		if (j.is_arr(v)) for (let x in v) {
			if (x == null || x.enabled == false) continue;
			if (exists(x, field) && x[field] != null) printf("%s\n", "" + x[field]);
		}
		exit(0);
	}

	if (cmd == "validation-status") {
		let a = parse_args(rest, 0);
		let targets = j.is_arr(a.targets) ? a.targets : [];
		let probed = j.is_arr(a.probed) ? a.probed : [];
		let eligible = 0, protectedN = 0, enabled = 0;
		for (let x in probed) {
			if (x == null) continue;
			if (x.eligible == true) eligible++;
			if (x.protected == true) protectedN++;
		}
		for (let t in targets) if (t != null && t.enabled != false) enabled++;
		let targetStatus = [];
		for (let t in targets) {
			if (t == null) continue;
			let ok = 0, bad = 0, lastError = null;
			for (let x in probed) {
				if (x == null || !j.is_arr(x.probes)) continue;
				for (let p in x.probes) {
					if (p == null || !j.is_arr(p.targetResults)) continue;
					for (let tr in p.targetResults) {
						if (tr == null || "" + tr.targetId != "" + t.id) continue;
						if (tr.success == true) ok++; else { bad++; if (lastError == null && tr.errorClass != null) lastError = tr.errorClass; }
					}
				}
			}
			let contract = t.contract != null ? t.contract : {};
			let authMode = t.auth != null && t.auth.mode != null ? t.auth.mode : "none";
			push(targetStatus, {
				id: t.id, name: t.name, enabled: t.enabled != false, host: t.host, port: t.port, adapter: t.adapter,
				contract: {
					ipFamily: t.ipFamily != null ? t.ipFamily : contract.ipFamily,
					validationLevel: t.validationLevel != null ? t.validationLevel : contract.validationLevel,
					path: t.path != null ? t.path : contract.path,
					method: t.method != null ? t.method : contract.method,
					httpVersion: t.httpVersion != null ? t.httpVersion : contract.httpVersion,
					expectedStatus: t.expectedStatus != null ? t.expectedStatus : contract.expectedStatus,
					dnsAnchor: t.dnsAnchor != null ? t.dnsAnchor : contract.dnsAnchor,
					sni: t.sni != null ? t.sni : contract.sni,
					authMode: authMode
				},
				passedCount: ok, failedCount: bad,
				lastError: (ok == 0 && bad > 0) ? lastError : null, lastSuccess: ok > 0
			});
		}
		let candidates = [];
		for (let x in probed) {
			if (x == null) continue;
			let review = null;
			if (x.review != null) {
				review = { sampleCount: x.review.sampleCount, successCount: x.review.successCount, flaky: x.review.flaky, median: x.review.median, worst: x.review.worst, errorClass: x.review.errorClass };
			}
			let errClass = null;
			if (j.is_arr(x.probes)) for (let p in x.probes) if (p != null && p.success != true && p.errorClass != null) { errClass = p.errorClass; break; }
			push(candidates, {
				ip: x.ip, eligible: x.eligible, protected: x.protected, origin: x.origin, dnsAnchor: x.dnsAnchor,
				anchorDomain: x.anchorDomain, selectionState: x.selectionState,
				reviewed: x.reviewed == true, lowConfidence: x.lowConfidence == true,
				colo: x.colo, colos: x.colos, review: review,
				probeSummary: x.probeSummary, errorClass: errClass
			});
		}
		j.emit({
			schemaVersion: 1, mode: "generic", completedAt: int(time()),
			fingerprint: a.fp == null || a.fp == "" ? null : a.fp,
			targetCount: length(targets), enabledTargetCount: enabled,
			coarseProbedCount: a.coarse == null ? 0 : a.coarse,
			shortlistCount: a.shortlist == null ? 0 : a.shortlist,
			reviewedCount: a.reviewed == null ? 0 : a.reviewed,
			eligibleCount: eligible, protectedCount: protectedN, protectedTotal: a.protectedTotal == null ? 0 : a.protectedTotal,
			anchorColos: j.is_arr(a.cols) ? a.cols : [], dnsAnchorState: a.anchor,
			targetStatus: targetStatus, candidates: candidates
		});
		exit(0);
	}

	// Source status file is due: any entry lacks refreshDueAt, or its due time
	// is in the past or beyond the stale horizon (43260s).
	if (cmd == "source-due") {
		let v = load(rest[0]);
		if (!j.is_arr(v)) exit(0);
		let now = time();
		for (let x in v) {
			if (x == null) continue;
			if (!exists(x, "refreshDueAt")) exit(0);
			let d = x.refreshDueAt;
			if (j.is_num(d) && (d <= now || d > now + 43260)) exit(0);
		}
		exit(1);
	}

	// Wrap source-status array with phase/changed-aware nextRefreshAt.
	if (cmd == "source-status-wrap") {
		let v = load(rest[0]) || [];
		let phase_s = rest[1];
		let changed = rest[2] == "true";
		let phase = phase_s != null && phase_s != "null" && phase_s != "" ? +phase_s : null;
		let due = changed ? 0 : null;
		if (!changed) {
			for (let x in v) if (x != null && j.is_num(x.refreshDueAt)) {
				if (due == null || x.refreshDueAt < due) due = x.refreshDueAt;
			}
		}
		let next = null;
		if (phase != null && due != null) {
			let floor_due = due != null ? due : 0;
			let now1 = time() + 1;
			let mx = now1 > floor_due ? now1 : floor_due;
			let raw = (mx - phase) / 300;
			let c = int(raw) + (raw > int(raw) ? 1 : 0);
			next = c * 300 + phase;
		}
		j.emit({ success: true, sources: v, nextRefreshAt: next });
		exit(0);
	}

	// Wrap builtin registry presets.
	if (cmd == "registry-wrap") {
		let v = load(rest[0]);
		j.emit({ success: true, presets: v });
		exit(0);
	}

	// Rill self-check result: success mirrors status.available, carry the
	// whole status object and its inspect summary (default {}).
	if (cmd == "self-check-wrap") {
		let v = load(rest[0]) || {};
		j.emit({ success: v.available == true, status: v, inspect: j.is_obj(v.inspect) ? v.inspect : {} });
		exit(0);
	}

	// Hosts configure payload: object with domains array.
	if (cmd == "hosts-shape") {
		let v = load(rest[0]);
		exit(j.is_obj(v) && j.is_arr(v.domains) ? 0 : 1);
	}

	// Hosts bindings accept: ipCount null/string/number, and each domain is a
	// string or an object with string domain and string/number count.
	if (cmd == "host-bindings-valid") {
		let v = load(rest[0]) || {};
		let ic = v.ipCount;
		if (ic != null && !j.is_str(ic) && !j.is_num(ic)) exit(1);
		if (!j.is_arr(v.domains)) exit(1);
		for (let d in v.domains) {
			if (d == null) exit(1);
			if (j.is_obj(d)) {
				if (!j.is_str(d.domain)) exit(1);
				if (d.count != null && !j.is_str(d.count) && !j.is_num(d.count)) exit(1);
			} else if (!j.is_str(d)) exit(1);
		}
		exit(0);
	}

	// Normalize domains to [{domain,count}] with shared ipCount default 1.
	if (cmd == "hosts-normalize") {
		let v = load(rest[0]) || {};
		let shared = v.ipCount != null ? "" + v.ipCount : "1";
		let out = [];
		for (let d in (j.is_arr(v.domains) ? v.domains : [])) {
			if (j.is_obj(d)) push(out, { domain: d.domain, count: d.count != null ? "" + d.count : shared });
			else push(out, { domain: "" + d, count: shared });
		}
		j.emit(out);
		exit(0);
	}

	// Overlay the hosts status object with configure outcome fields.
	if (cmd == "hosts-configure-result") {
		let v = load(rest[0]) || {};
		let readback = rest[1];
		let committed_path = rest[2];
		let err = rest[3];
		let committed = null;
		if (readback == "ok" && committed_path != null && committed_path != "" && fs.stat(committed_path) != null)
			committed = load(committed_path);
		let out = {};
		for (let k in keys(v)) out[k] = v[k];
		out.success = true;
		out.configurationSaved = true;
		out.configReadback = readback;
		out.committedBindings = committed;
		if (err != null && err != "") out.configurationError = err;
		j.emit(out);
		exit(0);
	}

	// Prefix intelligence summary.
	if (cmd == "prefix-summary") {
		let h = load(rest[0]) || {};
		let high = [], low = [];
		for (let k in keys(h)) {
			let v = h[k] || {};
			let sr = v.successRate != null ? v.successRate : 0;
			if (sr <= 1) {
				push(high, { prefix: k, samples: v.samples != null ? v.samples : 0, successRate: sr });
				push(low, { prefix: k, samples: v.samples != null ? v.samples : 0, successRate: sr, lastSeen: v.lastSeen != null ? v.lastSeen : 0 });
			}
		}
		high = c.sort_cmp(high, function(a, b) { return b.successRate - a.successRate || b.samples - a.samples; });
		low = c.sort_cmp(low, function(a, b) { return a.successRate - b.successRate || a.lastSeen - b.lastSeen; });
		j.emit({
			trackedPrefixes: j.is_obj(h) ? length(keys(h)) : 0,
			recentHighQuality: slice_arr(high, 0, 5),
			recentLowQuality: slice_arr(low, 0, 5)
		});
		exit(0);
	}

	// Colo intelligence summary.
	if (cmd == "colo-summary") {
		let h = load(rest[0]) || {};
		j.emit({
			observedColoCount: j.is_obj(h.entries) ? length(keys(h.entries)) : 0,
			latestObservedColo: h.lastObserved != null ? h.lastObserved : null,
			unknownCount: h.unknownCount != null ? h.unknownCount : 0,
			history: j.is_obj(h.entries) ? h.entries : {}
		});
		exit(0);
	}

	// US-separated tojson of learningContext and evidenceAggregate (raw text).
	if (cmd == "status-fields") {
		let v = load(rest[0]) || {};
		let ta = v.learningContext != null ? j.json_compact(v.learningContext) : "null";
		let tb = v.evidenceAggregate != null ? j.json_compact(v.evidenceAggregate) : "null";
		printf("%s\x1f%s", ta, tb);
		exit(0);
	}

	// Rill diagnostics assembly: stdin carries 14 JSON lines in fixed order.
	if (cmd == "diagnostics-wrap") {
		let raw = fs.stdin.read("all");
		let lines = split(raw, "\n");
		let arr = [];
		for (let ln in lines) { ln = trim(ln); if (length(ln) == 0) continue; try { push(arr, json(ln)); } catch (e) { push(arr, null); } }
		let g = function(i) { return arr[i] != null ? arr[i] : null; };
		let phase = rest[1] != "null" && rest[1] != "" ? +rest[1] : null;
		let scheduled = rest[2] == "true";
		let pending = g(2);
		let due = null;
		if (j.is_arr(pending)) for (let x in pending) if (x != null && j.is_num(x.dueAt)) { if (due == null || x.dueAt < due) due = x.dueAt; }
		let next = null;
		if (scheduled && due != null && phase != null) {
			let now1 = time() + 1;
			let mx = now1 > due ? now1 : due;
			let rv = (mx - phase) / 300;
			let cc = int(rv) + (rv > int(rv) ? 1 : 0);
			next = cc * 300 + phase;
		}
		j.emit({
			feedbackSchedule: { enabled: scheduled, nextCheckAt: next },
			success: true, runtime: g(0), qualification: g(1), recentDecisions: g(6),
			operationalHistory: g(12), operationalHealth: g(13),
			pendingFeedback: slice_arr(pending, 0, 64),
			sourcePolicy: g(4), reusePolicy: g(5), prefixIntelligence: g(7),
			coloIntelligence: g(8), stateMeta: g(3), learningContext: g(9),
			evidenceAggregate: g(11), evidenceWindow: g(10), warnings: []
		});
		exit(0);
	}

	// Last history entry matching runId and result.
	if (cmd == "history-one") {
		let arr = load(rest[0]);
		let wantId = rest[1], wantRes = rest[2];
		let out = {};
		if (j.is_arr(arr)) for (let x in arr) {
			if (j.is_obj(x) && j.is_str(x.runId) && x.runId == wantId && j.is_str(x.result) && x.result == wantRes) out = x;
		}
		j.emit(out);
		exit(0);
	}

	// Last valid history entry with runId and result strings.
	if (cmd == "history-last") {
		let arr = load(rest[0]);
		let out = {};
		if (j.is_arr(arr)) for (let x in arr) {
			if (j.is_obj(x) && j.is_str(x.runId) && j.is_str(x.result)) out = x;
		}
		j.emit(out);
		exit(0);
	}

	// Last successful history entry with nonempty bestIps.
	if (cmd == "history-last-success") {
		let arr = load(rest[0]);
		let out = {};
		if (j.is_arr(arr)) for (let x in arr) {
			if (j.is_obj(x) && x.result == "success" && j.is_arr(x.bestIps) && length(x.bestIps) > 0) out = x;
		}
		j.emit(out);
		exit(0);
	}

	// Status file as a single object array, else {}.
	if (cmd == "previous-status") {
		let v = load(rest[0]);
		if (j.is_arr(v) && length(v) == 1 && j.is_obj(v[0])) j.emit(v[0]); else j.emit({});
		exit(0);
	}

	// Rill reset meta object.
	if (cmd == "reset-meta") {
		let quarantine = rest[0], schema = rest[1];
		j.emit({
			resetRequired: false, resetReason: "manual_reset",
			migratedFrom: quarantine == "" ? null : quarantine,
			quarantinedState: quarantine != "",
			featureSchemaVersion: +schema, at: int(time())
		});
		exit(0);
	}

	// Rill reset result object.
	if (cmd == "reset-result") {
		let gen = rest[0], quarantine = rest[1];
		j.emit({ success: true, reset: true, previousStateGeneration: +gen, quarantinedState: quarantine == "" ? null : quarantine });
		exit(0);
	}

	// Validate-config result: argv schedule custom expression domains hostsEnabled validationMode targets resolver fingerprint.
	if (cmd == "validate-config-result") {
		let schedule = rest[0], custom = rest[1], expression = rest[2], domains = rest[3];
		let hostsEnabled = rest[4] == "true", validationMode = rest[5];
		let targets = json(rest[6]);
		let resolver = rest[7], fingerprint = rest[8];
		let doms = [];
		for (let d in split(domains, ",")) { d = trim(d); if (length(d) > 0) push(doms, d); }
		let expr = "" + expression;
		if (length(expr) > 0 && index(expr, "\n") == length(expr) - 1) expr = substr(expr, 0, length(expr) - 1);
		j.emit({
			success: true, valid: true,
			cron_interval: schedule,
			cron_custom: schedule == "custom" ? custom : null,
			cron_expression: expr,
			validation_domains: doms,
			validation_mode: validationMode,
			validation_targets: targets,
			validation_target_count: j.is_arr(targets) ? length(targets) : 0,
			dns_resolver: resolver == "" ? null : resolver,
			validation_targets_fingerprint: fingerprint == "" ? null : fingerprint,
			hosts_enabled: hostsEnabled
		});
		exit(0);
	}

	// Validate-targets result: argv targets count resolver fp.
	if (cmd == "validate-targets-result") {
		let targets = json(rest[0]), count = +rest[1], resolver = rest[2], fp = rest[3];
		j.emit({
			success: true, valid: true,
			validation_mode: count > 0 ? "generic" : "legacy",
			enabled_count: count,
			validation_targets: targets,
			dns_resolver: resolver == "" ? null : resolver,
			fingerprint: fp
		});
		exit(0);
	}

	// Write-status merge: stdin carries current previous latest lastSuccess.
	if (cmd == "write-status-merge") {
		let raw = fs.stdin.read("all");
		let lines = split(raw, "\n");
		let arr = [];
		for (let ln in lines) { ln = trim(ln); if (length(ln) == 0) continue; try { push(arr, json(ln)); } catch (e) { push(arr, null); } }
		let current = arr[0] || {}, previous = arr[1] || {}, latest = arr[2] || {}, lastSuccess = arr[3] || {};
		let terminal = function(o) {
			return j.is_obj(o) && o.active_run != true && o.jobRunning != true && o.last_completed_run_at != null &&
				o.last_result != null && o.last_result != "scheduled" && o.last_result != "running" && o.last_result != "unknown";
		};
		let hasPrevious = terminal(previous);
		let lastResult = hasPrevious ? previous.last_result : (latest.result != null ? latest.result : current.last_result);
		let best;
		if (hasPrevious && j.is_arr(previous.best_ips) && length(previous.best_ips) > 0) best = previous.best_ips;
		else if (j.is_arr(lastSuccess.bestIps) && length(lastSuccess.bestIps) > 0) best = lastSuccess.bestIps;
		else best = current.best_ips;
		let out = {};
		for (let k in keys(current)) out[k] = current[k];
		out.last_result = lastResult;
		out.best_ips = best;
		out.ip_count = (j.is_arr(best) && length(best) > 0) ? length(best) : (previous.ip_count != null ? previous.ip_count : current.ip_count);
		out.eligible_count = (terminal(previous) && ((previous.eligible_count || 0) > 0)) ? previous.eligible_count : (j.is_arr(best) ? length(best) : 0);
		out.runId = hasPrevious ? (previous.runId != null ? previous.runId : "") : (latest.runId != null ? latest.runId : current.runId);
		out.error = hasPrevious ? (previous.error != null ? previous.error : null) : null;
		j.emit(out);
		exit(0);
	}

	// Mark stopped: overlay existing status.
	if (cmd == "mark-stopped-merge") {
		let v = load(rest[0]) || {};
		let out = {};
		for (let k in keys(v)) out[k] = v[k];
		out.enabled = false; out.running = false; out.scheduled = false; out.disabled = true;
		out.jobRunning = v.active_run == true;
		out.status_updated_at = iso8601();
		j.emit(out);
		exit(0);
	}

	// Mark stopped: default status object.
	if (cmd == "mark-stopped-default") {
		j.emit({ schemaVersion: 2, enabled: false, running: false, scheduled: false, disabled: true, active_run: false, jobRunning: false, phase: "idle", last_result: "unknown", error: null, status_updated_at: iso8601() });
		exit(0);
	}

	// Adaptive status wrap.
	if (cmd == "adaptive-wrap") {
		let v = load(rest[0]);
		j.emit({ success: true, adaptiveMeasurement: v });
		exit(0);
	}

	// Mark info: merge capability with response packageAvailability/installEligible.
	if (cmd == "mark-info-wrap") {
		let resp = json(rest[0]);
		let cap = rest[1] != "null" && rest[1] != "" ? json(rest[1]) : null;
		let mark = null;
		if (j.is_obj(cap)) {
			mark = {};
			for (let k in keys(cap)) mark[k] = cap[k];
			mark.packageAvailability = exists(resp, "packageAvailability") ? resp.packageAvailability : cap.packageAvailability;
			mark.installEligible = exists(resp, "installEligible") ? resp.installEligible : cap.installEligible;
		}
		let out = {};
		for (let k in keys(resp)) out[k] = resp[k];
		out.markCapability = mark;
		j.emit(out);
		exit(0);
	}

	return null;
};
