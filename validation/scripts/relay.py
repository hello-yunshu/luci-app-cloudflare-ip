#!/usr/bin/env python3
"""Raw byte relay used by QEMU guestfwd (stdin/stdout <-> host endpoint)."""
import os, socket, sys, threading, time

LOG = "/tmp/owrt/relay.log"

def log(msg):
    with open(LOG, "a") as fh:
        fh.write(time.strftime("%H:%M:%S ") + msg + "\n")

def pump(reader, dst, tag):
    total = 0
    try:
        while True:
            data = reader(65536)
            if not data:
                log(f"{tag} eof after {total}")
                break
            if hasattr(dst, "sendall"):
                dst.sendall(data)
            else:
                dst.write(data); dst.flush()
            total += len(data)
            log(f"{tag} {len(data)} bytes (total {total})")
    except Exception as exc:
        log(f"{tag} error {type(exc).__name__}: {exc}")
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass

log("start")
try:
    s = socket.create_connection(("127.0.0.1", 9443), timeout=15)
except Exception as exc:
    log(f"connect failed {exc}")
    sys.exit(1)
s.settimeout(None)
log("connected")
t = threading.Thread(target=pump, args=(lambda n: os.read(0, n), s, "in"), daemon=True)
t.start()
pump(s.recv, sys.stdout.buffer, "out")
t.join(timeout=2)
s.close()
log("end")
