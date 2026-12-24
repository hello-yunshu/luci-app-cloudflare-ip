#!/usr/bin/env python3
"""Contract tests for cfip-json.uc / cfip-state.uc.

Covers read classification (missing/empty/invalid/type), defaults, atomic writes
(mode 0600, same-directory temp cleanup, validate-before-rename), bounded append
window trimming, quarantine, selection and JSON error objects.
"""
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LIB = ROOT / "package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip"
STATE_CLI = LIB / "cfip-state.uc"


def resolve_ucode():
    candidate = os.environ.get("CFIP_UCODE_BIN", "")
    if candidate and os.access(candidate, os.X_OK):
        return candidate
    for path in ("/usr/bin/ucode", "/usr/local/bin/ucode", shutil.which("ucode") or ""):
        if path and os.access(path, os.X_OK):
            return path
    raise SystemExit("FAIL: ucode binary unavailable (set CFIP_UCODE_BIN)")


UCODE = resolve_ucode()
failures = []
checks = 0


def check(condition, message):
    global checks
    checks += 1
    if not condition:
        failures.append(message)


def run(args, stdin=None):
    proc = subprocess.run(
        [UCODE, str(STATE_CLI)] + [str(a) for a in args],
        input=stdin,
        capture_output=True,
        text=True,
        timeout=20,
    )
    data = None
    if proc.stdout.strip():
        try:
            data = json.loads(proc.stdout)
        except json.JSONDecodeError as exc:
            failures.append(f"non-JSON stdout for {args}: {exc}: {proc.stdout!r}")
    return proc.returncode, data, proc.stdout, proc.stderr


def mode(path):
    return stat.S_IMODE(Path(path).stat().st_mode)


def has_temp(directory):
    return any(p.name.startswith(".") or ".tmp." in p.name for p in Path(directory).rglob("*"))


