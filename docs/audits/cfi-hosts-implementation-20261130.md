# CFI Hosts implementation and acceptance record

Date: 2026-11-30 (Asia/Shanghai)

## Baseline and scope

- Repository: `/Users/yunshu/Documents/GitHub/luci-app-cloudflare-ip`; branch `main`; initial worktree clean; initial `HEAD` `33de40f2e8e655e11056345d36d78836996c2df4`; `VERSION` `2.7.0`; remote `origin` points to `hello-yunshu/luci-app-cloudflare-ip`. The local HEAD exactly matches the goal document's historical reference commit; it was used as the local source baseline, without switching branches or changing version identity.
- Work implements the uploaded `/Users/yunshu/Downloads/CFI-Hosts-Codex-Goal.md` scope. No new dependency, optimizer mode, timer, daemon, third-party DNS configuration, release, commit, push, or production-router change was added.
- TRAE 宝 was not used: this run used the available Codex workspace and disposable OpenWrt containers. No TRAE task was sent or treated as evidence.
- Source change-set SHA-256: `63be03958ebf585caf8782c68acbde1bd88f2f417c836258528d6d87f525d32a` (26 changed source/test/workflow/spec files; path+content framed; excludes this audit note, captured evidence files, and the generated `real-luci-visual-evidence/report.json`).

## Implementation map

- `package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/hosts.sh`: validates domains and final IP records; stores a bounded trusted result snapshot with run/context identity; preserves and fingerprints only the marked block; detects external domain conflicts and manual block edits; stages same-directory replacements, verifies readback, keeps a bounded preimage for owned rollback, and refuses symlink or mounted `/etc/hosts` files. DNS refresh and local A/AAAA status are separate from the file update.
- `package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2`: publishes only after validated reuse or a committed final transaction (lines 805 and 935); Hosts failures are logged independently. It does not publish shadow recommendations or uncommitted candidates.
- `package/luci-app-cloudflare-ip/root/usr/libexec/rpcd/cf_ip`, `root/usr/share/rpcd/acl.d/luci-app-cloudflare-ip.json`, and `root/usr/share/luci/menu.d/luci-app-cloudflare-ip.json`: bounded JSON input and strict methods; read status is separate from configure/enable/sync writes; dedicated always-available Hosts route.
- `htdocs/luci-static/resources/view/cloudflare-ip/hosts.js` and `settings.js`: one default-off switch in Basic Settings, one Hosts page, save/reset/sync controls, status and DNS scope/error messaging. Sync is disabled until an on-disk configuration and compatible trusted result are available.
- `root/etc/config/cf_ip`, package `Makefile`, `tests/package-lifecycle.sh`: default-off compatibility, explicit Shell module installation, upgrade-safe hooks, offline-root guards and reconciliation only when enabled.
- English, POT, and Simplified Chinese catalogs are updated. Shared CSS/cache versioning and the UI runbook/spec include the new mobile action wrapping and cache selector. The visual test asserts the Sync label fits its rendered button.

## Verification performed

- Static gate passed: Bash syntax, init/RPC `sh -n`, JSON parsing, JavaScript `node --check`, ShellCheck `-S error`, and `git diff --check`.
- On a disposable real OpenWrt 24.10.8 x86_64 LuCI rootfs, passed `hosts-managed.sh`, `hosts-result-publish.sh`, and `hosts-dns-state.sh`. Coverage includes normalization and punycode, Top-1/Top-N/all, IPv4/IPv6, duplicates, conflicts, byte preservation, stale-context retention, no-op writes, disable cleanup, symlink refusal, injected atomic-replace failure, malformed/unowned markers, and shell-injection rejection. DNS match/mismatch/no-hosts cases are controlled fixtures, not a live daemon/client test.
- `tests/package-lifecycle.sh` passed, including old/default-disabled and enabled install reconciliation, offline-root behavior and upgrade-stop failures.
- Regression scripts passed in the OpenWrt environment: `v2-transaction.sh`, `v2-rill-shadow.sh`, `v2-lan-publisher.sh`, `reuse-policy-contract.sh`, `reuse-fresh-lifecycle.sh`, `reuse-loss-semantics.sh`, `reuse-runtime-independence.sh`, `v2-observation.sh`, and `v2-status.sh`.
- Real LuCI interaction gate passed in English and Simplified Chinese: Hosts route/saving while disabled, Settings enable/disable persistence, no-result sync disabled, and existing draft, modal/readability, reduced-motion and RPC-error checks. Evidence: [`interaction-en.json`](cfi-hosts-evidence/ui-gates/interaction-en.json), [`interaction-zh.json`](cfi-hosts-evidence/ui-gates/interaction-zh.json).
- Final Hosts visual gate passed 234/234 per locale across six themes, 36 common/breakpoint-adjacent widths, portrait/landscape short viewports, and the root alias. It includes an explicit rendered Sync-button text-fit assertion. Full JSON: [`hosts-en.json`](cfi-hosts-evidence/visual-matrix/hosts-en.json), [`hosts-zh.json`](cfi-hosts-evidence/visual-matrix/hosts-zh.json). Four final Bootstrap default light screenshots were opened and manually reviewed: [English 320px](cfi-hosts-evidence/screenshots/hosts-en-320-bootstrap-default-light.png), [English 1280px](cfi-hosts-evidence/screenshots/hosts-en-1280-bootstrap-default-light.png), [中文 320px](cfi-hosts-evidence/screenshots/hosts-zh-320-bootstrap-default-light.png), [中文 1280px](cfi-hosts-evidence/screenshots/hosts-zh-1280-bootstrap-default-light.png). The original 320px button label truncation was fixed and the final screenshots show the full label.
- The earlier complete-page visual runs covered all pages in both locales (2,058 rows per locale: 1,602 PASS, 456 N/A for absent optional proxy routes, zero FAIL); installed OpenClash/PassWall fixture runs passed 1,146/1,146 per locale. The final CSS change is scoped to the Hosts action bar; the final Hosts-specific matrix above was rerun after that change. These broad reports and screenshots remain in `/tmp/cfi-hosts-visual-*` for this workspace session.
- OpenWrt SDK image `ghcr.io/openwrt/sdk:x86_64-24.10.8` successfully built `luci-app-cloudflare-ip_2.7.0-r3_all.ipk`. The package content contract passed. Package SHA-256: `dbb31ff1ded3e26c8486044480669a03a82074d7607857412e73870f91f93a0c`.
- A separate disposable, privileged OpenWrt container detached Docker's `/etc/hosts` and `/etc/resolv.conf` mounts only inside its private mount namespace, then ran the production helper with `CFIP_HOSTS_TESTING` unset. Real dnsmasq 2.93 kept the same PID after HUP; A returned the written address, AAAA returned no address for the IPv4-only fixture, and the helper reported `verified`. Firmware, architecture, command, and helper/package/script hashes are recorded in [`h10-dnsmasq.json`](cfi-hosts-evidence/dns/h10-dnsmasq.json) with the raw [`log`](cfi-hosts-evidence/dns/h10-dnsmasq.log). No LAN client or physical router was used.

