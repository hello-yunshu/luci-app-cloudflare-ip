# 安装与第一次测速

适用版本为 [3.1.0](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/tag/v3.1.0-1)。已装好主包可直接跳到[填写验证域名](#2-填写验证域名)。从旧版升级请先看[备份和迁移说明](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Upgrade-and-Recovery.md)。

## 1. 按 OpenWrt 版本选安装包

先在 LuCI 查看固件版本和架构，按[Yun 签名软件源安装说明](https://github.com/hello-yunshu/yun-openwrt-packages/blob/main/docs/INSTALL.md)配置匹配的签名源。用 SSH 登录路由器，按包管理器选择一行。

| 系统 | 安装命令 |
| --- | --- |
| OpenWrt 24.10 · IPK | `opkg update && opkg install luci-app-cloudflare-ip` |
| OpenWrt 25.12 · APK | `apk update && apk add luci-app-cloudflare-ip` |

如需手动下载，请从[同一版本的发布页](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/tag/v3.1.0-1)核对主包、`qualification.json` 和 `sha256sums.txt`。主包名为 `luci-app-cloudflare-ip`。不要混用 IPK 和 APK。找不到包时先检查固件、架构、索引更新和公钥，不要关闭签名检查。

安装后刷新浏览器，打开 **服务 → Cloudflare IP 优选**。

CFST 是插件调用的测速工具。按页面概览/诊断入口安装或选择与设备匹配的版本；下载失败时先检查设备时间、DNS、CA 和网络。Rill 运行环境不是必需依赖。

`cloudflare-ip-mark-exec` 是主包的默认硬依赖，随主包一并安装；Native 或安全 UID/GID Identity 可用时不会使用 Mark。组件已安装时设置页显示已安装/版本/预检状态，不显示可选安装按钮；只有缺失、损坏或不兼容时才给出真实修复提示。运行时仍会执行 ABI、预检和路径证据门禁，缺失或不匹配时 fail-closed；安装 Mark 不等于直连证明通过。修复时核对 OpenWrt release、架构、格式和签名/ABI，不要使用 `--force-depends`、`--allow-untrusted` 或任意 URL 包。详见 [Mark 组件安装、升级与卸载](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md#106-mark-组件安装升级与卸载)。

## 2. 填写验证域名

打开 **设置** 页，找到 **验证域名**。从一个你实际使用、可通过 HTTPS 访问的 Cloudflare 站点开始。打开这个站点，例如浏览器地址栏显示 `https://www.cloudflare.com/learning/` 时，域名部分是 `www.cloudflare.com`。请按你实际访问的站点填写，每条只写一个域名。

CFI 会用这个站点检查候选地址能否建立 HTTPS 连接。填多个域名时，每个候选都要通过所有目标的验证。这里填真实站点的域名，本地 Hosts 别名留到需要使用优选 IP 时再添加。

## 3. 运行一次，确认有可用 IP

1. 保持 **启用定时优选** 关闭，保存并应用设置。
2. 回到 **概览**，点击 **立即测速**。
3. 等运行结束，查看本次结果是否列出了通过验证的优选 IP。如果只选出部分地址，查看数量不足提示。如果结果区仍显示上一次的地址，再看本次状态和日志确认是否生成了新结果。

**只想拿到可用 IP？** 看到本次通过验证的结果就可以了。Hosts、LAN 发布和 Rill 都可以按需再配置。

如果提示缺少 CFST、没有合格 IP 或 HTTPS 超时，先按页面提示检查，再查看[故障排查](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Troubleshooting.md)。验证失败时，优先检查验证域名、路由器时间、DNS 和网络。

## 4. 按需使用优选 IP

如果想让路由器把某个本地域名解析到优选 IP，按 [Hosts 绑定与 DNS](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Hosts-and-DNS.md#第一次绑定) 添加第一条绑定，并验证实际解析结果。想让 OpenClash、PassWall 或 HomeProxy 使用这些 IP 时，再按 [代理软件配合](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md) 用备用节点验证实际连接。

## 5. 按需开启定时运行

确认手动测速成功，并检查了你准备使用的绑定或连接后，回到 **基本设置**，勾选 **启用定时优选**，选择 **运行计划**，保存并应用。默认间隔为 6 小时，可以先沿用默认值。

**启用定时优选** 只控制自动优选计划。关闭后仍可手动测速；Hosts 映射和 LAN 结果发布不会因此停止，它们的开关分别在各自页面。

从旧模式升级后若发现定时服务暂停，请先完成[升级后的检查](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Upgrade-and-Recovery.md)。如果定时运行没有重新测速，先看本次是否[复用了现有 IP](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Intelligent-Optimization.md)。
