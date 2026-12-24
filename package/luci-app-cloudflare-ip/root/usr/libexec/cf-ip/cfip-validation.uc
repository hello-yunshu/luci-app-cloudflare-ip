// Facade for the validation-targets ucode migration. Composes the resolver,
// filtering and autodetect submodules and dispatches CLI subcommands for
// cfip-validation-cli.uc. Mirrors the old inline legacy JSON tool contracts exactly.
import * as j from "./cfip-json.uc";
import * as core from "./cfip-core.uc";
import * as c from "./cfip-validation-common.uc";
import * as R from "./cfip-validation-resolvers.uc";
import * as F from "./cfip-validation-filtering.uc";
import * as A from "./cfip-validation-autodetect.uc";

let fs = require("fs");

export function cli(argv) {
	let cmd = length(argv) > 0 ? argv[0] : "";
	let args = length(argv) > 1 ? slice(argv, 1, length(argv)) : [];
	let raw = fs.stdin.read("all");
	let stdin = null;
	if (raw != null && length(trim(raw)) > 0) {
		try { stdin = json(raw); } catch (e) { stdin = null; }
	}

	let finish = function(res) {
		if (res == null) return 2;
		if (res.rc != null) return res.rc;
		if (res.lines != null) {
			if (length(res.lines) > 0) printf("%s\n", join("\n", res.lines));
			return 0;
		}
		if (res.raw != null) { printf("%s", res.raw); return 0; }
		if (exists(res, "emit")) { j.emit(res.emit); return 0; }
		return 0;
	};

	// --- Generic JSON primitives -------------------------------------------
	if (cmd == "v-get") {
		let v = c.coalesce_get(stdin, args[0], args[1] == null ? "" : args[1]);
		return finish({ raw: c.raw_scalar(v) });
	}
	if (cmd == "v-count") {
		return finish({ emit: length(type(stdin) == "array" ? stdin : []) });
	}
	if (cmd == "v-arr-push") {
		return finish({ emit: c.arr_push(stdin, c.argv_json(args[0])) });
	}
	if (cmd == "v-arr-push-str") {
		return finish({ emit: c.arr_push_str(stdin, args[0]) });
	}
	if (cmd == "v-lines") {
		let arr = type(stdin) == "array" ? stdin : [];
		let lines = [];
		for (let x in arr) push(lines, j.json_compact(x));
		return finish({ lines: lines });
	}
	if (cmd == "v-lines-raw") {
		let arr = type(stdin) == "array" ? stdin : [];
		let lines = [];
		for (let x in arr) push(lines, c.raw_scalar(x));
		return finish({ lines: lines });
	}
	if (cmd == "v-field-lines") {
		let arr = c.get_path(stdin, args[0]);
		let lines = [];
		for (let x in type(arr) == "array" ? arr : []) push(lines, c.raw_scalar(x));
		return finish({ lines: lines });
	}
	if (cmd == "v-lines-tsv") {
		let arr = type(stdin) == "array" ? stdin : [];
		let fields = split(args[0] || "", ",");
		let lines = [];
		for (let x in arr) {
			let row = [];
			for (let f in fields) push(row, c.raw_scalar(c.get_path(x, f)));
			push(lines, join("\t", row));
		}
		return finish({ lines: lines });
	}
	if (cmd == "v-emit") return finish({ emit: stdin });
	if (cmd == "v-unique-by-ip") return finish({ emit: c.unique_by_ip(stdin) });
	if (cmd == "auto-load-samples") return finish({ emit: c.load_samples_file(args[0]) });

	// --- Shared core facade (compatible with cfip-report-cli) --------------
	if (cmd == "vt-combine") {
		let generic = type(stdin) == "array" ? stdin : [];
		return finish({ emit: core.combine_targets(args[0] || "", generic) });
	}
	if (cmd == "vt-fingerprint") {
		let targets = type(stdin) == "array" ? stdin : [];
		return finish({ raw: core.targets_fingerprint(targets, args[0] || "") });
	}

	// --- Resolvers / DNS ----------------------------------------------------
	if (cmd == "resolver-configured") return finish(R.resolver_configured(args));
	if (cmd == "resolver-dns-servers") return finish(R.resolver_dns_servers(stdin));
	if (cmd == "resolver-add") return finish(R.resolver_add(stdin, args));
	if (cmd == "resolver-wrap") return finish(R.resolver_wrap(stdin, args));
	if (cmd == "dns-unavailable") return finish(R.dns_unavailable(args));
	if (cmd == "lines-unique") return finish(R.lines_unique_array(raw));
	if (cmd == "dns-result") return finish(R.dns_result(stdin, args));
	if (cmd == "prove-unsupported") return finish(R.prove_unsupported(args));
	if (cmd == "prove-tcp-placeholder") return finish(R.prove_tcp_placeholder(args));
	if (cmd == "prove-result") return finish(R.prove_result(args, args[5], args[6]));
	if (cmd == "anchor-expand") return finish(R.anchor_expand(args));
	if (cmd == "anchor-has-targets") return finish(R.anchor_has_targets(stdin));
	if (cmd == "anchor-skipped") return finish(R.anchor_skipped());
	if (cmd == "anchor-resolvers") return finish(R.anchor_resolvers(stdin));
	if (cmd == "summary-resolver-excluded") return finish(R.summary_resolver_excluded(stdin, args));
	if (cmd == "summary-resolver-skipped") return finish(R.summary_resolver_skipped(stdin, args[0]));
	if (cmd == "anchor-result-merge") return finish(R.anchor_result_merge(stdin, args));
	if (cmd == "anchor-merge") return finish(R.anchor_merge(stdin, args));
	if (cmd == "anchor-target-hosts") return finish(R.anchor_target_hosts(stdin));
	if (cmd == "summary-resolver-used") return finish(R.summary_resolver_used(stdin, args));
	if (cmd == "anchor-truncate") return finish(R.anchor_truncate(stdin, args));
	if (cmd == "anchor-any-state") return finish(R.anchor_any_state(stdin, args));
	if (cmd == "anchor-final") return finish(R.anchor_final(args));
	if (cmd == "verify-ports") return finish(R.verify_ports(stdin));
	if (cmd == "verify-ips") return finish(R.verify_ips(stdin));
	if (cmd == "verify-failure") return finish(R.verify_failure(args));
	if (cmd == "verify-success") return finish(R.verify_success(args));

	// --- Filtering ----------------------------------------------------------
	if (cmd == "probe-summary") return finish(F.probe_summary(stdin));
	if (cmd == "candidate-record") return finish(F.candidate_record(args));
	if (cmd == "coarse-merge") return finish(F.coarse_merge(args));
	if (cmd == "inject-protected") return finish(F.inject_protected(stdin, args));
	if (cmd == "select-shortlist") return finish(F.select_shortlist(stdin, args));
	if (cmd == "anchor-colos") return finish(F.anchor_colos(stdin));
	if (cmd == "review-find") return finish(F.review_find(args));
	if (cmd == "review-samples-init") return finish(F.review_samples_init(stdin));
	if (cmd == "review-samples-push") return finish(F.review_samples_push(stdin, args));
	if (cmd == "review-partial") return finish(F.review_partial(args));
	if (cmd == "review-full") return finish(F.review_full(args));
	if (cmd == "review-finalize") return finish(F.review_finalize(stdin, args));
	if (cmd == "flaky-penalty") return finish(F.flaky_penalty(stdin));

	// --- Autodetect ---------------------------------------------------------
	if (cmd == "parse-fail") return finish(A.parse_fail(args));
	if (cmd == "parse-error-passthrough") return finish(A.parse_error_passthrough(stdin));
	if (cmd == "parse-result") return finish(A.parse_result(args));
	if (cmd == "auto-sample-add") return finish(A.auto_sample_add(stdin, args));
	if (cmd == "auto-safe-record") return finish(A.auto_safe_record(stdin));
	if (cmd == "auto-suggestion") return finish(A.auto_suggestion(args));
	if (cmd == "auto-safe-samples") return finish(A.auto_safe_samples(stdin));
	if (cmd == "auto-fail") return finish(A.auto_fail(args));
	if (cmd == "auto-literal-addresses") return finish(A.auto_literal_addresses(args));
	if (cmd == "auto-literal-summary") return finish(A.auto_literal_summary(stdin, args));
	if (cmd == "auto-configured-candidates") return finish(A.auto_configured_candidates(args));
	if (cmd == "auto-proof-failed-summary") return finish(A.auto_proof_failed_summary(stdin));
	if (cmd == "auto-addr-push") return finish(A.auto_addr_push(stdin, args));
	if (cmd == "auto-domain-summary") return finish(A.auto_domain_summary(stdin, args));
	if (cmd == "auto-negative-summary") return finish(A.auto_resolver_summary(stdin, args, "negative"));
	if (cmd == "auto-filtered-summary") return finish(A.auto_resolver_summary(stdin, args, "filtered"));
	if (cmd == "auto-unavailable-summary") return finish(A.auto_unavailable_summary(stdin, args));
	if (cmd == "auto-resolved-summary") return finish(A.auto_resolved_summary(stdin, args));
	if (cmd == "auto-budget-query") return finish(A.auto_budget_query(args));
	if (cmd == "auto-mk-base") return finish(A.auto_mk_base(args));
	if (cmd == "auto-target") return finish(A.auto_target(stdin, args));
	if (cmd == "auto-config") return finish(A.auto_config(stdin, args));
	if (cmd == "auto-wrap-array") return finish(A.auto_wrap_array(stdin));
	if (cmd == "auto-cfg-final") return finish(A.auto_cfg_final(stdin));
	if (cmd == "auto-sample-stats") return finish(A.auto_sample_stats(stdin, args));
	if (cmd == "auto-safe-headers") return finish(A.auto_safe_headers(stdin));
	if (cmd == "auto-sig") return finish({ raw: A.auto_sig(stdin).emit });
	if (cmd == "auto-final") return finish(A.auto_final(args));
	if (cmd == "status-summary") return finish(A.status_summary(stdin, args));

	return 2;
};
