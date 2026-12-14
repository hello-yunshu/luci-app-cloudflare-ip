#!/usr/bin/env python3
"""Controlled 'Cloudflare edge' for the OpenWrt guest.

Listens on 127.0.0.1:9443 with a certificate for cfi.test / speed.cloudflare.com,
accepts both plain HTTP and TLS, returns 200 with a body large enough for a
download measurement, and logs every accepted connection with peer and SNI.
"""
import socket, ssl, sys, threading, time

LOG = "/tmp/owrt/edge.log"
BODY = b"CFI-EDGE-OK\n" + b"x" * (256 * 1024)

def log(line):
    with open(LOG, "a") as fh:
        fh.write(time.strftime("%H:%M:%S ") + line + "\n")

def serve_conn(conn, addr, tls):
    try:
        conn.settimeout(10)
        first = conn.recv(1, socket.MSG_PEEK)
        if tls and first and first != b"\x16":
            # plain HTTP on the TLS port: read request and answer directly
            data = b""
            while b"\r\n\r\n" not in data and len(data) < 65536:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                data += chunk
            path = data.split(b" ")[1].decode("latin1") if b" " in data else "?"
            log(f"http peer={addr[0]}:{addr[1]} path={path}")
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(BODY) + BODY)
            return
        if tls:
            ctx = SSL_CTX
            tconn = ctx.wrap_socket(conn, server_side=True)
            sni = tconn.server_hostname or "-"
            log(f"tls  peer={addr[0]}:{addr[1]} sni={sni}")
            data = b""
            while b"\r\n\r\n" not in data and len(data) < 65536:
                chunk = tconn.recv(4096)
                if not chunk:
                    break
                data += chunk
            reqline = data.split(b"\r\n", 1)[0].decode("latin1")
            log(f"tls  request peer={addr[0]}:{addr[1]} sni={sni} {reqline}")
            tconn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(BODY) + BODY)
            tconn.close()
            return
        log(f"tcp  peer={addr[0]}:{addr[1]}")
    except Exception as exc:  # noqa: BLE001
        log(f"err  peer={addr[0]}:{addr[1]} {type(exc).__name__}: {exc}")
    finally:
        try:
            conn.close()
        except OSError:
            pass

def main():
    tls = "--tls" in sys.argv
    global SSL_CTX
    SSL_CTX = None
    if tls:
        SSL_CTX = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        SSL_CTX.load_cert_chain("/tmp/owrt/tls/srv.crt", "/tmp/owrt/tls/srv.key")
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 9443))
    srv.listen(64)
    log(f"listen tls={tls}")
    while True:
        conn, addr = srv.accept()
        threading.Thread(target=serve_conn, args=(conn, addr, tls), daemon=True).start()

if __name__ == "__main__":
    main()
