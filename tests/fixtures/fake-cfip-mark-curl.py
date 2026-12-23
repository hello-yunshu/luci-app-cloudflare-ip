#!/usr/bin/env python3
"""Minimal restricted curl double for validation-probe tests.

It accepts only the argument shapes the validation probe emits, records the
argv when FAKE_LOG is set, computes the RFC6455 accept value from the request
key, and emits the real helper's 7-field -w output. Any unsupported argument
exits 125 (fail closed), mirroring cfip-mark-curl.
"""
import base64, hashlib, json, os, sys

argv = sys.argv[1:]
log = os.environ.get("FAKE_LOG")
if log:
    with open(log, "a", encoding="utf-8") as fh:
        fh.write(json.dumps({"argv": argv, "mark": os.environ.get("CFIP_SO_MARK")}) + "\n")
if os.environ.get("FAKE_UNSUPPORTED") == "1":
    sys.stderr.write("fake helper: forced unsupported argument\n")
    sys.exit(125)

allowed_flags = {"-q", "-s", "-S", "-sS", "-4", "-6", "-I", "--noproxy", "--connect-timeout",
                 "--max-time", "--resolve", "--connect-to", "-D", "-H", "-X", "--http1.1",
                 "--http2", "--http2-prior-knowledge", "--data-binary", "--abort-on-status",
                 "--abort-after-headers", "--auth-mode", "--auth-user", "--auth-env",
                 "-o", "-w"}
takes_value = {"--noproxy", "--connect-timeout", "--max-time", "--resolve", "--connect-to", "-D",
               "-H", "-X", "--data-binary", "--abort-on-status", "--auth-mode", "--auth-user",
               "--auth-env", "-o", "-w"}
opts = {"headers": [], "abort_headers": False, "method": None, "output": None, "url": None,
        "http1": False, "http2": False, "h2c": False, "data": None, "resolve": [], "connect_to": []}
i = 0
while i < len(argv):
    a = argv[i]
    if not a.startswith("-"):
        if opts["url"] is not None:
            sys.exit(125)
        opts["url"] = a
        i += 1
        continue
    if a not in allowed_flags:
        sys.stderr.write("fake helper: unsupported argument: %s\n" % a)
        sys.exit(125)
    if a in takes_value:
        if i + 1 >= len(argv):
            sys.exit(125)
        val = argv[i + 1]
        if a == "-H": opts["headers"].append(val)
        elif a == "-X": opts["method"] = val
        elif a == "-D": opts["output"] = val
        elif a == "-w": opts["writeout"] = val
        elif a == "--data-binary": opts["data"] = val
        elif a == "--resolve": opts["resolve"].append(val)
        elif a == "--connect-to": opts["connect_to"].append(val)
        i += 2
        continue
    if a == "--abort-after-headers": opts["abort_headers"] = True
    elif a == "--http1.1": opts["http1"] = True
    elif a == "--http2": opts["http2"] = True
    elif a == "--http2-prior-knowledge": opts["h2c"] = True
    elif a == "-o":
        i += 2; continue
    else:
        if a.startswith("-"):
            pass
        else:
            if opts["url"] is not None: sys.exit(125)
            opts["url"] = a
    i += 1

url = opts.get("url")
if not url or "writeout" not in opts:
    sys.exit(125)
http_like = url.startswith(("http://", "https://"))
hdr_join = "\n".join(opts["headers"])
is_ws = opts["http1"] and "Sec-WebSocket-Key:" in hdr_join
is_grpc = opts["method"] == "POST" and ("--http2-prior-knowledge" in argv or "--http2" in argv)
if (is_ws or is_grpc) and not opts["abort_headers"]:
    sys.stderr.write("fake helper: protocol probe needs --abort-after-headers\n")
    sys.exit(125)
if is_ws and (not opts["url"].startswith(("http://", "https://"))):
    sys.exit(125)
if is_ws:
    key = ""
    for h in opts["headers"]:
        if h.lower().startswith("sec-websocket-key:"):
            key = h.split(":", 1)[1].strip()
    if len(key) != 24:
        sys.stderr.write("fake helper: bad ws key length %d\n" % len(key))
        sys.exit(125)
    if "Upgrade: websocket" not in hdr_join or "Connection: Upgrade" not in hdr_join:
        sys.exit(125)
if is_grpc:
    if "Content-Type: application/grpc" not in hdr_join or "TE: trailers" not in hdr_join:
        sys.exit(125)
    if not opts.get("data", "").startswith("@") or not os.path.isfile(opts["data"][1:]):
        sys.exit(125)
    if os.path.getsize(opts["data"][1:]) != 5:
        sys.exit(125)

scenario = os.environ.get("FAKE_SCENARIO", "ws-ok")
status, httpver, tls, remote = 200, "1.1", 0.0, "203.0.113.10"
headers = []
rc = 0
if scenario == "ws-ok":
    status, rc, httpver, tls = 101, 42, "1.1", 0.05
    accept = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
    headers = ["Upgrade: websocket", "Connection: keep-alive, Upgrade", "Sec-WebSocket-Accept: " + accept,
               "CF-RAY: 1234567890-LHR"]
    for h in opts["headers"]:
        if h.lower().startswith("sec-websocket-protocol:"):
            headers.append("Sec-WebSocket-Protocol: " + h.split(":", 1)[1].strip())
