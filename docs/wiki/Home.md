# Cloudflare IP 优选使用指南

[3.1.0 正式版](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/tag/v3.1.0-1) · [English](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Home.en.md)

第一次使用，先确认路由器能为你的 HTTPS 站点选出可用 IP。需要自动更新本地解析时再配置 Hosts。定时运行、Hosts 映射和局域网发布可以分别开启。

## 先选对教程

- **新安装** → [选择软件包，完成第一次测速](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Getting-Started.md)
- **升级旧版** → [先备份，再检查旧任务和迁移状态](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Upgrade-and-Recovery.md)
- **仍在使用 2.x** → [查看旧版节点写入说明](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/v2.7.2-4/docs/REFERENCE.md)。3.x 只维护本机 Hosts，不会改写代理节点。

## 三个容易混淆的名称

| 名称 | 填什么 | 用在哪里 |
| --- | --- | --- |
| 验证域名 | 实际通过 Cloudflare 访问的 HTTPS 主机名 | 判断候选 IP 能否访问目标站点 |
| Hosts 别名 | 自己选择的本地名称，如 `cf-a.home.arpa` | 让路由器把名称解析到优选 IP |
| TLS 服务器名称（SNI） | 服务端证书对应的原始名称 | 建立 TLS 连接，不能随意替换为本地别名 |

## 按你要做的事找教程

| 我想做什么 | 从哪里开始 |
| --- | --- |
| 选安装包、配置域名、第一次测速 | [安装与第一次测速](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Getting-Started.md) |
| 让路由器把一个本地域名解析到优选 IP | [添加 Hosts 绑定并检查 DNS](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Hosts-and-DNS.md) |
| 让 OpenClash、PassWall 或 HomeProxy 使用优选 IP | [照着示例配置并验证](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md) |
| 测不出 IP、绑定后没生效、代理还在用旧 IP | [按症状排查](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Troubleshooting.md) |
| 测速跑通了，想调整数量、运行时间或超时 | [测速参数](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Test-Settings.md) |

## 可选功能与技术参考

- [智能优选与复用](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Intelligent-Optimization.md)介绍原生模式、Rill、自适应测量，以及定时运行为什么有时会复用旧 IP。
- [局域网结果发布](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Advanced-and-LAN.md)适用于需要让其他局域网工具读取结果的用户。
- [技术配置参考](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/REFERENCE.md)列出配置项、默认值和文件路径。
- [English](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Home.en.md)
