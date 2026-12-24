#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
BIN="$ROOT/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
UTILS="$ROOT/package/luci-app-cloudflare-ip/htdocs/luci-static/resources/cloudflare-ip/utils.js"
mkdir -p "$TMP/bin" "$TMP/status" "$TMP/runtime"
cat >"$TMP/bin/uci" <<'EOF_UCI'
#!/usr/bin/env bash
set -e
[[ "${1:-}" == -q ]] && shift
case "${1:-}" in
    show)
        printf "%s\n" "cf_ip.main.builtin_sources='cloudflare-official-v4 cloudflare-official-v6'"
        ;;
    get)
        case "${2:-}" in
            cf_ip.main.enabled) printf '0' ;;
            cf_ip.main.ip_count) printf '4' ;;
            cf_ip.main.ip_type) printf 'ipv4' ;;
            cf_ip.main.speedtest_protocol) printf 'tcp' ;;
            cf_ip.main.speedtest_dn) printf '8' ;;
            cf_ip.main.speedtest_dt) printf '6' ;;
            cf_ip.main.speedtest_tll) printf '40' ;;
            cf_ip.main.speedtest_threads) printf '200' ;;
            cf_ip.main.speedtest_ping_count) printf '3' ;;
            cf_ip.main.work_dir) printf '%s' "/usr/bin" ;;
            cf_ip.main.cron_interval) printf '6h' ;;
            cf_ip.main.candidate_budget) printf '128' ;;
            cf_ip.main.probe_top_count) printf '8' ;;
            cf_ip.main.probe_concurrency) printf '4' ;;
            cf_ip.main.probe_timeout) printf '5' ;;
            cf_ip.main.measurement_timeout) printf '60' ;;
            cf_ip.main.recovery_timeout) printf '30' ;;
            cf_ip.main.probe_batch_size) printf '4' ;;
            cf_ip.main.max_probe_count) printf '8' ;;
            cf_ip.main.early_stop_enabled) printf '1' ;;
            cf_ip.main.source_policy) printf 'balanced' ;;
            cf_ip.main.reuse_enabled) printf '1' ;;
            cf_ip.main.max_full_optimize_interval) printf '86400' ;;
            cf_ip.main.reuse_validation_timeout) printf '5' ;;
            cf_ip.main.reuse_loss_limit) printf '0.25' ;;
            cf_ip.main.reuse_ttfb_limit) printf '3000' ;;
            cf_ip.main.reuse_total_limit) printf '5000' ;;
            cf_ip.main.validation_domains) printf 'one.example' ;;
            cf_ip.rill.enabled) printf '0' ;;
            cf_ip.rill.mode) printf 'shadow' ;;
            cf_ip.rill.runtime) printf '/usr/bin/rill-runtime' ;;
            cf_ip.rill.safe_top_k) printf '3' ;;
            cf_ip.rill.min_feedback_samples) printf '30' ;;
            cf_ip.rill.delayed_feedback_minutes) printf '10' ;;
            cf_ip.rill.evaluation_max_age_seconds) printf '86400' ;;
            cf_ip.rill.evaluation_stale_seconds) printf '604800' ;;
            cf_ip.rill.training_max_age_seconds) printf '604800' ;;
            cf_ip.rill.timeout_ms) printf '2000' ;;
            cf_ip.rill.state_file) printf '/etc/cf_ip/rill-state.json' ;;
            cf_ip.lan.enabled) printf '0' ;;
            *) exit 1 ;;
        esac
        ;;
    *) exit 1 ;;