elif scenario == "ws-wrongsubprotocol":
    status, rc, httpver, tls = 101, 42, "1.1", 0.05
    accept = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
    headers = ["Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Accept: " + accept,
               "Sec-WebSocket-Protocol: other"]
elif scenario == "ws-noaccept":
    status, rc, httpver, tls = 101, 42, "1.1", 0.05
    headers = ["Upgrade: websocket", "Connection: Upgrade"]
elif scenario == "ws-wrongaccept":
    status, rc, httpver, tls = 101, 42, "1.1", 0.05
    headers = ["Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Accept: AAAAAAAAAAAAAAAAAAAAAAAAAAA="]
elif scenario == "ws-noupgrade":
    status, rc, httpver, tls = 101, 42, "1.1", 0.05
    headers = ["Connection: Upgrade"]
elif scenario == "ws-badconn":
    status, rc, httpver, tls = 101, 42, "1.1", 0.05
    headers = ["Upgrade: websocket", "Connection: keep-alive"]
elif scenario == "ws-404":
    status, rc, httpver, tls = 404, (42 if is_ws else 0), "1.1", 0.05
    headers = ["Content-Type: text/html"]
elif scenario == "grpc-ok":
    status, rc, httpver, tls = 200, 42, "2", 0.06
    headers = ["Content-Type: application/grpc+proto", "Grpc-Status: 2"]
elif scenario == "grpc-nostatus":
    status, rc, httpver, tls = 200, 42, "2", 0.06
    headers = ["content-type: application/grpc"]
elif scenario == "grpc-badtype":
    status, rc, httpver, tls = 200, 42, "2", 0.06
    headers = ["Content-Type: text/html"]
elif scenario == "grpc-404":
    status, rc, httpver, tls = 404, 42, "2", 0.06
    headers = ["Content-Type: application/grpc"]
elif scenario == "grpc-http1":
    status, rc, httpver, tls = 200, 0, "1.1", 0.06
    headers = ["Content-Type: application/grpc"]
elif scenario == "grpc-timeout":
    status, rc, httpver, tls = 0, 28, "", 0.0
elif scenario == "grpc-timeout-headers":
    status, rc, httpver, tls = 200, 28, "2", 0.06
    headers = ["Content-Type: application/grpc"]
elif scenario == "cert":
    status, rc, httpver, tls = 0, 60, "", 0.0
elif scenario == "tls-handshake":
    status, rc, httpver, tls = 0, 35, "", 0.0
elif scenario == "tls-ok":
    status, rc, httpver, tls = 0, 0, "2", 0.04
elif scenario == "tls-alpn-http1":
    status, rc, httpver, tls = 200, 0, "1.1", 0.04
    headers = ["Content-Type: application/x-app"]
elif scenario == "http-ok":
    status, rc, httpver, tls = int(os.environ.get("FAKE_CODE", "200")), 0, "1.1", 0.03
    headers = ["Content-Type: application/x-app", "X-Contract: ready"]
elif scenario == "http-ct":
    status, rc, httpver, tls = 200, 0, "1.1", 0.03
    headers = ["Content-Type: text/html"]
elif scenario == "http-noheader":
    status, rc, httpver, tls = 200, 0, "1.1", 0.03
    headers = ["Content-Type: application/x-app"]
elif scenario == "unreachable":
    status, rc, httpver, tls = 0, 7, "", 0.0
elif scenario == "http-timeout":
    status, rc, httpver, tls = 0, 28, "", 0.0
else:
    sys.stderr.write("fake helper: unknown scenario %s\n" % scenario)
    sys.exit(125)

if opts.get("output"):
    with open(opts["output"], "w", encoding="utf-8") as fh:
        if status:
            if scenario.startswith("grpc-"):
                fh.write("HTTP/2 %d\r\n" % status)
            else:
                fh.write("HTTP/1.1 %d Test\r\n" % status)
            for h in headers:
                fh.write(h + "\r\n")
            fh.write("\r\n")
import re as _re
def _candidate_from_args():
    if opts["resolve"]:
        v = opts["resolve"][0]
        if "[" in v and "]" in v:
            return v[v.index("[") + 1:v.index("]")]
        return v.rsplit(":", 1)[1]
    if opts["connect_to"]:
        v = opts["connect_to"][0]
        m = _re.match(r"^\[([^\]]+)\]:(\d+):\[([^\]]+)\]:(\d+)$", v)
        if m:
            return m.group(3)
        if "[" not in v:
            parts = v.split(":")
            if len(parts) == 4:
                return parts[2]
    return remote
remote = os.environ.get("FAKE_REMOTE", _candidate_from_args())
tls_out = float(os.environ["FAKE_TLS"]) if "FAKE_TLS" in os.environ else tls
sys.stdout.write("%s,0.020000,%.6f,0.050000,0.080000,%s,%s" % (
    status if status else "", tls_out, remote, httpver))
sys.stdout.flush()
sys.exit(rc)
