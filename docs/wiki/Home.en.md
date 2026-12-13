# CFI Wiki — English start

[简体中文首页](Home)

> **Release status:** the 3.0.0 line is **Hosts Only**. This documentation covers current 3.x source and the `3.0.0-r2` fixes; check the Release and qualification pages for actual publication/validation status. `v2.7.2-4` and earlier proxy-node guides are historical and do not describe 3.x behavior.

CFI benchmarks Cloudflare IPs on OpenWrt and verifies them against real HTTPS targets. It can map the leading addresses of one shared ranked pool to names in the local Hosts file, or publish results independently over LAN. It is not a proxy, DNS server, load balancer, or speed guarantee.

## Read in English

- [Installation and quick start](../../README.en.md) — repository guide and package formats.
- [Configuration reference](REFERENCE.md) — technical reference, currently Chinese.
- [Runtime compatibility](RUNTIME_COMPATIBILITY.md) — Stable Rill Runtime and legacy Preview conflicts.
- [LAN result protocol](LAN_RESULT_PROTOCOL.md).
- [Rollback and recovery](ROLLBACK_AND_RECOVERY.md) — includes independent first-old-APK preflight.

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
