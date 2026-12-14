# luci-app-cloudflare-ip

[简体中文](README.md) · **English**

CFI is a Cloudflare IP optimization app for OpenWrt LuCI. It collects candidates, benchmarks them, verifies reachability through **real HTTPS validation targets**, and produces one shared ranked result. You can optionally map the first N addresses to selected domain names in the local Hosts file or publish the result independently to other LAN tools.

CFI is **not a proxy, DNS server, or guarantee of faster networking**. The current 3.1.0 development line no longer rewrites node settings in OpenClash, Mihomo, PassWall, PassWall2, or HomeProxy, and does not reconfigure their resolver chains or MosDNS; the measurement direct-path layer only reads local rules and reuses existing identity or Mark exemptions when they can be proven. Whether a proxy client uses a Hosts entry depends on its own name-resolution path.

[Releases](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases) · [Wiki](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki) · [Configuration reference](docs/REFERENCE.md)

> **Version status:** the 3.0.0 line uses **Hosts Only** and no longer writes third-party proxy nodes. This source tree corresponds to `3.0.0-r2`; check the [Release page](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases) and qualification manifest for whether `v3.0.0-2` is actually published and qualified. Before publication, do not treat the source version as an installable release. Proxy-node guides for `v2.7.2-4` and earlier apply only to those historical versions.

## Highlights

- IPv4, IPv6 and dual-stack candidates, with TCP/HTTP screening followed by real HTTPS target verification.
- One shared result pool; each Hosts domain independently requests its own leading N addresses without creating another benchmark job.
- A CFI-owned Hosts block, external-conflict protection, ownership/rollback evidence and sampled DNS status.
- Manual or scheduled runs, trusted-IP Reuse, logs, history and durable result snapshots.
- Optional Rill-assisted ranking, Adaptive Measurement scheduling and LAN publishing. Native optimization works without installing a Rill Runtime.
- The measurement direct-path layer reuses provable process-identity or Mark exemptions already present in the router firewall, so CFI does not need to stop or rewrite OpenClash, PassWall, HomeProxy or other proxies. Unknown rules, negated destinations and partial candidate exemptions are treated conservatively; when no trustworthy direct path can be proven, the run stops and keeps the previous results. Mark execution requires the separate architecture-specific `cloudflare-ip-mark-exec` package; without it or with insufficient routing evidence it remains unsupported. Real proxy coverage is limited to the versions and representative modes listed in the verification report (see [Proxy Integration](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Proxy-Integration)). The Settings page shows the current condition, while the last measurement run is kept as separately labelled evidence.

## Installation

Download the main package matching your OpenWrt version and architecture together with `sha256sums.txt` and `qualification.json` from the same [release](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases). Verify the published assets, then run:

```sh
sha256sum -c sha256sums.txt
```

| OpenWrt | Package format | Local installation example |
| --- | --- | --- |
| 24.10.x | `luci-app-cloudflare-ip_*.ipk` | `opkg install ./luci-app-cloudflare-ip_*.ipk` |
| 25.12+ | `luci-app-cloudflare-ip-*.apk` | `apk add --allow-untrusted ./luci-app-cloudflare-ip-*.apk`, or use the verified [Yun package feed](https://github.com/hello-yunshu/yun-openwrt-packages/blob/main/docs/INSTALL.md) |

Do not install both IPK and APK packages. Use the exact filenames listed on the release page and in `qualification.json`. The release workflow derives the names from the [package identity script](scripts/package_identity.py).

`uhttpd` is only required when LAN result publishing is enabled. The optimizer and Hosts updates run independently. Rill integration is included in the main package, and `rill-runtime` is an optional separate install. The current compatibility matrix requires the Stable channel and the minimum version in `rill-runtime-compat.json` (**1.5.6** on this branch). See [runtime compatibility](docs/RUNTIME_COMPATIBILITY.md).

Back up `/etc/config/cf_ip`, `/etc/cf_ip` and `/etc/hosts` before upgrading, and do not use force-reinstall options that erase configuration. `3.0.0-r1 → 3.0.0-r2` preserves existing 3.x configuration and results; upgrades from 2.x still perform the one-time architecture migration and may pause scheduling until confirmed from the overview. Before the first APK upgrade to a release containing the new commit hook, stop old CFI normally and check for unresolved `txn-*` journals as described in [rollback and recovery](docs/ROLLBACK_AND_RECOVERY.md). The first old APK does not receive retroactive protection from that hook.

## Quick start

1. Open LuCI **Services → Cloudflare IP Optimization** and install or check the architecture-matched CloudflareSpeedTest (CFST) from the overview/diagnostics entry.
2. In **Basic Settings**, enter at least one real **verification domain**: an HTTPS hostname you actually use and can reach, without `https://` or a path. This is not a Hosts alias and is no longer imported from proxy software.
3. Keep the scheduled service disabled while you manually run one optimization. Wait for authoritative HTTPS revalidation, then inspect the candidate count, log and trusted snapshot. Do not proceed to Hosts changes if every candidate failed.
4. Fresh installs enable **Hosts mappings** with an empty list. Upgrades preserve the existing switch; moving the UI never re-enables Hosts that was deliberately disabled. The **Hosts mappings card at the top of the Hosts page** now owns enabling, disabling and status. Disabling only removes CFI-managed mappings and keeps the configured domains. Add aliases and an IP count for each on the same page, then save and apply. Expand **Manual synchronization** to reapply the current result without starting a speed test.
5. Check the card's mapping state, sampled local DNS, and the client/proxy connection separately. A successful `nslookup` only proves that the queried resolver answered; it does not prove that a proxy or another client used that address.
6. Enable **Enable scheduled optimization** and scheduling in **Basic Settings** only after the connection and rollback path are understood. Hosts can remain disabled while CFI optimizes and saves results independently. LAN publishing is optional. Scheduling, Hosts mappings and LAN publishing are three independent features.

For proxy node `server` names, TLS `servername`, fake-IP, MosDNS and resolver-cache behavior, read [Proxy integration](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Proxy-Integration).

## Wiki navigation

- [Installation and quick start](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Getting-Started)
- [Hosts bindings and DNS](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Hosts-and-DNS)
- [OpenClash / Mihomo / PassWall / HomeProxy](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Proxy-Integration)
- [Test settings and conservative tuning](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Test-Settings)
- [Native / Rill / Adaptive / Reuse](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Intelligent-Optimization)
- [Troubleshooting](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Troubleshooting)
- [Upgrade, backup and recovery](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Upgrade-and-Recovery)
- [LAN publishing and advanced features](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Advanced-and-LAN)

Reviewable [Wiki Markdown sources](docs/wiki/) are versioned in this repository. Historical OpenClash/PassWall guides apply to their corresponding legacy releases and are not current Hosts Only procedures.

## Dependencies and license

- Speed-test core: [CloudflareSpeedTest](https://github.com/XIU2/CloudflareSpeedTest), subject to its own license and release terms.
- Project license: [GPL-3.0](LICENSE).
- LAN result protocol: [LAN_RESULT_PROTOCOL.md](docs/LAN_RESULT_PROTOCOL.md).
- Technical reference: [REFERENCE.md](docs/REFERENCE.md).
