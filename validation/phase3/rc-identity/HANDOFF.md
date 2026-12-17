# RC identity/P0 handoff

Time: 2026-12-15/16 (UTC+8). Production 192.168.2.1 was not accessed.
No git add/commit/push. No RPC/UI/release/Makefile/probe-exec edits.

## Source changes in this task

- `package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/direct-path.sh`
  - Rule-derived UID/GID candidates, no 60000..65535 trust range.
  - Installed-generator evidence: PassWall `DIRECT_GID=9911`, PassWall2
    `DIRECT_GID=9912`, OpenClash init `skgid == 65534 return` plus
    `procd_set_param group nogroup`; conventional nobody/nogroup UID/GID.
  - Rejects unknown/privileged named groups and non-nobody UIDs. UID 65534 is
    paired with GID 65534 and requires zero effective capabilities. Root+GID
    is labelled `root-group-exemption`, not a sandbox.
  - Each identity candidate receives firewall walks and exact per-address
    route checks; route failure continues to the next candidate, then Mark.
  - Adds top-level `markAnalysis` and `identity.kind/role`.
  - Static Mark analysis needs no executor and never sets top-level proven.
  - `checkedCount` is address-family queries (dual-stack sums); `totalCount`
    is unique addresses. `familyCounts` gives per-family denominators.
  - Scope complete only with explicit `CFIP_MEASUREMENT_SCOPE_COMPLETE`,
    matching pool count evidence, or authoritative `CFIP_INPUT_POOL_FILE`.
- `tests/measurement-direct-path.sh`
  - Isolated synthetic identity root; 9911/9912 acceptance, changed upstream
    assignment rejection, unknown/root/privileged rejection, UID-route failure
    then next candidate, static Mark verified/unknown/pending scope.

Final local source SHA256:
`7358561fefd7c4e8515a83bf85f5f0d270348e42544a60e951a3a7f439d2e0f0`.
The final two small changes distinguish known-incomplete Mark scope
(`unknown/scope_incomplete`) from no scope (`pending_scope`), and apply the
same identity eligibility check to the text fallback. Final unit RC=0 was
rerun after those changes. VM evidence above used the immediately preceding
resolver SHA `e3ff2520...` for the structured path; the two final changes do
not alter that PassWall result path, but the exact final SHA was not redeployed
for another full VM product run.

## Verification

Ubuntu 192.168.3.223, bash 5.3.9:
`tests/measurement-direct-path.sh` final RC=0.
`bash -n direct-path.sh` and task-scoped `git diff --check`: RC=0.
This is not the full repository CI.

Upstream evidence (main at inspection):
- Openwrt-Passwall/openwrt-passwall tag 26.12.13-1,
  `luci-app-passwall/root/usr/share/passwall/utils.sh:6` DIRECT_GID=9911;
  `nftables.sh:1555-1556` inserts skgid DIRECT_GID returns.
- openwrt-passwall2 tag 26.12.1-1,
  `.../passwall2/utils.sh:6` DIRECT_GID=9912;
  `nftables.sh:902-904` iterates direct_groups and DIRECT_GID.
- OpenClash 0.48.002 `/etc/init.d/openclash:869`, `:1426`, `:1600`, `:1647`.

## Real VM status

### PassWall 26.12.13 / Xray 26.11.9: full controlled product run PASS

Isolated proxy2410 only. `cloudflare-ip-mark-exec` was removed before the run
(`MARK_ABSENT`). Standard CFST v2.3.5 was rebuilt from pinned source hash
`50cdb7fe...`; binary SHA256 `2d49f5bf...`.

`run_v2` through the real product function path returned 0:
runId `1797357994-1020-32367`, best/eligible `10.0.2.2`,
`speedtestCompleted=true`, CFST sent/received 1/1, HTTPS 200 and
`remoteIp=10.0.2.2`; decision/outcome/transaction succeeded.
Resolver: `identity/identity_exempt proven=true uid=0 gid=9911`,
`kind=root-group-exemption role=passwall`, scope 1/1.
Fingerprint `7b03c5fb49cb6cf15ed830605a569e013bba7f9e366e305925300e49ddda3b51`.
Immediate before/after `cfip_dp_check`: RC=0/0, same fingerprint, HTTPS 200.
9911 nft counters increased (mangle 0 to 40 packets, nat 0 to 5 at first
snapshot; later 50/6). Ordinary-root comparison after temporarily deleting
`psw_lan 10.0.0.0/8`: curl rc=35/reset and no TLS request reached the
controlled endpoint; 0:9911 curl HTTPS 200 and endpoint logged
`/pw-gid9911-final`. The set element was restored and read back. Ordinary HTTPS
200 was NOT claimed; temporary upstream proxy state limited this control.

Harness limitation: source collection was bypassed for RFC1918 `10.0.2.2`
because product source validators reject private/test ranges. The pool then
went through the real `run_v2` scope/CFST/HTTPS/decision/outcome path. Hosts
and LAN publication were disabled. This is controlled TLS, not public
Cloudflare or download-speed proof.

