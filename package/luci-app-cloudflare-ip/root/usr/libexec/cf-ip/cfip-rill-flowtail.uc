// CFI Rill runtime flow helpers: request builders, response validation,
// status projection, shadow decision shaping, holdout/cadence, evidence,
// feedback/queue shaping and inspect summary. Pure JSON in / JSON out.

import * as r from "./cfip-rill-core.uc";
let fs = require("fs");


const CLIENTS = { name: "cloudflare-ip", version: "2.0.0" };

function emit(v) { printf("%s\n", r.compact(v)); }
function jstr(v, def) { return r.is_str(v) ? v : (def != null ? def : ""); }
function coal(a, b) { return (a == null || a == false) ? b : a; }
function as_arr(v) { return r.is_arr(v) ? v : []; }
function as_obj(v) { return r.is_obj(v) ? v : {}; }
function jval(s) {
	if (s == null) return null;
	if (r.is_str(s)) {
		if (fs.stat(s) != null) return r.load_file(s);
		try { return json(s); } catch (e) { return s; }
	}
	return s;
}
function coalition_bool(v) { return v == true; }
function numstr(s) { if (s == null) return null; let t = trim("" + s); if (t == "" || t == "null") return null; try { let v = +t; return ("" + v == t) ? v : null; } catch (e) { return null; } }
function lower(s) { let o = ""; for (let i = 0; i < length(s); i++) { let c = ord(substr(s, i, 1)); o += (c >= 65 && c <= 90) ? chr(c + 32) : substr(s, i, 1); } return o; }
function sorted_str(arr) {
	let out = [];
	for (let i = 0; i < length(arr); i++) push(out, "" + arr[i]);
	// insertion sort, legacy JSON tool `unique` sorts by unicode codepoint order
	for (let i = 1; i < length(out); i++) {
		let v = out[i], k = i - 1;
		while (k >= 0 && out[k] > v) { out[k + 1] = out[k]; k--; }
		out[k + 1] = v;
	}
	let ded = [];
	for (let i = 0; i < length(out); i++) if (i == 0 || out[i] != out[i - 1]) push(ded, out[i]);
	return ded;
}
function in_obj(v, key) { return r.is_obj(v) && exists(v, key); }

// ---- request builders / response validation ----
function anum(v, def) {
	if (def == null) def = 0;
	if (r.is_num(v)) return v;
	if (r.is_str(v)) { let t = r.trim(v); if (t == "") return def; let x = null; try { x = +t; } catch (e) { x = null; } if (r.is_num(x)) return x; }
	return def;
};

function request(id, schema, partition, capability, generation, method, extra) {
	let req = {
		requestId: id, apiVersion: 3, clientIdentity: CLIENTS, partitionKey: partition,
		capability: capability, featureSchemaHash: schema, modelGeneration: 2,
		stateGeneration: anum(generation, 0), payloadLimit: 1048576,
		request: extra == null ? { method: method } : extra
	};
	return req;
}