with tempfile.TemporaryDirectory(prefix="cfip-ucode-json-") as raw:
    base = Path(raw)

    missing = base / "missing.json"
    empty = base / "empty.json"
    empty.write_text("")
    invalid = base / "invalid.json"
    invalid.write_text("{broken")
    array_file = base / "array.json"
    array_file.write_text("[1,2]")
    object_file = base / "object.json"
    object_file.write_text('{"a":1,"nested":{"keep":true}}\n')

    # --- read classification ------------------------------------------------
    rc, data, out, _ = run(["validate", missing, "--type", "object"])
    check(rc == 1 and data and data["ok"] is False and data["error"]["code"] == "missing", f"missing: {rc} {out}")
    rc, data, out, _ = run(["validate", empty, "--type", "object"])
    check(rc == 1 and data and data["error"]["code"] == "empty", f"empty: {rc} {out}")
    rc, data, out, _ = run(["validate", invalid, "--type", "object"])
    check(rc == 1 and data and data["error"]["code"] == "invalid_json", f"invalid_json: {rc} {out}")
    rc, data, out, _ = run(["validate", array_file, "--type", "object"])
    check(rc == 1 and data and data["error"]["code"] == "type_error"
          and data["error"].get("expected") == "object" and data["error"].get("actual") == "array", f"type_error: {rc} {out}")
    rc, data, out, _ = run(["validate", object_file, "--type", "object"])
    check(rc == 0 and data == {"ok": True, "type": "object"}, f"valid: {rc} {out}")
    rc, data, out, _ = run(["read", object_file])
    check(rc == 0 and data == {"a": 1, "nested": {"keep": True}}, f"read object: {rc} {out}")

    # --- default values and strict/soft reads ------------------------------
    rc, data, out, _ = run(["read", missing, "--type", "object", "--default", '{"fallback":true}'])
    check(rc == 0 and data == {"fallback": True}, f"missing default: {rc} {out}")
    rc, data, out, _ = run(["read", empty, "--type", "object", "--default", '{"fallback":true}'])
    check(rc == 0 and data == {"fallback": True}, f"empty default: {rc} {out}")
    rc, data, out, _ = run(["read", invalid, "--type", "object", "--default", '{"fallback":true}'])
    check(rc == 1 and data and data["error"]["code"] == "invalid_json", f"invalid default must stay error: {rc} {out}")
    rc, data, out, _ = run(["read", invalid, "--type", "object", "--soft", "--default", '{"fallback":true}'])
    check(rc == 0 and data == {"fallback": True}, f"soft invalid default: {rc} {out}")
    rc, data, out, _ = run(["read", missing, "--type", "object", "--default", "[]"])
    check(rc == 2 and data and data["error"]["code"] == "type_error", f"default type mismatch: {rc} {out}")
    rc, data, out, _ = run(["read", missing, "--type", "object", "--default", "{bad"])
    check(rc == 2 and data and data["error"]["code"] == "invalid_json", f"default invalid JSON: {rc} {out}")
    rc, data, out, _ = run(["read", missing])
    check(rc == 1 and data and data["error"]["code"] == "missing", f"read missing without default: {rc} {out}")

    # --- atomic write: validate, mode 600, replace, cleanup ----------------
    cases = base / "cases"
    target = cases / "nested" / "state.json"
    rc, data, out, err = run(["write", target, "--type", "object"], stdin='{"b":2,"a":[1,2,3]}\n')
    check(rc == 0 and data and data.get("ok") is True, f"write: {rc} {out} {err}")
    check(target.read_text() == '{"b":2,"a":[1,2,3]}\n', f"written payload: {target.read_text()!r}")
    check(mode(target) == 0o600, f"written mode: {oct(mode(target))}")
    check(not has_temp(cases), "temporary file left behind after write")
    before = target.read_bytes()
    rc, data, out, _ = run(["write", target, "--type", "object"], stdin="{broken")
    check(rc == 1 and data and data["error"]["code"] == "invalid_json", f"invalid write: {rc} {out}")
    check(target.read_bytes() == before, "invalid write modified target")
    rc, data, out, _ = run(["write", target, "--type", "array"], stdin='{"a":1}')
    check(rc == 1 and data and data["error"]["code"] == "type_error", f"typed write refusal: {rc} {out}")
    check(target.read_bytes() == before, "type-error write modified target")
    rc, data, out, _ = run(["write", target, "--type", "object"], stdin='{"replacement":true}\n')
    check(rc == 0 and target.read_text() == '{"replacement":true}\n', f"atomic replacement: {rc} {out}")
    check(mode(target) == 0o600 and not has_temp(cases), "replacement lost mode or left temp")

    # --- bounded append and window trimming ---------------------------------
    history = base / "history.json"
    for n in range(1, 6):
        rc, data, out, _ = run(["append", history, "--limit", "3"], stdin=json.dumps({"n": n}))
        check(rc == 0 and data and data.get("ok") is True, f"append {n}: {rc} {out}")
    rc, data, out, _ = run(["read", history, "--type", "array"])
    check(rc == 0 and data == [{"n": 3}, {"n": 4}, {"n": 5}], f"append window: {rc} {out}")
    check(mode(history) == 0o600, "append mode is not 600")
    rc, data, out, _ = run(["trim", history, "--limit", "2"])
    check(rc == 0 and data == [{"n": 4}, {"n": 5}], f"trim: {rc} {out}")
    rc, data, out, _ = run(["validate", history, "--type", "array"])
    check(rc == 0, "trim left invalid JSON")

    corrupt = base / "corrupt.json"
    corrupt.write_text("{broken")
    rc, data, out, _ = run(["append", corrupt, "--limit", "3"], stdin='{"fresh":1}')
    check(rc == 1 and data and data["error"]["code"] == "invalid_json" and corrupt.read_text() == "{broken",
          f"corrupt append without quarantine: {rc} {out}")
    rc, data, out, _ = run(["append", corrupt, "--limit", "3", "--quarantine"], stdin='{"fresh":1}')
    check(rc == 0 and data and data.get("ok") is True, f"corrupt append quarantine: {rc} {out}")
    quarantined = list(base.glob("corrupt.json.quarantine.*"))
    check(len(quarantined) == 1 and quarantined[0].read_text() == "{broken", "corrupt state was not quarantined intact")
    rc, data, out, _ = run(["read", corrupt, "--type", "array"])
    check(rc == 0 and data == [{"fresh": 1}], f"quarantine reset value: {rc} {out}")

    # --- explicit quarantine command and select -----------------------------
    victim = base / "victim.json"
    victim.write_text('{"x":1}')
    rc, data, out, _ = run(["quarantine", victim, "--stamp", "fixed"])
    q1 = base / "victim.json.quarantine.fixed"
    check(rc == 0 and data and data.get("ok") is True and not victim.exists() and q1.read_text() == '{"x":1}',
          f"quarantine command: {rc} {out}")
    victim.write_text('{"x":2}')
    rc, data, out, _ = run(["quarantine", victim, "--stamp", "fixed"])
    q2 = base / "victim.json.quarantine.fixed.1"
    check(rc == 0 and q2.exists() and q2.read_text() == '{"x":2}', f"quarantine collision suffix: {rc} {out}")
    rc, data, out, _ = run(["select", object_file, "--keys", "a,missing"])
    check(rc == 0 and data == {"a": 1}, f"select: {rc} {out}")

    # --- JSON error object --------------------------------------------------
    rc, data, out, _ = run(["error", "boom"])
    check(rc == 0 and data == {"success": False, "error": "boom"}, f"error object: {rc} {out}")

    # --- trailing garbage rejection ----------------------------------------
    trailing = base / "trailing.json"
    trailing.write_text('{"a":1} trailing garbage')
    rc, data, out, _ = run(["validate", trailing, "--type", "object"])
    check(rc == 1 and data and data["error"]["code"] == "invalid_json", f"trailing garbage accepted: {rc} {out}")

    # --- compact JSON shape, key order and round-trip parity ----------------
    compact_cases = [
        {"b": 2, "a": [1, 2, 3], "s": "x", "z": None, "f": False},
        [1, True, None, "text", {"nested": [0, ""]}],
        {"empty": {}, "arr": []},
    ]
    for index, value in enumerate(compact_cases):
        raw_json = json.dumps(value, separators=(",", ":"))
        script = (
            'import * as j from "%s"; let v = json(getenv("CFIP_TEST_JSON")); '
            'print(j.json_compact(v));' % (LIB / "cfip-json.uc")
        )
        env = dict(os.environ)
        env["CFIP_TEST_JSON"] = raw_json
        proc = subprocess.run([UCODE, "-e", script], env=env, capture_output=True, text=True, timeout=20)
        expected = json.dumps(value, separators=(",", ":"), ensure_ascii=False)
        actual = proc.stdout.strip()
        check(proc.returncode == 0 and actual == expected and json.loads(actual) == value,
              f"compact JSON differs for case {index}: ucode={actual!r} expected={expected!r}")

    # --- SHA-256 tool failure fallback, repeated calls and handle cleanup ---
    sha_script = (
        'import * as j from "%s"; '
        'let expected = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"; '
        'let ok = true; '
        'for (let i = 0; i < 40; i++) { if (j.sha256_hex("abc") != expected) ok = false; } '
        'print(ok ? "OK" : "BAD");' % (LIB / "cfip-json.uc")
    )
    env = dict(os.environ)
    env["CFIP_SHA256_TOOL"] = "/bin/false"
    proc = subprocess.run([UCODE, "-e", sha_script], env=env, capture_output=True, text=True, timeout=30)
    check(proc.returncode == 0 and proc.stdout.strip() == "OK",
          f"pure SHA-256 fallback failed or leaked handles: rc={proc.returncode} out={proc.stdout!r} err={proc.stderr[-300:]!r}")

    # --- raw-preserving typed atomic write (cfip_atomic_write compatibility) ---
    raw_target = base / "raw-preserved.json"
    raw_payload = '{\n  "a": 1,\n  "b": [2, 3]\n}\n'
    rc, data, out, _ = run(["write", raw_target, "--type", "object", "--raw"], stdin=raw_payload)
    check(rc == 0 and data and data.get("ok") is True and raw_target.read_text() == raw_payload and mode(raw_target) == 0o600,
          f"raw atomic write did not preserve bytes/mode: rc={rc} out={out!r}")
    check(not has_temp(raw_target.parent), "raw atomic write left a temporary file")
    rc, data, out, _ = run(["write", raw_target, "--type", "array", "--raw"], stdin='{"a":9}')
    check(rc == 1 and raw_target.read_text() == raw_payload,
          f"raw atomic write accepted wrong type or clobbered target: rc={rc} out={out!r}")

    # --- quarantine stamp uses local time (matching shell date +%%Y%%m%%d%%H%%M%%S)
    stamp_script = (
        'import * as j from "%s"; print(j.stamp_now());' % (LIB / "cfip-json.uc")
    )
    env = dict(os.environ)
    env["TZ"] = "Asia/Shanghai"
    stamp_proc = subprocess.run([UCODE, "-e", stamp_script], env=env, capture_output=True, text=True, timeout=20)
    date_proc = subprocess.run(["date", "+%Y%m%d%H%M%S"], env=env, capture_output=True, text=True, timeout=20)
    stamp = stamp_proc.stdout.strip()
    date_stamp = date_proc.stdout.strip()
    check(stamp_proc.returncode == 0 and len(stamp) == 14 and stamp.isdigit(), f"quarantine stamp format: {stamp!r}")
    # Allow the one-second boundary between the two clock reads.
    differ = 0
    if len(stamp) == 14 and len(date_stamp) == 14:
        import datetime as _dt
        try:
            a = _dt.datetime.strptime(stamp, "%Y%m%d%H%M%S")
            b = _dt.datetime.strptime(date_stamp, "%Y%m%d%H%M%S")
            differ = abs((a - b).total_seconds())
        except ValueError:
            differ = 999
    check(differ <= 1, f"quarantine stamp is not localtime TZ=Asia/Shanghai: stamp={stamp} date={date_stamp}")

print(json.dumps({"status": "FAIL" if failures else "PASS", "checks": checks, "failures": failures}, indent=2))
sys.exit(1 if failures else 0)
