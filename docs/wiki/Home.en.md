# CFI Wiki — English start

[简体中文首页](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Home.md)

[Stable 3.1.0](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/tag/v3.1.0-1) · [Installation and first run](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/README.en.md)

CFI benchmarks Cloudflare IPs on OpenWrt and verifies them against real HTTPS targets. It can map the leading addresses of one shared ranked pool to names in the local Hosts file, or publish results independently over LAN. It is not a proxy, DNS server, load balancer, or speed guarantee.

## Read in English

- [Installation and quick start](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/README.en.md) — repository guide and package formats.
- [Configuration reference](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/REFERENCE.md) — technical reference, currently Chinese.
- [Runtime compatibility](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/RUNTIME_COMPATIBILITY.md) — Stable Rill Runtime and legacy Preview conflicts.
- [LAN result protocol](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/LAN_RESULT_PROTOCOL.md).
- [Rollback and recovery](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/ROLLBACK_AND_RECOVERY.md) — includes independent first-old-APK preflight.

## Full Chinese user guide

The detailed Wiki is currently in Chinese. These pages use GitHub Wiki links:

1. [安装与快速开始](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Getting-Started.md)
2. [Hosts 域名绑定与 DNS](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Hosts-and-DNS.md)
3. [OpenClash / Mihomo / PassWall / HomeProxy 配合](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md)
4. [测速参数](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Test-Settings.md)
5. [Native / Rill / Adaptive / Reuse](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Intelligent-Optimization.md)
6. [常见问题](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Troubleshooting.md)
7. [升级、备份与恢复](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Upgrade-and-Recovery.md)
8. [LAN 发布与高级功能](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Advanced-and-LAN.md)

No empty machine-translated stubs are published as English guides. Browser translation may help, but field names should be checked against the actual LuCI interface.

## Four names to keep separate

- **Verification domain:** the real HTTPS target used to qualify candidate IPs.
- **Proxy node `server` / connection name:** the name the proxy client resolves and connects to.
- **TLS SNI / `servername`:** preserve the correct original certificate/service semantics; do not replace it blindly with a Hosts alias.
- **Hosts alias:** the local mapping key, such as `cf-a.home.arpa`.

A direct IP node `server` is unaffected by Hosts. Writing the Hosts file, passing sampled local DNS, changing the proxy's actual connection, and succeeding on the real service are separate checks. No proxy/DNS combination is claimed to have passed real-device compatibility testing unless a specific release report says so.
