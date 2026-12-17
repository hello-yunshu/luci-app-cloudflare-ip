# luci-app-cloudflare-ip

[简体中文](README.md) · **English**

CFI is a Cloudflare IP optimization app for OpenWrt LuCI. It collects candidates, benchmarks them, verifies reachability through **real HTTPS validation targets**, and produces one shared ranked result. You can optionally map the first N addresses to selected domain names in the local Hosts file or publish the result independently to other LAN tools.

CFI is **not a proxy, DNS server, or guarantee of faster networking**. The current 3.1.0 development line no longer rewrites node settings in OpenClash, Mihomo, PassWall, PassWall2, or HomeProxy, and does not reconfigure their resolver chains or MosDNS; the measurement direct-path layer only reads local rules and reuses existing identity or Mark exemptions when they can be proven. Whether a proxy client uses a Hosts entry depends on its own name-resolution path.

[Releases](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases) · [Wiki](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki) · [Configuration reference](docs/REFERENCE.md)

> **Version status:** the 3.0.0 line uses **Hosts Only** and no longer writes third-party proxy nodes. This tree is the **3.1.0 RC development source** and keeps that boundary. Software candidate `8eb9c6f4127fbed787273fa98b214282fee0e204`, CI run [`49677621869`](https://github.com/hello-yunshu/luci-app-cloudflare-ip/actions/runs/49677621869) attempt 1, completed **34/34** jobs and produced a `releaseEligible=true` [qualification manifest](validation/phase3/rc-release-8eb9c6f/qualification.json) (SHA256 `00c5560d773d64f1179e20d76612cd619b8d191ec2b2d61b8f3901d6b4e9bbab`). Offline six-package release preflight and 10 rejection cases passed. **This is not a merged main commit, a created Tag/Release, or a Yun-feed publication.** Later documentation commits may advance the branch head without changing the qualified source tree. Before formal publication, do not treat the source version as a downloadable Release. Check the [Release page](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases) for `v3.0.0-2` and earlier releases. Proxy-node guides for `v2.7.2-4` and earlier apply only to those historical versions.

## Highlights

- IPv4, IPv6 and dual-stack candidates, with TCP/HTTP screening followed by real HTTPS target verification.
- One shared result pool; each Hosts domain independently requests its own leading N addresses without creating another benchmark job.
- A CFI-owned Hosts block, external-conflict protection, ownership/rollback evidence and sampled DNS status.
- Manual or scheduled runs, trusted-IP Reuse, logs, history and durable result snapshots.
- Optional Rill-assisted ranking, Adaptive Measurement scheduling and LAN publishing. Native optimization works without installing a Rill Runtime.
- The measurement direct path selects **Native → proven safe UID/GID Identity → on-demand Mark → unsupported / pending confirmation**, based on the actual candidate scope, firewall and routes rather than proxy brand or fixed IDs. Standard CFST/curl are used whenever Mark is unnecessary. Unknown rules, pending scope, partial exemptions and unproven paths are not treated as direct access and do not trigger an installation prompt. If no trustworthy path can be established, no new result is published and the previous trusted result is retained.
- `cloudflare-ip-mark-exec` is a separate optional package, **not a hard main-package dependency and not downloaded or installed by default**. Ordinary status polling does not query package metadata; only an explicit action such as “Get installation information” contacts the fixed signed Yun feed. Installation is offered only when the static Mark path is verified and a matching component is the missing condition. Unknown rules, no matching package, or source/signature/ABI/architecture mismatches lead to trusted manual guidance rather than an install prompt. Installation does not restart the proxy or router, start a full benchmark automatically, or submit UCI drafts. The component is upgraded and removed independently; a main-package upgrade does not automatically remove it, and post-removal state follows the current Native/Identity/Mark evidence.
- The identity values are limited clues, not a universal high-UID/GID allowlist: OpenClash GID 65534, PassWall 9911 and PassWall2 9912 come from the corresponding installer/account evidence and observed rules. They are **not guaranteed across every version, core or mode**. `root + an unprivileged GID` retains root capabilities and is not a privilege-dropping sandbox. See [Proxy Integration](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Proxy-Integration) for the controlled RC full-product runs, historical Mark evidence and unverified boundaries; do not extrapolate them to every proxy, CPU or public network. Settings shows current conditions, with the last actual run kept as separately labelled historical evidence.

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

The Mark release matrix is fixed to **OpenWrt 24.10.8 / x86_64 and aarch64_cortex-a53 IPK, and 25.12.6 / x86_64 and aarch64_cortex-a53 APK**. Lookup uses the device's exact release and architecture directory; it never substitutes another patch release or CPU name. All four final local builds passed package-name/version/architecture/provides/dependency/CFST-version and dual ABI-manifest checks. The x86_64 APK was really installed on an isolated 25.12.6 VM and passed CFST/curl `SO_MARK` preflight plus public HTTPS/TCP execution; the x86_64 IPK was installed and read back on an isolated 24.10.8 HomeProxy VM. Target installation and execution of both aarch64 IPK/APK packages remain unverified; cross-compilation is not runtime evidence. All four SHA-256 values are identical to the CI-qualified assets for `8eb9c6f` / run `49677621869` attempt 1, so the x86 runtime checks correspond to the same byte hashes; the CI target-installation/execution fields still separately remain `NOT_RUN`. No formal Release has been created and the packages are not yet admitted to the Yun feed; actual downloads remain subject to the future Release and its same-run `qualification.json`. See the [RC report](validation/phase3/RC-3.1.0-REPORT.md#3-mark-包矩阵) and [SHA256SUMS](validation/phase3/rc-release-8eb9c6f/SHA256SUMS) for all six package names, sizes and digests.

Use the native package manager with the fixed package name only when the OpenWrt release, architecture, format and ABI all match, the [signed Yun feed](https://github.com/hello-yunshu/yun-openwrt-packages/blob/main/docs/INSTALL.md) is configured, and system trust is valid. **At the time of this RC evidence update, `cloudflare-ip-mark-exec` is not yet published in the live Yun feed. Until that feed is updated, the correct UI result is “no matching component for this system” plus manual guidance, not an immediately installable offer.** Installation drills using temporary test keys/feeds are not the production signing chain or evidence of a live one-click release. Choose one command family for your system:

```sh
# 24.10 / IPK
opkg update && opkg install cloudflare-ip-mark-exec

# 25.12 / APK
apk update && apk add cloudflare-ip-mark-exec
```

Do not add `--force-depends`, `--allow-untrusted`, or other architecture/signature bypass options, and do not substitute an arbitrary URL, local path or third-party package. If the feed is unconfigured, trust is invalid or no matching package exists, keep the manual diagnostics rather than forcing installation. The component is upgraded/removed independently: use `opkg upgrade` / `opkg remove` for IPK or `apk upgrade` / `apk del` for APK, still with only the fixed package name. A main-package upgrade does not automatically remove it. After removal, recheck the current path: CFI may return to Native/Identity, still require the component, or report unsupported. See [Proxy integration](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Proxy-Integration#106-mark-组件安装升级与卸载).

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
