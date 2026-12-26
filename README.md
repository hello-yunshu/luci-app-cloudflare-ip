# Cloudflare IP 优选 · OpenWrt LuCI

<!-- release-version:start -->
当前版本：[v3.2.1-8](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/tag/v3.2.1-8)
<!-- release-version:end -->

[使用指南](docs/wiki/Home.md) · [故障排查](docs/wiki/Troubleshooting.md) · [English](README.en.md)

CFI 在路由器上筛选 Cloudflare IP，再用你指定的网站做 HTTPS 验证。只想找出可用地址，跑一次手动测速就够了。希望设备自动使用结果，可以把优选 IP 绑定到本地域名。

## 安装

先[配置 Yun 签名软件源](https://github.com/hello-yunshu/yun-openwrt-packages/blob/main/docs/INSTALL.md)，确认支持你的固件版本和架构。按设备上的包管理器选择一行。

| OpenWrt | 安装主包 |
| --- | --- |
| 24.10 · opkg | `opkg update && opkg install luci-app-cloudflare-ip` |
| 25.12 · apk | `apk update && apk add luci-app-cloudflare-ip` |

也可从[发布页](../../releases)下载主包。主包硬依赖 `cloudflare-ip-mark-exec`，手动下载时请从同一 Release 下载同版本、同 release 的配套 Mark 包并一并安装；日常安装优先使用上面的 Yun 签名源，源会自动解析依赖并校验签名。发布页资产未使用 Yun 源签名密钥签名，直接 `apk add` 会遇到 `UNTRUSTED signature`，手动安装前请按下方方式核对 SHA-256。不要同时安装 IPK 和 APK。升级时：24.10 执行 `opkg update && opkg upgrade luci-app-cloudflare-ip cloudflare-ip-mark-exec`；25.12 执行 `apk update && apk upgrade`（或 `apk add --upgrade luci-app-cloudflare-ip cloudflare-ip-mark-exec`）。升级前先[备份配置和 Hosts](docs/wiki/Upgrade-and-Recovery.md)。

`jq` 过渡依赖：从 r6 起直到下一个 0.1 升级版本之前的 0.0.x 补丁版本，主包会保留 `jq` 依赖，用于兼容 r4 及更早版本的旧卸载脚本；这些旧脚本在升级时仍需要 `jq`，而 opkg 可能先清理自动安装的 `jq` 导致升级失败。CFI 运行时本身已不调用 `jq`；该依赖将在下一个 0.1 版本移除（届时 r4 及更早版本请先升级到 r6 再升级，或不再直接升级到最新版）。

<!-- release-download:start -->
- [Release 页面](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/tag/v3.2.1-8)
- IPK：[luci-app-cloudflare-ip_3.2.1-r8_all.ipk](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/download/v3.2.1-8/luci-app-cloudflare-ip_3.2.1-r8_all.ipk)
- APK：[luci-app-cloudflare-ip-3.2.1-r8.apk](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/download/v3.2.1-8/luci-app-cloudflare-ip-3.2.1-r8.apk)
- 校验：[sha256sums.txt](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/download/v3.2.1-8/sha256sums.txt)
- 资格证据：[qualification.json](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/download/v3.2.1-8/qualification.json)
<!-- release-download:end -->

## 第一次测速

1. 打开 LuCI **服务 → Cloudflare IP 优选**，按概览提示检查测速工具 CFST。
2. 在 **基本设置** 填写你实际使用、通过 Cloudflare 提供服务的 HTTPS 域名。只填主机名，不带协议或路径。首次先填一个，多个目标须全部通过。
3. 保存并应用，回到 **概览 → 立即测速**。核对本次运行时间和通过验证的地址数，避免把上次保留的结果当成本次结果。
4. 手动测速成功后，再按需启用定时优选、Hosts 映射或局域网发布。三个开关相互独立。

### IP 池自动刷新

启用定时优选后，CFI 根据测速计划选择每 5 分钟一次的维护时间，同时检查 Rill 反馈和来源缓存。只有到期的来源才会联网刷新。DustinWin 每 12 小时检查一次，其他远程来源默认每 6 小时检查一次，手动刷新可提前拉取。刷新失败后，后台约 1 小时后重试，校验通过的旧列表最多保留 7 天。测速占用写锁时，维护任务顺延。测速请求在维护期间到达时，维护任务会处理完当前一条反馈或一个来源再让出写锁。定时测速最多等待 5 分钟，页面手动测速最多等待 3 秒，仍忙时可稍后重试。来源页显示预计的下一次刷新时间。

## 怎样使用结果

| 你的目标 | 下一步 |
| --- | --- |
| 给一个域名分配多个 IP | [在 Hosts 页添加映射，设置每个域名取前几个地址](docs/wiki/Hosts-and-DNS.md) |
| 让 OpenClash、PassWall 或 HomeProxy 使用优选 IP | [用备用节点验证地址、SNI 和实际连接](docs/wiki/Proxy-Integration.md) |
| 配置 HTTP/WS/gRPC/TLS/TCP 多目标验证、DNS Anchor 与自动检测 | [通用验证目标](docs/GENERIC_VALIDATION_TARGETS.md) |
| 排查测速绕过代理失败 | [检查当前候选范围和 Mark 组件状态](docs/wiki/Proxy-Integration.md#106-mark-组件安装升级与卸载) |
| 缩短测速时间或了解为何复用了旧 IP | [测速参数](docs/wiki/Test-Settings.md) · [复用与 Rill](docs/wiki/Intelligent-Optimization.md) |
| 让局域网工具读取结果 | [局域网发布](docs/wiki/Advanced-and-LAN.md) |

**Hosts 已写入，代理仍连旧 IP？** 3.x 只维护本机 Hosts，不改写代理节点。若节点地址写的是固定 IP，Hosts 不会生效。若使用域名，检查代理的 DNS、缓存和现有连接。路由器 DNS 返回正确地址后，还要核对代理新连接的目标 IP。

**主包和 Mark 依赖怎么装？** `cloudflare-ip-mark-exec` 是 `luci-app-cloudflare-ip` 的默认硬依赖，安装主包时会由包管理器一并安装同版本、同 release 的配套 Mark 包（`cfip-mark-curl` 与 `cfst-mark` 随包提供）。安装成功只表示具备运行前提，Mark 模式仍会在运行时执行 ABI、预检和路径证据门禁，缺失或不匹配时 fail-closed；安装 Mark 不等于直连证明通过。Native 和 Identity 仍可独立使用。Rill 是可选的候选辅助工具，`rill-runtime-manager` 不会再随主包自动安装。`uhttpd` 不是硬依赖，启用 LAN 发布时才需要它提供 HTTP 服务。

**Rill 自动模式会做什么？** 选一次「自动」即可：CFI 自行完成初始学习、资格评估、参与排序和持续评估；性能下降、资源紧张或证据过期时退回原生排序，条件恢复后再自动参与。主页面只显示五种状态：正在学习、智能选址已生效、暂时使用原生选址、正在自动恢复、需要处理。有效反馈只统计 Runtime 明确接受且成功归因的样本；拒绝、过期（`expired`）、被屏蔽（`censored`）、归因失败和运行错误分别计数，细节在高级诊断。模型代次、探索比例、窗口大小等技术参数无需调整。

<details>
<summary>手动下载与文件校验</summary>

主包文件名为 `luci-app-cloudflare-ip_*.ipk` 或 `luci-app-cloudflare-ip-*.apk`。对照同一版本的 `qualification.json`、`sha256sums.txt` 核对文件名和 SHA-256。校验和用于检查文件完整性。遇到信任或架构错误时，先检查软件源、公钥和系统版本，保留签名验证。发布页的 APK 是未签名构建，不能通过系统 `apk` 的信任校验；希望受信安装时请使用 Yun 签名软件源（源内包由发布签名密钥签名并可被 25.12 公钥验证）。文件名由 [软件包标识脚本](scripts/package_identity.py) 生成。

</details>

[配置参考](docs/REFERENCE.md) · [CloudflareSpeedTest](https://github.com/XIU2/CloudflareSpeedTest) · [GPL-3.0](LICENSE)