Raw evidence on Ubuntu: `/tmp/cfi-identity-rc/product/`
(`run-controlled.rc`, `run4.log`, `rt/run-1797357994-1020-32367/`,
`nft-before/after`, `check-before/final`, `code-before.sha256`).

### PassWall2 26.12.1: full controlled product run PASS (later continuation)

PassWall was stopped with configuration retained; its old table remained but
had no PSW_DIRECT/:1041 redirect. PassWall2 Xray and nft hooks were used alone.
Mark exec remained absent and was not called.

With `psw2_direct 10.0.0.0/8` temporarily removed, ordinary root HTTPS and
0:9912 HTTPS both returned 200, but attribution differed: root hit :2001 and
the temporary upstream SOCKS Xray logged one accepted `10.0.2.2:443` flow;
9912 hit PSW2_DIRECT and produced no second upstream SOCKS flow. The element
was restored; a later concurrent change removed it again, so it was re-added
and final `nft get element ... { 10.0.0.0/8 }` returned RC=0.

Using final resolver SHA `7358561f...` and current `cf-ip-auto-v2` plus its
candidate/mark libraries, real `run_v2` returned RC=0:
runId `1797359518-9358-23185`, standard CFST v2.3.5 sent/received 1/1,
HTTPS 200/remote 10.0.2.2, decision/outcome/transaction success.
Resolver: `identity/identity_exempt proven=true uid=0 gid=9912`,
`kind=root-group-exemption role=passwall2`, scope 1/1, fingerprint
`1bb262fd908b1647aa3a40d110ba597276f8673792fddfc2e1579ccf5e870fa2`.
Console reported before/after `cfip_dp_check` RC=0/0 and the same fingerprint;
HTTPS product check was 200. 9912 mangle/nat counters increased 40->88 and
4->10 around the product run; the :2001 redirect did not increase during the
identity CFST/HTTPS portion.

Limit: only RFC1918 pool preparation was injected; subsequent scope/CFST/HTTPS/
decision/transaction were product code. Controlled TLS, no public Cloudflare
or download-speed claim. `v2ray-geosite` remained uninstalled; this Xray test
did not require it. Persisted `directPath` was correct, but at completion
`candidateScope=null`, `measurementScope=[]`, `scopeComplete=false` despite
`inputCount=1`; a later standalone scope-normalize trace returned 0. This
projection/integration discrepancy was not resolved at that moment and was
not hidden. Integrator follow-up root cause: BusyBox `sort -u ... -o ...`
wrote sorted IP lines to stdout before the JSON. Replaced with explicit
redirection and added a one-JSON-object regression. On the VM, the preserved
pool then normalized to `scopeComplete=true, checkedCount=1, totalCount=1`.
The original status record remains unchanged; see
`../rc-execution/README.md`.

Evidence: Ubuntu `/tmp/cfi-identity-rc/pw2-final/SUMMARY.json`, `SHA256SUMS`,
`endpoint-selected.ndjson`, `guest/` (resolver, run artifacts, counters,
status) and raw VM files under the same path. Temporary upstream PID 9290 was
stopped; no run_v2/CFST process remained.

### OpenClash: read-only live resolver PASS; full product run NOT RUN

On port 12240 with 0.48.002, new resolver returned CAPTURE_RC=0,
`identity/openclash_exempt_identity proven=true uid=0 gid=65534`,
`role=unprivileged-nogroup`, direct route, fingerprint
`926b466dabc1bc6c836503759e53a2c2d72943c6afcebf5dc768003d4cd4ef13`.
No new CFST/HTTPS/full-run/counter sequence was executed. Previous full run
evidence remains historical and must not be relabelled as this SHA's run.

## Preserved state / cleanup needed by main agent

- Ubuntu test files: `/tmp/cfi-identity-rc`, `/tmp/cfi-id-test`,
  `/tmp/cfi-identity-direct-path-new.sh`, `/tmp/cfi-run-controlled.sh`.
- proxy2410: original resolver backed up at
  `/tmp/cfi-identity-rc/direct-path.sh.before`; installed resolver was NOT
  replaced (new code was sourced from `/tmp`). Mark package was absent.
  PassWall was stopped during the PassWall2 attribution test and its config
  retained; PassWall2 remained running at handoff. Final `psw2_direct 10/8`
  readback succeeded. Temporary upstream Xray PID 9290 was stopped.
- A temporary bind mount remains:
  `/usr/share/cf-ip/rc-identity/cfst/cfst` -> tmpfs binary.
  Unmount it and remove `/usr/share/cf-ip/rc-identity` when no longer needed.
  Do not delete evidence before collection.
- No CFI run wrote `/etc/cf_ip` in the product harness; status/runtime were
  under `/tmp/cfi-identity-rc/product`.
- No active `run_v2`/CFST process at final check.

## Remaining code risk for review

The eligibility policy intentionally accepts numeric PassWall DIRECT_GID
constants without requiring an `/etc/group` entry, because upstream does not
create one. If a local group with that numeric GID exists and is not a
dedicated PassWall group, it is rejected. Root+GID keeps root capabilities.
The text-only nft fallback remains conservative and does not extract arbitrary
identity values.
