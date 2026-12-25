#!/usr/bin/env python3
"""Status parity against the pinned baseline commit.

Each deterministic scenario is executed twice on the same host and with the
same seeded state: once with the baseline commit's `cf-ip-auto-v2 --status`
(extracted from Git into a temporary directory) and once with the current
tree. Host-derived capability fields (OpenWrt release, package manager, cfst,
mark capability, hosts/DNS state) therefore match by construction instead of
freezing one router's environment into a fixture. Epoch timestamps are
compared as offsets from each scenario seed clock, and timestamp-derived scope
ids are verified from their canonical preimage.
"""
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
BASELINE_REF = os.environ.get("CFIP_STATUS_BASELINE_REF", "31aa299a867c3eec0a41f65f07899046fb7da00e")
CLI_REL = Path("package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2")
LIB_REL = Path("package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip")
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")


def resolve_ucode():
    candidate = os.environ.get("CFIP_UCODE_BIN", "")
    if candidate and os.access(candidate, os.X_OK):
        return candidate
    for path in ("/usr/bin/ucode", "/usr/local/bin/ucode", shutil.which("ucode") or ""):
        if path and os.access(path, os.X_OK):
            return path
    return ""


UCODE = resolve_ucode()
if not UCODE:
    print(json.dumps({"status": "FAIL", "error": "ucode binary unavailable (set CFIP_UCODE_BIN)"}, indent=2))
    sys.exit(1)

failures = []


def normalize_dynamic(value, now):
    if isinstance(value, bool):
        return value
    if isinstance(value, int) and 1_000_000_000 < value < 4_000_000_000:
        return {"$epochOffset": value - now}
    if isinstance(value, dict):
        out = {}
        for key, item in value.items():
            if key in ("scopeId", "measurementScopeId") and isinstance(item, str) and HEX64_RE.match(item):
                out[key] = {"$dynamicScopeId": True}
            else:
                out[key] = normalize_dynamic(item, now)
        return out
    if isinstance(value, list):
        return [normalize_dynamic(item, now) for item in value]
    return value


def verify_dynamic_scope_ids(name, data):
    diffs = []
    found = []

    def walk(value, path):
        if isinstance(value, dict):
            for key, item in value.items():
                if key in ("scopeId", "measurementScopeId") and isinstance(item, str) and HEX64_RE.match(item):
                    found.append((path + "." + key, item))
                walk(item, path + "." + key)
        elif isinstance(value, list):
            for index, item in enumerate(value):
                walk(item, "%s[%d]" % (path, index))

    walk(data, "$")
    if name != "states-coexist":
        if found:
            diffs.append("unexpected dynamic scope ids in %s: %s" % (name, [path for path, _ in found]))
        return diffs
    checked = data.get("measurementScopeCheckedAt")
    cfg = ((data.get("candidateScope") or {}).get("config") or {})
    addresses = sorted(set(str(item) for item in (data.get("measurementScope") or [])))
    if not isinstance(checked, int) or not addresses or not isinstance(cfg.get("budget"), int):
        diffs.append("states-coexist scope id inputs unavailable: checked=%r config=%r addresses=%r" % (checked, cfg, addresses))
        return diffs
    preimage = "path_check|%d|%s|%d|%s," % (checked, cfg.get("ipType"), cfg.get("budget"), ",".join(addresses))
    expected = hashlib.sha256(preimage.encode()).hexdigest()
    if not found:
        diffs.append("states-coexist dynamic scope ids are missing")
    for path, value in found:
        if value != expected:
            diffs.append("%s scope id mismatch: expected %s got %s" % (path, expected, value))
    return diffs


def write_json(path: Path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, separators=(",", ":")) + "\n")


def write_uci(bin_dir: Path, snapshot_path: Path):
    script = bin_dir / "uci"
    script.write_text(
        """#!/bin/sh
[ "${1:-}" = "-q" ] && shift
cmd="${1:-}"; shift || true
case "$cmd" in
  show)
    key="${1:-}"
    if [ "$key" = "cf_ip.main" ]; then echo "cf_ip.main=main"; exit 0; fi
    if [ "$key" = "cf_ip" ]; then cat "$CFIP_TEST_UCI_SNAPSHOT"; exit 0; fi
    if grep -q "^${key}\\." "$CFIP_TEST_UCI_SNAPSHOT"; then exit 0; fi
    exit 1
    ;;
  get)
    key="${1:-}"
    line="$(grep -E "^${key}=" "$CFIP_TEST_UCI_SNAPSHOT" | head -n 1 || true)"
    [ -n "$line" ] || exit 1
    val="${line#*=}"; val="${val#\\'}"; val="${val%\\'}"
    printf '%s\\n' "$val"
    exit 0
    ;;
  *) exit 1 ;;
esac
"""
    )
    script.chmod(0o755)


