# HomeProxy representative redirect_tproxy verification

Date: 2026-12-15. Isolated QEMU only; production 192.168.2.1 was not accessed.

## Environment

- OpenWrt 24.10.8 x86_64, kernel 6.6.144.
- `luci-app-homeproxy` 26.300.08316~d72e293.
- Running core reported by `sing-box version`: **1.12.22** (the package database also contained a newer 1.14.6 install record; do not infer the running core from opkg alone).
- CFI final 24.10 IPK from `51e420e`, plus `cloudflare-ip-mark-exec` 3.1.0-r1.
- Temporary upstream: real sing-box SOCKS inbound on 127.0.0.1:11082, direct outbound with `routing_mark=100`. This was test-only and stopped afterward.
- Controlled TLS endpoint on the Ubuntu host at 10.0.2.2:443, certificate/SNI `probe.cfip.test`, CA verification enabled.

## Product defect found and fixed

Before the fix, with Mark executables installed, unscoped status returned:

```text
mode=mark reason=socket_mark_exempt proven=false
socketMark=100/4294967295
ip4.state=intercept
```

The preliminary selection had found the Mark return, but the no-scope final
family recomputation walked `mark` and `identity` modes again as unmarked
`uid/gid/mark=0`, overwriting the selected exemption.

Fix: skip that second unmarked walk for `identity` and `mark`; their states were
already recomputed with the selected execution context. Unscoped results remain
`proven=false / candidate_scope_pending`. Exact candidate scopes can be proven.

- Changed: `package/.../cf-ip/direct-path.sh`.
- Regression: `tests/measurement-direct-path.sh`, unscoped Mark case now expects
  `mode=mark`, `proven=false`, `reason=candidate_scope_pending`, and
  `ip4.state=direct`.
- Red before fix: `reason socket_mark_exempt != candidate_scope_pending`.
- Green after fix: direct-path and proxy-guard PASS; phase3-learning-boundaries
  PASS; shellcheck error-level PASS.
- Fixed resolver SHA256:
  `be7d86a36bce1221ca5c6a44fa3d815e7333db119739f14358d80b5eeadac7ed`.

## Live results

With the usual HomeProxy private-address set restored and exact candidate
`10.0.2.2`:

```text
mode=mark reason=socket_mark_exempt proven=true mark=100 mask=4294967295
families={"ip4":{"state":"direct","route":"direct"}}
fingerprint=dca33c691349cddaf2ba014eda537c91e035310a668a47b0f57e80bb56b1e0ef
CHECK_BEFORE_RC=0
HTTPS 200 remote_ip=10.0.2.2
CHECK_AFTER_RC=0
```

A separately captured baseline followed by adding one temporary nft return rule
changed the fingerprint and `cfip_dp_check` returned **2**. Restarting
HomeProxy removed the temporary rule, restored the original fingerprint and
check=0.

For the ordinary-vs-mark data-plane distinction, the test temporarily removed
`10.0.0.0/8` from `homeproxy_local_addr_v4`, because `10.0.2.2` is otherwise in
the default private-address direct set:

- ordinary curl: reset/TLS error; nft counters showed the non-Mark flow reached
  `homeproxy_redirect_proxy` and `redirect to :5331`; no `/hp-ordinary` request
  reached the controlled TLS endpoint;
- Mark curl through `cfip-mark-curl`: HTTP 200, remote `10.0.2.2`, endpoint
  logged `GET /hp-mark`;
- same through `probe-exec`: HTTP 200, endpoint logged
  `GET /hp-executor-mark`;
- real CFST v2.3.5-cfi-mark: one candidate sent/received 1/1, and endpoint
  logged two `HEAD /hp-cfst` requests. `-dd` was present; no download-speed or
  public-Cloudflare claim.

Afterward HomeProxy was restarted. The `10.0.0.0/8` set element and original
Mark-100 return were restored; the temporary rule count was zero. No persistent
CFI firewall rule was added.

## Limits

- This is one `redirect_tproxy` / global mode with a controlled local endpoint,
  not every HomeProxy routing mode, TPROXY/UDP/IPv6, real subscription, public
  Internet, PPPoE, multi-WAN or conntrack-mark scenario.
- The ordinary path used a temporary SOCKS upstream and failed at TLS while the
  nft redirect was proven. It is evidence of interception, not a successful
  ordinary proxy browsing test.
- Route proof used `10.0.2.2` with no fwmark policy rule; BusyBox `ip` still
  misparses `route get ... mark 100`, so the resolver deliberately omits that
  query when no fwmark rule exists. No separate fwmark policy table was proven.
- Raw evidence is on `windows-ubuntu` at
  `/mnt/storage/cfi-phase3-proxy/homeproxy-final/` (`guest-evidence.tar`,
  `endpoint-selected.ndjson`, `SHA256SUMS.txt`).