export function run_tail(cmd, a, x) {
	if (cmd == "feedback-request") {
		// argv: id decisionId selected schema partition stateGeneration reward
		let req = request(a[0], a[3], a[4], "org.rill.preview.feedback", a[5], "feedback", {
			method: "feedback", decisionId: a[1], selectedActionId: a[2], reward: anum(a[6], 0),
			outcomeTimeMs: int(anum(a[7], 0) * 1000), generation: 2
		});
		emit(req);
		return 0;
	}
	if (cmd == "feedback-response-ok") {
		// argv: file expected-id
		let s = r.load_input(a[0]);
		let ok = r.is_obj(s) && r.is_str(s.requestId) && s.requestId == a[1] && s.apiVersion == 3 &&
			((s.response.kind == "result" && s.response.output.accepted == true) || (s.response.kind == "error" && r.is_str(s.response.error.code)));
		exit(ok ? 0 : 1);
	}
	if (cmd == "feedback-response-error") {
		let s = r.load_input(a[0]);
		exit(r.is_obj(s) && s.response.kind == "error" ? 0 : 1);
	}
	if (cmd == "feedback-identity") {
		// argv: decision-file lineage fp generation action
		let d = as_obj(r.load_input(a[0]));
		emit({ decisionId: coal(d.decisionId, null), stateLineage: a[1] == "" ? null : a[1], contextFingerprint: a[2] == "" ? null : a[2], modelGeneration: 2, stateGeneration: anum(a[3], 0), runtimeSelectedActionId: a[4] });
		return 0;
	}
	if (cmd == "feedback-identity-set-generation") {
		// stdin identity; arg generation
		let id = as_obj(r.load_input("-"));
		let n = {};
		for (let k in id) n[k] = id[k];
		n.stateGeneration = anum(a[0], 0);
		emit(n);
		return 0;
	}
	if (cmd == "string-obj") {
		// argv: key1 val1 key2 val2 ... -> {key:val}
		let o = {};
		for (let i = 0; i + 1 < length(a); i += 2) o[a[i]] = a[i + 1];
		emit(o);
		return 0;
	}
	if (cmd == "feedback-eligible-check") {
		let o = r.load_input(a[0]);
		let eligible = true;
		if (r.is_obj(o) && exists(o, "feedbackEligible")) eligible = o.feedbackEligible == true;
		exit(eligible ? 0 : 1);
	}
	if (cmd == "queue-upsert") {
		// argv: current-file decision-file outcome-file due expires queued schema lineage partition domains fp context-json measurement-json
		let cur = [];
		if (fs.stat(a[0]) != null) cur = as_arr(r.load_input(a[0]));
		let decision = as_obj(r.load_input(a[1]));
		let outcome = as_obj(r.load_input(a[2]));
		let due = anum(a[3], 0), expires = anum(a[4], 0), queued = anum(a[5], 0);
		let schema = a[6], lineage = a[7], partition = a[8], domains = a[9], fp = a[10];
		let context = jval(a[11]);
		let measurement = jval(a[12]);
		let measured = coal(outcome.measurementContext, measurement);
		let decisionId = coal(decision.decisionId, "");
		let list = [];
		for (let i = 0; i < length(cur); i++) {
			let it = as_obj(cur[i]);
			if (decisionId != "") {
				let d1 = r.is_obj(it.decision) ? coal(it.decision.decisionId, "") : "";
				let d2 = coal(it.decisionId, "");
				if (d1 == decisionId || d2 == decisionId) continue;
			}
			push(list, it);
		}
		let oc = {};
		for (let k in outcome) oc[k] = outcome[k];
		oc.measurementContext = measured;
		let sel = decision.runtimeSelectedActionId;
		if (sel == null) sel = decision.selectedActionId;
		push(list, {
			dueAt: due, expiresAt: expires, decision: decision, outcome: oc,
			domains: domains == "" ? null : domains, queuedAt: queued, attempts: 0,
			decisionId: decisionId == "" ? null : decisionId,
			runtimeSelectedActionId: coal(sel, null), modelGeneration: 2, featureSchemaHash: schema,
			contextSchemaVersion: 2, contextFingerprint: fp, contextSummary: context,
			measurementContext: measured, partitionKey: partition,
			stateGeneration: coal(decision.generation, 0), stateLineage: lineage == "" ? null : lineage
		});
		// reverse | unique_by(decisionId // decisionId // selectedActionId + ":" + tostring(stateGeneration)) | reverse | [-64:]
		let rev = [];
		for (let i = length(list) - 1; i >= 0; i--) push(rev, list[i]);
		let seen = {}, uniq = [];
		for (let i = 0; i < length(rev); i++) {
			let it = rev[i];
			let did = r.is_obj(it.decision) ? coal(it.decision.decisionId, null) : null;
			if (did == null) did = coal(it.decisionId, null);
			let key;
			if (did != null) key = "d:" + r.raw_text(did);
			else {
				let sa = r.is_obj(it.decision) ? coal(it.decision.selectedActionId, "") : "";
				key = "s:" + r.raw_text(sa) + ":" + r.raw_text(coal(it.stateGeneration, 0));
			}
			if (seen[key] == true) continue;
			seen[key] = true;
			push(uniq, it);
		}
		let out = [];
		for (let i = length(uniq) - 1; i >= 0; i--) push(out, uniq[i]);
		while (length(out) > 64) shift(out);
		emit(out);
		return 0;
	}
	if (cmd == "qual-counter") {
		// stdin qualification; args field now
		let q = as_obj(r.load_input("-"));
		let n = {};
		for (let k in q) n[k] = q[k];
		let f = a[0];
		n[f] = r.num(n[f], 0) + 1;
		n.updatedAt = anum(a[1], 0);
		emit(n);
		return 0;
	}
	if (cmd == "probe-family") {
		let o = r.load_input(a[0]);
		let p = r.is_obj(o) && r.is_arr(o.probes) && length(o.probes) > 0 && r.is_obj(o.probes[0]) ? o.probes[0].family : null;
		printf("%s", r.raw_text(p));
		return 0;
	}
	if (cmd == "observed-action") {
		let fp = a[0] == "--file" ? a[1] : a[0];
		let o = r.load_input(fp);
		if (!r.is_obj(o)) o = {};
		let v = o.observedIp;
		if (v == null) v = o.decisionActionId;
		printf("%s", r.raw_text(v));
		return 0;
	}
	if (cmd == "runtime-action") {
		let fp = a[0] == "--file" ? a[1] : a[0];
		let d = r.load_input(fp);
		if (!r.is_obj(d)) d = {};
		let v = d.runtimeSelectedActionId;
		if (v == null) v = d.selectedActionId;
		printf("%s", r.raw_text(v));
		return 0;
	}
	if (cmd == "candidate-loss") {
		// stdin candidate object; print lossRate raw or null; throughput second line
		let c = as_obj(r.load_input(a[0]));
		printf("%s\n%s", r.is_num(c.lossRate) ? r.raw_text(c.lossRate) : "null", r.raw_text(coal(c.downloadMBps, 0)));
		return 0;
	}
	if (cmd == "last-deferral-reason") {
		let o = r.load_input(a[0]);
		printf("%s", r.raw_text(o.lastDeferralReason));
		return 0;
	}
	if (cmd == "pending-valid") {
		let v = r.load_input(a[0]);
		let ok = r.is_arr(v) && length(v) <= 64;
		if (ok) for (let i = 0; i < length(v); i++) {
			let it = v[i];
			let ex = it.expiresAt == null ? 0 : it.expiresAt;
			if (!r.is_obj(it) || !r.is_obj(it.decision) || !r.is_obj(it.outcome) || !r.is_num(it.dueAt) || !r.is_num(ex)) { ok = false; break; }
		}
		exit(ok ? 0 : 1);
	}
	if (cmd == "array-append") {
		// stdin a; arg item-json -> a + [item]
		let arr = as_arr(r.load_input("-"));
		push(arr, jval(a[0]));
		emit(arr);
		return 0;
	}
	if (cmd == "pending-slice") {
		// argv: remaining-json done current-file
		let rem = as_arr(jval(a[0])), cur = as_arr(r.load_input(a[2]));
		let done = anum(a[1], 0), out = [];
		for (let i = 0; i < length(rem); i++) push(out, rem[i]);
		for (let i = done; i < length(cur); i++) push(out, cur[i]);
		emit(out);
		return 0;
	}
	if (cmd == "pending-iter") {
		// emit each pending item as compact JSON line
		let v = as_arr(r.load_input(a[0]));
		for (let i = 0; i < length(v); i++) printf("%s\n", r.compact(v[i]));
		return 0;
	}
	if (cmd == "item-merge") {
		// stdin item; args key type value ... (s/n/b/now/json)
		let base = as_obj(r.load_input("-"));
		let n = {};
		for (let k in base) n[k] = base[k];
		let i = 0;
		while (i + 2 < length(a)) {
			let key = a[i], ty = a[i + 1], val = a[i + 2];
			if (ty == "now") n[key] = int(r.num(val, 0));
			else if (ty == "s") n[key] = val;
			else if (ty == "n") n[key] = r.num(val, 0);
			else if (ty == "b") n[key] = val == "true";
			else if (ty == "null") n[key] = null;
			else if (ty == "j") n[key] = jval(val);
			i += 3;
		}
		emit(n);
		return 0;
	}
	if (cmd == "decision-field") {
		let it = as_obj(r.load_input("-"));
		let d = r.is_obj(it.decision) ? it.decision : {};
		let v = it.decisionId;
		if (v == null) v = d.decisionId;
		printf("%s", r.raw_text(v));
		return 0;
	}
	if (cmd == "partition-field") {
		let it = as_obj(r.load_input("-"));
		let v = it.partitionKey;
		if (v == null && r.is_obj(it.decision)) v = it.decision.partitionKey;
		printf("%s", r.raw_text(v));
		return 0;
	}
	if (cmd == "outcome-selected") {
		// argv: [item-json-file] -> .outcome.observedIp // .outcome.decisionActionId // .decision.selectedActionId // ""
		let it = as_obj(r.load_input(a[0]));
		let o = as_obj(it.outcome), d = as_obj(it.decision);
		let v = o.observedIp;
		if (v == null) v = o.decisionActionId;
		if (v == null) v = d.selectedActionId;
		printf("%s", r.raw_text(v));
		return 0;
	}
	if (cmd == "outcome-probe-family") {
		let it = as_obj(r.load_input(a[0]));
		let o = as_obj(it.outcome);
		let v = (r.is_arr(o.probes) && length(o.probes) > 0 && r.is_obj(o.probes[0])) ? o.probes[0].family : null;
		printf("%s", r.raw_text(v));
		return 0;
	}
	if (cmd == "item-measurement") {
		let it = as_obj(r.load_input(a[0]));
		let v = it.measurementContext;
		if (v == null && r.is_obj(it.outcome)) v = it.outcome.measurementContext;
		if (v == null) printf("\n"); else emit(v);
		return 0;
	}
	if (cmd == "outcome-measurement") {
		// argv: [outcome-json-file]; omitted arg reads stdin.
		let o = as_obj(r.load_input(a[0]));
		if (o.measurementContext == null) printf("\n"); else emit(o.measurementContext);
		return 0;
	}
	if (cmd == "stored-measurement-trusted") {
		// stdin measurement; exit 0 if authorityAvailable != true or trustedDirect==true and non-empty string pathFingerprint
		let m = r.load_input("-");
		let ok = r.is_obj(m) && (m.authorityAvailable != true || (m.trustedDirect == true && r.is_str(m.pathFingerprint) && length(m.pathFingerprint) > 0));
		exit(ok ? 0 : 1);
	}
	if (cmd == "dead-letter-valid") {
		let v = r.load_input(a[0]);
		exit(r.is_arr(v) ? 0 : 1);
	}
	if (cmd == "dead-letter-push") {
		// stdin current array; arg item-json
		let arr = as_arr(r.load_input("-"));
		push(arr, jval(a[0]));
		while (length(arr) > 64) shift(arr);
		emit(arr);
		return 0;
	}
	if (cmd == "probe-record-blocked") {
		let o = r.load_input(a[0]);
		let ps = as_obj(o).probes;
		let blocked = false;
		if (r.is_arr(ps)) for (let i = 0; i < length(ps); i++) if (r.is_obj(ps[i]) && ps[i].pathBlocked == true) blocked = true;
		exit(blocked ? 0 : 1);
	}

	// ---- inspect / status projection ----
	if (cmd == "inspect-request-raw") {
		emit(request("inspect-" + a[0], a[1], a[2], "org.rill.preview.inspect", a[3], "inspect", null));
		return 0;
	}
	if (cmd == "inspect-summary") {
		let v = r.load_input(a[0]);
		if (!r.is_obj(v)) { emit({}); return 0; }
		emit((v.response.kind == "inspection" && r.is_obj(v.response.summary)) ? v.response.summary : {});
		return 0;
	}
	if (cmd == "status-handshake-ok") {
		let v = r.load_input(a[0]);
		let ok = r.is_obj(v) && v.requestId == a[0] && false;
		// argv: id schema ; stdin response
		let s = v;
		let caps = r.is_arr(s.response.capabilities) ? s.response.capabilities : [];
		ok = r.is_obj(s) && s.requestId == a[0] && s.response.kind == "handshake" && s.apiVersion == 3 && r.is_arr(s.response.capabilities) &&
			s.response.featureSchemaHash == a[1] && index(caps, "org.rill.preview.decide") >= 0 && index(caps, "org.rill.preview.feedback") >= 0 && s.response.handlerApiVersion == 2;
		exit(ok ? 0 : 1);
	}
	if (cmd == "status-available-build") {
		// argv: s h i q m ctx agg package partition mode now schema maxage staleage pending history qualifiedNow lastEffective
		let s = as_obj(r.load_input(a[0]));
		let h = as_obj(r.load_input(a[1]));
		let insp = as_obj(r.load_input(a[2]));
		let q = as_obj(r.load_input(a[3]));
		let m = as_obj(r.load_input(a[4]));
		let ctx = jval(a[5]);
		let agg = jval(a[6]);
		let pkg = a[7], partition = a[8], mode = a[9], now = anum(a[10], 0), schema = a[11];
		let maxAge = anum(a[12], 0), staleAge = anum(a[13], 0);
		let pending = anum(a[14], 0), historyCount = anum(a[15], 0);
		let qualifiedNow = a[16] == "true", lastEffective = a[17] != null ? a[17] : "";
		let reasonCodes = as_arr(h.reasonCodes);
		let near = (used, limit) => (r.is_num(limit) && limit > 0 && r.is_num(used) && used * 10 >= limit * 9);
		let ru = as_obj(insp.resourceUtilization), rp = as_obj(insp.resourceProfile);
		let pressure = h.status == "resource_pressure";
		if (!pressure) for (let i = 0; i < length(reasonCodes); i++) if (reasonCodes[i] == "resource_pressure") pressure = true;
		if (!pressure) pressure = near(ru.stateBytes, rp.maxModelStateBytes) || near(ru.pendingDecisions, rp.maxPendingDecisions) || near(ru.completedDecisions, rp.maxCompletedDecisions);
		let codes = [];
		for (let i = 0; i < length(reasonCodes); i++) push(codes, "" + reasonCodes[i]);
		if (pressure) push(codes, "resource_pressure");
		codes = sorted_str(codes);
		let healthStatus = pressure ? "resource_pressure" : coal(h.status, "unknown");
		let healthHealthy = h.healthy == true;
		let wl = as_arr(q.evaluationWindow), windowLatest = 0;
		for (let i = 0; i < length(wl); i++) {
			let e = as_obj(wl[i]);
			if (e.comparisonResult == "win" || e.comparisonResult == "tie" || e.comparisonResult == "loss") {
				if (r.is_num(e.at) && e.at > windowLatest) windowLatest = e.at;
			}
		}
		let latest = coal(q.evaluationFreshAt, windowLatest);
		if (latest == null) latest = 0;
		let freshness = "none";
		if (r.is_num(latest) && latest == int(latest) && latest > 0) {
			let age = now - latest; if (age < 0) age = 0;
			freshness = age <= maxAge ? "fresh" : (age <= staleAge ? "stale" : "expired");
		}
		let revalPending = q.qualificationRevalidationRequired == true;
		let migrationUnverified = m.contextMigrated == true && !r.is_num(q.revalidationCompletedAt);
		let qstate = q.state;
		let learningState;
		if (m.resetRequired == true) learningState = (m.resetReason == "invalid_or_legacy_snapshot" && healthHealthy) ? "recovering" : "attention";
		else if (pressure || !healthHealthy || mode == "off") learningState = "native";
		else if ((revalPending || migrationUnverified) && !qualifiedNow) learningState = "learning";
		else if (qualifiedNow) learningState = mode == "shadow" ? "observe" : (lastEffective == "assisted" ? "assisted" : "native");
		else if (qstate == "shadow-qualified" || qstate == "guarded-assisted") learningState = "native";
		else learningState = "learning";
		let learningReason;
		if (learningState == "recovering") learningReason = "verified_recovery_in_progress";
		else if (learningState == "attention") learningReason = coal(m.resetReason, "runtime_attention");
		else if (learningState == "learning") learningReason = (revalPending || migrationUnverified) ? "context_migration_revalidation" : "qualification_in_progress";
		else if (learningState == "native") {
			if (pressure) learningReason = "resource_pressure";
			else if (!healthHealthy) learningReason = "runtime_unhealthy";
			else if (mode == "off") learningReason = "automatic_disabled";
			else if (!qualifiedNow) learningReason = "qualification_not_verified";
			else learningReason = "last_run_not_assisted";
		} else if (learningState == "observe") learningReason = "observe_only_mode";
		else learningReason = "qualified";
		let response = as_obj(s.response);
		let rid = r.is_obj(s.runtimeIdentity) ? s.runtimeIdentity : (r.is_obj(response.runtimeIdentity) ? response.runtimeIdentity : {});
		let out = {
			available: true, state: (pressure || !healthHealthy) ? "degraded" : "healthy",
			protocolChannel: coal(response.channel, null), packageChannel: pkg, partitionKey: partition, mode: mode,
			runtimeVersion: coal(rid.version, null), runtimeApiVersion: s.apiVersion,
			capabilities: response.capabilities, featureSchemaVersion: 2, featureSchemaHash: schema,
			modelGeneration: s.modelGeneration, stateGeneration: s.stateGeneration,
			handlerApiVersion: response.handlerApiVersion, health: healthStatus,
			healthHealthy: healthHealthy && !pressure, healthReasonCodes: codes,
			qualificationState: m.resetRequired == true ? "reset-required" : coal(qstate, "cold"),
			learningState: learningState, learningReason: learningReason, runtimeQualified: qualifiedNow,
			validFeedback: r.num(q.validFeedback, 0), attributedFeedback: r.num(q.attributedFeedback, 0),
			feedbackAttempted: r.num(q.feedbackAttempted, 0), feedbackAccepted: r.num(q.feedbackAccepted, 0),
			feedbackRejected: r.num(q.feedbackRejected, 0), feedbackExpired: r.num(q.feedbackExpired, 0),
			feedbackCensored: r.num(q.feedbackCensored, 0), feedbackAttributionFailed: r.num(q.feedbackAttributionFailed, 0),
			feedbackRuntimeError: r.num(q.feedbackRuntimeError, 0), feedbackDuplicateSuppressed: r.num(q.feedbackDuplicateSuppressed, 0),
			feedbackDeadLettered: r.num(q.feedbackDeadLettered, 0),
			qualificationRevalidationRequired: revalPending,
			revalidationBaselineAt: coal(q.revalidationBaselineAt, null),
			contextMigratedAt: coal(q.contextMigratedAt, coal(m.contextMigratedAt, null)),
			delayedCompleted: r.num(q.delayedCompleted, 0), delayedExpired: r.num(q.delayedExpired, 0),
			delayedRejected: r.num(q.delayedRejected, 0), candidateFailures: r.num(q.candidateFailures, 0),
			trainingHealth: coal(q.trainingHealth, "unknown"), evaluationHealth: coal(q.evaluationHealth, "insufficient"),
			qualificationFreshness: freshness,
			trainingWindowSize: coal(q.trainingWindowSize, length(as_arr(q.window))),
			evaluationWindowSize: coal(q.evaluationWindowSize, length(as_arr(q.evaluationWindow))),
			evaluationCount: r.num(q.evaluationCount, 0),
			lastReward: coal(q.lastReward, null), rollingReward: coal(q.rollingReward, null),
			nativeReward: coal(q.nativeReward, null), rillReward: coal(q.rillReward, null),
			rewardDelta: coal(q.rewardDelta, null), shadowRegret: r.num(q.shadowRegret, 0),
			disagreements: r.num(q.disagreements, 0), disagreementWinRate: coal(q.disagreementWinRate, null),
			pendingDelayedFeedback: pending, candidateHistoryCount: historyCount,
			lastResetReason: coal(m.resetReason, null), resetRequired: m.resetRequired == true,
			resourcePressure: pressure, inspect: insp, learningContext: ctx, evidenceAggregate: agg,
			contextChangedAt: coal(m.contextChangedAt, null), contextChanged: m.contextChanged == true,
			contextTransitionPending: m.contextTransitionPending == true,
			contextLineageId: coal(m.lineageId, null),
			confidenceLevel: coal(q.lastDecisionConfidenceLevel, null),
			confidenceReasons: as_arr(q.lastDecisionConfidenceReasons)
		};
		emit(out);
		return 0;
	}
	if (cmd == "status-incompatible-build") {
		// argv: q m ctx agg mode partition pkg pending
		let q = as_obj(r.load_input(a[0]));
		let m = as_obj(r.load_input(a[1]));
		let ctx = jval(a[2]), agg = jval(a[3]);
		let mode = a[4], partition = a[5], pkg = a[6], pending = anum(a[7], 0);
		emit({
			available: false, state: "incompatible", protocolChannel: null, packageChannel: pkg,
			partitionKey: partition, mode: mode, runtimeApiVersion: 3, featureSchemaVersion: 2,
			modelGeneration: 2, qualificationState: m.resetRequired == true ? "reset-required" : q.state,
			learningState: mode == "off" ? "native" : "attention",
			learningReason: mode == "off" ? "automatic_disabled" : "runtime_incompatible",
			runtimeQualified: false, qualificationFreshness: null, pendingDelayedFeedback: pending,
			lastResetReason: coal(m.resetReason, null), resetRequired: m.resetRequired == true,
			validFeedback: r.num(q.validFeedback, 0), attributedFeedback: r.num(q.attributedFeedback, 0),
			feedbackAttempted: r.num(q.feedbackAttempted, 0), feedbackAccepted: r.num(q.feedbackAccepted, 0),
			feedbackRejected: r.num(q.feedbackRejected, 0), feedbackExpired: r.num(q.feedbackExpired, 0),
			feedbackCensored: r.num(q.feedbackCensored, 0), feedbackAttributionFailed: r.num(q.feedbackAttributionFailed, 0),
			feedbackRuntimeError: r.num(q.feedbackRuntimeError, 0), feedbackDuplicateSuppressed: r.num(q.feedbackDuplicateSuppressed, 0),
			qualificationRevalidationRequired: q.qualificationRevalidationRequired == true,
			learningContext: ctx, evidenceAggregate: agg,
			contextChangedAt: coal(m.contextChangedAt, null), contextChanged: m.contextChanged == true,
			contextTransitionPending: m.contextTransitionPending == true,
			contextLineageId: coal(m.lineageId, null),
			confidenceLevel: coal(q.lastDecisionConfidenceLevel, null),
			confidenceReasons: as_arr(q.lastDecisionConfidenceReasons)
		});
		return 0;
	}
	return null;
};
