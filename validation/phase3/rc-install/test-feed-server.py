#!/usr/bin/env python3
"""TEST_ONLY isolated HTTPS feed; bind loopback only, no production content."""
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler
from pathlib import Path
import os
import ssl
import time

ROOT = Path("/mnt/storage/cfi-rc-install/feed")
CERT = "/mnt/storage/cfi-rc-install/tls/feed.crt"
KEY = "/mnt/storage/cfi-rc-install/tls/feed.key"
LOG = Path("/mnt/storage/cfi-rc-install/evidence/http-requests.ndjson")
THROTTLE = Path("/mnt/storage/cfi-rc-install/work/throttle-bytes-per-second")


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(ROOT), **kwargs)

    def end_headers(self):
        self.send_header("X-CFI-TEST-ONLY", "true")
        self.send_header("Cache-Control", "no-store")
        super().end_headers()

    def log_message(self, fmt, *args):
        # Paths only; this fixed-purpose feed never receives tokens or secrets.
        with LOG.open("a", encoding="utf-8") as fh:
            fh.write('{"testOnly":true,"path":%r,"status":%r,"message":%r}\n'
                     % (self.path, args[1] if len(args) > 1 else None, fmt % args))

    def copyfile(self, source, outputfile):
        if not self.path.endswith(".ipk"):
            return super().copyfile(source, outputfile)
        try:
            rate = int(THROTTLE.read_text().strip())
        except (OSError, ValueError):
            rate = 0
        if rate <= 0:
            return super().copyfile(source, outputfile)
        chunk = min(16384, rate)
        while True:
            data = source.read(chunk)
            if not data:
                break
            outputfile.write(data)
            outputfile.flush()
            time.sleep(len(data) / rate)


if __name__ == "__main__":
    LOG.parent.mkdir(parents=True, exist_ok=True)
    server = ThreadingHTTPServer(("127.0.0.1", 8443), Handler)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(CERT, KEY)
    server.socket = ctx.wrap_socket(server.socket, server_side=True)
    print("TEST_ONLY feed https://127.0.0.1:8443/TEST_ONLY/", flush=True)
    server.serve_forever()
