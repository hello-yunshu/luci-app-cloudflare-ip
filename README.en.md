# Cloudflare IP selection for OpenWrt LuCI

<!-- release-version:start -->
Current version: [v3.2.2-2](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/tag/v3.2.2-2)
<!-- release-version:end -->

[Guide](docs/wiki/Home.en.md) · [简体中文](README.md)

CFI tests Cloudflare IPs on your router and checks each candidate against your HTTPS hostnames. You can use the ranked list directly or map local names to the first few addresses in the list. CFI 3.x manages local Hosts entries and leaves proxy node configurations unchanged.

## Install

[Configure the signed Yun feed](https://github.com/hello-yunshu/yun-openwrt-packages/blob/main/docs/INSTALL.md) for your exact firmware and architecture. Run the command for your package manager.

| OpenWrt | Command |
| --- | --- |
| 24.10 · opkg | `opkg update && opkg install luci-app-cloudflare-ip` |
| 25.12 · apk | `apk update && apk add luci-app-cloudflare-ip` |

The main package hard-depends on `cloudflare-ip-mark-exec`. For a manual download, also download the matching same-version/same-release Mark asset from the same Release and install both together; prefer the signed Yun feed above so dependencies and feed signatures are resolved automatically. Standalone Release assets are not signed with the Yun feed key, and `apk add` on the standalone APK reports `UNTRUSTED signature`; verify SHA-256 before installing manually. To upgrade, run `opkg update && opkg upgrade luci-app-cloudflare-ip cloudflare-ip-mark-exec` on 24.10, or `apk update && apk upgrade` (or `apk add --upgrade luci-app-cloudflare-ip cloudflare-ip-mark-exec`) on 25.12. Before upgrading, back up `/etc/config/cf_ip`, `/etc/cf_ip` and `/etc/hosts`. See [recovery notes](docs/ROLLBACK_AND_RECOVERY.md).

`jq` transitional dependency: from r6 through the 0.0.x patch releases before the next 0.1 version, the main package keeps the `jq` dependency for compatibility with releases up to r4, whose old prerm still needs `jq` while opkg may remove auto-installed `jq` first. The CFI runtime no longer calls `jq`. This dependency will be removed in the next 0.1 version (users on r4 or earlier should upgrade through r6 first, or those versions will no longer be supported for direct upgrades to the latest release).

## Run a first test

1. Open the Cloudflare IP page under **Services** in LuCI. Check the CloudflareSpeedTest (CFST) installation on the overview page.
2. In basic settings, enter one real HTTPS hostname served through Cloudflare. Omit the scheme and path. If you enter several hosts, candidates must pass all of them.
3. Save and apply, then run a manual speed test. Check the latest run time and accepted IPs. A failed run can leave the previous results visible.
4. Enable scheduling, Hosts mappings or LAN publishing independently as needed. Rill is optional. Only LAN publishing requires uhttpd.

### Automatic IP pool refresh

With scheduled optimization enabled, CFI chooses a five-minute maintenance schedule around the configured measurement times. Each tick checks Rill feedback and refreshes only due sources. DustinWin lists use a 12-hour interval. Other remote sources default to six hours. Manual refresh fetches immediately. Background retries are due after one hour and validated fallback lists remain usable for up to seven days. A busy writer defers maintenance. When a measurement requests the lock, maintenance finishes the current feedback item or source before yielding. Scheduled runs wait up to five minutes. Manual runs wait up to three seconds before reporting that the service is busy. The Sources page shows the next estimated refresh.

## Connect a client

A node with a fixed IP ignores Hosts. Test a local alias on a spare node and keep the original TLS server name. Confirm the destination of a new connection. A DNS lookup alone cannot confirm which resolver the proxy used.

`cloudflare-ip-mark-exec` is a default hard dependency of `luci-app-cloudflare-ip`: installing the main package brings in the matching same-version/same-release Mark package from the trusted feed (`cfip-mark-curl` and `cfst-mark` included). Installation only provides the runtime prerequisite; Mark mode still enforces ABI, preflight and path evidence at runtime and fails closed when missing or mismatched. Installing Mark does not prove a direct path. Optional Rill runtime helper `rill-runtime-manager` is no longer pulled in automatically. Mark artifacts cover every supported CFI branch/format on all eleven supported architectures (x86_64, aarch64_generic, aarch64_cortex-a53, aarch64_cortex-a72, aarch64_cortex-a76, arm_cortex-a7_neon-vfpv4, mipsel_24kc, arm_cortex-a15_neon-vfpv4, arm_cortex-a9, arm_cortex-a9_vfpv3-d16, mips_24kc); keep signature and architecture checks enabled.

## Release files

<!-- release-download:start -->
- [Release page](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/tag/v3.2.2-2)
- IPK: [luci-app-cloudflare-ip_3.2.2-r2_all.ipk](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/download/v3.2.2-2/luci-app-cloudflare-ip_3.2.2-r2_all.ipk)
- APK: [luci-app-cloudflare-ip-3.2.2-r2.apk](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/download/v3.2.2-2/luci-app-cloudflare-ip-3.2.2-r2.apk)
- Checksums: [sha256sums.txt](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/download/v3.2.2-2/sha256sums.txt)
- Qualification: [qualification.json](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/download/v3.2.2-2/qualification.json)
<!-- release-download:end -->

Do not install both IPK and APK. For manual downloads, match `luci-app-cloudflare-ip_*.ipk` or `luci-app-cloudflare-ip-*.apk` against the same release’s `qualification.json` and `sha256sums.txt`. Check the SHA-256 digest and verify the source independently. Standalone Release APKs are unsigned builds and will fail the system `apk` trust check; use the signed Yun feed for trusted unattended installation. See [package naming](scripts/package_identity.py).

[CFST](https://github.com/XIU2/CloudflareSpeedTest) · [LAN protocol](docs/LAN_RESULT_PROTOCOL.md) · [GPL-3.0](LICENSE)

## Generic validation targets

For HTTP/HTTPS, WebSocket, gRPC, TLS and TCP validation targets, DNS Anchor, upstream `dns_resolver`, read-only auto-detection and smart filtering, see [docs/GENERIC_VALIDATION_TARGETS.md](docs/GENERIC_VALIDATION_TARGETS.md) (Chinese). Legacy `validation_domains` remains compatible when `validation_targets` is empty.
