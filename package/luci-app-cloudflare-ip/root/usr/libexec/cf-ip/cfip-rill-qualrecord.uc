// CFI Rill qualification record projection and recovery math helpers.

import * as r from "./cfip-rill-core.uc";
import * as j from "./cfip-json.uc";

function copy_obj(o) {
	let out = {};
	if (r.is_obj(o)) for (let k in o) out[k] = o[k];
	return out;
};

function tail(arr, n) {
	if (n <= 0) return [];
	if (length(arr) <= n) return slice(arr, 0, length(arr));
	return slice(arr, length(arr) - n, length(arr));
};

function median_lower(arr) {
	let n = sort(r.nums(arr));
	let len = length(n);
	if (len == 0) return null;
	return n[(len - 1) / 2 | 0];
};

function p95_of(arr) {
	let n = sort(r.nums(arr));
	let len = length(n);
	if (len == 0) return null;
	let idx = (len * 0.95) | 0;
	if (idx > len - 1) idx = len - 1;
	return n[idx];
};

function mean_num(arr, def) {
	let n = r.nums(arr);
	if (length(n) == 0) return def;
	let s = 0;
	for (let x in n) s += x;
	return s / (length(n) * 1.0);
};

function jdefault(v, def) {
	return (v == null || v == false) ? def : v;
};

function compare_result(delta) {
	if (!r.is_num(delta)) return "unavailable";
	if (delta > 0.02) return "win";
	if (delta < -0.02) return "loss";
	return "tie";
};

function json_val(raw) {
	if (raw == null || raw == "") return null;
	try { return json(raw); } catch (e) { return null; };
};

function parse_num_text(raw) {
	if (raw == null) return null;
	let t = r.trim("" + raw);
	if (!match(t, /^-?[0-9]+([.][0-9]+)?$/)) return null;
	let x = json_val(t);
	return r.is_num(x) ? x : null;
};

function median_avg(arr) {
	let n = sort(r.nums(arr));
	let len = length(n);
	if (len == 0) return null;
	if (len % 2 == 1) return n[(len - 1) / 2 | 0];
	return (n[len / 2 - 1] + n[len / 2]) / 2.0;
};

function anum(v, def) {
	if (def == null) def = 0;
	if (r.is_num(v)) return v;
	if (r.is_str(v)) { let t = r.trim(v); if (t == "") return def; let x = null; try { x = +t; } catch (e) { x = null; } if (r.is_num(x)) return x; }
	return def;
};

export function qualification_default(minimum) {
	return { state: "cold", validFeedback: 0, attributedFeedback: 0, feedbackAttempted: 0,
		feedbackAccepted: 0, feedbackRejected: 0, feedbackExpired: 0, feedbackCensored: 0,
		feedbackAttributionFailed: 0, feedbackRuntimeError: 0, feedbackDuplicateSuppressed: 0,
		delayedCompleted: 0, delayedExpired: 0, delayedRejected: 0, disagreements: 0,
		disagreementWin: 0, disagreementLoss: 0, disagreementTie: 0, disagreementWinRate: null,
		errors: 0, candidateFailures: 0, recentRewards: [], window: [], trainingWindow: [],
		evaluationWindow: [], feedbackLedger: {}, feedbackEvents: [],
		legacyEvaluationCompatibility: true, lastReward: null, rollingReward: null,
		nativeReward: null, rillReward: null, rewardDelta: null, shadowRegret: 0,
		minFeedbackSamples: minimum, minDisagreementSamples: 10, trainingHealth: "cold",
		evaluationHealth: "insufficient", evaluationFreshAt: null,
		qualificationRevalidationRequired: false, revalidationBaselineAt: null,
		revalidationCompletedAt: null, lastDecisionConfidenceLevel: null,
		lastDecisionConfidenceReasons: [], updatedAt: null };
};

