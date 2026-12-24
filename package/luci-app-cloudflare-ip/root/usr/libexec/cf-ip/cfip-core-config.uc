// Configuration loading and validation plus validation summary projection.
import * as j from "./cfip-json.uc";
import { combine_targets, legacy_targets, normalize_targets, redact_targets, targets_fingerprint } from "./cfip-core-targets.uc";
import { all_digits, coalesce, env, is_ip_literal, is_pos_int_str, is_space_all, is_uint_str, normalize_domain_list, remove_ws } from "./cfip-core-text.uc";

export function github_mirror_ok(v) {
	if (v == "") return { ok: true };
	if (substr(v, 0, 8) != "https://" || length(v) <= 8) return { ok: false, error: "github_mirror must use https" };
	for (let i = 0; i < length(v); i++) {
		let c = ord(substr(v, i, 1));
		if (c <= 32 || c == 127) return { ok: false, error: "github_mirror must use https" };
	}
	if (substr(v, length(v) - 1, 1) != "/") return { ok: false, error: "github_mirror must end with /" };
	return { ok: true };
};
export function load_cfg() {
	let c = {};
	let s = function(name, def) {
		let v = getenv(name);
		c[name] = v == null ? def : v;
	};
	s("CFIP_ENABLED", "false");
	s("CFIP_IP_COUNT", "4");
	s("CFIP_BYPASS_PROXY", "1");
	s("CFIP_IP_TYPE", "ipv4");
	s("CFIP_SPEEDTEST_PROTOCOL", "tcp");
	s("CFIP_SPEEDTEST_CFCOLO", "");
	s("CFIP_SPEEDTEST_DN", "8");
	s("CFIP_SPEEDTEST_DT", "6");
	s("CFIP_SPEEDTEST_TLL", "40");
	s("CFIP_SPEEDTEST_TL", "");
	s("CFIP_SPEEDTEST_THREADS", "200");
	s("CFIP_SPEEDTEST_PING_COUNT", "3");
	s("CFIP_STARTUP_DELAY", "");
	s("CFIP_WORK_DIR", "/usr/bin");
	s("CFIP_CRON_INTERVAL", "6h");
	s("CFIP_CANDIDATE_BUDGET", "128");
	s("CFIP_PROBE_TOP_COUNT", c.CFIP_IP_COUNT);
	s("CFIP_PROBE_CONCURRENCY", "4");
	s("CFIP_PROBE_TIMEOUT", "8");
	s("CFIP_MEASUREMENT_TIMEOUT", "180");
	s("CFIP_RECOVERY_TIMEOUT", "30");
	s("CFIP_PROBE_BATCH_SIZE", "4");
	s("CFIP_MAX_PROBE_COUNT", c.CFIP_PROBE_TOP_COUNT);
	s("CFIP_EARLY_STOP_ENABLED", "true");
	s("CFIP_ADAPTIVE_MEASUREMENT_ENABLED", "true");
	s("CFIP_ADAPTIVE_MEASUREMENT_MODE", "shadow");
	s("CFIP_ADAPTIVE_TARGET_RATIO_PERCENT", "25");
	s("CFIP_ADAPTIVE_MIN_PROBE_COUNT", "8");
	s("CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT", "10");
	s("CFIP_ADAPTIVE_MIN_EVIDENCE", "50");
	s("CFIP_ADAPTIVE_EVIDENCE_WINDOW", "100");
	s("CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS", "604800");
	s("CFIP_ADAPTIVE_AUDIT_INTERVAL", "20");
	s("CFIP_ADAPTIVE_AUDITS_PER_INTERVAL", "1");
	s("CFIP_ADAPTIVE_MAX_PROBE_COUNT", "60");
	s("CFIP_ADAPTIVE_EXPANSION_BATCH_SIZE", "8");
	s("CFIP_BUILTIN_SOURCES", "cloudflare-official-v4 cloudflare-official-v6");
	s("CFIP_SOURCE_POLICY", "balanced");
	s("CFIP_GITHUB_MIRROR", "");
	s("CFIP_DOWNLOAD_RETRIES", "3");
	s("CFIP_DOWNLOAD_RETRY_DELAY", "5");
	s("CFIP_VERBOSE", "false");
	s("CFIP_CRON_CUSTOM", "");
	s("CFIP_VALIDATION_DOMAINS", "");
	s("CFIP_VALIDATION_TARGETS", "");
	s("CFIP_DNS_RESOLVER", "");
	s("CFIP_PUBLISH_ENABLED", "false");
	s("CFIP_PUBLISH_BIND", "");
	s("CFIP_PUBLISH_PORT", "12345");
	s("CFIP_HOSTS_ENABLED", "false");
	s("CFIP_RILL_ENABLED", "false");
	s("CFIP_RILL_MODE", "shadow");
	s("CFIP_RILL_RUNTIME", "/usr/bin/rill-runtime");
	s("CFIP_RILL_STATE", "");
	s("CFIP_RILL_SAFE_TOP_K", "3");
	s("CFIP_RILL_MIN_FEEDBACK_SAMPLES", "30");
	s("CFIP_RILL_EVALUATION_MAX_AGE_SECONDS", "86400");
	s("CFIP_RILL_EVALUATION_STALE_SECONDS", "604800");
	s("CFIP_RILL_TRAINING_MAX_AGE_SECONDS", "604800");
	s("CFIP_RILL_DELAYED_FEEDBACK_SECONDS", "600");
	s("CFIP_REUSE_ENABLED", "true");
	s("CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL", "86400");
	s("CFIP_REUSE_VALIDATION_TIMEOUT", "5");
	s("CFIP_REUSE_LOSS_LIMIT", "0.25");
	s("CFIP_REUSE_TTFB_LIMIT", "3000");
	s("CFIP_REUSE_TOTAL_LIMIT", "5000");
	c.CFIP_ADAPTIVE_SCHEDULER_VERSION = env("CFIP_ADAPTIVE_SCHEDULER_VERSION", "3");
	c.CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION = env("CFIP_ADAPTIVE_FEATURE_CONTRACT_VERSION", "1");
	return c;
};
export function validate_config(c, mode) {
	function fail(msg) { return { ok: false, error: msg }; }
	let ipCount = c.CFIP_IP_COUNT;
	if (!is_pos_int_str(ipCount) || !is_pos_int_str(c.CFIP_CANDIDATE_BUDGET) || !is_pos_int_str(c.CFIP_PROBE_TOP_COUNT))
		return fail("invalid candidate count");
	let budget = int(c.CFIP_CANDIDATE_BUDGET), top = int(c.CFIP_PROBE_TOP_COUNT), ipn = int(ipCount);
	if (!(budget >= 100 && budget <= 512))
		return fail("candidate_budget must be 100..512");
	if (!(top >= ipn && top <= 32 && top <= budget))
		return fail("probe_top_count must be between ip_count and min(32,candidate_budget)");
	if (!(is_pos_int_str(c.CFIP_PROBE_CONCURRENCY) && int(c.CFIP_PROBE_CONCURRENCY) <= 16))
		return fail("probe_concurrency must be 1..16");
	if (!(is_pos_int_str(c.CFIP_PROBE_BATCH_SIZE) && int(c.CFIP_PROBE_BATCH_SIZE) <= 16))
		return fail("probe_batch_size must be 1..16");
	if (!(is_pos_int_str(c.CFIP_MAX_PROBE_COUNT) && int(c.CFIP_MAX_PROBE_COUNT) >= ipn && int(c.CFIP_MAX_PROBE_COUNT) <= top))
		return fail("max_probe_count must be between ip_count and probe_top_count");
	if (!(c.CFIP_ADAPTIVE_MEASUREMENT_MODE == "off" || c.CFIP_ADAPTIVE_MEASUREMENT_MODE == "shadow" || c.CFIP_ADAPTIVE_MEASUREMENT_MODE == "guarded"))
		return fail("invalid adaptive_measurement_mode");
	if (!(is_uint_str(c.CFIP_ADAPTIVE_TARGET_RATIO_PERCENT) && int(c.CFIP_ADAPTIVE_TARGET_RATIO_PERCENT) >= 1 && int(c.CFIP_ADAPTIVE_TARGET_RATIO_PERCENT) <= 100))
		return fail("adaptive_target_ratio_percent must be 1..100");
	if (!(is_pos_int_str(c.CFIP_ADAPTIVE_MIN_PROBE_COUNT) && is_pos_int_str(c.CFIP_ADAPTIVE_MAX_PROBE_COUNT) && is_pos_int_str(c.CFIP_ADAPTIVE_EXPANSION_BATCH_SIZE)))
		return fail("invalid adaptive probe bounds");
	if (!(int(c.CFIP_ADAPTIVE_MIN_PROBE_COUNT) >= ipn && int(c.CFIP_ADAPTIVE_MAX_PROBE_COUNT) >= int(c.CFIP_ADAPTIVE_MIN_PROBE_COUNT) && int(c.CFIP_ADAPTIVE_MAX_PROBE_COUNT) <= budget && int(c.CFIP_ADAPTIVE_EXPANSION_BATCH_SIZE) <= 32))
		return fail("adaptive probe bounds are unsafe");
	if (!(is_uint_str(c.CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT) && int(c.CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT) <= 50))
		return fail("adaptive_exploration_ratio_percent must be 0..50");
	if (!(is_pos_int_str(c.CFIP_ADAPTIVE_MIN_EVIDENCE) && is_pos_int_str(c.CFIP_ADAPTIVE_EVIDENCE_WINDOW)))
		return fail("invalid adaptive evidence bounds");
	if (!(int(c.CFIP_ADAPTIVE_MIN_EVIDENCE) <= int(c.CFIP_ADAPTIVE_EVIDENCE_WINDOW) && int(c.CFIP_ADAPTIVE_EVIDENCE_WINDOW) <= 100 && int(c.CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS) >= 3600 && int(c.CFIP_ADAPTIVE_EVALUATION_MAX_AGE_SECONDS) <= 2592000 && int(c.CFIP_ADAPTIVE_AUDIT_INTERVAL) >= 1 && int(c.CFIP_ADAPTIVE_AUDIT_INTERVAL) <= 1000))
		return fail("adaptive evidence or audit bounds are unsafe");
	if (!(is_pos_int_str(c.CFIP_PROBE_TIMEOUT) && int(c.CFIP_PROBE_TIMEOUT) <= 30))
		return fail("probe_timeout must be 1..30");
	if (!(is_pos_int_str(c.CFIP_MEASUREMENT_TIMEOUT) && int(c.CFIP_MEASUREMENT_TIMEOUT) >= 20 && int(c.CFIP_MEASUREMENT_TIMEOUT) <= 300))
		return fail("measurement_timeout must be 20..300");
	if (!(is_pos_int_str(c.CFIP_RECOVERY_TIMEOUT) && int(c.CFIP_RECOVERY_TIMEOUT) >= 10 && int(c.CFIP_RECOVERY_TIMEOUT) <= 120))
		return fail("recovery_timeout must be 10..120");
	if (!(is_uint_str(c.CFIP_SPEEDTEST_DN) && is_pos_int_str(c.CFIP_SPEEDTEST_DT) && is_pos_int_str(c.CFIP_SPEEDTEST_THREADS) && is_pos_int_str(c.CFIP_SPEEDTEST_PING_COUNT)))
		return fail("invalid CFST limits");
	if (!(int(c.CFIP_SPEEDTEST_DN) <= 100 && int(c.CFIP_SPEEDTEST_DT) <= 60 && int(c.CFIP_SPEEDTEST_THREADS) <= 1000 && int(c.CFIP_SPEEDTEST_PING_COUNT) <= 20))
		return fail("CFST limits out of range");
	if (!(c.CFIP_BYPASS_PROXY == "0" || c.CFIP_BYPASS_PROXY == "1"))
		return fail("invalid bypass_proxy");
	if (!(c.CFIP_IP_TYPE == "ipv4" || c.CFIP_IP_TYPE == "ipv6" || c.CFIP_IP_TYPE == "both"))
		return fail("invalid ip_type");
	if (!(c.CFIP_SPEEDTEST_PROTOCOL == "tcp" || c.CFIP_SPEEDTEST_PROTOCOL == "http"))
		return fail("invalid speedtest_protocol");
	if (!(c.CFIP_RILL_MODE == "off" || c.CFIP_RILL_MODE == "shadow" || c.CFIP_RILL_MODE == "assisted"))
		return fail("invalid rill mode");
	if (!(is_pos_int_str(c.CFIP_RILL_SAFE_TOP_K) && int(c.CFIP_RILL_SAFE_TOP_K) <= 8))
		return fail("safe_top_k must be 1..8");
	if (!(is_pos_int_str(c.CFIP_RILL_MIN_FEEDBACK_SAMPLES) && int(c.CFIP_RILL_MIN_FEEDBACK_SAMPLES) <= 200))
		return fail("min_feedback_samples must be 1..200");
	if (!(is_pos_int_str(c.CFIP_RILL_EVALUATION_MAX_AGE_SECONDS) && int(c.CFIP_RILL_EVALUATION_MAX_AGE_SECONDS) <= 604800))
		return fail("evaluation_max_age_seconds must be 1..604800");
	if (!(is_pos_int_str(c.CFIP_RILL_EVALUATION_STALE_SECONDS) && int(c.CFIP_RILL_EVALUATION_STALE_SECONDS) <= 2592000))
		return fail("evaluation_stale_seconds must be 1..2592000");
	if (!(int(c.CFIP_RILL_EVALUATION_STALE_SECONDS) >= int(c.CFIP_RILL_EVALUATION_MAX_AGE_SECONDS)))
		return fail("evaluation_stale_seconds must be >= evaluation_max_age_seconds");
	if (!(is_pos_int_str(c.CFIP_RILL_TRAINING_MAX_AGE_SECONDS) && int(c.CFIP_RILL_TRAINING_MAX_AGE_SECONDS) <= 2592000))
		return fail("training_max_age_seconds must be 1..2592000");
	let policy_ok = false;
	for (let p in ["balanced", "official-heavy", "history-heavy", "diversity-heavy", "community-heavy"])
		if (c.CFIP_SOURCE_POLICY == p) policy_ok = true;
	if (!policy_ok)
		return fail("invalid source_policy");
	if (!(int(c.CFIP_RILL_DELAYED_FEEDBACK_SECONDS) >= 60 && int(c.CFIP_RILL_DELAYED_FEEDBACK_SECONDS) <= 86400))
		return fail("delayed_feedback_minutes must be 1..1440");
	if (!(is_pos_int_str(c.CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL) && int(c.CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL) >= 300 && int(c.CFIP_REUSE_MAX_FULL_OPTIMIZE_INTERVAL) <= 604800))
		return fail("max_full_optimize_interval must be 300..604800");
	if (!(is_pos_int_str(c.CFIP_REUSE_VALIDATION_TIMEOUT) && int(c.CFIP_REUSE_VALIDATION_TIMEOUT) <= 30))
		return fail("reuse_validation_timeout must be 1..30");
	let loss = c.CFIP_REUSE_LOSS_LIMIT;
	let loss_ok = false;
	if (length(loss) >= 1 && substr(loss, 0, 1) == "0") {
		let rest = substr(loss, 1);
		loss_ok = rest == "" || (substr(rest, 0, 1) == "." && length(rest) > 1 && all_digits(substr(rest, 1)));
	} else if (length(loss) >= 1 && substr(loss, 0, 1) == "1") {
		let rest = substr(loss, 1);
		loss_ok = rest == "" || (substr(rest, 0, 1) == "." && length(rest) > 1 && all_digits(substr(rest, 1)) && int(substr(rest, 1)) == 0);
	}
	if (!loss_ok)
		return fail("reuse_loss_limit must be 0..1");
	if (!(is_pos_int_str(c.CFIP_REUSE_TTFB_LIMIT) && is_pos_int_str(c.CFIP_REUSE_TOTAL_LIMIT)))
		return fail("reuse latency limits must be positive");
	if (!(is_uint_str(c.CFIP_PUBLISH_PORT) && int(c.CFIP_PUBLISH_PORT) >= 1024 && int(c.CFIP_PUBLISH_PORT) <= 65535))
		return fail("LAN publisher port must be 1024..65535");
	if (!(c.CFIP_PUBLISH_BIND == "" || c.CFIP_PUBLISH_BIND != "0.0.0.0"))
		return fail("LAN publisher may not bind 0.0.0.0");
	if (env("CFIP_SHELL_WORK_DIR_SAFE", "true") != "true")
		return fail("work_dir must be root-owned /usr/bin or /usr/share/cf-ip");
	if (env("CFIP_SHELL_RILL_STATE_SAFE", "true") != "true")
		return fail("rill state_file must stay under /etc/cf_ip and be root-owned/non-symlink");
	if (env("CFIP_SHELL_RILL_OVERRIDE_SET", "false") == "true") {
		if (env("CFIP_SHELL_RILL_OVERRIDE_SAFE", "true") != "true")
			return fail("rill runtime override must be an executable regular file");
	} else if (c.CFIP_RILL_RUNTIME != "/usr/bin/rill-runtime") {
		return fail("rill runtime path is not package-managed");
	}
	if (c.CFIP_RILL_ENABLED == "true" && (mode == "run" || mode == "save")) {
		let ch = env("CFIP_SHELL_RILL_CHANNEL", "unknown");
		if (ch != "stable") {
			if (ch == "legacy-preview")
				return fail("Legacy rill-runtime-preview is installed; remove it and install Stable rill-runtime");
			if (ch == "unknown")
				return fail("Rill Runtime is not installed; install Stable rill-runtime first");
			return fail("Rill requires Stable rill-runtime; current channel is not compatible");
		}
	}
	if (c.CFIP_CRON_INTERVAL == "custom" && coalesce(c.CFIP_CRON_CUSTOM, "") == "")
		return fail("custom cron schedule is empty");
	if (env("CFIP_SHELL_CRON_VALID", "true") != "true")
		return fail("invalid cron schedule");
	let gm = github_mirror_ok(c.CFIP_GITHUB_MIRROR);
	if (!gm.ok)
		return fail(gm.error);
	let require_targets = true;
	if (mode == "aux") require_targets = false;
	else if (mode == "save" && c.CFIP_ENABLED == "false") require_targets = false;
	let resolver_norm = "";
	let cfg_resolver = c.CFIP_DNS_RESOLVER;
	if (!is_space_all(cfg_resolver) && cfg_resolver != "auto") {
		if (env("CFIP_SHELL_RESOLVER_OK", "false") != "true")
			return fail("main.dns_resolver must be a non-loopback unicast DNS server IP");
		resolver_norm = env("CFIP_SHELL_RESOLVER_NORM", "");
	}
	let domains_csv = normalize_domain_list(c.CFIP_VALIDATION_DOMAINS);
	if (!is_space_all(c.CFIP_VALIDATION_DOMAINS) && domains_csv == "")
		return fail("main.validation_domains must list at least one valid target domain");
	let legacy = legacy_targets(domains_csv);
	let raw_targets = remove_ws(c.CFIP_VALIDATION_TARGETS);
	let normalized = [];
	let enabled_targets = [];
	let enabled_count = 0;
	if (raw_targets != "" && raw_targets != "[]") {
		let nr = normalize_targets(c.CFIP_VALIDATION_TARGETS);
		if (!nr.ok)
			return fail("main.validation_targets is invalid: " + nr.error);
		normalized = nr.targets;
		for (let t in normalized) if (t.enabled != false) push(enabled_targets, t);
		enabled_count = length(enabled_targets);
	}
	let vmode = "legacy", targets_json = legacy, validation_targets_json = [], fingerprint = "", context_key = "", target_domains = domains_csv;
	if (enabled_count > 0) {
		vmode = "generic";
		let combined = combine_targets(domains_csv, normalized);
		validation_targets_json = combined;
		targets_json = [];
		for (let t in combined) if (t.enabled != false) push(targets_json, t);
		fingerprint = targets_fingerprint(combined, resolver_norm);
		context_key = "targets:" + fingerprint;
		target_domains = "";
		let seen = [];
		for (let t in targets_json) {
			let h = t.host;
			if (is_ip_literal(h)) continue;
			let dup = false;
			for (let s in seen) if (s == h) dup = true;
			if (dup) continue;
			push(seen, h);
			target_domains = target_domains == "" ? h : target_domains + "," + h;
		}
	} else {
		if (raw_targets != "" && raw_targets != "[]" && domains_csv == "" && require_targets)
			return fail("main.validation_targets must contain at least one enabled target");
		if (require_targets && domains_csv == "")
			return fail("main.validation_domains must list at least one valid target domain");
	}
	return {
		ok: true, mode: vmode, resolver: resolver_norm,
		target_domains: target_domains, validation_targets_json: validation_targets_json,
		targets_json: targets_json, fingerprint: fingerprint, context_key: context_key
	};
};
export function validation_summary(val, runtime_dir, resolver, fallback_fp) {
	let dns_path = runtime_dir + "/dns-anchor-status.json";
	let val_path = runtime_dir + "/validation-targets-status.json";
	let dns = null, last = null;
	let dr = j.read(dns_path);
	if (dr.ok) dns = dr.value;
	let vr = j.read(val_path);
	if (vr.ok) last = vr.value;
	let fp = val.fingerprint != "" ? val.fingerprint : fallback_fp;
	let fp_out = fp == "" ? null : fp;
	let last_out = null;
	if (last != null && fp_out != null && type(last) == "object" && last.fingerprint != null && last.fingerprint != false && last.fingerprint == fp_out)
		last_out = last;
	return {
		schemaVersion: 1,
		mode: val.mode,
		dnsResolver: resolver == "" ? null : resolver,
		fingerprint: fp_out,
		targets: redact_targets(val.validation_targets_json),
		dnsAnchor: dns,
		lastValidation: last_out
	};
};
