# 安装与第一次测速

这篇指南适用于 Hosts Only 开发包。若你使用正式发布包，请先从[首页确认版本](Home#先选对教程)。从旧版升级的用户先看[升级、备份与恢复](Upgrade-and-Recovery)。

已经能打开路由器后台的 **服务 → Cloudflare IP 优选**？直接从[填写验证域名](#2-填写验证域名)开始。

## 1. 按 OpenWrt 版本选安装包

先在路由器后台查看 OpenWrt 版本，再到发布页面找对应格式：

| OpenWrt 版本 | 安装包格式 |
| --- | --- |
| 24.10.x | `.ipk` |
| 25.12 或更新 | `.apk` |

以下是通过终端校验和安装的步骤。

1. 打开 [Releases](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases)，确认该版本是否明确包含 Hosts Only 功能。不要把开发分支源码当作已发布 APK/IPK。
2. 24.10.x 通常使用 `all` 架构的 IPK；25.12+ 使用 APK。仍要以 Release 资产名、`qualification.json` 和你的 OpenWrt 版本/架构为准。
3. 下载同一 Release 的主包、`sha256sums.txt` 和 `qualification.json`，按 Release 说明核对资产和哈希：

   ```sh
   sha256sum -c sha256sums.txt
   ```

4. 本地安装示例（把文件名换成实际下载文件）：

   ```sh
   # OpenWrt 24.10.x / IPK
   opkg install ./luci-app-cloudflare-ip_*.ipk

   # OpenWrt 25.12+ / APK；已验证签名的软件源可使用 apk add luci-app-cloudflare-ip
   apk add --allow-untrusted ./luci-app-cloudflare-ip-*.apk
   ```

   `--allow-untrusted` 只跳过签名信任，不证明包来源；使用它之前必须独立核对可信 SHA-256。不要混装 IPK 与 APK。

5. 安装后打开 LuCI **服务 → Cloudflare IP 优选**。如果菜单未出现，先刷新浏览器；需要时由管理员检查 rpcd，而不是重启整台路由器。

CFST 是独立测速核心。按页面概览/诊断入口安装或选择与设备匹配的版本；下载失败时先检查设备时间、DNS、CA 和网络。Rill Runtime 不是必需依赖。

## 2. 填写验证域名

进入 **基本设置 → 验证域名**（Verification Domains）。从一个你实际使用、可通过 HTTPS 访问的 Cloudflare 站点开始。打开这个站点，把地址栏里 `https://` 后、第一个斜杠前的主机名填进去。只填主机名，省略协议、端口和路径。

CFI 会用这个站点检查候选地址能否建立 HTTPS 连接。填多个域名时，每个候选都要通过所有目标的验证。这里填真实站点的域名，本地 Hosts 别名留到需要使用优选 IP 时再添加。

## 3. 运行一次，确认有可用 IP

1. 保持 **启用服务** 关闭，保存并应用设置。
2. 回到 **概览**，点击 **立即测速**（Run Speed Test）。
3. 等运行结束，查看本次结果是否列出了通过验证的优选 IP。如果只选出部分地址，查看数量不足提示。如果结果区仍显示上一次的地址，再看本次状态和日志确认是否生成了新结果。

**只想拿到可用 IP？** 看到本次通过验证的结果就可以了。Hosts、LAN 发布和 Rill 都可以按需再配置。

如果提示缺少 CFST、没有合格 IP 或 HTTPS 超时，先按页面提示检查，再查看[故障排查](Troubleshooting)。验证失败时，优先检查验证域名、路由器时间、DNS 和网络。

## 4. 按需使用优选 IP

如果想让路由器把某个本地域名解析到优选 IP，按 [Hosts 绑定与 DNS](Hosts-and-DNS#第一次绑定) 添加第一条绑定，并验证实际解析结果。想让 OpenClash、PassWall 或 HomeProxy 使用这些 IP 时，再按 [代理软件配合](Proxy-Integration) 用备用节点验证实际连接。

## 5. 按需开启定时运行

确认手动测速成功，并检查了你准备使用的绑定或连接后，回到 **基本设置**，勾选 **启用服务**，选择 **运行计划**，保存并应用。默认间隔为 6 小时，可以先沿用默认值。

从旧模式升级后若发现定时服务暂停，请先完成[升级后的检查](Upgrade-and-Recovery)。如果定时运行没有重新测速，先看本次是否[复用了现有 IP](Intelligent-Optimization)。
