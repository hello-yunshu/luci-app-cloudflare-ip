# Cloudflare IP selection for OpenWrt LuCI

[Stable 3.2.0-2](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/tag/v3.2.0-2) · [Guide](docs/wiki/Home.en.md) · [简体中文](README.md)

CFI tests Cloudflare IPs on your router and checks each candidate against your HTTPS hostnames. You can use the ranked list directly or map local names to the first few addresses in the list. CFI 3.x manages local Hosts entries and leaves proxy node configurations unchanged.

## Install

[Configure the signed Yun feed](https://github.com/hello-yunshu/yun-openwrt-packages/blob/main/docs/INSTALL.md) for your exact firmware and architecture. Run the command for your package manager.

| OpenWrt | Command |
| --- | --- |
| 24.10 · opkg | `opkg update && opkg install luci-app-cloudflare-ip` |
| 25.12 · apk | `apk update && apk add luci-app-cloudflare-ip` |

Before upgrading, back up `/etc/config/cf_ip`, `/etc/cf_ip` and `/etc/hosts`. See [recovery notes](docs/ROLLBACK_AND_RECOVERY.md).

## Run a first test

1. Open the Cloudflare IP page under **Services** in LuCI. Check the CloudflareSpeedTest (CFST) installation on the overview page.
2. In basic settings, enter one real HTTPS hostname served through Cloudflare. Omit the scheme and path. If you enter several hosts, candidates must pass all of them.
3. Save and apply, then run a manual speed test. Check the latest run time and accepted IPs. A failed run can leave the previous results visible.
4. Enable scheduling, Hosts mappings or LAN publishing independently as needed. Rill is optional. Only LAN publishing requires uhttpd.

## Connect a client

A node with a fixed IP ignores Hosts. Test a local alias on a spare node and keep the original TLS server name. Confirm the destination of a new connection. A DNS lookup alone cannot confirm which resolver the proxy used.

Proxy bypass during measurement is a separate setting. Install `cloudflare-ip-mark-exec` only when the current path check requests it. The 3.2.0-r2 Mark builds target OpenWrt 24.10.8 and 25.12.6 on x86_64 and aarch64_cortex-a53. Keep signature and architecture checks enabled.

## Release files

Do not install both IPK and APK. For manual downloads, match `luci-app-cloudflare-ip_*.ipk` or `luci-app-cloudflare-ip-*.apk` against the same release’s `qualification.json` and `sha256sums.txt`. Check the SHA-256 digest and verify the source independently. See [package naming](scripts/package_identity.py).

[CFST](https://github.com/XIU2/CloudflareSpeedTest) · [LAN protocol](docs/LAN_RESULT_PROTOCOL.md) · [GPL-3.0](LICENSE)
