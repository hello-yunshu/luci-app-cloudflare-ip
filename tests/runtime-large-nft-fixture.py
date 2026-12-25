#!/usr/bin/env python3
"""Regression: a >128KB nft ruleset JSON must never reach child environments.

The real router exports ~330KB from `nft -j list ruleset`.  Passing that
document through an exported CFIP_* variable made execve fail with E2BIG
when `--mark-info` later spawned dirname/ucode.  This test builds a large
fixture from the real native.json ruleset, exercises `--mark-info`,
`--status`, direct-path resolution and a follow-up ucode call over the same
flow, and asserts the resolver result is valid instead of silently falling
back to unknown.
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
LIBDIR = ROOT / "package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
CLI = ROOT / "package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
NATIVE = ROOT / "tests/fixtures/measurement-direct-path/native.json"

spec = importlib.util.spec_from_file_location("status_parity_fixture", str(ROOT / "tests" / "ucode-status-parity.py"))
parity = importlib.util.module_from_spec(spec)
spec.loader.exec_module(parity)


def make_large_ruleset(path: Path) -> int:
    doc = json.loads(NATIVE.read_text(encoding="utf-8"))
    doc["nftables"].append({"table": {"family": "inet", "name": "cfip_large", "handle": 9000}})
    doc["nftables"].append({"chain": {
        "family": "inet", "table": "cfip_large", "name": "pad_in",
        "handle": 9001, "type": "filter", "hook": "input", "prio": 50, "policy": "accept"
    }})
    for index in range(4000):
        doc["nftables"].append({"rule": {
            "family": "inet", "table": "cfip_large", "chain": "pad_in",
            "handle": 10000 + index,
            "expr": [{"counter": {"packets": 0, "bytes": 0}}],
        }})
    text = json.dumps(doc, separators=(",", ":"))
    path.write_text(text, encoding="utf-8")
    return len(text.encode("utf-8"))


def run_cli(env, *args):
    return subprocess.run(["bash", str(CLI), *args], env=env, capture_output=True, text=True, timeout=90)


def main() -> int:
    ucode = parity.resolve_ucode()
    if not ucode or not os.access(ucode, os.X_OK):
        print(json.dumps({"status": "FAIL", "error": "ucode binary unavailable (set CFIP_UCODE_BIN)"}))
        return 1
    with tempfile.TemporaryDirectory(prefix="cfip-large-nft-") as raw:
        base = Path(raw)
        status_dir, runtime_dir, init_dir = base / "status", base / "runtime", base / "init"
        bin_dir = base / "bin"
        for directory in (status_dir, runtime_dir, init_dir, bin_dir):
            directory.mkdir(parents=True)
        large_json = base / "large-ruleset.json"
        size = make_large_ruleset(large_json)
        assert size > 128 * 1024, size

        snapshot = base / "uci.snapshot"
        parity.seed_state(status_dir, runtime_dir, int(time.time()), False, "valid")
        snapshot.write_text(parity.uci_snapshot(1, "verify.example.test", "[]", status_dir))
        parity.write_uci(bin_dir, snapshot)
        # Keep direct-path probing deterministic on minimal images (for
        # example an OpenWrt rootfs without iproute2) as well as full hosts.
        ip_stub = bin_dir / "ip"
        ip_stub.write_text(
            "#!/bin/sh\n"
            "case \"$*\" in\n"
            "  *\"route get\"*) echo \"1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.2\" ;;\n"
            "  *\"rule show\"*) echo \"0: from all lookup local\"; echo \"32766: from all lookup main\" ;;\n"
            "esac\n"
        )
        ip_stub.chmod(0o755)
        # Keep xtables discovery deterministic too: CI hosts can ship
        # iptables-legacy-save that fails without CAP_NET_ADMIN, which would
        # turn the fixture into legacy_inventory_unreadable even though the
        # structured nft snapshot succeeded.
        for name in ("iptables-save", "ip6tables-save", "iptables-legacy-save", "ip6tables-legacy-save"):
            stub = bin_dir / name
            stub.write_text("#!/bin/sh\nexit 0\n")
            stub.chmod(0o755)

        probe_exec = base / "probe-exec"
        probe_exec.write_text("#!/bin/sh\nexec \"$@\"\n")
        probe_exec.chmod(0o755)
        env = dict(os.environ)
        env.pop("CFIP_UCODE_BIN", None)
        env.update({
            "PATH": "%s:%s" % (bin_dir, env.get("PATH", "/usr/bin:/bin")),
            "CFIP_TEST_UCI_SNAPSHOT": str(snapshot),
            "CFIP_STATUS_DIR": str(status_dir),
            "CFIP_STATUS_FILE": str(status_dir / "status.json"),
            "CFIP_RUNTIME_DIR": str(runtime_dir),
            "CFIP_INIT_DIR": str(init_dir),
            "CFIP_LOG_FILE": str(runtime_dir / "log"),
            "CFIP_CRONTAB_FILE": str(base / "crontab"),
            "CFIP_CRON_CUSTOM": "",
            "CFIP_CANDIDATE_BUDGET": "128",
            "CFIP_DP_NFT_JSON_FIXTURE": str(large_json),
            "CFIP_IP_TYPE": "ipv4",
            "CFIP_MEASUREMENT_CANDIDATE_IPS": "1.1.1.1",
            "CFIP_BYPASS_PROXY": "1",
            "CFIP_PROBE_EXEC": str(probe_exec),
            "HOME": str(base),
            "CFIP_LIB_DIR": str(LIBDIR),
        })
        failures = []
        results = {}
        for action in ("--mark-info", "--status"):
            proc = run_cli(env, action)
            ok = proc.returncode == 0
            parsed = None
            try:
                parsed = json.loads(proc.stdout)
            except Exception:
                ok = False
            if "Argument list too long" in proc.stdout + proc.stderr:
                ok = False
            if action == "--mark-info" and isinstance(parsed, dict):
                # A swallowed direct-path failure surfaces as configuration_unavailable;
                # the fixture must resolve cleanly and still carry markCapability.
                capability = parsed.get("markCapability") or {}
                ok = ok and "markCapability" in parsed
                ok = ok and parsed.get("errorCode") != "configuration_unavailable"
                if capability.get("platformSupported") is True:
                    ok = ok and parsed.get("success") is True
                else:
                    # Non-OpenWrt hosts cannot install the Mark component; the
                    # CLI must report that exact capability boundary instead of
                    # failing the direct-path fixture itself.
                    ok = ok and parsed.get("success") is False
                    ok = ok and parsed.get("errorCode") == "platform_unsupported"
            results[action] = {"exit": proc.returncode, "json": parsed is not None, "ok": ok}
            if not ok:
                failures.append("%s failed rc=%d stdout=%s stderr=%s" % (action, proc.returncode, proc.stdout[-500:], proc.stderr[-500:]))

        shell = r'''
set -euo pipefail
root="$1"; large="$2"; bin="$3"
export CFIP_LIB_DIR="$root/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
export CFIP_UCODE_BIN="$bin"
export CFIP_RUNTIME_DIR="$4/rt" CFIP_STATUS_DIR="$4/st"
mkdir -p "$CFIP_RUNTIME_DIR" "$CFIP_STATUS_DIR"
source "$root/package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2"
ip() { case "$2 $3" in "route get") echo "1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.2" ;; "rule show") echo "0: from all lookup local"; echo "32766: from all lookup main" ;; *) : ;; esac; }
uci() { echo 0; }
nft() { return 1; }
iptables-save() { :; }
ip6tables-save() { :; }
iptables-legacy-save() { :; }
ip6tables-legacy-save() { :; }
CFIP_DP_NFT_JSON_FIXTURE="$large"
CFIP_IP_TYPE=ipv4
CFIP_MEASUREMENT_CANDIDATE_IPS=1.1.1.1
CFIP_BYPASS_PROXY=1
CFIP_PROBE_EXEC="$4/probe"
echo '#!/bin/sh' >"$CFIP_PROBE_EXEC"; echo 'exec "$@"' >>"$CFIP_PROBE_EXEC"; chmod +x "$CFIP_PROBE_EXEC"
cfip_dp_capture
[[ "$CFIP_DP_MODE" == native ]] || { echo "mode=$CFIP_DP_MODE reason=$CFIP_DP_REASON" >&2; exit 31; }
[[ "$CFIP_DP_PROVEN" == true ]] || { echo "not proven: $CFIP_DP_REASON" >&2; exit 32; }
[[ "$CFIP_DP_REASON" == direct_egress ]] || { echo "reason=$CFIP_DP_REASON" >&2; exit 33; }
# Simulate a caller that exported the large snapshot before calling helpers.
export CFIP_DP_SNAPSHOT_JSON="$(cat "$large")"
cfip_export_cfip_env
env | grep -q '^CFIP_DP_SNAPSHOT_JSON=' && { echo 'large snapshot leaked into child env' >&2; exit 34; }
json="$(cfip_dp_json_from_globals)"
python3 - "$json" <<'PYI'
import json,sys
d=json.loads(sys.argv[1])
assert d.get("mode")=="native" and d.get("proven") is True, d
PYI
# A follow-up ucode invocation after handling the large document must succeed.
printf '%s' "$json" | "$CFIP_UCODE_BIN" "$CFIP_LIB_DIR/cfip-runtime-cli.uc" valid-json - >/dev/null
printf '%s' "$json" | "$CFIP_UCODE_BIN" "$CFIP_LIB_DIR/cfip-runtime-cli.uc" get - mode
'''
        shell_path = base / "run-direct-path.sh"
        shell_path.write_text(shell)
        proc = subprocess.run(["bash", str(shell_path), str(ROOT), str(large_json), ucode, str(base)],
                              env=env, capture_output=True, text=True, timeout=90)
        ok = proc.returncode == 0 and proc.stdout.strip().splitlines()[-1:] == ["native"]
        results["direct-path"] = {"exit": proc.returncode, "ok": ok, "mode": proc.stdout.strip().splitlines()[-1:] }
        if not ok:
            failures.append("direct-path failed rc=%d stdout=%s stderr=%s" % (proc.returncode, proc.stdout[-500:], proc.stderr[-500:]))

        print(json.dumps({"status": "FAIL" if failures else "PASS", "fixture_bytes": size, "results": results, "failures": failures}, indent=2))
        return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
