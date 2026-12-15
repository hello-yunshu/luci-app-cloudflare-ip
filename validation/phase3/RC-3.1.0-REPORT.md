# CFI 3.1.0 RC convergence evidence

Date: 2026-12-16 (Asia/Shanghai). Baseline: `b80f490e56445e3e4761cf5aa89f23a7ccd6463c`.
Development branch: `trae/agent-cfi-phase3-convergence`.

This report separates **source/unit contracts**, **cross-built package inspection**, **real isolated VM execution**, and **full product/proxy evidence**. It does not turn a synthetic fixture, cross-compilation, or test-feed drill into production release evidence. Final commit/CI/run-attempt values are filled only after the final push and run.

## 1. Delivered increments

- Rule-derived Identity candidates now use installed-generator/account evidence for PassWall 9911, PassWall2 9912 and OpenClash/nogroup 65534; the old `60000..65535` trust range is gone. Unknown, privileged or unrelated service identities fail closed. Multiple candidates are tried with per-address firewall/route validation before Mark.
- Current and historical scope are separated. The old `[0:256]` truncation is removed; 128/256/512 pools, 513 overflow, invalid/duplicate addresses, family and config changes are represented explicitly. `candidateScope.authoritativeIps` is populated only for a validated complete pool.
- CFST is prepared only after the real pool and authoritative path decision. The selected executor version/run record is reported; Mark uses only the version-matched `cfst-mark` and does not download standard CFST. Nonzero CFST exits with parseable partial CSV are rejected and stale output is removed.
- Mark applicability is separate from component state. Pending/incomplete/unknown scope cannot unlock installation. `markAnalysis` retains checked/total counts, family coverage, candidate values and scope completeness; static analysis never sets top-level `proven=true`.
- Settings reuses the existing bypass-proxy card: neutral waiting state, explicit component-needed state only for `candidate_verified + absent + trusted matching package`, confirmation modal, real task phases, cancellation only before the package transaction, terminal recheck and draft protection. No automatic install, proxy/router restart, full speedtest or UCI apply.
- Fixed-purpose Mark RPC/ACL and backend: confirmation token bound to path fingerprint, architecture/format/version and expiry; one-time use; exact package name; signed IPK index and pinned usign key; APK fixed-Yun repository/key for metadata/fetch/verify, with system repositories/keys only for ordinary dependency resolution during local-package install; space/concurrency/pending-UCI/path rechecks; no arbitrary URL/path/shell/root command.
- Hosts retains the 2×2 card and adds Chinese unknown/not-reported/inactive states, theme-scoped switch/surface tokens and removal of the duplicate Aurora divider in that card. Reuse, Rill and Adaptive protections were preserved and their focused contracts rerun.
- Performance: Identity's immediately repeated successful route query is reused only for final serialization within the same resolve invocation; cross-run/checkpoint checks still query again. Route field extraction was reduced from five AWK processes to one, with empty-table field handling and direct-route regression coverage.

## 2. No-Mark compatibility matrix

| Environment | Actual evidence | Status / boundary |
|---|---|---|
| PassWall 26.12.13 + Xray 26.11.9, isolated proxy2410 | Mark absent; standard CFST/curl; real `run_v2` RC=0, runId `1797357994-1020-32367`; `identity/identity_exempt proven=true uid=0 gid=9911`, role passwall; scope 1/1; CFST 1/1; HTTPS 200 remote `10.0.2.2`; decision/outcome/transaction success; before/after path check 0/0 and 9911 counters | **Controlled full product flow PASS** for this representative mode. RFC1918 pool injection only at source boundary; controlled TLS, not public Internet/download. Resolver was just before the last two small scope/text changes, not the final integrated package SHA |
| PassWall2 26.12.1 + Xray, same isolated VM after PassWall stopped | Mark absent and not called; final resolver SHA `7358561f…`; real `run_v2` RC=0, runId `1797359518-9358-23185`; `0:9912`, role passwall2; CFST 1/1; HTTPS 200/`10.0.2.2`; transaction success; 9912 counters and attribution | **Controlled full product flow PASS** for this mode. Original status projection bug from BusyBox `sort -o` was subsequently fixed and the preserved pool normalized to complete; original record is not rewritten |
| OpenClash 0.48.002 | Read-only live resolver: `identity/openclash_exempt_identity proven=true 0:65534`, fingerprint `926b466d…` | **Resolver PASS; new full CFST/HTTPS product run NOT RUN**. Historical full run belongs to the previous evidence generation and is not relabelled |
| Native/public Internet, isolated 25.12.6 x86_64 QEMU | Standard curl with `--resolve` to real Cloudflare addresses: three HTTPS 200; two `speed.cloudflare.com` downloads of 10,000,000 B, HTTP 200, 2.402/2.365 s, 4,162,925/4,228,229 B/s | **Public reachability/download PASS for this environment**. QEMU NAT, not physical WAN/PPPoE; not full CFI product optimization or CFST's own download phase; no IPv6 claim |
| HomeProxy | No safe UID/GID exemption inferred; Mark 100 representative historical path only | **Not a no-Mark success**. Current pending scope correctly avoids install promotion until complete evidence exists |

