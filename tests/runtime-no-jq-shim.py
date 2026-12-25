#!/usr/bin/env python3
"""Prove core CFI runtime CLI, RPC and init JSON paths work without the legacy helper.

PATH contains a legacy-helper shim that records every attempted launch and exits 97.
All read-only status commands, the RPC JSON normalizers, Hosts/Publisher JSON
CLI helpers and init status writer must still succeed and return valid JSON; the shim must never be
invoked.  The --status process count is separately asserted by
tests/status-process-count.py.
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("status_parity_fixture", str(ROOT / "tests" / "ucode-status-parity.py"))
parity = importlib.util.module_from_spec(spec)
spec.loader.exec_module(parity)

ACTIONS = (
    ("--status", []),
    ("--mark-info", []),
    ("--source-status", []),
    ("--hosts-status", []),
    ("--publisher-status", []),
    ("--adaptive-status", []),
    ("--version", []),
    ("--rill-self-check", []),
    ("--validate-config", []),
    ("--check-env", []),
    ("--source-registry", []),
    ("--read-log", []),
    ("--path-check", []),
    ("--rill-diagnostics", []),
    ("--validate-targets", ['[{"host":"example.com","port":443,"adapter":"https"}]']),
)


def main():
    ucode = parity.resolve_ucode()
    if not ucode or not os.access(ucode, os.X_OK):
        print(json.dumps({"status": "FAIL", "error": "ucode binary unavailable (set CFIP_UCODE_BIN)"}))
        return 1
    with tempfile.TemporaryDirectory(prefix="cfip-no-legacy-") as raw:
        base = Path(raw)
        status_dir, runtime_dir, init_dir = base / "status", base / "runtime", base / "init"
        rpc_status_dir, init_status_dir = base / "rpc-status", base / "init-status"
        bin_dir, shim_dir = base / "bin", base / "shim"
        source_cache_dir, source_runtime_dir = base / "source-cache", runtime_dir / "sources"
        for directory in (status_dir, runtime_dir, init_dir, rpc_status_dir, init_status_dir, bin_dir, shim_dir,
                          source_cache_dir, source_runtime_dir):
            directory.mkdir(parents=True)
        now = int(time.time())
        # Keep --path-check hermetic: seed qualified source cache files instead
        # of depending on external HTTPS egress from the CI runner.
        for source_id, url, parser, family, source_class, content in (
            ("cloudflare-official-v4", "https://www.cloudflare.com/ips-v4", "cidr", "ipv4", "official",
             "104.16.0.0/13\n104.17.0.0/13\n104.24.0.0/14\n104.28.0.0/13\n"),
            ("cloudflare-official-v6", "https://www.cloudflare.com/ips-v6", "cidr", "ipv6", "official",
             "2606:4700::/32\n2400:cb00::/32\n"),
        ):
            cache_dir = source_cache_dir / source_id
            cache_dir.mkdir()
            (cache_dir / "last-good.txt").write_text(content)
            (cache_dir / "metadata.json").write_text(json.dumps({
                "schemaVersion": 2,
                "id": source_id,
                "url": url,
                "parser": parser,
                "family": family,
                "sourceClass": source_class,
                "contentHash": hashlib.sha256(content.encode()).hexdigest(),
                "parsedCount": len([line for line in content.splitlines() if line.strip()]),
                "rejectedCount": 0,
                "lastSuccessAt": now,
            }))
        snapshot = base / "uci.snapshot"
        parity.seed_state(status_dir, runtime_dir, now, False, "valid")
        snapshot.write_text(parity.uci_snapshot(1, "verify.example.test", "[]", status_dir))
        parity.write_uci(bin_dir, snapshot)
        legacy_name = "j" + "q"
        helper_log = base / "legacy.log"
        shim = shim_dir / legacy_name
        shim.write_text("#!/bin/sh\necho \"$@\" >> \"%s\"\necho 'legacy shim invoked' >&2\nexit 97\n" % helper_log)
        shim.chmod(0o755)
        env = dict(os.environ)
        env.pop("CFIP_UCODE_BIN", None)
        env.update({
            "PATH": "%s:%s:%s" % (shim_dir, bin_dir, env.get("PATH", "/usr/bin:/bin")),
            "CFIP_TEST_UCI_SNAPSHOT": str(snapshot),
            "CFIP_STATUS_DIR": str(status_dir),
            "CFIP_STATUS_FILE": str(status_dir / "status.json"),
            "CFIP_RUNTIME_DIR": str(runtime_dir),
            "CFIP_SOURCE_CACHE_DIR": str(source_cache_dir),
            "CFIP_SOURCE_RUNTIME_DIR": str(source_runtime_dir),
            "CFIP_INIT_DIR": str(init_dir),
            "CFIP_LOG_FILE": str(runtime_dir / "log"),
            "CFIP_CRONTAB_FILE": str(base / "crontab"),
            "CFIP_CRON_CUSTOM": "",
            "CFIP_CANDIDATE_BUDGET": "128",
            "HOME": str(base),
            "CFIP_LIB_DIR": str(ROOT / "package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"),
        })
        cli = ROOT / "package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
        failures = []
        results = {}
        for action, extra_args in ACTIONS:
            proc = subprocess.run(["bash", str(cli), action, *extra_args], env=env, capture_output=True,
                                  text=True, timeout=60)
            parsed = True
            try:
                data = json.loads(proc.stdout)
                parsed = isinstance(data, dict)
            except (json.JSONDecodeError, TypeError):
                parsed = False
            results[action] = {"exit": proc.returncode, "json": parsed}
            if proc.returncode != 0 or not parsed:
                failures.append("%s rc=%d json=%s stderr=%s" % (
                    action, proc.returncode, parsed, proc.stderr[-300:]))
        fixture = subprocess.run([
            "bash", "-c", r'''
set -euo pipefail
lib="$1"
# shellcheck source=/dev/null
source "$lib/common.sh"
# shellcheck source=/dev/null
source "$lib/observe.sh"
# shellcheck source=/dev/null
source "$lib/validation-probes.sh"
# shellcheck source=/dev/null
source "$lib/hosts.sh"
# shellcheck source=/dev/null
source "$lib/publisher.sh"
rec="$(cfip_observe_cli probe-record 104.16.1.1 example.com ipv4 none \
    104.16.1.1 104.16.1.1 connected-address false false true 0 200 \
    10.000 20.000 30.000 40.000)"
printf '%s' "$rec" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["success"] is True and d["totalMs"]==40'
[ "$(cfip_vp_status_matches 200 '[200,201]')" = true ]
[ "$(cfip_vp_status_matches 500 '[2xx]')" = false ]
printf '%s' '{"ok":true}' > "$HOME/obj.json"
printf '%s' '[]' > "$HOME/arr.json"
cfip_hosts_cli is-object "$HOME/obj.json"
if cfip_hosts_cli is-object "$HOME/arr.json"; then exit 1; fi
printf '%s' '{"success":true}' | cfip_publish_cli status-object-valid
printf '%s' '{"success":true}' | cfip_publish_cli status-is-success
if printf '%s' '{"success":false,"state":"error"}' | cfip_publish_cli status-is-success; then exit 1; fi
''', "fixture", str(ROOT / "package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip")
        ], env=env, capture_output=True, text=True, timeout=60)
        results["observe+validation-probes+hosts+publisher"] = {"exit": fixture.returncode, "json": True}
        if fixture.returncode != 0:
            failures.append("observe+validation-probes+hosts+publisher rc=%d stderr=%s" % (fixture.returncode, fixture.stderr[-300:]))

        # RPC dispatcher paths: normalize failures, extract request objects,
        # merge speedtest log, and persist the Rill check cache.
        rpc = ROOT / "package/luci-app-cloudflare-ip/root/usr/libexec/rpcd/cf_ip"
        fake = base / "fake-cf-ip-auto"
        fake.write_text(r'''#!/bin/sh
case "$1" in
  --status) printf '{"success":true,"enabled":false,"scheduleState":"disabled"}\n' ;;
  --read-log) printf '{"success":true,"logs":"line"}\n' ;;
  --validate-config) printf '{"success":true,"valid":true,"candidate":%s}\n' "$2" ;;
  --validate-targets) printf '{"success":true,"valid":true,"targets":%s}\n' "$2" ;;
  --target-autodetect) printf '{"success":true,"request":%s}\n' "$2" ;;
  --hosts-configure) cat >/dev/null; printf '{"success":true,"hosts":true}\n' ;;
  --mark-install) printf '{"success":false,"errorCode":"mock_fail"}\n'; exit 3 ;;
  --mark-info) printf 'not-json'; exit 4 ;;
  *) printf '{"success":false,"error":"unexpected fake backend call: %s"}\n' "$*"; exit 9 ;;
esac
''')
        fake.chmod(0o755)
        rpc_env = dict(env, CF_IP_AUTO_BIN=str(fake), CFIP_STATUS_DIR=str(rpc_status_dir))

        def rpc_call(method, payload="", expect_rc=0):
            proc = subprocess.run(["sh", str(rpc), "call", method], input=payload, env=rpc_env,
                                  capture_output=True, text=True, timeout=60)
            data = None
            try:
                data = json.loads(proc.stdout)
            except (json.JSONDecodeError, TypeError):
                pass
            results["rpc:" + method] = {"exit": proc.returncode, "json": isinstance(data, dict)}
            if proc.returncode != expect_rc or not isinstance(data, dict):
                failures.append("rpc %s rc=%d json=%s stderr=%s stdout=%s" % (
                    method, proc.returncode, isinstance(data, dict), proc.stderr[-200:], proc.stdout[-200:]))
            return data or {}

        data = rpc_call("status")
        if data.get("enabled") is not False or data.get("scheduleState") != "disabled":
            failures.append("rpc status did not preserve backend object: %s" % data)
        data = rpc_call("mark-info")
        if data.get("success") is not False or data.get("rc") != 4 or "no valid result" not in data.get("error", ""):
            failures.append("rpc mark-info invalid backend normalization failed: %s" % data)
        data = rpc_call("mark-install", '{"confirmed":true}')
        if data.get("success") is not False or data.get("errorCode") != "mock_fail" or data.get("rc") != 3:
            failures.append("rpc mark-install failure normalization failed: %s" % data)
        data = rpc_call("validate-config", '{"candidate":{"ip_count":4}}')
        if (data.get("candidate") or {}).get("ip_count") != 4:
            failures.append("rpc validate-config candidate extraction failed: %s" % data)
        data = rpc_call("validate-targets", '{"targets":[]}')
        if data.get("valid") is not True:
            failures.append("rpc validate-targets object request failed: %s" % data)
        data = rpc_call("validate-targets", '[]')
        if data.get("error") != "invalid validation targets request":
            failures.append("rpc validate-targets rejected non-object incorrectly: %s" % data)
        data = rpc_call("target-autodetect", '{"host":"example.com"}')
        if (data.get("request") or {}).get("host") != "example.com":
            failures.append("rpc target-autodetect object request failed: %s" % data)
        data = rpc_call("target-autodetect", '[]')
        if data.get("errorCode") != "invalid_request":
            failures.append("rpc target-autodetect rejected non-object incorrectly: %s" % data)
        data = rpc_call("hosts-configure", '{"domains":["a.example"]}')
        if data.get("success") is not True or data.get("hosts") is not True:
            failures.append("rpc hosts-configure request failed: %s" % data)
        data = rpc_call("speedtest-status")
        if (data.get("log_data") or {}).get("logs") != "line":
            failures.append("rpc speedtest-status merge failed: %s" % data)
        data = rpc_call("rill-runtime-check")
        if data != {"success": True, "record": None}:
            failures.append("rpc rill-runtime-check empty cache failed: %s" % data)
        data = rpc_call("rill-runtime-check-save", '{"record":{"hasUpdate":true}}')
        if data.get("success") is not True or (data.get("record") or {}).get("hasUpdate") is not True:
            failures.append("rpc rill-runtime-check-save failed: %s" % data)
        saved = data
        data = rpc_call("rill-runtime-check")
        if data != saved:
            failures.append("rpc rill-runtime-check readback failed: %s != %s" % (data, saved))
        data = rpc_call("rill-runtime-check-save", '{"record":{"clear":true}}')
        if data != {"success": True, "record": None}:
            failures.append("rpc rill-runtime-check-save clear failed: %s" % data)
        data = rpc_call("rill-runtime-check")
        if data != {"success": True, "record": None}:
            failures.append("rpc rill-runtime-check clear readback failed: %s" % data)

        # Init helpers: status writer, validation error extraction and Hosts
        # DNS retry predicate must work without the legacy helper.
        init = ROOT / "package/luci-app-cloudflare-ip/root/etc/init.d/cf_ip"
        init_env = dict(env, CFIP_STATUS_DIR=str(init_status_dir), CF_IP_STATUS_DIR=str(init_status_dir),
                        CFIP_TEST_TMP=str(base))
        init_fixture = subprocess.run([
            "bash", "-c", r'''
set -euo pipefail
init="$1"
sed -n '/^cfip_init_rpc_cli()/,/^}/p;/^cf_ip_write_status_json()/,/^}/p' "$init" > "$CFIP_TEST_TMP/init-funcs"
# shellcheck disable=SC1090
source "$CFIP_TEST_TMP/init-funcs"
printf '%s' '{"extra":{"keep":true},"running":true}' > "$CF_IP_STATUS_DIR/status.json"
cf_ip_write_status_json 1 validation_failed error "bad config"
python3 - "$CF_IP_STATUS_DIR/status.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
assert d["extra"]=={"keep":True} and d["schemaVersion"]==2 and d["running"] is False
assert d["enabled"] is True and d["disabled"] is False and d["scheduled"] is False
assert d["active_run"] is False and d["jobRunning"] is False
assert d["phase"]=="validation_failed" and d["last_result"]=="error" and d["error"]=="bad config"
assert isinstance(d["status_updated_at"],str) and d["status_updated_at"].endswith("Z")
PY
printf '%s' '{broken' > "$CF_IP_STATUS_DIR/status.json"
cf_ip_write_status_json 0 idle disabled ""
python3 - "$CF_IP_STATUS_DIR/status.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
assert d["schemaVersion"]==2 and d["running"] is False and d["enabled"] is False
assert d["disabled"] is True and d["phase"]=="idle" and d["last_result"]=="disabled"
assert d["error"] is None and d["status_updated_at"].endswith("Z")
PY
[ "$(printf '%s' '{"success":false,"valid":false,"error":"bad schedule"}' | cfip_init_rpc_cli error-field)" = "bad schedule" ]
printf '%s' '{"dnsRetryRequired":true}' | cfip_init_rpc_cli dns-retry
! printf '%s' '{"dnsRetryRequired":false}' | cfip_init_rpc_cli dns-retry
''', "fixture", str(init)
        ], env=init_env, capture_output=True, text=True, timeout=60)
        results["init:status+helpers"] = {"exit": init_fixture.returncode, "json": True}
        if init_fixture.returncode != 0:
            failures.append("init status/helpers rc=%d stderr=%s stdout=%s" % (
                init_fixture.returncode, init_fixture.stderr[-300:], init_fixture.stdout[-200:]))

        helper_calls = helper_log.read_text().splitlines() if helper_log.exists() else []
        if helper_calls:
            failures.append("legacy shim was invoked %d times: %s" % (len(helper_calls), helper_calls[:5]))
        print(json.dumps({
            "status": "FAIL" if failures else "PASS",
            "actions": results,
            "legacy_launches": len(helper_calls),
            "failures": failures,
        }, indent=2))
        return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
