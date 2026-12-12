# luci-app-cloudflare-ip

[简体中文](README.md) · **English**

A LuCI app that benchmarks and verifies Cloudflare IPs on OpenWrt, with optional updates to PassWall, PassWall2, OpenClash, or HomeProxy nodes.

[Releases](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases) · [Configuration (Chinese)](docs/REFERENCE.md)

## Install

Get the main package and `sha256sums.txt` from the same [release](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases). Check `qualification.json` for the published assets and targets, and verify downloads with `sha256sum -c sha256sums.txt`. Use `python3 scripts/package_identity.py` to inspect the source package identity.

| OpenWrt | Main package | Install |
| --- | --- | --- |
| 24.10.x | `luci-app-cloudflare-ip_*.ipk` | `opkg install ./luci-app-cloudflare-ip_*.ipk` |
| 25.12+ | `luci-app-cloudflare-ip-*.apk` | [Signed Yun feed](https://github.com/hello-yunshu/yun-openwrt-packages/blob/main/docs/INSTALL.md) · `apk add luci-app-cloudflare-ip` |

Do not install both IPK and APK. The main package includes Rill integration. Install `rill-runtime` separately if needed. Only LAN result publishing requires `uhttpd`.

## Get started

Open **Services → Cloudflare IP** in LuCI and set up CloudflareSpeedTest. Choose the candidate sources and test protocol. To update proxy nodes, select an installed and supported PassWall, PassWall2, OpenClash, or HomeProxy, and enter the Cloudflare-backed domain used by the nodes. Run once and inspect the results before scheduling runs.

See [configuration and troubleshooting (Chinese)](docs/REFERENCE.md), [runtime compatibility](docs/RUNTIME_COMPATIBILITY.md), and [rollback and recovery](docs/ROLLBACK_AND_RECOVERY.md).

## License

[GPL-3.0](LICENSE).
