#!/usr/bin/env python3
"""Verify endpoint logs and nft deltas for one run-netns.sh output directory."""
import json
import re
import sys
from pathlib import Path

out = Path(sys.argv[1])
summary = []
failed = 0


def events(case, service):
    path = case / f"{service}.events.ndjson"
    if not path.exists():
        return []
    rows = []
    for line in path.read_text(errors="replace").splitlines():
        try:
            rows.append(json.loads(line))
        except json.JSONDecodeError:
            pass
    return rows


def counters(path):
    data = json.loads(path.read_text())
    result = {}
    for obj in data.get("nftables", []):
        rule = obj.get("rule")
        if not rule:
            continue
        comments = [rule.get("comment")] if rule.get("comment") else []
        for expr in rule["expr"]:
            if "counter" in expr:
                for comment in comments or ["unlabelled"]:
                    c = expr["counter"]
                    result[comment] = (c.get("packets", 0), c.get("bytes", 0))
    return result


for expect in sorted((out / "cases").glob("*/expect.txt")):
    case = expect.parent
    expected, want_rc, family, stage, *rest = expect.read_text().split()
    text = (case / "stdout-stderr.txt").read_text(errors="replace")
    m = re.search(r"(?:^|\n)(?:\[?CFIP_EXIT\]?\s*)?EXIT:(\d+)", text)
    # run-netns appends the actual rc to command.txt-adjacent rc.txt below.
    rc_file = case / "rc.txt"
    rc = int(rc_file.read_text().strip()) if rc_file.exists() else None
    direct = events(case, "direct" if family == "4" else "direct6")
    proxy = events(case, "proxy" if family == "4" else "proxy6")
    accepts = [e for e in direct + proxy if e.get("event") == "accept"]
    requests = [e for e in direct + proxy if e.get("event") == "request"]
    get_requests = [e for e in requests if e.get("method") == "GET"]
    target_events = direct if expected == "direct" else proxy if expected == "proxy" else []
    other_events = proxy if expected == "direct" else direct if expected == "proxy" else proxy + direct
    target_accepts = [e for e in target_events if e.get("event") == "accept"]
    other_accepts = [e for e in other_events if e.get("event") == "accept"]
    before = counters(case / "nft-before.json")
    after = counters(case / "nft-after.json")
    delta = {k: after.get(k, (0, 0))[0] - before.get(k, (0, 0))[0]
             for k in set(before) | set(after)}
    ok = rc == int(want_rc)
    why = [f"rc={rc} expected={want_rc}"]
    if expected == "direct" or expected == "proxy":
        ok = ok and bool(target_accepts) and not other_accepts
        why.append(f"target_accept={len(target_accepts)} other_accept={len(other_accepts)}")
        if stage in ("http", "download", "download-slow", "https"):
            ok = ok and bool(requests)
            why.append(f"requests={len(requests)}")
        if stage in ("download", "download-slow"):
            ok = ok and bool(get_requests)
            why.append(f"GET={len(get_requests)}")
        if stage == "download":
            csv = case / "result.csv"
            csv_text = csv.read_text(errors="replace") if csv.exists() else ""
            csv_rows = [line for line in csv_text.splitlines()[1:]
                        if "," in line and not line.startswith("IP ")]
            ok = ok and bool(csv_rows)
            why.append(f"csv_rows={len(csv_rows)}")
        if stage == "https" and want_rc == "0":
            match = re.search(r"(\d{3}),([0-9.]+),([0-9.]+),([0-9.]+),([0-9.]+),([0-9a-fA-F:.]+)", text)
            ok = ok and bool(match) and match.group(1) == "200" and float(match.group(3)) > 0
            why.append(f"curl_metrics={match.group(0) if match else 'missing'}")
        if stage == "https" and want_rc == "28":
            # curl's actual CURLE_OPERATION_TIMEDOUT is 28 and TLS completed.
            ok = ok and any(e.get("event") == "request" for e in direct)
    else:
        ok = ok and not accepts
        why.append(f"accepts={len(accepts)}")
        ok = ok and "SO_MARK" in text
        why.append("SO_MARK_error_text=" + str("SO_MARK" in text))
    if expected == "proxy":
        ok = ok and delta.get("proxy_v4" if family == "4" else "proxy_v6", 0) > 0
    if expected == "direct":
        ok = ok and delta.get("mark_exempt", 0) > 0
    if expected in ("direct", "proxy"):
        # Capture is diagnostic only in this prototype because the automated
        # tcpdump stop path produced empty pcaps. nft + endpoint logs decide.
        packet_lines = 0
        for capture in ("eth0.txt", "lo.txt"):
            capture_path = case / capture
            if capture_path.exists():
                packet_lines += sum(1 for line in capture_path.read_text(errors="replace").splitlines()
                                    if re.match(r"^\d\d:\d\d:\d\d\.", line))
        why.append(f"captured_packet_lines={packet_lines}")
    why.append("nft_delta=" + json.dumps(delta, sort_keys=True))
    record = {"case": case.name, "ok": bool(ok), "detail": "; ".join(why)}
    summary.append(record)
    print(("PASS " if ok else "FAIL ") + case.name + " :: " + record["detail"])
    if not ok:
        failed += 1
        print("  tail:", " | ".join(text.splitlines()[-4:])[:900])

(out / "verification.json").write_text(json.dumps(summary, indent=2) + "\n")
print(f"TOTAL={len(summary)} FAILED={failed}")
sys.exit(1 if failed else 0)
