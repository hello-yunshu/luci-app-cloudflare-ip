# 验证工具与历史记录

这里保留可重复使用的验证工具。日常回归脚本在 [tests](../tests/)。历史运行输出已归档，查看旧报告时请在同一快照中打开配套日志和截图。

| 任务 | 工具 |
| --- | --- |
| OpenWrt 虚拟机与网络探测 | [scripts](scripts/) · [浏览器环境](phase3/environment/) |
| Mark 测试源、安装与结果判定 | [rc-install](phase3/rc-install/) |
| 浏览器测速 | [browser-speedtest.cjs](phase3/rc-r2/browser-speedtest.cjs) |
| RPC 性能采样 | [rc-performance](phase3/rc-performance/scripts/) |
| 隔离网络实验 | [mark-prototype](phase3/mark-prototype/) |

## 历史归档

- [3.1.0 R2 验收报告](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/ba045697bd55afbc3a37663f1280e66e8bfee21d/validation/phase3/RC-3.1.0-R2-REPORT.md) · [对应测试输出](https://github.com/hello-yunshu/luci-app-cloudflare-ip/tree/ba045697bd55afbc3a37663f1280e66e8bfee21d/validation/phase3/rc-r2)
- [完整验证快照](https://github.com/hello-yunshu/luci-app-cloudflare-ip/tree/ba045697bd55afbc3a37663f1280e66e8bfee21d/validation) · [3.1.0 正式发布](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/tag/v3.1.0-1)

旧报告描述当时的测试环境和制品。测试用签名源、密钥与虚拟机配置仅限隔离环境。新增截图、抓包、临时软件包及运行日志请保存在工作区外或 CI 制品中。
