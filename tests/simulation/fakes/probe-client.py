#!/usr/bin/env python3
"""TLS measurement client used by the kernel layer.

It pins the candidate address, verifies the fake CA and the probe hostname, and
prints one JSON line: which endpoint answered, plus what getpeername() reported.
The second value is the documented reason the kernel test exists: an OUTPUT
redirect is invisible to the client, so only the rule proof (and the answering
endpoint) can distinguish a direct connection from an intercepted one.
"""
from __future__ import annotations

import argparse
import json
import socket
import ssl
import sys


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", required=True)
    parser.add_argument("--port", type=int, default=443)
    parser.add_argument("--ca", required=True)
    parser.add_argument("--servername", default="probe.cfip.test")
    parser.add_argument("--timeout", type=float, default=5.0)
    args = parser.parse_args()

    result = {"host": args.host, "port": args.port}
    try:
        raw = socket.create_connection((args.host, args.port), timeout=args.timeout)
        result["peer"] = list(raw.getpeername())
        context = ssl.create_default_context(cafile=args.ca)
        context.check_hostname = True
        tls = context.wrap_socket(raw, server_hostname=args.servername)
        # Read the peer certificate before the response: a server that closes
        # right after writing can leave the SSL object unusable for queries.
        result["certCN"] = dict(pair for pair in tls.getpeercert().get("subject", ())
                                if pair[0] == "commonName").get("commonName")
        tls.sendall(("GET / HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n"
                     % args.servername).encode())
        data = b""
        while True:
            chunk = tls.recv(4096)
            if not chunk:
                break
            data += chunk
        result["service"] = data.split(b"\r\n\r\n", 1)[1].decode().strip()
        tls.close()
    except Exception as exc:
        result["error"] = "%s: %s" % (type(exc).__name__, exc)
        print(json.dumps(result, sort_keys=True))
        return 1
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
