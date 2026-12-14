#!/usr/bin/env python3
"""Small IPv4/IPv6 TLS endpoint for the isolated CFI mark experiment.

It logs accept before TLS so raw TCPing connections are attributable too.
HEAD replies have no body; GET /fast sends a finite body and GET /slow trickles
until the client times out. No proxy protocol or external network is used.
"""
import argparse
import json
import socket
import ssl
import threading
import time


def emit(path, record):
    record["at"] = round(time.time(), 6)
    with open(path, "a", encoding="utf-8") as output:
        output.write(json.dumps(record, sort_keys=True) + "\n")
        output.flush()


def handle(conn, addr, args, context):
    emit(args.log, {"event": "accept", "service": args.service,
                    "peer": "[%s]:%s" % addr[:2] if ":" in addr[0] else "%s:%s" % addr[:2]})
    try:
        conn.settimeout(8)
        tls = context.wrap_socket(conn, server_side=True)
        data = tls.recv(8192)
        first = data.decode("latin-1").split("\r\n", 1)[0]
        parts = first.split(" ")
        method, path = (parts[0], parts[1]) if len(parts) >= 2 else ("", "")
        emit(args.log, {"event": "request", "service": args.service,
                        "method": method, "path": path, "request": first})
        if path.startswith("/fast"):
            length = 8 * 1024 * 1024
        elif path.startswith("/slow"):
            length = 64 * 1024 * 1024
        else:
            length = 64
        headers = ("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n"
                   "Content-Length: %d\r\nX-CFIP-Endpoint: %s\r\nConnection: close\r\n\r\n"
                   % (length, args.service)).encode()
        tls.sendall(headers)
        if method != "HEAD":
            block = b"x" * 16384
            sent = 0
            while sent < length:
                tls.sendall(block)
                sent += len(block)
                if path.startswith("/slow"):
                    time.sleep(0.005)
        tls.close()
    except Exception as exc:
        # EOF during raw TCPing and client timeout during /slow are expected.
        emit(args.log, {"event": "close", "service": args.service,
                        "error": "%s: %s" % (type(exc).__name__, exc)})
    finally:
        try:
            conn.close()
        except OSError:
            pass


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--service", required=True)
    p.add_argument("--bind", required=True)
    p.add_argument("--port", type=int, required=True)
    p.add_argument("--cert", required=True)
    p.add_argument("--key", required=True)
    p.add_argument("--log", required=True)
    p.add_argument("--ready", required=True)
    args = p.parse_args()
    family = socket.AF_INET6 if ":" in args.bind else socket.AF_INET
    listener = socket.socket(family, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if family == socket.AF_INET6:
        listener.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    listener.bind((args.bind, args.port))
    listener.listen(64)
    listener.settimeout(0.5)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(args.cert, args.key)
    with open(args.ready, "w", encoding="utf-8") as ready_output:
        ready_output.write("ready\n")
    stop = threading.Event()

    def stop_handler(_signum, _frame):
        stop.set()

    import signal
    signal.signal(signal.SIGTERM, stop_handler)
    threads = []
    while not stop.is_set():
        try:
            conn, addr = listener.accept()
        except socket.timeout:
            continue
        except OSError:
            break
        thread = threading.Thread(target=handle, args=(conn, addr, args, context), daemon=True)
        thread.start()
        threads.append(thread)
    listener.close()
    for thread in threads:
        thread.join(1)


if __name__ == "__main__":
    main()
