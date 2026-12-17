# CFI phase3 P0-A · SO_MARK prototype evidence

Status: **PROTOTYPE_PASS (isolated Linux amd64)**. This file records the original
prototype, not the later acceptance result. Product integration subsequently
passed OpenWrt 24.10.8/musl preflight and a PassWall2 representative REDIRECT
data-plane test; see `../../PHASE3-REPORT.md` for exact SHA, package hashes,
topology limits and unresolved modes. The integration gates remain mandatory.

## Fixed identities

- Repository baseline: `68ad8f012d458c5be8af0d50ec1ca7f5e802f410`.
- Upstream: `XIU2/CloudflareSpeedTest` tag `v2.3.5`, tag object
  `65b43aa58c5f9c7ab8ab83d2d27e35fc00d9cec4`; GPL-3.0.
- Release asset `cfst_linux_amd64.tar.gz`, 3,166,688 bytes,
  SHA-256 `c4c8fc76b4e1bf2bdb5ced8b765956d82dda7bc4eb59df5c04053f0f7db98d90`,
  matching the GitHub release asset digest.
- Upstream source archive SHA-256
  `50cdb7fe8fba26b5e2564772605860a5b8843b797b7f8ab58626d5e1a493b00f`;
  `LICENSE` SHA-256
  `3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986`.
- Host: Ubuntu 26.04, kernel `7.0.0-48-generic` x86_64, nftables 1.1.6,
  curl/libcurl 8.18.0 OpenSSL 3.5.5, Go 1.25.5.
- Mark `42 (0x2a)`, mask `0xff`; wrong mark `43`; policy rule
  `fwmark 0x2a/0xff lookup 100`. The nft Mark-only return is
  `meta mark & 0xff == 0x2a counter return`. **No UID/GID firewall exemption.**
- Client runs as uid/gid 0 for normal/wrong-mark cases and `65534:65534` for
  permission-denied cases. Only the latter is unprivileged; there is no skuid/skgid rule.

## Network topology

Two throwaway network namespaces connected by a veth:

- client: `10.77.0.1/24`, `fd77::1/64`;
- controlled TLS endpoint: `10.77.0.2:443`, `[fd77::2]:443` in the peer netns;
- transparent-redirect endpoint: `127.0.0.1:7892` and `[::1]:7892` in the client netns;
- nat OUTPUT redirects unmarked TCP dport 443 to the local proxy endpoint.
  Marked packets return before the redirect and use table 100.

Answering endpoint accept/request logs and real nft counter deltas are retained.
**PCAP_PARTIAL in the automated runs:** most cases wrote only a 24-byte header
and `0 packets captured`; the slow curl case reached `-c 8` and produced eight
decodable packets. A separate minimal loopback ping control produced a valid
4-packet pcap (`evidence/lo-mini.pcap`). Thus capture is not complete for every
case and is not cited as the decisive proof. Empty pcaps are retained.
`getpeername()`/`remote_ip` alone was never accepted as proof.
The test CA is trusted only through the per-run bundle and `SSL_CERT_FILE` for
CFST or `--cacert` for curl; certificate and hostname verification stay on.

## Commands

From the remote work directory containing these prototype files and the built
binaries described below:

```sh
CFIP_MARK_OUT=$PWD/evidence/run-final-current bash run-netns.sh
python3 verify-cases.py "$PWD/evidence/run-final-current"
```

The script prints each actual client rc. It exits nonzero if any selected case
fails. `CFIP_ONLY=case1,case2` limits a debug run. No host nft/ip rule is changed;
cleanup removes only netns/veth/PIDs created by that invocation.

CFST invocation pattern (the script expands stage-specific flags):

```sh
cfst-mark -f input4.txt -n 1 -t 1 -dd -o result.csv -so-mark 42
SSL_CERT_FILE=$OUT/test-ca-bundle.pem cfst-mark ... \
  -httping -httping-code 200 -url https://probe.cfip.test/ -dd -so-mark 42
SSL_CERT_FILE=$OUT/test-ca-bundle.pem cfst-mark ... \
  -url https://probe.cfip.test/fast -dn 1 -dt 1 -so-mark 42
```

curl adapter pattern:

```sh
CFIP_SO_MARK=42 cfip-mark-curl -4 --noproxy '*' \
  --connect-timeout 2 --max-time 2 \
  --resolve probe.cfip.test:443:10.77.0.2 --cacert cert.pem \
  -o /dev/null -w '%{http_code},%{time_connect},%{time_appconnect},%{time_starttransfer},%{time_total},%{remote_ip}' \
  https://probe.cfip.test/
```

## Build

```sh
# After unpacking the verified v2.3.5 source archive:
patch -p1 < cfst-v2.3.5-so-mark.patch
CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o cfst-mark .

gcc -O2 -Wall -Wextra -Werror -o cfip-mark-curl \
  cfip-mark-curl.c $(curl-config --cflags) $(curl-config --libs)
```

The patch was replayed onto a clean v2.3.5 tree and rebuilt; the amd64 binary
hash matched the tested binary. Linux arm64 and 32-bit ARM CFST cross-builds
also succeeded, but were not executed.

## Remote evidence and binary manifest

Root: `/mnt/storage/cfi-phase3-mark` on `windows-ubuntu` (`192.168.3.223`).

- Final valid matrix: `evidence/run-final-current/` (`verification.json`, per-case
  `command.txt`, `rc.txt`, `stdout-stderr.txt`, `result.csv`, endpoint NDJSON,
  `nft-before.json`, `nft-after.json`, `eth0.pcap`, `lo.pcap`).
