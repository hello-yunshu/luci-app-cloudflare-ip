# 安装与第一次测速

这篇指南适用于 Hosts Only 开发包。若你使用正式发布包，请先从[首页确认版本](Home#先选对教程)。从旧版升级的用户先看[升级、备份与恢复](Upgrade-and-Recovery)。

已经能打开路由器后台的 **服务 → Cloudflare IP 优选**？直接从[填写验证域名](#2-填写验证域名)开始。

## 1. 按 OpenWrt 版本选安装包

先在路由器后台查看 OpenWrt 版本，再到发布页面找对应格式：

| OpenWrt 版本 | 安装包格式 |
| --- | --- |
| 24.10.x | `.ipk` |
| 25.12 或更新 | `.apk` |

有多个资产时，以发布说明支持的固件和架构为准。以下是通过终端校验和安装的步骤。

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

CFI 会用这个站点检查候选地址能否建立 HTTPS 连接。填多个域名时，每个候选都要通过所有目标的验证。这里填真实站点的域名，本地 Hosts 别名留到第 4 步再填。

## 3. 运行一次，确认有可用 IP

1. 保持 **启用服务** 关闭，保存并应用设置。
2. 回到 **概览**，点击 **立即测速**（Run Speed Test）。
3. 等运行结束，查看本次结果是否列出了通过验证的优选 IP。如果只选出部分地址，查看数量不足提示。如果结果区仍显示上一次的地址，再看本次状态和日志确认是否生成了新结果。

**只想拿到可用 IP？** 看到本次通过验证的结果就可以了。Hosts、LAN 发布和 Rill 都可以按需再配置。

如果提示缺少 CFST、没有合格 IP 或 HTTPS 超时，先按页面提示检查，再查看[故障排查](Troubleshooting)。验证失败时，优先检查验证域名、路由器时间、DNS 和网络。

## 4. 按需开启 Hosts

只有需要让本机名称解析使用优选地址时才开启：

1. 在 **基本设置** 启用 **启用 Hosts 域名优选**（Enable Hosts Domain Optimization）。
2. 打开 **Hosts / 域名绑定**，添加本地别名和该域名希望请求的 IP 数量。新手可从 **1** 开始。
3. 保存并应用。保存会提交 UCI 配置并尝试按当前结果应用；如果尚无兼容结果，会显示等待，而不是凭空生成映射。
4. 如已有可信结果且配置未脏，可点击 **同步现有优选结果**（Sync current optimized result）。它只同步当前结果，**不会启动新一轮 CFST 测速**。
5. 在状态区分别查看：Hosts 映射、本地 DNS 抽样、最近操作和错误/冲突提示。

CFI 只修改 `# BEGIN CFI MANAGED HOSTS` 与 `# END CFI MANAGED HOSTS` 之间的自有区块。外部同名记录不会被覆盖。删除所有行并保存表示明确清理 CFI 管理的映射；留空行不是“删除全部”的可靠提交方式。

更多语义见 [Hosts 与 DNS](Hosts-and-DNS)。

## 5. 验证真实连接路径

按顺序确认：

1. **文件**：Hosts 页显示实际映射，而不是只看“保存成功”。
2. **DNS**：用与目标客户端相同的解析链查询别名。路由器上的一次 `nslookup` 不能证明 dnsmasq、MosDNS、fake-IP 或代理内部 resolver 使用同一答案。
3. **代理**：确认节点连接域名确实被改成/解析为该别名（如果你决定采用这种配合方式），并保留原节点的 TLS SNI/servername、证书校验、端口和传输参数。
4. **连接**：用你自己的授权服务做一次实际连接，观察代理日志中的解析地址/连接目标；已有长连接可能需要按对应客户端官方方法重连。
5. **回退**：保留原节点或备用连接方式。出现异常时先恢复原连接配置，再决定是否删除 Hosts 别名。

代理专项步骤见 [代理配合](Proxy-Integration)。

## 6. 最后再开启定时

确认手动结果和连接路径后，回到基本设置：

- 打开 **启用服务**（Enable Service）；
- 选择运行频率。默认 `6h` 只是初始配置，不是所有网络的最佳周期；
- 如果旧代理模式升级后自动运行被暂停，需先确认连接域名、验证目标和迁移结果，再显式启用；
- 不要为了“样本更多”盲目把频率调到很高。Rill/Adaptive 的资格还受证据完整性、时间和质量门限制。

Reuse 可能在可信当前 IP 复验通过时跳过完整 CFST，因此“定时到了却没有重新测速”不一定是故障。详见 [智能优选](Intelligent-Optimization)。
