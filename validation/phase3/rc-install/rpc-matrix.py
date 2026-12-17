#!/usr/bin/env python3
"""Run from macOS; real LuCI JSON-RPC, tokens never written to evidence."""
import json
import os
import re
import sys
import time
import urllib.request
from pathlib import Path

BASE = os.environ.get("CFIP_UI_BASE", "http://127.0.0.1:18280")
PASSWORD = os.environ["CFIP_LUCI_PASSWORD"]
OUT = Path(__file__).resolve().parent / "raw"
OUT.mkdir(exist_ok=True)


class RPC:
    def __init__(self):
        self.request_id = 10
        self.session = self.call("session", "login", {"username": "root", "password": PASSWORD}, login=True)[1]["ubus_rpc_session"]

    def call(self, obj, method, params, login=False):
        self.request_id += 1
        payload = {"jsonrpc": "2.0", "id": self.request_id, "method": "call",
                   "params": ["00000000000000000000000000000000" if login else self.session, obj, method, params]}
        req = urllib.request.Request(BASE + "/ubus/", data=json.dumps(payload).encode(),
                                     headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=60) as response:
            return json.load(response)["result"]

    def info(self):
        result = self.call("cf_ip", "mark-info", {})[1]
        return result

    def install(self, params):
        return self.call("cf_ip", "mark-install", params)[1]


def sanitize(value):
    if isinstance(value, dict):
        return {k: ("[TOKEN_REDACTED]" if k == "confirmationToken" else sanitize(v)) for k, v in value.items()}
    if isinstance(value, list):
        return [sanitize(v) for v in value]
    if isinstance(value, str):
        return re.sub(r"[0-9a-f]{48}", "[TOKEN_REDACTED]", value)
    return value


def main():
    rpc = RPC()
    results = {"testOnly": True, "warning": "TEST_ONLY VM feed/trust; not production Yun", "cases": []}
    info = rpc.info()
    token = info.get("confirmationToken")
    assert len(token or "") == 48, info.get("errorCode")

    def case(name, params, expected):
        response = rpc.install(params)
        results["cases"].append({"name": name, "expected": expected, "actual": response.get("errorCode"),
                                 "accepted": response.get("accepted"), "pass": response.get("errorCode") == expected,
                                 "response": sanitize(response)})
        print(name, response.get("errorCode"), "PASS" if response.get("errorCode") == expected else "FAIL")
        return response

    case("unconfirmed", {"confirmed": False, "confirmationToken": token}, "invalid_request")
    case("extra-field", {"confirmed": True, "confirmationToken": token, "url": "https://example.invalid"}, "invalid_request")
    case("malformed-token", {"confirmed": True, "confirmationToken": "x" * 48}, "invalid_request")
    # The same token remains usable after malformed requests; consume it once.
    accepted = case("valid-once", {"confirmed": True, "confirmationToken": token}, None)
    if accepted.get("accepted") is True:
        time.sleep(1)
        case("replay-same-token", {"confirmed": True, "confirmationToken": token}, "confirmation_expired")
    results["taskId"] = accepted.get("taskId")
    results["at"] = int(time.time())
    (OUT / "rpc-rejection-matrix.json").write_text(json.dumps(results, indent=2))
    if not all(c["pass"] for c in results["cases"]):
        sys.exit(1)


if __name__ == "__main__":
    main()