- Earlier valid split runs retained for audit: `evidence/run-baseline/`,
  `evidence/run-core/`, `evidence/run-cfst-tls/`, `evidence/run-extended/`.
- Harness-failure archive (**not** evidence that Mark is impossible):
  `evidence/run-main/`, `evidence/run-main-wrapper.log`; the endpoint's
  `handle` variable shadowing caused `TypeError: '_io.TextIOWrapper' object is
  not callable` before TLS handling. `run-cfst-tls` also preserves the expected
  `SSLV3_ALERT_BAD_CERTIFICATE` from the initial missing test-CA trust.
- Downloads/source/toolchain: `downloads/`, `src/cfst-v2.3.5/`,
  `src/cfst-build/`, `toolchain/`.
- `SHA256SUMS` at the remote root records tested binaries and evidence files.
  Large pcap/binary files intentionally are not committed to Git.

## Integration notes for the main agent

- Suggested internal context: `mode=mark`, numeric mark and full mask verified
  against the live rule, plus a required executor capability probe. Do not map
  this to the existing identity UID/GID path or silently `exec` the stock CFST.
- CFST must be a CFI-pinned/rebuilt artifact. Disable/guard CFST self-update so
  it cannot silently replace the patched binary. Verify archive and extracted
  binary provenance; upstream GPL-3.0 source obligations apply to the modified
  CFST distribution. Keep the patch tied to v2.3.5 and re-audit dial paths on
  every version bump. Upstream maintenance cost is small: one flag, one Dialer
  helper, Linux/non-Linux files and three call sites.
- Upstream TCPing hides dial errors and can exit 0 with no usable CSV. The
  prototype preflight returns 125 on `SO_MARK` failure; product integration must
  also treat missing/unparseable results and path-fingerprint changes as failure.
- curl adapter is deliberately not a general curl replacement: it accepts only
  the current HTTPS probe arguments, retains TLS verification, disables redirect
  following, and emits the same six metrics. Production can instead add the
  equivalent sockopt callback to its small HTTPS probe helper. Do not add a
  second HTTP stack or change unrelated source/publisher downloads.
- Source audit: `task/tcping.go` uses `net.DialTimeout`; `task/httping.go` and
  `task/download.go` use `getDialContext(ip)`, whose returned dialer connects to
  the fixed candidate for every request. `main.go`'s update check is only in
  `-v`, which the product does not invoke. The patch covers all measurement
  dial sites; there is no DNS dial in the pinned-IP measurement path.
- Redirects: CFST's `http.Client` may follow up to 10 redirects for download.
  `getDialContext` ignores the requested URL address and keeps dialing the
  original candidate IP, and the marked dialer still applies. A redirect can
  nevertheless change HTTP authority/SNI/path, so product policy should reject
  or explicitly authorize it. The controlled endpoint emitted no redirects;
  redirect behavior is not dynamically covered.
- Privilege: `SO_MARK` generally requires `CAP_NET_ADMIN`; product runs as root
  on OpenWrt but that must be verified with the actual procd/seccomp context.
  A dedicated capability wrapper or granting the measurement binary file
  capabilities needs separate OpenWrt validation; do not borrow proxy UIDs/GIDs.
- Original prototype limitation, later resolved by the optional package: the
  first supplied SDK lacked libcurl headers, so that early musl helper was not
  cross-compiled/run. The final package adds curl build dependencies and was
  actually built and preflighted on OpenWrt 24.10.8/musl; APK/multi-architecture
  coverage remains limited by the final CI matrix. The Ubuntu helper was
  17,480 bytes and dynamically linked only to libcurl/libc; this is not an
  OpenWrt size claim. CFST amd64 was 7,962,808 bytes, arm64 7,536,824 bytes,
  ARMv7 7,667,896 bytes. Observed RSS: short TCP about 7.3 MB, concurrent CFST
  about 7.8 MB, download about 11.0 MB, curl about 14.5 MB on Ubuntu. These are
  host observations, not router benchmarks.
- Timeouts/cancellation: Go dialer contexts preserve upstream timeouts; curl
  uses `CONNECTTIMEOUT_MS`/`TIMEOUT_MS` and `NOSIGNAL`. The observed curl
  `/slow` completed TLS/request then returned curl 28; CFST `/slow` retained its
  upstream ~1 s `dt=1` behavior and CSV result. External process-group kill
  under the existing CFI timeout tree still needs an integrated test.
- IPv6: TCPing, HTTPing, download GET/CSV and curl HTTPS passed in the isolated
  veth topology. Real PPPoE/source-address policy routing remains unverified.

## Not covered by the original prototype

This list is the prototype-time boundary, not the final integration matrix.
Later OpenWrt and real-proxy evidence is recorded in `../../PHASE3-REPORT.md`.

Real OpenClash/PassWall/PassWall2/HomeProxy rules and reloads, real WAN/PPPoE
and multi-WAN route selection, production `192.168.2.1`, OpenWrt musl execution,
APK/IPK install/upgrade/uninstall and self-update lockdown, concurrent whole-run
CFST plus HTTPS scheduling at product scale, external SIGKILL/process-group
cancellation, redirect-scope enforcement, and conntrack-mark interactions.
Of these, later work covered OpenWrt musl preflight/IPK reinstall and one real
PassWall2 mode; whole-run cancellation, full APK lifecycle and the other listed
complex environments remain outside this prototype's claim.