export function qual_record(args) {
	// args: status outcome attribution delayed error reward_raw outcome_file identity_json now minimum epsilon training_max_age max_age
	let status = args[0] == null ? "" : args[0];
	let candidate_outcome = args[1] == null ? "" : args[1];
	let attribution = args[2] == null ? "" : args[2];
	let delayed_s = args[3] == null ? "" : args[3];
	let error_s = args[4] == null ? "" : args[4];
	let reward_raw = args[5] == null ? "" : args[5];
	let outcome_file = args[6] == null ? "" : args[6];
	let identity = json_val(args[7] == null || args[7] == "" ? "{}" : args[7]);
	if (!r.is_obj(identity)) identity = {};
	let now = anum(args[8], 0);
	let minimum = anum(args[9], 30);
	let epsilon = anum(args[10], 0.02);
	let training_max_age = anum(args[11], 604800);
	let max_age = anum(args[12], 86400);
	let delayed = delayed_s == "true";
	let error = error_s == "true";
	let reward_val = reward_raw == "" ? null : json_val(reward_raw);

	let current = r.load_file(r.env("CFIP_RILL_QUALIFICATION_FILE", ""));
	if (!r.is_obj(current)) current = qualification_default(minimum);
	else current = copy_obj(current);

	// Extract counters / windows.
	let state = current.state;
	if (state == null || state == false || state == "") state = "cold";
	let count = r.num(jdefault(current.validFeedback, 0), 0);
	let attributed = r.num(jdefault(current.attributedFeedback, 0), 0);
	let feedback_attempted = r.num(jdefault(current.feedbackAttempted, 0), 0);
	let feedback_accepted = r.num(jdefault(current.feedbackAccepted, 0), 0);
	let feedback_rejected = r.num(jdefault(current.feedbackRejected, 0), 0);
	let feedback_expired = r.num(jdefault(current.feedbackExpired, 0), 0);
	let feedback_censored = r.num(jdefault(current.feedbackCensored, 0), 0);
	let feedback_attribution_failed = r.num(jdefault(current.feedbackAttributionFailed, 0), 0);
	let feedback_runtime_error = r.num(jdefault(current.feedbackRuntimeError, 0), 0);
	let feedback_duplicate = r.num(jdefault(current.feedbackDuplicateSuppressed, 0), 0);
	let feedback_dead_lettered = r.num(jdefault(current.feedbackDeadLettered, 0), 0);
	let completed = r.num(jdefault(current.delayedCompleted, 0), 0);
	let delayed_expired = r.num(jdefault(current.delayedExpired, 0), 0);
	let delayed_rejected = r.num(jdefault(current.delayedRejected, 0), 0);
	let errors = r.num(jdefault(current.errors, 0), 0);
	let failures = r.num(jdefault(current.candidateFailures, 0), 0);
	let recent_rewards = r.is_arr(current.recentRewards) ? slice(current.recentRewards, 0, length(current.recentRewards)) : [];
	let training_window = [];
	if (r.is_arr(current.trainingWindow)) training_window = slice(current.trainingWindow, 0, length(current.trainingWindow));
	else if (r.is_arr(current.window)) training_window = slice(current.window, 0, length(current.window));
	let feedback_ledger = r.is_obj(current.feedbackLedger) ? current.feedbackLedger : {};
	let feedback_events = r.is_arr(current.feedbackEvents) ? slice(current.feedbackEvents, 0, length(current.feedbackEvents)) : [];
	let revalidation_required = current.qualificationRevalidationRequired == true;
	let revalidation_baseline = r.num(jdefault(current.revalidationBaselineAt, 0), 0);
	let reval_completed_raw = current.revalidationCompletedAt;
	let revalidation_completed_at = "";
	if (r.is_num(reval_completed_raw)) revalidation_completed_at = "" + reval_completed_raw;
	else if (r.is_str(reval_completed_raw)) revalidation_completed_at = reval_completed_raw;
	let evaluation_window = [];
	let legacy_evaluation = false;
	if (exists(current, "evaluationWindow")) {
		evaluation_window = r.is_arr(current.evaluationWindow) ? slice(current.evaluationWindow, 0, length(current.evaluationWindow)) : [];
		if (current.legacyEvaluationCompatibility == true) legacy_evaluation = true;
	} else {
		evaluation_window = r.is_arr(current.window) ? slice(current.window, 0, length(current.window)) : [];
		legacy_evaluation = true;
	}
	let decision_id = r.is_str(identity.decisionId) ? identity.decisionId : (identity.decisionId == null ? "" : r.raw_text(identity.decisionId));
	let lineage = r.is_str(identity.stateLineage) ? identity.stateLineage : (identity.stateLineage == null ? "" : r.raw_text(identity.stateLineage));
	let context_fp = r.is_str(identity.contextFingerprint) ? identity.contextFingerprint : (identity.contextFingerprint == null ? "" : r.raw_text(identity.contextFingerprint));
	let state_generation = identity.stateGeneration == null ? null : identity.stateGeneration;
	let runtime_action = r.is_str(identity.runtimeSelectedActionId) ? identity.runtimeSelectedActionId : (identity.runtimeSelectedActionId == null ? "" : r.raw_text(identity.runtimeSelectedActionId));
	let event_reason = r.is_str(identity.reason) ? identity.reason : (identity.reason == null ? "" : r.raw_text(identity.reason));

	// Status derivation.
	let valid_status = ["accepted", "rejected", "expired", "censored", "attribution_failed", "runtime_error", "duplicate", "attempted", "evaluation"];
	let status_ok = false;
	for (let x in valid_status) if (status == x) status_ok = true;
	if (!status_ok) {
		if (candidate_outcome == "" && outcome_file == "") status = "evaluation";
		else if (attribution == "true") status = "accepted";
		else if (error) status = "runtime_error";
		else status = "censored";
	}
	if (status != "evaluation") feedback_attempted++;
	if (decision_id != "") {
		let prior = "none";
		if (r.is_obj(feedback_ledger) && r.is_obj(feedback_ledger[decision_id]) && feedback_ledger[decision_id].status != null && feedback_ledger[decision_id].status != false)
			prior = r.raw_text(feedback_ledger[decision_id].status);
		let has_training_id = false;
		for (let row in training_window) if (r.is_obj(row) && row.decisionId == decision_id) has_training_id = true;
		if ((prior == "accepted" && status == "accepted") || (status == "accepted" && has_training_id)) status = "duplicate";
		if ((prior == "rejected" || prior == "expired") && status == "accepted") status = "duplicate";
	}
	if (status == "accepted") {
		count++; attributed++; feedback_accepted++;
		if (candidate_outcome == "failure") failures++;
		if (delayed) completed++;
		if (r.is_num(reward_val)) {
			push(recent_rewards, reward_val);
			recent_rewards = tail(recent_rewards, 32);
		}
	} else if (status == "rejected") feedback_rejected++;
	else if (status == "expired") { feedback_expired++; delayed_expired++; }
	else if (status == "censored") feedback_censored++;
	else if (status == "attribution_failed") feedback_attribution_failed++;
	else if (status == "runtime_error") { feedback_runtime_error++; errors++; }
	else if (status == "duplicate") feedback_duplicate++;

	let verdict = status;
	if (decision_id != "" && status != "duplicate" && status != "attempted") {
		let entries = [];
		let found = false;
		for (let k in feedback_ledger) {
			let val = feedback_ledger[k];
			if (k == decision_id) {
				val = { status: verdict, reason: (event_reason == "" ? null : event_reason), at: now,
					modelGeneration: 2, stateGeneration: state_generation, reward: reward_val };
				found = true;
			}
			push(entries, { key: k, value: val });
		}
		if (!found) push(entries, { key: decision_id, value: { status: verdict, reason: (event_reason == "" ? null : event_reason),
			at: now, modelGeneration: 2, stateGeneration: state_generation, reward: reward_val } });
		entries = sort(entries, (a, b) => {
			let x = r.num(jdefault(a.value.at, 0), 0), y = r.num(jdefault(b.value.at, 0), 0);
			return x < y ? -1 : (x > y ? 1 : 0);
		});
		entries = tail(entries, 256);
		let outledger = {};
		for (let e in entries) outledger[e.key] = e.value;
		feedback_ledger = outledger;
	}
	push(feedback_events, { decisionId: (decision_id == "" ? null : decision_id), status: verdict,
		reason: (event_reason == "" ? null : event_reason), candidateOutcome: candidate_outcome,
		delayed: delayed, reward: reward_val, at: now });
	feedback_events = tail(feedback_events, 64);
	if (status == "accepted") {
		push(training_window, { evidenceType: "training", decisionId: (decision_id == "" ? null : decision_id),
			stateLineage: (lineage == "" ? null : lineage), contextFingerprint: (context_fp == "" ? null : context_fp),
			modelGeneration: 2, stateGeneration: state_generation,
			runtimeSelectedActionId: (runtime_action == "" ? null : runtime_action),
			candidateOutcome: candidate_outcome, attributed: true, delayed: delayed, error: false,
			reward: reward_val, at: now });
		training_window = tail(training_window, 64);
	} else if (status == "runtime_error") {
		push(training_window, { evidenceType: "feedback_error", decisionId: (decision_id == "" ? null : decision_id),
			stateLineage: (lineage == "" ? null : lineage), contextFingerprint: (context_fp == "" ? null : context_fp),
			modelGeneration: 2, stateGeneration: state_generation,
			runtimeSelectedActionId: (runtime_action == "" ? null : runtime_action),
			candidateOutcome: candidate_outcome, attributed: false, delayed: delayed, error: true,
			reward: reward_val, at: now });
		if (decision_id != "") {
			let last = -1;
			for (let i = 0; i < length(training_window); i++) {
				let row = training_window[i];
				if (r.is_obj(row) && row.error == true && row.decisionId == decision_id) last = i;
			}
			if (last >= 0) {
				let cleaned = [];
				for (let i = 0; i < length(training_window); i++) {
					let row = training_window[i];
					let matchrow = r.is_obj(row) && row.error == true && row.decisionId == decision_id;
					if (!matchrow || i == last) push(cleaned, row);
				}
				training_window = cleaned;
			}
		}
		training_window = tail(training_window, 64);
	}
	if (status == "accepted" && outcome_file != "" && r.load_file(outcome_file) != null) {
		let outcome = r.load_file(outcome_file);
		if (r.is_obj(outcome)) {
			let nr_raw = null, rr_raw = null;
			for (let k in ["nativeCounterfactualReward", "nativeReward"]) {
				if (exists(outcome, k) && outcome[k] != null && outcome[k] != false) { nr_raw = outcome[k]; break; }
			}
			for (let k in ["rillShadowReward", "reward"]) {
				if (exists(outcome, k) && outcome[k] != null && outcome[k] != false) { rr_raw = outcome[k]; break; }
			}
			let native_reward = r.is_num(nr_raw) ? nr_raw : parse_num_text(nr_raw == null ? null : r.raw_text(nr_raw));
			let rill_reward = r.is_num(rr_raw) ? rr_raw : parse_num_text(rr_raw == null ? null : r.raw_text(rr_raw));
			let delta_raw = null;
			if (exists(outcome, "rewardDelta") && outcome.rewardDelta != null && outcome.rewardDelta != false) delta_raw = outcome.rewardDelta;
			let delta = r.is_num(delta_raw) ? delta_raw : parse_num_text(delta_raw == null ? null : r.raw_text(delta_raw));
			let disagreement = outcome.disagreement == true;
			if (disagreement && legacy_evaluation) {
				push(evaluation_window, { evaluationSource: "shadow", decisionId: (decision_id == "" ? null : decision_id),
					nativeReward: native_reward, rillReward: rill_reward, rewardDelta: delta,
					comparisonResult: compare_result(delta), at: now });
				evaluation_window = tail(evaluation_window, 64);
			}
		}
	}

	let training_count = length(training_window);
	let training_attributed = 0, training_delayed = 0, training_errors = 0;
	for (let row in training_window) {
		if (!r.is_obj(row)) continue;
		if (row.attributed == true) training_attributed++;
		if (row.delayed == true) training_delayed++;
		if (row.error == true) training_errors++;
	}
	let eval_count = 0, wins = 0, losses = 0, ties = 0, severe = 0;
	let deltas = [], nativeRewards = [], rillRewards = [];
	for (let row in evaluation_window) {
		if (!r.is_obj(row)) continue;
		let cr = row.comparisonResult;
		let rd = row.rewardDelta;
		let is_comp = (cr == "win" || cr == "tie" || cr == "loss");
		if (is_comp) eval_count++;
		if (cr == "win" || (r.is_num(rd) && rd > epsilon)) wins++;
		if (cr == "loss" || (r.is_num(rd) && rd < -epsilon)) losses++;
		if (cr == "tie" || (r.is_num(rd) && rd >= -epsilon && rd <= epsilon)) ties++;
		if (r.is_num(rd)) {
			push(deltas, rd);
			if (rd < -0.25) severe++;
		}
		if (r.is_num(row.nativeReward)) push(nativeRewards, row.nativeReward);
		if (r.is_num(row.rillReward)) push(rillRewards, row.rillReward);
	}
	let mean_delta = length(deltas) > 0 ? mean_num(deltas, null) : null;
	let median_delta = length(deltas) > 0 ? median_avg(deltas) : null;
	let recent_median = length(recent_rewards) > 0 ? median_avg(recent_rewards) : null;
	let newest_training = 0;
	for (let row in training_window) if (r.is_obj(row) && r.is_num(row.at) && row.at > newest_training) newest_training = row.at;
	let training_healthy = count >= minimum && training_count > 0 && (training_count - training_errors) > 0
		&& training_attributed == (training_count - training_errors)
		&& training_delayed * 100 >= training_count * 80
		&& training_errors * 100 <= training_count * 5;
	if (training_healthy) {
		if (recent_median != null && recent_median < 0) training_healthy = false;
		if (newest_training != 0 && now - newest_training > training_max_age) training_healthy = false;
	}
	let latest_eval = 0;
	for (let row in evaluation_window) {
		if (!r.is_obj(row)) continue;
		let cr = row.comparisonResult;
		if ((cr == "win" || cr == "tie" || cr == "loss") && r.is_num(row.at) && row.at > latest_eval) latest_eval = row.at;
	}
	let eval_healthy = (eval_count >= 10 && severe * 100 <= eval_count * 10);
	if (median_delta != null && median_delta < -0.05) eval_healthy = false;
	let eval_health = "";
	if (eval_count == 0) eval_health = "cold";
	else if (eval_count < 10) eval_health = "insufficient";
	else if (severe * 100 > eval_count * 10 || (median_delta != null && median_delta < -0.05)) eval_health = "negative";
	else if (latest_eval > 0 && now - latest_eval > max_age) eval_health = "stale";
	else if (eval_healthy) eval_health = "healthy";
	else eval_health = "insufficient";
	if (eval_health != "healthy" && eval_health != "stale") eval_healthy = false;
	let was_qualified = (state == "guarded-assisted" || state == "shadow-qualified");
	let revalidation_done = false;
	if (revalidation_required) {
		let post_training = 0, post_eval = 0;
		for (let row in training_window) {
			if (r.is_obj(row) && r.is_num(row.at) && row.at >= revalidation_baseline
				&& r.is_str(row.decisionId) && row.error != true) post_training++;
		}
		for (let row in evaluation_window) {
			if (!r.is_obj(row)) continue;
			let cr = row.comparisonResult;
			if (r.is_num(row.at) && row.at >= revalidation_baseline && (cr == "win" || cr == "tie" || cr == "loss")) post_eval++;
		}
		if (post_training >= minimum && post_eval >= 10) {
			revalidation_done = true;
			revalidation_completed_at = "" + now;
		}
	}
	if (state != "reset-required") {
		if (revalidation_done && training_healthy && eval_healthy) state = "shadow-qualified";
		else if (revalidation_required) state = "shadow";
		else if (training_healthy && eval_healthy) state = "shadow-qualified";
		else if (was_qualified || state == "shadow") state = "shadow";
		else if (count > 0) state = "learning";
		else state = "cold";
	}
	let revalidation_still_required = revalidation_required;
	if (revalidation_done) revalidation_still_required = false;

	let recent_reward_median = recent_median;
	let last_reward = length(recent_rewards) > 0 ? recent_rewards[length(recent_rewards) - 1] : null;
	let rolling_reward = length(recent_rewards) > 0 ? mean_num(recent_rewards, null) : null;
	let native_reward_mean = length(nativeRewards) > 0 ? mean_num(nativeRewards, null) : null;
	let rill_reward_mean = length(rillRewards) > 0 ? mean_num(rillRewards, null) : null;
	let shadow_regret = 0;
	for (let x in deltas) if (x < 0) shadow_regret += -x;
	let reval_completed_num = null;
	if (revalidation_completed_at != "") {
		let x = parse_num_text(revalidation_completed_at);
		if (x != null) reval_completed_num = x;
	}

	return { state: state, validFeedback: count, attributedFeedback: attributed,
		feedbackAttempted: feedback_attempted, feedbackAccepted: feedback_accepted,
		feedbackRejected: feedback_rejected, feedbackExpired: feedback_expired,
		feedbackCensored: feedback_censored, feedbackAttributionFailed: feedback_attribution_failed,
		feedbackRuntimeError: feedback_runtime_error, feedbackDuplicateSuppressed: feedback_duplicate,
		feedbackDeadLettered: feedback_dead_lettered, feedbackLedger: feedback_ledger,
		feedbackEvents: feedback_events, delayedCompleted: completed, delayedExpired: delayed_expired,
		delayedRejected: delayed_rejected, errors: errors, candidateFailures: failures,
		recentRewards: recent_rewards, recentRewardMedian: recent_reward_median,
		window: training_window, trainingWindow: training_window, evaluationWindow: evaluation_window,
		legacyEvaluationCompatibility: legacy_evaluation, lastReward: last_reward,
		rollingReward: rolling_reward, nativeReward: native_reward_mean,
		rillReward: rill_reward_mean, rewardDelta: mean_delta, medianRewardDelta: median_delta,
		shadowRegret: shadow_regret, disagreements: eval_count, disagreementWin: wins,
		disagreementLoss: losses, disagreementTie: ties,
		disagreementWinRate: (eval_count > 0 ? wins * 1.0 / eval_count : null),
		recentWindowErrors: training_errors, windowSize: training_count,
		trainingWindowSize: training_count,
		newestTrainingAt: (newest_training == 0 ? null : newest_training),
		trainingMaxAgeSeconds: training_max_age, evaluationWindowSize: length(evaluation_window),
		evaluationCount: eval_count, severeRegressionCount: severe,
		trainingHealth: (training_healthy ? "healthy" : "insufficient"),
		evaluationHealth: eval_health, minFeedbackSamples: minimum, minDisagreementSamples: 10,
		evaluationFreshAt: (latest_eval == 0 ? null : latest_eval),
		evaluationMaxAgeSeconds: max_age,
		qualificationRevalidationRequired: revalidation_still_required,
		revalidationBaselineAt: (revalidation_baseline == 0 ? null : revalidation_baseline),
		revalidationCompletedAt: reval_completed_num, updatedAt: now };
};
