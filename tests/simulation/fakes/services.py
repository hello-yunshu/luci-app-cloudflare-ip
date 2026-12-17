#!/usr/bin/env python3
"""Fake proxy / upstream endpoint for the CFI simulation harness.

Each process is one TLS endpoint. The body identifies the endpoint, so the
client can tell a redirected connection from a direct one even though the
kernel's redirect is invisible to getpeername(). Every accepted connection is
appended to an ndjson log.
"""
from __future__ import annotations

import argparse
import json
import os
import signal
import socket
import ssl
import sys
import threading
import time

STOP = threading.Event()


def log(path: str, record: dict) -> None:
    if not path:
        return
    with open(path, "a", encoding="utf-8") as handle:
        handle.write(json.dumps(record, sort_keys=True) + "\n")


def serve_connection(conn: socket.socket, addr, args, context: ssl.SSLContext) -> None:
    record = {"service": args.service, "at": round(time.time(), 3),
              "peer": "%s:%d" % (addr[0], addr[1])}
    try:
        conn.settimeout(5)
        tls = context.wrap_socket(conn, server_side=True)
        request = tls.recv(4096)
        body = args.body
        response = ("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n"
                    "Content-Length: %d\r\nConnection: close\r\n\r\n%s"
                    % (len(body), body)).encode()
        tls.sendall(response)
        record["request"] = request.decode("latin-1").split("\r\n")[0]
        record["body"] = body
        tls.close()
    except Exception as exc:  # the client closing early is normal
        record["error"] = "%s: %s" % (type(exc).__name__, exc)
    finally:
        try:
            conn.close()
        except Exception:
            pass
        log(args.log, record)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--service", required=True)
    parser.add_argument("--bind", required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--cert", required=True)
    parser.add_argument("--key", required=True)
    parser.add_argument("--body", required=True)
    parser.add_argument("--log", default="")
    parser.add_argument("--ready", default="")
    args = parser.parse_args()

    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(args.cert, args.key)

    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind((args.bind, args.port))
    listener.listen(16)
    listener.settimeout(0.5)

    if args.ready:
        with open(args.ready, "w", encoding="utf-8") as handle:
            handle.write("%s:%d\n" % (args.bind, args.port))

    def stop(_signum, _frame):
        STOP.set()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    threads: list[threading.Thread] = []
    while not STOP.is_set():
        try:
            conn, addr = listener.accept()
        except socket.timeout:
            continue
        except OSError:
            break
        thread = threading.Thread(target=serve_connection,
                                  args=(conn, addr, args, context), daemon=True)
        thread.start()
        threads.append(thread)
    for thread in threads:
        thread.join(2)
    listener.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