esac
EOF_UCI
chmod +x "$TMP/bin/uci"
export PATH="$TMP/bin:$PATH" CFIP_STATUS_DIR="$TMP/status" CFIP_RUNTIME_DIR="$TMP/runtime" CFIP_LOG_FILE="$TMP/log" CFIP_INIT_DIR="$TMP/init" CFIP_LIB_DIR="$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
mkdir -p "$CFIP_INIT_DIR"
committed="$($BIN --validate-config)"
jsonq -e '.success == true and .valid == true' <<<"$committed" >/dev/null
mkdir -p "$CFIP_STATUS_DIR"
printf '%s\n' '{"formatVersion":1,"partitions":[]}' >"$CFIP_STATUS_DIR/rill-state.json"
printf '%s\n' '{"releaseEligible":true}' >"$CFIP_STATUS_DIR/rill-qualification.json"
printf '%s\n' '{"decisions":[]}' >"$CFIP_STATUS_DIR/candidate-history.json"
printf '%s\n' '{"entries":{}}' >"$CFIP_STATUS_DIR/prefix-history.json"
printf '%s\n' '{"entries":{}}' >"$CFIP_STATUS_DIR/colo-history.json"
printf '%s\n' '[]' >"$CFIP_STATUS_DIR/rill-pending-feedback.json"
printf '%s\n' '{"truncated":' >"$CFIP_STATUS_DIR/rill-evidence.json"
printf '%s\n' '{"assistedDisagreementCount":2}' >"$CFIP_STATUS_DIR/rill-holdout-cadence.json"
printf '{"contextFingerprint":"%064d"}\n' 1 >"$CFIP_STATUS_DIR/rill-state-meta.json"
snapshot_state() {
    python3 - "$CFIP_STATUS_DIR" <<'PY_SNAPSHOT'
import hashlib,json,sys
from pathlib import Path
root=Path(sys.argv[1]);files=sorted(p for p in root.rglob('*') if p.is_file())
if not files: raise SystemExit('state fixture must not be empty')
for file in files:
    print(json.dumps([str(file.relative_to(root)),hashlib.sha256(file.read_bytes()).hexdigest()]))
PY_SNAPSHOT
}

# A fresh/disabled installation has no verification domain yet. Saving it must
# not require one, while enabling or actually running still must.
before_disabled_validation="$(snapshot_state)"
absent="$(jsonq -cn '{"cf_ip.main.enabled":"0","cf_ip.main.validation_domains":""}')"
disabled="$($BIN --validate-config "$absent")" || { echo "disabled save wrongly requires a verification domain: $disabled" >&2; exit 1; }
jsonq -e '.success == true and .valid == true and (.validation_domains|length) == 0' <<<"$disabled" >/dev/null
enabled="$(jsonq '. + {"cf_ip.main.enabled":"1"}' <<<"$absent")"
if "$BIN" --validate-config "$enabled" >/dev/null 2>&1; then
    echo 'enabled service without a verification domain was accepted' >&2; exit 1
fi
malformed="$(jsonq '. + {"cf_ip.main.validation_domains":"bad;domain"}' <<<"$absent")"
if "$BIN" --validate-config "$malformed" >/dev/null 2>&1; then
    echo 'disabled service with a malformed verification domain was accepted' >&2; exit 1
fi
strict="$(CFIP_VALIDATE_CANDIDATE_JSON="$absent" "$BIN" --run 2>&1)" && {
    echo 'an actual run accepted a configuration without a verification domain' >&2; exit 1
}
grep -Eq 'validation_domains' <<<"$strict"
[[ "$before_disabled_validation" == "$(snapshot_state)" ]] || { echo 'disabled validation/execution refusal changed persisted state' >&2; exit 1; }
echo 'disabled staged settings permit an absent verification domain; enable/run and malformed domains remain rejected'

