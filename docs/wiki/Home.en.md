# CFI Wiki — English start

[简体中文首页](Home)

> **Release status:** the latest formal release is `v2.7.2-4` (2026-12-09) and may still use the legacy proxy-node update model. The **Hosts Only development documentation** describes `codex/hosts-only-safety-fixes` at baseline `2ca8252` and later source changes. It is **not yet a new formal release**. Check the actual package and LuCI interface before following development instructions.

CFI benchmarks Cloudflare IPs on OpenWrt and verifies them against real HTTPS targets. It can map the leading addresses of one shared ranked pool to names in the local Hosts file, or publish results independently over LAN. It is not a proxy, DNS server, load balancer, or speed guarantee.

## Read in English

- [Installation and quick start](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/README.en.md) — repository guide and package formats.
- [Configuration reference](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/docs/REFERENCE.md) — technical reference, currently Chinese.
- [Runtime compatibility](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/docs/RUNTIME_COMPATIBILITY.md) — Stable Rill Runtime and legacy Preview conflicts.
- [LAN result protocol](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/docs/LAN_RESULT_PROTOCOL.md).
- [Rollback and recovery](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/docs/ROLLBACK_AND_RECOVERY.md) — includes independent first-old-APK preflight.

## Full Chinese user guide

The detailed Wiki is currently in Chinese. These pages use GitHub Wiki links:

1. [安装与快速开始](Getting-Started)
2. [Hosts 域名绑定与 DNS](Hosts-and-DNS)
3. [OpenClash / Mihomo / PassWall / HomeProxy 配合](Proxy-Integration)
4. [测速参数](Test-Settings)
5. [Native / Rill / Adaptive / Reuse](Intelligent-Optimization)
6. [常见问题](Troubleshooting)
7. [升级、备份与恢复](Upgrade-and-Recovery)
8. [LAN 发布与高级功能](Advanced-and-LAN)

No empty machine-translated stubs are published as English guides. Browser translation may help, but field names should be checked against the actual LuCI interface.

## Four names to keep separate

- **Verification domain:** the real HTTPS target used to qualify candidate IPs.
- **Proxy node `server` / connection name:** the name the proxy client resolves and connects to.
- **TLS SNI / `servername`:** preserve the correct original certificate/service semantics; do not replace it blindly with a Hosts alias.
- **Hosts alias:** the local mapping key, such as `cf-a.home.arpa`.

A direct IP node `server` is unaffected by Hosts. Writing the Hosts file, passing sampled local DNS, changing the proxy's actual connection, and succeeding on the real service are separate checks. No proxy/DNS combination is claimed to have passed real-device compatibility testing unless a specific release report says so.
