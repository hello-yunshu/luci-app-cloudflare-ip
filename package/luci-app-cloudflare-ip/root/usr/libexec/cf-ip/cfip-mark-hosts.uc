// Hosts mapping parsing, result freshness, status and health aggregation.
import * as j from "./cfip-json.uc";
import * as core from "./cfip-core.uc";
import * as reuse from "./cfip-reuse.uc";
import { jqeq } from "./cfip-mark-dp.uc";

let fs = require("fs");

export function hosts_mappings_parse(c) {
	let file = core.env("CFIP_HOSTS_FILE", "/etc/hosts");
	let st = fs.lstat(file);
	if (st == null || st.type != "file")
		return { ok: false, mappings: [] };
	let raw = fs.readfile(file);
	if (raw == null)
		return { ok: false, mappings: [] };
	let lines = core.split_literal(raw, "\n");
	let begin = "# BEGIN CFI MANAGED HOSTS";
	let end = "# END CFI MANAGED HOSTS";
	let begins = 0, ends = 0;
	for (let l in lines) {
		if (l == begin) begins++;
		if (l == end) ends++;
	}
	if (!(begins == ends && begins <= 1))
		return { ok: false, mappings: [] };
	let inside = false, seen = false;
	let mappings = [];
	for (let line in lines) {
		if (line == begin) {
			if (inside) return { ok: false, mappings: [] };
			inside = true;
			continue;
		}
		if (line == end) {
			if (!inside) return { ok: false, mappings: [] };
			inside = false;
			seen = true;
			continue;
		}
		if (!inside) continue;
		let trimmed = core.trim_ws(line);
		if (trimmed == "" || substr(trimmed, 0, 1) == "#") continue;
		let fields = core.split_ws(line);
		if (length(fields) < 2) continue;
		let ip = fields[0];
		for (let i = 1; i < length(fields); i++) {
			let name = core.lower(fields[i]);
			if (length(name) > 0 && substr(name, length(name) - 1, 1) == ".")
				name = substr(name, 0, length(name) - 1);
			push(mappings, { ip: ip, domain: name });
		}
	}
	if (inside || (begins == 1 && !seen))
		return { ok: false, mappings: [] };
	return { ok: true, mappings: mappings };
};
export function hosts_mappings_fingerprint(mappings) {
	let copy = [];
	for (let m in mappings) push(copy, { ip: m.ip, domain: m.domain });
	for (let i = 1; i < length(copy); i++) {
		let v = copy[i], k = i - 1;
		while (k >= 0) {
			let a = copy[k];
			let gt = a.domain > v.domain || (a.domain == v.domain && a.ip > v.ip);
			if (!gt) break;
			copy[k + 1] = a;
			k--;
		}
		copy[k + 1] = v;
	}
	return j.sha256_hex(j.json_compact(copy) + "\n");
};
export function hosts_result_is_current(c, val, now) {
	let file = core.env("CFIP_HOSTS_RESULT_FILE", core.env("CFIP_STATUS_DIR", "/etc/cf_ip") + "/hosts-result.json");
	let st = fs.lstat(file);
	if (st == null || st.type != "file") return false;
	let r = j.read(file, { type: "object" });
	if (!r.ok) return false;
	let o = r.value;
	let schema = core.env_int("CFIP_HOSTS_RESULT_SCHEMA", 2);
	if (o.schemaVersion != schema) return false;
	if (type(o.runId) != "string" || !j.is_arr(o.ips) || length(o.ips) < 1) return false;
	if (type(o.contextFingerprint) != "string" || !j.is_num(o.createdAt)) return false;
	if (!j.is_arr(o.targetDomains) || length(o.targetDomains) < 1 || o.verified != true) return false;
	let fp = reuse.reuse_config_fingerprint(c, val);
	if (o.contextFingerprint != fp) return false;
	let at = o.createdAt;
	let max_age = core.env("CFIP_HOSTS_RESULT_MAX_AGE", "604800");
	if (!core.is_pos_int_str(max_age)) max_age = 604800;
	max_age = int(max_age);
	if (!(core.is_intlike_num(at) && at > 0 && at <= now && now - at <= max_age)) return false;
	return true;
};
export function hosts_status(c, val, status_dir, now) {
	let enabled = core.env("CFIP_SHELL_HOSTS_ENABLED", "false") == "true";
	let enabled_known = core.env("CFIP_SHELL_HOSTS_ENABLED_KNOWN", "true") == "true";
	let status_file = core.env("CFIP_HOSTS_STATUS_FILE", status_dir + "/hosts-status.json");
	let snapshot = null;
	let sst = fs.stat(status_file);
	if (sst != null && sst.type == "file" && sst.size > 0) {
		let sr = j.read(status_file, { type: "object" });
		if (sr.ok) snapshot = sr.value;
	}
	if (snapshot == null) {
		let base = { success: true, state: enabled ? "waiting" : "disabled", bindings: [], domains: [], ips: [], mappings: [], mappedKnown: false, conflicts: [], dnsState: "unverified", statusSource: "none" };
		snapshot = base;
	}
	let lm = hosts_mappings_parse(c);
	let live_known = lm.ok;
	let live_mappings = lm.mappings;
	let live_dns_state = core.coalesce(snapshot.dnsState, "unverified");
	let live_checked = core.coalesce(snapshot.dnsCheckedDomains, 0);
	let live_total = core.coalesce(snapshot.dnsTotalDomains, 0);
	let live_checked_at_raw = core.coalesce(snapshot.dnsCheckedAt, "");
	let current = false;
	if (enabled) current = hosts_result_is_current(c, val, now);
	let live_fp = "";
	if (live_known) live_fp = hosts_mappings_fingerprint(live_mappings);
	let dns_integration = core.env("CFIP_SHELL_HOSTS_DNS_INTEGRATION", "unknown");
	let dns_projection = core.env("CFIP_SHELL_HOSTS_DNS_PROJECTION_PRESENT", "false") == "true";
	let dns_dropin = core.env("CFIP_SHELL_HOSTS_DNS_DROPIN_PRESENT", "false") == "true";
	let dns_jail = core.env("CFIP_SHELL_HOSTS_DNS_JAIL_READBACK", "unknown");
	let dns_runtime = core.env("CFIP_SHELL_HOSTS_DNS_RUNTIME_STATE", "unknown");
	let hosts_enabled_json = enabled_known ? enabled : null;
	let m = live_mappings;
	let ips = [], domains = [];
	if (live_known) {
		for (let x in m) push(ips, x.ip);
		ips = core.unique_sorted(ips);
		for (let x in m) push(domains, x.domain);
		domains = core.unique_sorted(domains);
	}
	let mapping_current = live_known && jqeq(core.coalesce(snapshot.mappingFingerprint, null), live_fp);
	let dns_current = live_known && jqeq(core.coalesce(snapshot.dnsMappingFingerprint, null), live_fp);
	let runtime_bad = hosts_enabled_json == true && live_known && length(m) > 0 && dns_integration == "managed" && (dns_runtime == "inactive" || dns_runtime == "missing" || dns_runtime == "stale");
	let dns_retry = dns_integration == "confdir_missing";
	let dns_cleanup;
	if (hosts_enabled_json != false || enabled_known != true) dns_cleanup = "not_requested";
	else if (dns_integration == "unmanaged") dns_cleanup = "not_applicable";
	else if (dns_integration != "managed") dns_cleanup = "unknown";
	else if (dns_dropin || dns_projection || dns_jail == "stale" || dns_runtime == "missing" || dns_runtime == "stale") dns_cleanup = "residual";
	else dns_cleanup = "clean";
	let dns_state;
	if (runtime_bad) {
		if (dns_runtime == "stale") dns_state = "mismatch";
		else if (dns_runtime == "missing") dns_state = "failed";
		else dns_state = "unverified";
	} else if (dns_current) dns_state = live_dns_state;
	else dns_state = "unverified";
	let usable_dns = dns_current && dns_runtime != "missing" && dns_runtime != "stale";
	let out = core.copy_obj(snapshot);
	out.canSync = current;
	out.mappedKnown = live_known;
	out.managedMappingCount = live_known ? length(m) : null;
	out.hostsEnabled = hosts_enabled_json;
	out.hostsEnabledKnown = enabled_known;
	out.dnsCleanupState = dns_cleanup;
	out.mappingCurrent = mapping_current;
	out.dnsCurrent = dns_current;
	out.dnsRetryRequired = dns_retry;
	out.mappings = live_known ? m : [];
	out.ips = live_known ? ips : [];
	out.actualIpCount = live_known ? length(ips) : null;
	out.mappedDomains = live_known ? domains : [];
	out.statusSource = snapshot.updatedAt != null ? "last-operation" : "none";
	out.dnsState = dns_state;
	out.dnsCheckedDomains = usable_dns ? live_checked : 0;
	out.dnsCompletedDomains = usable_dns ? core.coalesce(snapshot.dnsCompletedDomains, 0) : 0;
	out.dnsUnmappedDomains = core.coalesce(snapshot.dnsUnmappedDomains, 0);
	out.dnsTotalDomains = usable_dns ? live_total : 0;
	out.dnsCheckedAt = (usable_dns && live_checked_at_raw != "") ? core.to_num(live_checked_at_raw, null) : null;
	out.dnsIntegration = dns_integration;
	out.dnsDropinPresent = dns_dropin;
	out.dnsProjectionPresent = dns_projection;
	out.dnsJailReadback = dns_jail;
	out.dnsRuntimeState = dns_runtime;
	out.mappingFingerprint = live_fp;
	return out;
};
export function hosts_health_from_status(raw) {
	return {
		current: raw.mappingCurrent == true,
		dnsCurrent: raw.dnsCurrent == true,
		writeState: raw.applyState == null ? null : raw.applyState,
		dnsState: raw.dnsState == null ? null : raw.dnsState,
		lastOperationState: raw.state == null ? null : raw.state,
		lastError: raw.error == null ? null : raw.error,
		lastCheckedAt: raw.dnsCheckedAt == null ? null : raw.dnsCheckedAt,
		checkedDomains: core.coalesce(raw.dnsCheckedDomains, 0),
		totalDomains: core.coalesce(raw.dnsTotalDomains, 0),
		mappingFingerprint: raw.mappingFingerprint == null ? null : raw.mappingFingerprint,
		dnsIntegration: raw.dnsIntegration == null ? null : raw.dnsIntegration,
		dnsDropinPresent: core.coalesce(raw.dnsDropinPresent, false),
		dnsProjectionPresent: core.coalesce(raw.dnsProjectionPresent, false),
		dnsJailReadback: core.coalesce(raw.dnsJailReadback, "unknown"),
		dnsRuntimeState: core.coalesce(raw.dnsRuntimeState, "unknown"),
		dnsRetryRequired: raw.dnsRetryRequired == true,
		recoveryState: raw.recoveryState == null ? null : raw.recoveryState,
		fileChanged: raw.fileChanged == null ? null : raw.fileChanged
	};
};
export function current_hosts_health(c, val, status_dir, now) {
	let status_file = core.env("CFIP_HOSTS_STATUS_FILE", status_dir + "/hosts-status.json");
	let st = fs.lstat(status_file);
	if (st == null || st.type != "file")
		return null;
	let raw = hosts_status(c, val, status_dir, now);
	return hosts_health_from_status(raw);
};
