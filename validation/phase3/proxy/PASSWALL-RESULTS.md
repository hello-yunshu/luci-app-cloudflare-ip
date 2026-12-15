# PassWall representative REDIRECT verification

Date: 2026-12-15. Isolated `proxy2410` QEMU only; production 192.168.2.1 was
not modified.

## Installation blockers resolved

PassWall 26.12.13-r1 was installed successfully with real dependencies:

- `chinadns-ng` 2025.08.09-r1;
- `dns2socks` 2.1-r3;
- `coreutils-nohup` 9.7-r1;
- `libgmp10` 6.3.0-r1;
- `microsocks` 1.0.5-r2;
- `dnsmasq-full` 2.93-r1, after removing the conflicting base `dnsmasq`;
- `xray-core` **26.11.9-r1**.

Earlier missing-package errors were not proof of architecture incompatibility.
The VM's DNS was redirected to fake-IP `198.18.x`, causing `opkg` download
failures. Missing files were downloaded from official OpenWrt feeds on the
Ubuntu host and copied over SSH; `opkg update` then succeeded after the proxy
DNS state was stopped. No `--force-depends`, `--force-architecture` or signature
bypass was used.

The VM had stale package-database/file state and limited overlay space from
earlier experiments. The unused `v2ray-geoip` / `v2ray-geosite` packages were
removed to make room for Xray; PassWall's own rules and configuration were
retained. This is a disposable test VM, not a recommended production cleanup.

**Xray 25.1.30 failed** on the generated PassWall configuration:
`unknown config id: tunnel`. The same configuration passed
`xray run -test` with **26.11.9**, so this was a core-version compatibility
problem, not a CFI rule problem.

## Representative data plane

- PassWall global node: local Xray socks node `cfi_local`, TCP REDIRECT.
- Upstream: temporary Xray socks inbound on `127.0.0.1:11082`, freedom outbound
  with `sockopt.mark=255`. Test-only and stopped afterward.
- Controlled TLS endpoint: `10.0.2.2:443`, SNI/certificate
  `probe.cfip.test`, CA verification enabled.
- CFI Mark value: **255/255**.

Because `10.0.0.0/8` was in `psw_lan`, that element was temporarily removed to
force `10.0.2.2` through the ordinary proxy path:

| Request | Actual result |
|---|---|
| Ordinary curl `/pw-ordinary` | HTTP 200; nft counter showed the flow hit `redirect to :1041`; endpoint logged the request |
| `cfip-mark-curl` `/pw-mark` | HTTP 200, remote `10.0.2.2`; endpoint logged GET |
| Through `probe-exec` `/pw-executor-mark` | HTTP 200, remote `10.0.2.2`; endpoint logged GET |
| Real CFST v2.3.5-cfi-mark | one candidate sent/received 1/1; endpoint logged two HEAD `/pw-cfst` |

After restarting PassWall, `psw_lan` again contained `10.0.0.0/8`. With exact
candidate `10.0.2.2` and the restored normal rule set:

```text
mode=mark reason=socket_mark_exempt proven=true mark=255 mask=255
families={"ip4":{"state":"direct","route":"direct"}}
fingerprint=8eeebdc8c0f2c6ae3de7f85caf8b005d659c4f36c7f4017495c33630463df985
CHECK_BEFORE_RC=0
HTTPS 200 /pw-final-path-check
CHECK_AFTER_RC=0
```

The resolver uses the Mark family-state fix described in
[HOMEPROXY-RESULTS.md](HOMEPROXY-RESULTS.md); without it, unscoped status could
show `intercept` despite selecting Mark.

## Limits

- One PassWall 26.12.13 / Xray 26.11.9 REDIRECT mode only. Other cores, TPROXY,
  UDP, IPv6, shunt/subscription and multi-WAN modes remain unverified.
- Controlled local TLS, not a real public proxy subscription, public Cloudflare
  latency/download test or end-to-end Internet directness proof.
- Exact route evidence is for `10.0.2.2` via eth1/main routing; no separate
  fwmark policy table or PPPoE/multi-WAN topology was proven.
- Raw guest evidence: `windows-ubuntu:/mnt/storage/cfi-phase3-proxy/passwall-final/`
  (`guest-evidence.tar`, `DATAPLANE-SHA256.txt`, package hashes and downloaded
  dependency packages). Selected endpoint requests are retained here as
  [passwall-endpoint-selected.ndjson](passwall-endpoint-selected.ndjson).