def uci_snapshot(enabled: int, domains: str, targets: str, status_dir: Path, rill_enabled: int = 0, overrides=None):
    overrides = overrides or {}
    lines = [
        "cf_ip.main=main",
        "cf_ip.main.enabled='%d'" % enabled,
        "cf_ip.main.ip_count='2'",
        "cf_ip.main.ip_type='ipv4'",
        "cf_ip.main.speedtest_protocol='tcp'",
        "cf_ip.main.work_dir='/usr/bin'",
        "cf_ip.main.cron_interval='6h'",
        "cf_ip.main.candidate_budget='128'",
        "cf_ip.main.probe_top_count='4'",
        "cf_ip.main.candidate_limit='4'",
        "cf_ip.main.max_probe_count='4'",
        "cf_ip.main.probe_concurrency='2'",
        "cf_ip.main.probe_timeout='2'",
        "cf_ip.main.measurement_timeout='60'",
        "cf_ip.main.recovery_timeout='10'",
        "cf_ip.main.probe_batch_size='2'",
        "cf_ip.main.validation_domains='%s'" % domains,
        "cf_ip.main.validation_targets='%s'" % targets,
        "cf_ip.main.dns_resolver=''",
        "cf_ip.main.bypass_proxy='1'",
        "cf_ip.main.builtin_sources=''",
        "cf_ip.main.source_policy='balanced'",
        "cf_ip.main.github_mirror=''",
        "cf_ip.main.download_retries='1'",
        "cf_ip.main.download_retry_delay='1'",
        "cf_ip.main.verbose='0'",
        "cf_ip.main.reuse_enabled='1'",
        "cf_ip.main.max_full_optimize_interval='86400'",
        "cf_ip.main.reuse_validation_timeout='5'",
        "cf_ip.main.reuse_loss_limit='0.25'",
        "cf_ip.main.reuse_ttfb_limit='3000'",
        "cf_ip.main.reuse_total_limit='5000'",
        "cf_ip.main.adaptive_measurement_enabled='1'",
        "cf_ip.main.adaptive_measurement_mode='shadow'",
        "cf_ip.main.adaptive_target_ratio_percent='25'",
        "cf_ip.main.adaptive_min_probe_count='2'",
        "cf_ip.main.adaptive_max_probe_count='4'",
        "cf_ip.main.adaptive_expansion_batch_size='2'",
        "cf_ip.main.adaptive_exploration_ratio_percent='10'",
        "cf_ip.main.adaptive_min_evidence='50'",
        "cf_ip.main.adaptive_evidence_window='100'",
        "cf_ip.main.adaptive_evaluation_max_age_seconds='604800'",
        "cf_ip.main.adaptive_audit_interval='20'",
        "cf_ip.main.adaptive_audits_per_interval='1'",
        "cf_ip.main.early_stop_enabled='1'",
        "cf_ip.hosts=hosts",
        "cf_ip.hosts.enabled='0'",
        "cf_ip.hosts.binding='verify.example.test=1'",
        "cf_ip.rill=rill",
        "cf_ip.rill.enabled='%d'" % rill_enabled,
        "cf_ip.rill.mode='shadow'",
        "cf_ip.rill.state_file='%s'" % (status_dir / "rill-state.json"),
        "cf_ip.rill.safe_top_k='3'",
        "cf_ip.rill.min_feedback_samples='30'",
        "cf_ip.rill.evaluation_max_age_seconds='86400'",
        "cf_ip.rill.evaluation_stale_seconds='604800'",
        "cf_ip.rill.training_max_age_seconds='604800'",
        "cf_ip.rill.delayed_feedback_minutes='10'",
        "cf_ip.rill.timeout_ms='2000'",
        "cf_ip.lan=lan",
        "cf_ip.lan.enabled='0'",
        "cf_ip.lan.bind_address=''",
        "cf_ip.lan.port='12345'",
    ]
    # Apply scenario-specific override values (key -> raw string value).
    out = []
    for line in lines:
        key = line.split("=", 1)[0]
        if key in overrides:
            out.append("%s='%s'" % (key, overrides[key]))
        else:
            out.append(line)
    return "\n".join(out) + "\n"


