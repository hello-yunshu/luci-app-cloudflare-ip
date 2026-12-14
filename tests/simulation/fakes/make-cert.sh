#!/usr/bin/env bash
# Throwaway TLS material for the loopback kernel layer. One self-signed
# CA:TRUE certificate is both the server certificate and the client trust
# anchor, so the client still verifies the TLS chain and the hostname.
set -euo pipefail
out="$1"
mkdir -p "$out"
openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 2 \
    -keyout "$out/key.pem" -out "$out/cert.pem" \
    -subj "/CN=probe.cfip.test" \
    -addext "subjectAltName=DNS:probe.cfip.test,IP:127.0.0.1,IP:127.0.0.2,IP:127.0.0.9" \
    -addext "basicConstraints=critical,CA:TRUE" >/dev/null 2>&1
