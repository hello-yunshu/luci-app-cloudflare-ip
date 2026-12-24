// Deterministic 2.4 context-policy framework. Ported from context-policy.sh;
// the shipped policy stays deliberately conservative and never changes Native
// eligibility or transaction thresholds.
import * as j from "./cfip-json.uc";
import * as core from "./cfip-core.uc";

function pool_bucket(size) {
	let n = core.to_num(size, 0);
	if (n == null)
		n = 0;
	if (n <= 16)
		return "small";
	if (n <= 64)
		return "medium";
	return "large";
};

export function policy_json() {
	let family = core.coalesce(core.env("CFIP_IP_TYPE", "ipv4"), "ipv4");
	let bucket = pool_bucket(core.env("CFIP_PROBE_TOP_COUNT", "0"));
	return {
		schemaVersion: 1,
		policyId: core.env("CFIP_CONTEXT_POLICY_ID", "conservative-default"),
		supported: false,
		reason: "insufficient_context_evidence",
		context: {
			ipFamily: family,
			poolBucket: bucket,
			ipCount: core.to_num(core.env("CFIP_IP_COUNT", "1"), 1)
		},
		targetRatioPercent: core.to_num(core.env("CFIP_ADAPTIVE_TARGET_RATIO_PERCENT", "25"), 25),
		minProbeCount: core.to_num(core.env("CFIP_ADAPTIVE_MIN_PROBE_COUNT", "8"), 8),
		auditInterval: core.to_num(core.env("CFIP_ADAPTIVE_AUDIT_INTERVAL", "20"), 20),
		explorationRatioPercent: core.to_num(core.env("CFIP_ADAPTIVE_EXPLORATION_RATIO_PERCENT", "10"), 10),
		allowedAdjustments: ["targetRatioPercent", "minProbeCount", "auditInterval", "explorationRatioPercent"],
		protectedBoundaries: ["nativeEligibility", "transactionHealth", "rillSafeTopK", "rollbackPolicy"]
	};
};

export function policy_id() {
	return policy_json().policyId;
};
