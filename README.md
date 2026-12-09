# luci-app-cloudflare-ip

**简体中文** · [English](README.en.md)

在 OpenWrt LuCI 中测速、验证并优选 Cloudflare IP，可将结果应用到 PassWall、PassWall2、OpenClash 或 HomeProxy 节点。

[发布版本](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases) · [配置与排错](docs/REFERENCE.md)

## 主要功能

- 支持 IPv4、IPv6 和双栈测速，按目标域名验证候选 IP。
- 支持手动与定时运行、多域名匹配、运行日志和历史记录。
- 节点更新有备份与事务回滚（PassWall、OpenClash）。内置 Native 优选，可选 Rill 辅助排序和 LAN 结果发布。

## 安装

从同一个 [Release](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases) 下载主包和 `sha256sums.txt`，核对 `qualification.json` 中的发布资产与目标，并用 `sha256sum -c sha256sums.txt` 校验下载。源码包身份可用 `python3 scripts/package_identity.py` 查询。

| OpenWrt | 主包 | 安装 |
| --- | --- | --- |
| 24.10.x | `luci-app-cloudflare-ip_*.ipk` | `opkg install ./luci-app-cloudflare-ip_*.ipk` |
| 25.12+ | `luci-app-cloudflare-ip-*.apk` | [Yun 签名软件源](https://github.com/hello-yunshu/yun-openwrt-packages/blob/main/docs/INSTALL.md) · `apk add luci-app-cloudflare-ip` |

不要同时安装 IPK 和 APK。主包已包含 Rill 集成，`rill-runtime` 按需单独安装。`uhttpd` 不是硬依赖，仅 LAN 结果发布功能需要它。

## 快速开始

1. 打开 LuCI **服务 → Cloudflare IP 优选**，安装或检查 CloudflareSpeedTest。
2. 在基本设置中填写 **真实验证域名**（`main.validation_domains`）。这是每个候选 IP 必须通过 HTTPS 验证的目标，不是 Hosts 别名，也不再从 PassWall/OpenClash 等第三方配置自动读取。
3. 如需让本机 DNS 使用优选地址，在 Hosts 页配置别名及每个域名请求的 IP 数量。Hosts 别名可以与验证目标不同；CFI 只修改 `# BEGIN/END CFI MANAGED HOSTS` 之间的自有记录。
4. 手动运行一次，检查测速、真实目标验证、结果快照与 Hosts 应用状态，再开启定时运行。旧代理模式升级后会暂停自动优选；请自行确认节点连接域名和验证目标后再显式启用，CFI 不会修改第三方代理配置。

## 文档

- [配置与排错](docs/REFERENCE.md)
- [运行时兼容性](docs/RUNTIME_COMPATIBILITY.md) · [OpenClash YAML 支持](docs/OPENCLASH_YAML_SUPPORT.md)
- [真实设备验证](docs/REAL_DEVICE_VALIDATION.md) · [回滚与恢复](docs/ROLLBACK_AND_RECOVERY.md)

## 许可证

[GPL-3.0](LICENSE)。测速由 [CloudflareSpeedTest](https://github.com/XIU2/CloudflareSpeedTest) 提供。