def seed_state(status_dir: Path, runtime_dir: Path, now: int, rich: bool, status_mode: str):
    if status_mode == "valid":
        cached = {
            "schemaVersion": 2,
            "running": False,
            "enabled": False,
            "active_run": False,
            "runId": "retained-run",
            "requestId": "retained-request",
            "phase": "idle",
            "extra": {"keep": True},
            "env": {"legacy_other": "keep", "tar": True, "cfst_installed": True, "jq": True},
            "measurementScopeComplete": True,
            "measurementScopeCheckedAt": now - 45,
            "measurementScopeTotal": 2,
            "measurementScope": ["104.16.1.1", "104.17.2.2"],
            "measurementScopePoolComplete": True,
            "candidateScope": {
                "schemaVersion": 1,
                "source": "run_pool",
                "totalCount": 2,
                "checkedCount": 2,
                "poolComplete": True,
                "scopeComplete": True,
                "historyOnly": False,
                "authoritativeIps": ["104.16.1.1", "104.17.2.2"],
                "config": {"ipType": "ipv4", "budget": 128, "bypassEnabled": True},
                "configMatches": True,
                "checkedAt": now - 45,
                "stale": False,
                "scopeId": "cached-scope-id",
                "reasonCode": "",
            },
        }
        write_json(status_dir / "status.json", cached)
    elif status_mode == "corrupt":
        (status_dir / "status.json").write_text("{broken\n")
    elif status_mode == "array":
        (status_dir / "status.json").write_text("[]\n")
    # missing: leave absent

    if not rich:
        return
    write_json(status_dir / "adaptive-measurement-state.json", {
        "schemaVersion": 1,
        "requestedMode": "shadow",
        "effectiveMode": "shadow",
        "qualificationState": "insufficient",
        "qualificationReason": "insufficient_evidence",
        "evidenceCount": 0,
        "freshAt": None,
        "contextFingerprint": "fixture-ctx",
        "lastContextFingerprint": "fixture-ctx",
        "schedulerVersion": 3,
        "featureContractVersion": 1,
        "targetRatioPercent": 25,
        "minProbeCount": 2,
        "explorationRatioPercent": 10,
        "selectedK": 4,
        "lastRunId": "fixture-run",
        "runCount": 2,
        "auditSequence": 0,
        "lastAuditAt": None,
        "lastAuditDue": False,
        "lastFallbackReason": None,
        "lastExpansionCount": 0,
        "updatedAt": now - 30,
    })
    write_json(status_dir / "adaptive-measurement-evidence.json", [])
    write_json(status_dir / "mark-path.json", {
        "schemaVersion": 1,
        "state": "ready",
        "reasonCode": "",
        "checkedAt": now - 20,
        "scopeComplete": True,
        "totalCount": 2,
        "checkedCount": 2,
        "addresses": ["104.16.1.1", "104.17.2.2"],
        "config": {"ipType": "ipv4", "budget": 128, "bypassEnabled": True},
    })
    write_json(status_dir / "reuse-policy.json", {
        "schemaVersion": 1,
        "lastFullOptimizeAt": now - 120,
        "lastValidationAt": now - 60,
        "validationSuccess": True,
        "configFingerprint": "fixture-fp",
        "reuseCount": 0,
        "fullOptimizeCount": 1,
        "savedProbes": 0,
        "savedRuntimeSeconds": 0,
        "fullOptimizeCandidates": [],
        "recent": [],
    })
    write_json(status_dir / "rill-state.json", {"formatVersion": 1, "schemaVersion": 2, "partitions": []})
    write_json(status_dir / "hosts-status.json", {
        "schemaVersion": 1,
        "mappedKnown": True,
        "mappingFingerprint": "fixture-fp",
        "dnsMappingFingerprint": "fixture-fp",
        "dnsState": "verified",
        "applyState": "applied",
        "state": "verified",
        "error": None,
        "updatedAt": now - 25,
        "dnsCheckedAt": now - 15,
        "dnsCheckedDomains": 1,
        "dnsTotalDomains": 1,
        "mappings": [{"domain": "verify.example.test", "ip": "104.16.1.1"}],
    })
    write_json(status_dir / "hosts-result.json", {"success": True})
    write_json(status_dir / "operational-health.json", {
        "schemaVersion": 1,
        "state": "healthy",
        "reasonCodes": [],
        "lastFullOptimizeAt": now - 120,
        "updatedAt": now - 30,
    })
    write_json(status_dir / "operational-history.json", {
        "schemaVersion": 1,
        "records": [],
        "events": [],
    })
    write_json(runtime_dir / "measurement-path.json", {
        "schemaVersion": 1,
        "mode": "identity",
        "reason": "fixture",
        "proven": True,
        "fingerprint": "fixture-path-fp",
        "checkedAt": now - 40,
        "scopeComplete": True,
        "addresses": ["104.16.1.1", "104.17.2.2"],
    })