Detailed evidence: [rc-identity/HANDOFF.md](rc-identity/HANDOFF.md), [rc-execution/README.md](rc-execution/README.md), [rc-public/SUMMARY.json](rc-public/SUMMARY.json).

## 3. Mark package matrix

All four final local packages are `3.1.0-r1`, provide `cfip-mark-exec-abi-1`, depend on libc/libcurl4, and contain both `/usr/share/cf-ip/mark-exec-compat.json` and `/usr/libexec/cf-ip/mark-exec-compat.json` (`executorAbi:1`, `cfstVersion:v2.3.5-cfi-mark`).

| Target | File | Bytes | SHA256 | Runtime evidence |
|---|---|---:|---|---|
| 24.10.8 x86_64 IPK | `cloudflare-ip-mark-exec_3.1.0-r1_x86_64.ipk` | 3,017,511 | `04d362aeb20d1940c5864c7ad94717fd768b1dedd8fdce305fea585e283f40e2` | Installed/read back on isolated HomeProxy VM; focused lifecycle evidence is retained separately |
| 24.10.8 aarch64_cortex-a53 IPK | `cloudflare-ip-mark-exec_3.1.0-r1_aarch64_cortex-a53.ipk` | 2,772,892 | `7e6fa9b7ffd05a7c4064c76295343b369d8e4be71f7adf6ad5f4f3c8f345284c` | Build/package inspection PASS; target installation/execution **NOT RUN** |
| 25.12.6 x86_64 APK | `cloudflare-ip-mark-exec-3.1.0-r1.apk` | 3,310,678 | `174a0c3ba63110c47cb7f839b20334bc07a3c44ced107230a79422463f3d6bed` | Real `apk add` on isolated VM; compat readback, CFST preflight RC=0, curl public HTTPS 200, CFST TCP 2/2 |
| 25.12.6 aarch64_cortex-a53 APK | `cloudflare-ip-mark-exec-3.1.0-r1.apk` | 2,992,119 | `b90c59d40cd3cdac128360a3c0f22f0df85b241059e092b365b534cc5a4160db` | Build/package inspection PASS; target installation/execution **NOT RUN** |

Release names add `--x86_64` / `--aarch64_cortex-a53` to APK files. Build logs and inspection JSON remain on the Ubuntu build host under `/mnt/storage/cfi-phase3-artifacts/mark-apk/final-matrix/`; they are not CI qualification bytes.

**Distribution blocker:** the live Yun feed checked during this round has no Mark package in the 24.10.8/x86_64 index and cannot be treated as published for 25.12. Until the final qualified assets are admitted to the signed feed, the production UI must offer manual/no-match guidance rather than a false one-click install. Temporary test-key/feed drills are explicitly `TEST_ONLY` and do not close this gap.

## 4. Performance and UI evidence

Baseline comparison was recorded before the final small optimizations in [rc-performance/RESULTS.md](rc-performance/RESULTS.md). In that snapshot, Identity/Mark duplicated route queries and took about 1.8–2.0× baseline; full 512 status took 19.64 s versus baseline 8.93 s while baseline checked only 256.

After Identity route reuse, one Ubuntu fixture sample per cell returned: Identity 128/512 capture 4.74/19.52 s and Mark 128/512 9.46/38.06 s, all expected mode/proven/scope. These are diagnostic samples, not a new n=3 median and not router benchmarks. Mark still has independent static analysis plus final authoritative route checks; no cross-run route cache was introduced. Final post-AWK measurements must be added before claiming a final performance ratio.

