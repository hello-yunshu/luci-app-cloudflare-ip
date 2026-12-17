# 安装与第一次测速

这篇指南适用于新版 Hosts 开发包。若你使用正式发布包，请先从[首页确认版本](Home#先选对教程)。从旧版升级的用户先看[升级、备份与恢复](Upgrade-and-Recovery)。

已经能打开路由器后台的 **服务 → Cloudflare IP 优选**？直接从[填写验证域名](#2-填写验证域名)开始。

## 1. 按 OpenWrt 版本选安装包

先在路由器后台查看 OpenWrt 版本，再到发布页面找对应格式：

| OpenWrt 版本 | 安装包格式 |
| --- | --- |
| 24.10.x | `.ipk` |
| 25.12 或更新 | `.apk` |

以下是通过终端校验和安装的步骤。

1. 打开 [发布列表](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases)，确认该版本是否明确包含新版 Hosts 功能。不要把开发分支源码当作已发布 APK/IPK。
2. 24.10.x 通常使用 `all` 架构的 IPK；25.12+ 使用 APK。仍要以发布页的文件名、`qualification.json` 和你的 OpenWrt 版本/架构为准。
3. 下载同一发布版本的主包、`sha256sums.txt` 和 `qualification.json`，按发布说明核对资产和哈希：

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

CFST 是插件调用的测速工具。按页面概览/诊断入口安装或选择与设备匹配的版本；下载失败时先检查设备时间、DNS、CA 和网络。Rill 运行环境不是必需依赖。

Native 或安全 UID/GID Identity 可用时，不需要额外安装 Mark 组件。`cloudflare-ip-mark-exec` 仅在当前 Mark 路径已验证且确实缺包时按需安装；它不是主包硬依赖，普通状态页不会自动下载或查询软件包。安装前核对 OpenWrt release、架构、格式和签名/ABI，不要使用 `--force-depends`、`--allow-untrusted` 或任意 URL 包。详见 [Mark 组件安装、升级与卸载](Proxy-Integration#106-mark-组件安装升级与卸载)。

## 2. 填写验证域名

打开 **设置** 页，找到 **验证域名**。从一个你实际使用、可通过 HTTPS 访问的 Cloudflare 站点开始。打开这个站点，例如浏览器地址栏显示 `https://www.cloudflare.com/learning/` 时，域名部分是 `www.cloudflare.com`。请按你实际访问的站点填写，每条只写一个域名。

CFI 会用这个站点检查候选地址能否建立 HTTPS 连接。填多个域名时，每个候选都要通过所有目标的验证。这里填真实站点的域名，本地 Hosts 别名留到需要使用优选 IP 时再添加。

## 3. 运行一次，确认有可用 IP

1. 保持 **启用定时优选** 关闭，保存并应用设置。
2. 回到 **概览**，点击 **立即测速**。
3. 等运行结束，查看本次结果是否列出了通过验证的优选 IP。如果只选出部分地址，查看数量不足提示。如果结果区仍显示上一次的地址，再看本次状态和日志确认是否生成了新结果。

**只想拿到可用 IP？** 看到本次通过验证的结果就可以了。Hosts、LAN 发布和 Rill 都可以按需再配置。

如果提示缺少 CFST、没有合格 IP 或 HTTPS 超时，先按页面提示检查，再查看[故障排查](Troubleshooting)。验证失败时，优先检查验证域名、路由器时间、DNS 和网络。

## 4. 按需使用优选 IP

如果想让路由器把某个本地域名解析到优选 IP，按 [Hosts 绑定与 DNS](Hosts-and-DNS#第一次绑定) 添加第一条绑定，并验证实际解析结果。想让 OpenClash、PassWall 或 HomeProxy 使用这些 IP 时，再按 [代理软件配合](Proxy-Integration) 用备用节点验证实际连接。

## 5. 按需开启定时运行

确认手动测速成功，并检查了你准备使用的绑定或连接后，回到 **基本设置**，勾选 **启用定时优选**，选择 **运行计划**，保存并应用。默认间隔为 6 小时，可以先沿用默认值。

**启用定时优选** 只控制自动优选计划。关闭后仍可手动测速；Hosts 映射和 LAN 结果发布不会因此停止，它们的开关分别在各自页面。

从旧模式升级后若发现定时服务暂停，请先完成[升级后的检查](Upgrade-and-Recovery)。如果定时运行没有重新测速，先看本次是否[复用了现有 IP](Intelligent-Optimization)。