def seed_adaptive_evidence(status_dir: Path, now: int, ctx: str, mode: str):
    age = 8 * 86400 if mode == "stale" else 0
    records = []
    for i in range(60):
        at = now - age - i
        records.append({
            "runId": "adaptive-fixture-%02d" % i,
            "at": at,
            "fullAudit": True,
            "auditComplete": True,
            "auditCensored": False,
            "contextFingerprint": ctx,
            "schedulerVersion": 3,
            "featureContractVersion": 1,
            "winnerRecall": 1.0,
            "topNRecall": 1.0,
            "severeMiss": 0.0,
            "eligibleInsufficiencyRate": 0.0,
            "probeSavings": 0.25,
        })
    write_json(status_dir / "adaptive-measurement-evidence.json", records)
    write_json(status_dir / "adaptive-measurement-state.json", {
        "schemaVersion": 1,
        "requestedMode": "guarded",
        "effectiveMode": "guarded" if mode == "qualified" else "shadow",
        "qualificationState": "qualified" if mode == "qualified" else "insufficient",
        "qualificationReason": "thresholds_met" if mode == "qualified" else "insufficient_evidence",
        "evidenceCount": 60,
        "freshAt": now - age - 1,
        "contextFingerprint": ctx,
        "lastContextFingerprint": ctx,
        "schedulerVersion": 3,
        "featureContractVersion": 1,
        "targetRatioPercent": 25,
        "minProbeCount": 2,
        "explorationRatioPercent": 10,
        "selectedK": 4,
        "lastRunId": "adaptive-fixture-run",
        "runCount": 2,
        "auditSequence": 2,
        "lastAuditAt": now - age - 1,
        "lastAuditDue": False,
        "lastFallbackReason": None,
        "lastExpansionCount": 0,
        "updatedAt": now - 30,
    })


def compare(old, new, path, diffs, now):
    if isinstance(old, dict) and isinstance(new, dict) and set(old) == {"$epochOffset"} and set(new) == {"$epochOffset"}:
        if abs(old["$epochOffset"] - new["$epochOffset"]) > 5:
            diffs.append("%s: epoch offset %r != %r" % (path, old["$epochOffset"], new["$epochOffset"]))
        return
    if type(old) is not type(new):
        diffs.append("%s: type %s != %s" % (path, type(old).__name__, type(new).__name__))
        return
    if isinstance(old, dict):
        old_keys, new_keys = set(old), set(new)
        if old_keys != new_keys:
            diffs.append("%s: keys only old=%s only new=%s" % (path, sorted(old_keys - new_keys), sorted(new_keys - old_keys)))
        for key in sorted(old_keys & new_keys):
            compare(old[key], new[key], path + "." + key, diffs, now)
        return
    if isinstance(old, list):
        if len(old) != len(new):
            diffs.append("%s: length %d != %d" % (path, len(old), len(new)))
            return
        for index, (a, b) in enumerate(zip(old, new)):
            compare(a, b, "%s[%d]" % (path, index), diffs, now)
        return
    if old != new:
        if isinstance(old, int) and isinstance(new, int):
            if path.endswith("measurementScopeAgeSeconds") and abs(old - new) <= 5:
                return
            # Fields stamped from the query clock (not cached fixture state) may
            # advance by a few seconds between the slower legacy run and the new
            # implementation. Only tolerate small deltas close to the run time.
            if path.endswith((".updatedAt", ".checkedAt")) and abs(old - new) <= 5 \
                    and abs(old - now) <= 10 and abs(new - now) <= 10:
                return
        diffs.append("%s: %r != %r" % (path, old, new))


