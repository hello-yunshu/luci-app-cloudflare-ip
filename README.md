# luci-app-cloudflare-ip

**简体中文** · [English](README.en.md)

CFI 是运行在 OpenWrt LuCI 中的 Cloudflare IP 优选工具。它从多个候选来源收集地址，通过测速和**真实 HTTPS 验证目标**筛选可用 IP，生成共享优选结果；你可以按需把结果中的前 N 个地址写入指定域名的本机 Hosts，或通过 LAN 接口独立发布给其他工具。

CFI **不是代理软件、DNS 服务器或网络加速保证**。当前 3.1.0 开发线不再主动改写 OpenClash、Mihomo、PassWall、PassWall2、HomeProxy 的节点配置，也不会自动修改这些软件或 MosDNS 的解析设置；测量直连层只读分析本机规则，并在可证明时复用已有身份或 Mark 豁免。代理客户端是否采用 Hosts 地址，取决于它自己的域名解析链路。

[发布版本](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases) · [完整 Wiki](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki) · [配置参考](docs/REFERENCE.md)

> **版本状态**：3.0.0 系列采用 **Hosts Only** 架构，不再写入第三方代理节点。本文对应当前 **3.1.0 RC 开发源码**，继续沿用该边界。软件候选 `8eb9c6f4127fbed787273fa98b214282fee0e204` 的 CI run [`49677621869`](https://github.com/hello-yunshu/luci-app-cloudflare-ip/actions/runs/49677621869) attempt 1 已完成 **34/34** 项并生成 `releaseEligible=true` 的[资格清单](validation/phase3/rc-release-8eb9c6f/qualification.json)（SHA256 `00c5560d773d64f1179e20d76612cd619b8d191ec2b2d61b8f3901d6b4e9bbab`），离线六包 release preflight 与 10 个拒绝场景通过。**这不是已合并 main、已创建 Tag/Release 或已发布到 Yun feed 的正式版本**；文档后续提交可能改变分支头，但不改变已资格验证的源码树。未正式发布前，不要把源码版本号当作可下载的 Release 包。`v3.0.0-2` 及更早版本的发布状态以 [Release 页面](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases) 为准；`v2.7.2-4` 及更早版本的代理节点教程只适用于对应历史版本。

## 核心功能

- IPv4、IPv6 与双栈候选，TCP/HTTP 初筛后进行真实目标 HTTPS 验证。
- 单一共享优选池；Hosts 中每个域名独立请求前 N 个地址，不创建额外测速任务。
- CFI 自有 Hosts 区块、外部同名冲突保护、文件所有权/回滚和 DNS 抽样状态。
- 手动或定时运行、Reuse 当前可信 IP、运行日志、历史与结果快照。
- 可选 Rill 辅助排序、Adaptive Measurement 探测调度和 LAN 结果发布；不安装 Rill Runtime 也能完整使用 Native 优选。
- 测量直连层按 **Native 原生直连 → 已验证的安全 UID/GID Identity → 按需 Mark → unsupported / 待确认** 选择，实际依据是当前候选 scope、防火墙和路由，而不是代理品牌或固定 UID/GID。无需 Mark 时使用标准 CFST/curl；未知规则、待确认范围、部分候选豁免或无法证明的路径不会被当成直连，也不会诱导安装组件。无法建立可信路径时不发布新结果，并保留上一份可信结果。
- Mark 组件 `cloudflare-ip-mark-exec` 是独立可选包，**不是主包硬依赖，不会默认下载或安装**。普通状态轮询不查询软件包；只有点击“获取安装信息”等明确操作，才访问固定的 Yun 签名源。仅在静态 Mark 路径已验证、只缺匹配组件等条件成立时提供安装入口；无匹配包、来源/签名/ABI/架构不符或规则仍未知时只给可信说明。安装不重启代理或路由器、不自动开始完整测速、不提交 UCI 草稿；组件可独立升级/卸载，主包升级不会自动卸载它，卸载后的状态以当前 Native/Identity/Mark 证据为准。
- 身份线索也有边界：OpenClash GID 65534、PassWall 9911、PassWall2 9912 来自相应安装脚本/账户证据和实际规则核对，**不是通用高 UID/GID 白名单，也不保证所有版本、核心或模式**。`root + 非特权 GID` 仍保留 root 能力，不是降权沙箱。已证实的 RC 受控完整产品流程、历史 Mark 结果及未验证范围见 [Proxy Integration](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Proxy-Integration)；不要外推为所有代理、CPU 或公网环境均已支持。设置页显示当前条件，最近一次实际测量单独标为历史证据。

## 安装

从同一个 [Release](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases) 下载与设备架构、OpenWrt 版本匹配的主包、`sha256sums.txt` 和 `qualification.json`。核对发布资产后执行：

```sh
sha256sum -c sha256sums.txt
```

| OpenWrt | 主包格式 | 本地安装示例 |
| --- | --- | --- |
| 24.10.x | `luci-app-cloudflare-ip_*.ipk` | `opkg install ./luci-app-cloudflare-ip_*.ipk` |
| 25.12+ | `luci-app-cloudflare-ip-*.apk` | `apk add --allow-untrusted ./luci-app-cloudflare-ip-*.apk`，或使用已核验签名的 [Yun 软件源](https://github.com/hello-yunshu/yun-openwrt-packages/blob/main/docs/INSTALL.md) |

不要同时安装 IPK 和 APK。以发布页和 `qualification.json` 中列出的实际文件名为准，发布流程通过 [软件包标识脚本](scripts/package_identity.py) 生成文件名。

`uhttpd` 不是硬依赖。只有启用局域网结果发布时，发布器才需要 `uhttpd` 提供 HTTP 服务。优选和 Hosts 更新可以独立运行。Rill 集成已包含在主包中，但 `rill-runtime` 需按 [运行时兼容性](docs/RUNTIME_COMPATIBILITY.md) 单独安装；当前兼容矩阵的 Stable 最低版本以 `rill-runtime-compat.json` 为准（本分支为 **1.5.6**）。

Mark 组件的发布矩阵固定为 **OpenWrt 24.10.8 / x86_64 与 aarch64_cortex-a53 IPK、25.12.6 / x86_64 与 aarch64_cortex-a53 APK**，查询也只使用设备自身精确 release/架构对应的目录，不跨补丁版本或 CPU 名称拼包。四个最终本地构建均已核验包名、版本、架构、provides、依赖、CFST 版本及两份 ABI compat JSON；x86_64 APK 已在隔离 25.12.6 VM 真实安装，CFST/curl 的 `SO_MARK` 预检及公网 HTTPS/TCP 执行通过，x86_64 IPK 已在隔离 24.10.8 HomeProxy VM 安装并回读。aarch64 IPK/APK 的目标机安装与运行仍未验证，交叉编译不等于实际执行。上述四个包的 SHA256 与 `8eb9c6f` / run `49677621869` attempt 1 的 CI 资格资产完全一致（x86 实机证据因此可对应同哈希字节），但 CI 的目标安装/执行字段仍单独保持 `NOT_RUN`。它们尚未创建为正式 Release，也尚未准入 Yun feed；正式下载仍以实际 Release 与同 run 的 `qualification.json` 为准。六包名称、大小和 SHA256 见 [RC 报告](validation/phase3/RC-3.1.0-REPORT.md#3-mark-包矩阵)及 [SHA256SUMS](validation/phase3/rc-release-8eb9c6f/SHA256SUMS)。

仅当 OpenWrt release、架构、包格式和 ABI 均匹配，且 [Yun 签名源](https://github.com/hello-yunshu/yun-openwrt-packages/blob/main/docs/INSTALL.md) 已配置、系统信任有效时，才使用原生包管理器安装固定包名（按系统二选一）。**截至本 RC 证据整理时，线上 Yun feed 尚未发布 `cloudflare-ip-mark-exec`；因此正式 feed 更新前，页面应显示“当前系统暂无匹配组件”和手动说明，而不是可立即安装。** 测试 VM 中使用临时测试密钥/测试源的安装演练不属于生产签名链，也不代表线上一键安装已验收。

```sh
# 24.10 / IPK
opkg update && opkg install cloudflare-ip-mark-exec

# 25.12 / APK
apk update && apk add cloudflare-ip-mark-exec
```

不要加 `--force-depends`、`--allow-untrusted` 或其他强制忽略架构/签名的参数，也不要改成任意 URL、文件路径或第三方包。源未配置、信任无效或没有匹配包时，请保留手动诊断，不要强行安装。组件独立升级/卸载：IPK 使用 `opkg upgrade` / `opkg remove`，APK 使用 `apk upgrade` / `apk del`，命令中仍只指定固定包名。主包升级不自动卸载组件，卸载后重新检查当前路径，可能回到 Native/Identity，也可能仍需要组件或显示 unsupported。详见 [代理配合](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Proxy-Integration#106-mark-组件安装升级与卸载)。

升级前备份 `/etc/config/cf_ip`、`/etc/cf_ip` 与 `/etc/hosts`，不要用会清除配置的强制重装参数。`3.0.0-r1 → 3.0.0-r2` 保留现有 3.x 配置与结果；从 2.x 升级仍会执行一次性架构迁移并可能暂停自动优选，需按概览提示确认。从旧 APK 第一次升级到带新提交 hook 的版本前，先按 [回滚与恢复](docs/ROLLBACK_AND_RECOVERY.md) 停止旧运行并检查未决 `txn-*`。首次旧 APK 不会获得新 hook 的追溯保护。

## 快速开始

1. 打开 LuCI **服务 → Cloudflare IP 优选**，在概览/诊断入口确认或安装与设备匹配的 CloudflareSpeedTest（CFST）。
2. 在 **基本设置** 填写至少一个**真实验证域名**，例如你实际使用且可访问的 HTTPS 域名，只填主机名，不带 `https://` 或路径。它不是 Hosts 别名，也不会再从代理软件自动读取。
3. 先关闭定时服务，手动执行一次优选，等待真实 HTTPS 复验完成。查看结果数量、日志和可信快照；候选全部失败时不要先改 Hosts。
4. 全新安装默认开启 **Hosts 映射**，初始列表为空。升级保留原有开关，不会因为界面迁移自动开启已关闭的 Hosts。启用、停用和状态都在 **Hosts 页顶部的 Hosts 映射卡片**完成；停用只移除 CFI 托管的映射，域名配置会保留。需要本机映射时，在同一页添加别名并设置各自的 IP 数量，保存并应用。需要重新应用已有结果时，可展开 **手动同步**，不会启动测速。
5. 在 Hosts 页分别核对顶部卡片的“映射状态”“本地 DNS 抽样”，以及“客户端/代理实际连接”。`nslookup` 成功只代表被查询的 DNS 应答，不证明代理或其他客户端使用了该地址。
6. 确认连接与回退方式符合预期后，再在 **基本设置** 启用 **启用定时优选** 和运行周期。Hosts 可以保持关闭，此时 CFI 仍可独立优选并保存结果；LAN 发布也不是必需步骤。定时优选、Hosts 映射和 LAN 发布是三个独立功能。

代理节点如何使用 Hosts 别名、何时应设置 `servername`、为什么 fake-IP/MosDNS/代理内部解析可能绕过系统 Hosts，请阅读 [代理配合](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Proxy-Integration)。

## Wiki 导航

- [安装与快速开始](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Getting-Started)
- [Hosts 域名绑定与 DNS](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Hosts-and-DNS)
- [OpenClash / Mihomo / PassWall / HomeProxy 配合](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Proxy-Integration)
- [测速参数与推荐调整](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Test-Settings)
- [Native / Rill / Adaptive / Reuse](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Intelligent-Optimization)
- [常见问题与排障](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Troubleshooting)
- [升级、备份与恢复](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Upgrade-and-Recovery)
- [LAN 发布与高级功能](https://github.com/hello-yunshu/luci-app-cloudflare-ip/wiki/Advanced-and-LAN)

仓库内也保留可审阅的 [Wiki Markdown 源文件](docs/wiki/)。历史 OpenClash/PassWall 专属内容仅适用于 v2.x 对应旧版本；当前 3.x 的代理配合只通过 Hosts 别名，不恢复旧节点写入。

## 依赖与许可

- 测速核心：[CloudflareSpeedTest](https://github.com/XIU2/CloudflareSpeedTest)，按其自身许可与发布条款使用。
- 项目许可：[GPL-3.0](LICENSE)。
- LAN 结果协议：[LAN_RESULT_PROTOCOL.md](docs/LAN_RESULT_PROTOCOL.md)。
- 技术配置参考：[REFERENCE.md](docs/REFERENCE.md)。
