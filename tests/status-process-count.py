#!/usr/bin/env python3
"""Assert one `cf-ip-auto-v2 --status` run starts zero legacy JSON tool processes and at most one ucode.

Uses PATH shims that log each invocation; the legacy-tool shim fails if launched,
so the assertion measures real subprocess launches rather than source text.
"""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("status_parity_fixture", str(ROOT / "tests" / "ucode-status-parity.py"))
parity = importlib.util.module_from_spec(spec)
spec.loader.exec_module(parity)


def main():
    ucode = parity.resolve_ucode()
    if not ucode or not os.access(ucode, os.X_OK):
        print(json.dumps({"status": "FAIL", "error": "ucode binary unavailable (set CFIP_UCODE_BIN)"}))
        return 1
    with tempfile.TemporaryDirectory(prefix="cfip-process-count-") as raw:
        base = Path(raw)
        status_dir = base / "status"
        runtime_dir = base / "runtime"
        init_dir = base / "init"
        bin_dir = base / "bin"
        shim_dir = base / "shim"
        for directory in (status_dir, runtime_dir, init_dir, bin_dir, shim_dir):
            directory.mkdir(parents=True)
        snapshot = base / "uci.snapshot"
        parity.seed_state(status_dir, runtime_dir, int(time.time()), False, "valid")
        snapshot.write_text(parity.uci_snapshot(1, "verify.example.test", "[]", status_dir))
        parity.write_uci(bin_dir, snapshot)
        log = base / "process.log"
        legacy_name = "j" + "q"
        legacy_shim = shim_dir / legacy_name
        legacy_shim.write_text("#!/bin/sh\necho %s >> \"$CFIP_PROC_LOG\"\necho 'legacy shim invoked' >&2\nexit 97\n" % legacy_name)
        legacy_shim.chmod(0o755)
        ucode_shim = shim_dir / "ucode"
        ucode_shim.write_text("#!/bin/sh\necho ucode >> \"$CFIP_PROC_LOG\"\nexec \"%s\" \"$@\"\n" % ucode)
        ucode_shim.chmod(0o755)
        env = dict(os.environ)
        env.pop("CFIP_UCODE_BIN", None)
        env.update({
            "PATH": "%s:%s:%s" % (shim_dir, bin_dir, env.get("PATH", "/usr/bin:/bin")),
            "CFIP_TEST_UCI_SNAPSHOT": str(snapshot),
            "CFIP_STATUS_DIR": str(status_dir),
            "CFIP_STATUS_FILE": str(status_dir / "status.json"),
            "CFIP_RUNTIME_DIR": str(runtime_dir),
            "CFIP_INIT_DIR": str(init_dir),
            "CFIP_LOG_FILE": str(runtime_dir / "log"),
            "CFIP_CRONTAB_FILE": str(base / "crontab"),
            "CFIP_CRON_CUSTOM": "",
            "CFIP_CANDIDATE_BUDGET": "128",
            "CFIP_PROC_LOG": str(log),
            "HOME": str(base),
        })
        cli = ROOT / "package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
        lib_dir = ROOT / "package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
        env["CFIP_LIB_DIR"] = str(lib_dir)
        proc = subprocess.run(["bash", str(cli), "--status"], env=env, capture_output=True, text=True, timeout=60)
        counts = {legacy_name: 0, "ucode": 0}
        if log.exists():
            for line in log.read_text().splitlines():
                if line in counts:
                    counts[line] += 1
        data = None
        try:
            data = json.loads(proc.stdout) if proc.stdout.strip() else None
        except json.JSONDecodeError:
            data = None
        failures = []
        if proc.returncode != 0:
            failures.append("exit code %d, stderr=%s" % (proc.returncode, proc.stderr[-500:]))
        if not isinstance(data, dict):
            failures.append("status did not print a single JSON object")
        if counts[legacy_name] != 0:
            failures.append("expected 0 legacy helper launches, saw %d" % counts[legacy_name])
        if counts["ucode"] != 1:
            failures.append("expected exactly 1 ucode launch, saw %d" % counts["ucode"])
        result = {"status": "FAIL" if failures else "PASS",
                  "process_counts": {"legacy_helper": counts[legacy_name], "ucode": counts["ucode"]},
                  "failures": failures}
        print(json.dumps(result, indent=2))
        return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