def materialize_baseline(base: Path, ref: str):
    """Extract the pinned baseline package tree from Git for a same-host run."""
    if not shutil.which("jq"):
        raise RuntimeError("jq is required to execute the baseline status implementation")
    proc = subprocess.run(
        ["git", "-C", str(ROOT), "archive", ref, "--", str(CLI_REL.parents[4])],
        capture_output=True, timeout=120,
    )
    if proc.returncode != 0 or not proc.stdout:
        raise RuntimeError("cannot extract baseline %s from Git: %s" % (ref, proc.stderr.decode("utf-8", "replace")[-400:]))
    dest = base / "baseline"
    dest.mkdir()
    with tarfile.open(fileobj=io.BytesIO(proc.stdout), mode="r:") as archive:
        archive.extractall(dest)
    cli = dest / CLI_REL
    lib = dest / LIB_REL
    if not cli.is_file() or not lib.is_dir():
        raise RuntimeError("baseline %s does not contain %s" % (ref, CLI_REL))
    return cli, lib


def run_cli(cli: Path, lib_dir: Path, env: dict, root: Path):
    run_env = dict(env)
    run_env["CFIP_LIB_DIR"] = str(lib_dir)
    run_env["CFIP_UCODE_BIN"] = UCODE
    proc = subprocess.run(["bash", str(cli), "--status"], env=run_env, capture_output=True, text=True, timeout=60)
    data = None
    parse_error = None
    if proc.stdout.strip():
        try:
            data = json.loads(proc.stdout)
        except json.JSONDecodeError as exc:
            parse_error = str(exc)
    return proc.returncode, data, proc.stdout, proc.stderr, parse_error