before_validation="$(snapshot_state)"
staged="$($BIN --validate-config '{"cf_ip.main.validation_domains":"two.example"}')"
jsonq -e '.success == true and .valid == true and .validation_domains == ["two.example"]' <<<"$staged" >/dev/null
custom_rule='[{"id":"rule-one","enabled":true,"host":"two.example","adapter":"https","port":443,"path":"/health"}]'
rule_only="$($BIN --validate-config "$(jsonq -cn --argjson t "$custom_rule" '{"cf_ip.main.enabled":"1","cf_ip.main.validation_domains":"","cf_ip.main.validation_targets":($t|tostring)}')")"
jsonq -e '.success == true and .valid == true and .validation_mode == "generic" and .validation_domains == ["two.example"] and (.validation_targets|length) == 1 and .validation_targets[0].id == "rule-one"' <<<"$rule_only" >/dev/null
both="$($BIN --validate-config "$(jsonq -cn --argjson t "$custom_rule" '{"cf_ip.main.enabled":"1","cf_ip.main.validation_domains":"one.example","cf_ip.main.validation_targets":($t|tostring)}')")"
jsonq -e '.success == true and .valid == true and .validation_mode == "generic" and (.validation_targets|length) == 2 and ([.validation_targets[].origin]|sort) == ["generic","legacy"] and .validation_domains == ["one.example","two.example"]' <<<"$both" >/dev/null
single_status="$(jsonq -cn --argjson t '[{"id":"rule-single","enabled":true,"host":"two.example","adapter":"https","expectedStatus":["400"]}]' '{"cf_ip.main.enabled":"1","cf_ip.main.validation_domains":"","cf_ip.main.validation_targets":($t|tostring)}')"
single_result="$($BIN --validate-config "$single_status")"
jsonq -e '.success == true and .valid == true and .validation_targets[0].expectedStatus == [400]' <<<"$single_result" >/dev/null
invalid_rule="$(jsonq -cn --argjson t '[{"id":"rule-bad","enabled":true,"host":"bad host","adapter":"https"}]' '{"cf_ip.main.enabled":"1","cf_ip.main.validation_domains":"","cf_ip.main.validation_targets":($t|tostring)}')"
invalid_result="$($BIN --validate-config "$invalid_rule" 2>/dev/null || true)"
jsonq -e '.success == false and (.error|contains("target #1: host must be a valid hostname or IP literal"))' <<<"$invalid_result" >/dev/null
disabled_rule='[{"id":"rule-off","enabled":false,"host":"two.example","adapter":"https"}]'
if "$BIN" --validate-config "$(jsonq -cn --argjson t "$disabled_rule" '{"cf_ip.main.enabled":"1","cf_ip.main.validation_domains":"","cf_ip.main.validation_targets":($t|tostring)}')" >/dev/null 2>&1; then
    echo 'enabled service with only disabled custom rules was accepted' >&2; exit 1
fi
echo 'simple domains and custom rules are complementary and all enabled checks participate'
after_validation="$(snapshot_state)"
if [[ "$before_validation" != "$after_validation" ]]; then
    echo 'staged validation changed persisted Rill state or lineage' >&2
    diff -u <(printf '%s\n' "$before_validation") <(printf '%s\n' "$after_validation") >&2 || true
    exit 1
fi
before_diagnostics="$(snapshot_state)"
diagnostics="$($BIN --rill-diagnostics)"
jsonq -e '.success == true' <<<"$diagnostics" >/dev/null
after_diagnostics="$(snapshot_state)"
if [[ "$before_diagnostics" != "$after_diagnostics" ]]; then
    echo 'read-only diagnostics changed persisted Rill state or lineage' >&2
    diff -u <(printf '%s\n' "$before_diagnostics") <(printf '%s\n' "$after_diagnostics") >&2 || true
    exit 1
fi
if "$BIN" --validate-config '{"cf_ip.main.candidate_budget":"10"}' >/dev/null 2>&1; then
    echo 'staged invalid budget was accepted' >&2
    exit 1
fi
grep -Fq 'callValidateConfig(candidate)' "$UTILS"
if grep -Fq 'callValidateConfig()' "$UTILS"; then
    echo 'validation call omitted staged candidate' >&2
    exit 1
fi
validate_line="$(grep -n 'callValidateConfig(candidate)' "$UTILS" | head -n1 | cut -d: -f1)"
apply_line="$(grep -n 'return safeApply' "$UTILS" | head -n1 | cut -d: -f1)"
test "$validate_line" -lt "$apply_line"
echo 'LuCI staged candidate validation rejects before safeApply'