Real Chromium/LuCI screenshots: 12 final theme scenarios in [screenshots/rc/theme-results.json](screenshots/rc/theme-results.json): Bootstrap light settings/hosts at 1440 and 375; Aurora light/dark and Vantage light/dark settings/hosts at 1440. All final scenes rendered without loading text, horizontal overflow, page errors or login-after HTTP errors. Anonymous pre-login UCI 403 responses are separately recorded, not mislabelled as an authenticated ACL failure. Hosts coverage is the empty/zero-mapping state; populated mappings and every install failure state are not all covered.

Installation interaction evidence is under [screenshots/rc/install/](screenshots/rc/install/) and [rc-install/](rc-install/). The real LuCI TEST_ONLY drill observed `package_hash_mismatch` before opkg for a bad digest; after the signed test index was corrected, opkg installed and read back `3.1.0-r1`, both executables passed preflight, and the task ended `recheck_failed/path_not_proven` rather than green. One-time token replay, unconfirmed/extra-field/malformed-token RPC requests were rejected. This used a temporary test feed/key and VM compatibility copy, so it is **PARTIAL_TEST_ONLY**, not an unmodified-production one-click PASS. No proxy restart/rule edit, CFST measurement or publication occurred. A submitting/installing screenshot is never counted as path success.

## 5. Verification and release boundary

- Focused Ubuntu host contracts: direct-path including ambiguous multiline route rejection, candidate scope 128/512/counterexample, executor ordering/nonzero CSV, mark security/context/APK metadata 32 checks, status current-vs-history, Reuse lifecycle, RPC ACL, Mark package identity and release binding passed.
- The full local V2 host script advanced through all listed tests; its only nonzero exit was `release-tag-immutability.sh` because the rsync source archive had no `.git`. That test passed separately in this full Git work tree. Final CI is authoritative for the pushed SHA.
- UI Node contracts: settings install gating/stale responses and timer teardown, Settings/Hosts bindings passed; i18n coverage and `msgfmt -c` passed.
- `bash -n` and `shellcheck -x -S error` on changed shell entry points passed; `git diff --check` passed at integration checkpoints. CI test inventory reports all executable tests wired or documented.
- Four-target Mark package contract tests passed (8 tests) and synthetic exact-SHA/run/attempt release-binding negatives passed. A real release dry-run is **NOT PASS** until one CI run produces the exact main IPK+APK and four Mark packages at the same commit/run/attempt. No tag, Release, main merge or automatic publication was performed.

## 6. CI iteration records

- `af27d4e89dd41634a45f60d8848c323304e40cd4`, CI run `49646385991` attempt 1: host-contract **PASS**, all four main-package targets and all four Mark targets **PASS**, migration/package drills and release asset metadata reached the final checks. `release-asset-contract` failed only because APK extraction tried to restore ownership and received EPERM on `/tmp/cfip-mark-apk-*`; `check-package-assets.py` now uses `--no-chown` on both host and Docker extraction paths. All four real Mark APK/IPK packages from that run were re-inspected with the fix on Ubuntu + SDK apk 3.0.5 and passed name/version/arch/provides/dependencies/dual-compat. `Same-release generic Runtime integration` failed when GitHub returned HTTP 500 for the otherwise readable pinned Rill run `45984125953`; no Rill pin or qualification assertion was weakened. The final qualification guard correctly rejected the failed required jobs.
- Earlier cancelled CI runs are not counted as code failures or passes. `7bb9fe2` host-contract failed because the new view observer accessed `document` in a non-DOM binding test; `af27d4e` added the guard and passed.
- Final candidate after the APK inspection fix: `2beb07b9af46590ea918e08545869c2fc7c7de98`. Its exact CI result and same-run qualification are recorded after completion; do not mix `af27d4e` artifact hashes into a `2beb07b` qualification manifest.

Remaining honest gaps: production signed-feed publication and full unmodified one-click lifecycle; real OpenClash full run this generation; HomeProxy final full Mark product flow and `done/pathProven`; aarch64 runtime; physical WAN/PPPoE, IPv6 public/download, multi-WAN/TUN; full CFST product download phase; complete Reuse/Rill performance and real ubus/browser timing; 1024/320/English/200% visual spot checks. Do not claim these as PASS.
