# Cloudflare IP 优选使用指南

CFI 帮你在 OpenWrt 路由器上筛选 Cloudflare IP，并用你指定的 HTTPS 域名验证它们。第一次使用，先在路由器后台手动跑一次，看到可用 IP 就完成了第一步。需要让某个本地域名或代理使用这些 IP 时，再继续设置。

## 先选对教程

- **你用的是正式发布包**：先看对应版本的发布说明。使用 `v2.7.2-4` 或更早版本时，旧版代理节点更新功能请查同版本文档。 [发布列表](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases) · [v2.7.2-4 配置参考](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/v2.7.2-4/docs/REFERENCE.md)
- **你装的是 Hosts Only 开发包**：下面的步骤适用于 `codex/hosts-only-safety-fixes` 分支的开发包。进入路由器后台（LuCI），可在基本设置查找 **启用 Hosts 域名优选**。界面与教程不一致时，以安装包的版本和发布说明为准。
- **你准备从旧版升级**：先备份。旧 APK 首次升级还需要在安装前检查旧事务是否已完成。 [升级、备份与恢复](Upgrade-and-Recovery)

## 按你要做的事找教程

| 我想做什么 | 从哪里开始 |
| --- | --- |
| 选安装包、配置域名、第一次测速 | [安装与第一次测速](Getting-Started) |
| 让路由器把一个本地域名解析到优选 IP | [添加 Hosts 绑定并检查 DNS](Hosts-and-DNS) |
| 让 OpenClash、PassWall 或 HomeProxy 使用优选 IP | [代理软件配合](Proxy-Integration) |
| 测不出 IP、绑定后没生效、代理还在用旧 IP | [按症状排查](Troubleshooting) |
| 测速跑通了，想调整数量、运行时间或超时 | [测速参数](Test-Settings) |

## 可选功能与技术参考

- [智能优选与复用](Intelligent-Optimization)介绍 Native、Rill、Adaptive，以及定时运行为什么有时会复用旧 IP。
- [局域网结果发布](Advanced-and-LAN)适用于需要让其他局域网工具读取结果的用户。
- [技术配置参考](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/docs/REFERENCE.md)列出配置项、默认值和文件路径。
- [English start](Home.en)