def main():
    with tempfile.TemporaryDirectory(prefix="cfip-status-parity-") as raw:
        base = Path(raw)
        baseline_ref = BASELINE_REF
        new_cli = ROOT / CLI_REL
        new_lib = ROOT / LIB_REL
        try:
            old_cli, old_lib = materialize_baseline(base, baseline_ref)
        except Exception as exc:
            print(json.dumps({"status": "FAIL", "baseline": baseline_ref, "error": str(exc)}, indent=2))
            return 1
        bin_dir = base / "bin"
        bin_dir.mkdir()
        snapshot = base / "uci.snapshot"

        advanced_targets = json.dumps([
            {"id": "https-host", "enabled": True, "host": "example.test", "port": 8443,
             "adapter": "https", "path": "/health", "expectedStatus": [200, 204, 301],
             "headers": {"X-CFIP-Test": "1"}, "auth": {"type": "bearer", "token": "fixture-token"}},
            {"id": "ws-disabled", "enabled": False, "host": "disabled.example.test",
             "adapter": "wss", "expectedStatus": [101]},
            {"id": "ipv4-target", "enabled": True, "host": "104.16.1.1",
             "adapter": "https", "expectedStatus": ["200-499"]},
            {"id": "ipv6-target", "enabled": True, "host": "2606:4700::1",
             "adapter": "https", "expectedStatus": [200]},
        ], separators=(",", ":"))
        scenarios = [
            {"name": "normal-enabled", "enabled": 1, "domains": "verify.example.test", "status_mode": "valid"},
            {"name": "disabled", "enabled": 0, "domains": "verify.example.test", "status_mode": "valid"},
            {"name": "status-missing", "enabled": 1, "domains": "verify.example.test", "status_mode": "missing"},
            {"name": "status-corrupt", "enabled": 1, "domains": "verify.example.test", "status_mode": "corrupt"},
            {"name": "status-array-type", "enabled": 1, "domains": "verify.example.test", "status_mode": "array"},
            {"name": "config-invalid", "enabled": 1, "domains": "", "status_mode": "valid"},
            {"name": "states-coexist", "enabled": 1, "domains": "verify.example.test", "status_mode": "valid", "rich": True},
            {"name": "validation-targets-advanced", "enabled": 1, "domains": "", "status_mode": "valid",
             "targets": advanced_targets},
            {"name": "adaptive-qualified-evidence", "enabled": 1, "domains": "verify.example.test",
             "status_mode": "valid", "adaptive": "qualified",
             "overrides": {"cf_ip.main.adaptive_measurement_mode": "guarded"}},
            {"name": "adaptive-stale-evidence", "enabled": 1, "domains": "verify.example.test",
             "status_mode": "valid", "adaptive": "stale",
             "overrides": {"cf_ip.main.adaptive_measurement_mode": "guarded"}},
            {"name": "config-invalid-cron", "enabled": 1, "domains": "verify.example.test",
             "status_mode": "valid", "overrides": {"cf_ip.main.cron_interval": "not-a-schedule"}},
            {"name": "config-invalid-audit-cadence", "enabled": 1, "domains": "verify.example.test",
             "status_mode": "valid", "overrides": {"cf_ip.main.adaptive_audit_interval": "0"}},
            {"name": "config-invalid-resolver", "enabled": 1, "domains": "verify.example.test",
             "status_mode": "valid", "overrides": {"cf_ip.main.dns_resolver": "bad resolver"}},
            {"name": "config-invalid-mirror", "enabled": 1, "domains": "verify.example.test",
             "status_mode": "valid", "overrides": {"cf_ip.main.github_mirror": "not a mirror url"}},
        ]
        results = []
        for scenario in scenarios:
            name = scenario["name"]
            enabled = scenario.get("enabled", 1)
            domains = scenario.get("domains", "verify.example.test")
            targets = scenario.get("targets", "[]")
            status_mode = scenario.get("status_mode", "valid")
            rich = scenario.get("rich", False)
            overrides = scenario.get("overrides")
            adaptive_mode = scenario.get("adaptive")
            root = base / name
            status_dir = root / "status"
            runtime_dir = root / "runtime"
            init_dir = root / "init"
            for directory in (status_dir, runtime_dir, init_dir):
                directory.mkdir(parents=True)
            now = int(time.time())
            seed_state(status_dir, runtime_dir, now, rich, status_mode)
            snapshot.write_text(uci_snapshot(enabled, domains, targets, status_dir, overrides=overrides))
            write_uci(bin_dir, snapshot)
            crontab = root / "crontab"
            crontab.write_text(
                "0 */6 * * * /usr/bin/cf-ip-auto --run >/dev/null 2>&1 # cf_ip managed\n"
                "3,8,13,18,23,28,33,38,43,48,53,58 * * * * /usr/bin/cf-ip-auto --maintenance >/dev/null 2>&1 # cf_ip managed\n"
            )
            env = dict(os.environ)
            env.update({
                "PATH": str(bin_dir) + os.pathsep + os.environ.get("PATH", "/usr/bin:/bin"),
                "CFIP_TEST_UCI_SNAPSHOT": str(snapshot),
                "CFIP_STATUS_DIR": str(status_dir),
                "CFIP_STATUS_FILE": str(status_dir / "status.json"),
                "CFIP_RUNTIME_DIR": str(runtime_dir),
                "CFIP_INIT_DIR": str(init_dir),
                "CFIP_LOG_FILE": str(runtime_dir / "cf-ip.log"),
                "CFIP_CRONTAB_FILE": str(crontab),
                "CFIP_REUSE_STATE_FILE": str(status_dir / "reuse-policy.json"),
                "CFIP_ADAPTIVE_STATE_FILE": str(status_dir / "adaptive-measurement-state.json"),
                "CFIP_ADAPTIVE_EVIDENCE_FILE": str(status_dir / "adaptive-measurement-evidence.json"),
                "CFIP_HOSTS_STATUS_FILE": str(status_dir / "hosts-status.json"),
                "CFIP_HOSTS_RESULT_FILE": str(status_dir / "hosts-result.json"),
                "CFIP_MIGRATION_STATE_FILE": str(status_dir / "migration.json"),
                "CFIP_DP_STATE_FILE": str(runtime_dir / "measurement-path.json"),
                "HOME": str(root),
            })
            if adaptive_mode:
                probe_env = dict(env)
                probe_rc, probe_data, _, probe_err, _ = run_cli(new_cli, new_lib, probe_env, root)
                if probe_rc != 0 or not isinstance(probe_data, dict):
                    failures.append({"scenario": name, "diffs": ["adaptive probe status failed: %s" % probe_err[-300:]]})
                    results.append({"scenario": name, "status": "FAIL"})
                    continue
                ctx = (probe_data.get("adaptiveMeasurement") or {}).get("contextFingerprint", "")
                if not ctx:
                    failures.append({"scenario": name, "diffs": ["adaptive probe returned empty contextFingerprint"]})
                    results.append({"scenario": name, "status": "FAIL"})
                    continue
                seed_adaptive_evidence(status_dir, int(time.time()), ctx, adaptive_mode)
            compare_now = int(time.time())
            old_rc, old_data, old_out, old_err, old_parse = run_cli(old_cli, old_lib, env, root)
            new_rc, new_data, new_out, new_err, new_parse = run_cli(new_cli, new_lib, env, root)
            diffs = []
            if old_parse:
                diffs.append("baseline parse error: %s; stderr=%s" % (old_parse, old_err[-300:]))
            if new_rc != old_rc:
                diffs.append("exit code: old=%d new=%d" % (old_rc, new_rc))
            if status_mode in ("corrupt", "array"):
                if new_data != {"success": False, "error": "status file is empty or invalid"}:
                    diffs.append("corrupt status must return legacy error object, got %r" % (new_data,))
            elif not isinstance(new_data, dict):
                diffs.append("expected status JSON object, got %r" % (new_data,))
            else:
                if name == "normal-enabled" and (new_data.get("enabled") is not True or new_data.get("configValid") is not True):
                    diffs.append("normal-enabled expectations failed: enabled=%r configValid=%r" % (new_data.get("enabled"), new_data.get("configValid")))
                if name == "disabled" and new_data.get("enabled") is not False:
                    diffs.append("disabled expectation failed: enabled=%r" % (new_data.get("enabled"),))
                if name == "config-invalid" and new_data.get("configValid") is not False:
                    diffs.append("config-invalid expectation failed: configValid=%r" % (new_data.get("configValid"),))
                if name == "states-coexist":
                    for key in ("adaptiveMeasurement", "hostsHealth", "measurementPath", "markCapability", "validation"):
                        if not isinstance(new_data.get(key), dict):
                            diffs.append("states-coexist missing object %s, got %r" % (key, new_data.get(key)))
                if name == "validation-targets-advanced":
                    if new_data.get("configValid") is not True:
                        diffs.append("advanced targets config should be valid: %r" % (new_data.get("validation"),))
                    targets_out = (new_data.get("validation") or {}).get("targets") or []
                    if len(targets_out) != 4:
                        diffs.append("advanced targets expected 4 normalized targets, got %r" % (targets_out,))
                if name == "adaptive-qualified-evidence":
                    am = new_data.get("adaptiveMeasurement") or {}
                    if am.get("qualificationState") != "qualified" or am.get("effectiveMode") != "guarded":
                        diffs.append("qualified evidence did not qualify adaptive mode: %r" % ({k: am.get(k) for k in ("qualificationState", "effectiveMode", "evidenceCount", "qualificationReason")},))
                if name == "adaptive-stale-evidence":
                    am = new_data.get("adaptiveMeasurement") or {}
                    if am.get("qualificationState") == "qualified" or am.get("effectiveMode") == "guarded":
                        diffs.append("stale evidence was accepted as qualified: %r" % ({k: am.get(k) for k in ("qualificationState", "effectiveMode", "evidenceCount", "qualificationReason")},))
            retired_field = "j" + "q"
            if isinstance(new_data, dict) and (retired_field in new_data or retired_field in (new_data.get("env") or {})):
                diffs.append("removed legacy JSON helper field is still present in status JSON")
            if new_parse:
                diffs.append("parse error: %s" % new_parse)
            elif old_data is not None and new_data is not None:
                if isinstance(new_data, dict):
                    diffs.extend(verify_dynamic_scope_ids(name, new_data))
                normalized_new = normalize_dynamic(new_data, now)
                normalized_old = normalize_dynamic(old_data, now)
                # The baseline still emits env.jq; the new tree intentionally
                # retires that field (asserted separately below).
                if isinstance(normalized_old, dict) and isinstance(normalized_old.get("env"), dict):
                    normalized_old["env"].pop("jq", None)
                compare(normalized_old, normalized_new, "$", diffs, compare_now)
            elif (old_data is None) != (new_data is None):
                diffs.append("JSON presence differs: old=%r new=%r" % (old_data is not None, new_data is not None))
            if diffs:
                failures.append({
                    "scenario": name,
                    "diffs": diffs[:25],
                    "old_rc": old_rc,
                    "new_rc": new_rc,
                    "old_stderr": old_err[-600:],
                    "new_stderr": new_err[-600:],
                    "new_stdout": new_out[-600:],
                })
            results.append({"scenario": name, "status": "FAIL" if diffs else "PASS", "old_rc": old_rc, "new_rc": new_rc})
        print(json.dumps({"status": "FAIL" if failures else "PASS", "baseline": baseline_ref, "scenarios": results, "failures": failures}, indent=2))
        return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