## H01–H15 acceptance matrix

| ID | Result | Evidence and limits |
|---|---|---|
| H01 | PASS | Default UCI value is off; old/missing setting reads as false. UI and lifecycle tests confirm no default reconciliation; only enabled post-install calls Hosts sync. |
| H02 | PASS | Final publish hooks occur after validated reuse and committed transaction. Shadow-boundary and transaction regressions pass. |
| H03 | PASS | Reuse path publishes revalidated result; idempotent helper test confirms unchanged content has no file write. Config mutation/context mismatch retains prior mapping. |
| H04 | PASS | Top-1, Top-N, all, insufficient count, duplicates, IPv4 and IPv6 are covered by production `hosts.sh` tests. N counts the combined ordered result. |
| H05 | PASS | Case/trailing-dot/duplicate handling, punycode, reserved/invalid names, control characters, empty inputs and command-substitution injection rejection covered. |
| H06 | PASS | Original lines and aliases preserved; outside-block same-name conflicts are skipped; malformed, unowned and manually edited blocks fail closed. |
| H07 | PARTIAL | Symlink/mount refusal and injected atomic replacement failure preserve the original file. Real ENOSPC, read-only filesystem, abrupt process death, and cross-process/external-writer race were not exercised; external writers that do not honor CFI's lock retain a narrow race. |
| H08 | PASS | Stale or context-mismatched result does not replace last mappings; shadow recommendations are excluded by the publication boundary. |
| H09 | PARTIAL | UI enable/disable persistence, waiting without a result, configuration handling, and helper-level disable cleanup pass. Production `/etc/hosts` cleanup on a real writable router is not verifiable in this environment (see H10). |
| H10 | PASS (isolated local DNS) | Production helper updated a regular `/etc/hosts` in a private disposable OpenWrt mount namespace, sent dnsmasq 2.93 a SIGHUP without changing its PID, then real local A/AAAA queries matched the IPv4-only mapping and no AAAA record. The ordinary UI container's bind-mounted file was separately refused. No LAN client or physical-router observation was available. |
| H11 | PASS (controlled) | Controlled resolver fixtures distinguish matching, mismatching, and dnsmasq `no-hosts`; mismatches keep correct file data and report separately. No real mosdns/OpenClash/Fake-IP installation was changed or claimed compatible. |
| H12 | PARTIAL | Package hook tests pass for enabled reconciliation, disabled default, offline root and upgrade service stop behavior. Actual opkg install/upgrade/uninstall and router reboot were not completed. |
| H13 | PASS | Listed transaction, Rill Shadow, LAN Publisher, reuse, observation and status regression scripts pass; Hosts failures remain independent of successful optimizer transactions. |
| H14 | PARTIAL | Final Hosts screen matrix and sampled manual screenshot review pass in EN/ZH and six themes. The broader all-page and installed proxy route matrices also passed earlier. Real 125%/200% browser zoom, the complete 51-point interaction matrix, physical router, and every screenshot's manual review were not completed. |
| H15 | PARTIAL | Actual x86_64 24.10.8 SDK IPK build and content contract pass. Isolated OpenWrt `opkg` refused installation with architecture incompatibility and unresolved `rill-runtime-manager` metadata even with dependency override; no successful install claim. The package's control metadata says `Architecture: all`; the test rootfs/source metadata mismatch remains an environment blocker. |

## Remaining limits

The implementation is complete for the authorized product boundary. H10 passed in an isolated OpenWrt/dnsmasq environment; actual package-manager installation H15 remains blocked by the test rootfs's opkg architecture/dependency metadata. H07, H09, H12 and H14 retain the stated partial evidence. No user production router, physical client, 125%/200% browser zoom, full 51-point interaction pass, CI run, push, or release was used. The package version remains 2.7.0-r3.
