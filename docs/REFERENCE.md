# Cloudflare IP 配置与排错参考

[返回项目首页](../README.md)

## 页面与配置

### 基本设置

| 配置项 | 说明 | 默认值 |
| --- | --- | --- |
| 启用 | 开启定时自动优选 | 关 |
| 模式 | `none`、`passwall`、`passwall2`、`openclash` 或 `homeproxy`；下拉只列出已安装且版本受支持的代理 | `passwall` |
| IP 数量 | 保留的优选 IP 数量 | `4` |
| IP 类型 | `ipv4`、`ipv6` 或 `both` | `ipv4` |
| 测速协议 | `tcp` 或 `http` | `tcp` |
| 运行调度 | `6h`、`30m` 或五字段 cron | `6h` |

新安装默认不允许自动停服。OpenClash TCP/443 测量会先尝试按候选 IP 临时绕行；PassWall 等尚无已验证绕行方式的运行中代理会失败关闭，不会静默经代理测速。只有启用“允许测速维护停服”后，才会在缺少已验证绕行时短暂停服并恢复；这属于维护窗口，不代表全程无停机。已有配置中的 `stop_service` 值不会因升级自动覆盖。

### PassWall

| 配置项 | 说明 | 默认值 |
| --- | --- | --- |
| 目标域名 | 需要优化的节点域名，可用逗号分隔多个 | — |
| 名称后缀 | 支持 `{n}` 序号和 `{ip}` 占位符 | ` [CF-{n}]` |

插件只处理 `address` 匹配目标域名的节点，并按优选 IP 数量生成节点。

### PassWall2

| 配置项 | 说明 | 默认值 |
| --- | --- | --- |
| 目标域名 | 需要优化的 SOCKS 节点域名 | — |

CFI 解析当前全局节点和完整的静态叶子 / `_shunt` 引用闭包，只用排名最高的候选更新唯一精确匹配的 SOCKS 叶子。ACL 根、额外 SOCKS 服务、链式、URLTest / 负载均衡 / 接口节点、批量节点、未知协议和无效引用都按失败处理。CFI 只持久化地址，不调用 PassWall2 的 reload、restart、start 或 stop。

### HomeProxy

| 配置项 | 说明 | 默认值 |
| --- | --- | --- |
| 目标域名 | 需要优化的 SOCKS `main_node` 域名 | — |

只有处于活动状态、且 `address` 精确匹配目标域名的普通 SOCKS `main_node` 才会被处理；CFI 只把排名最高的候选写入该节点，不新建也不复制节点。每次写入前会重新校验 HomeProxy 版本和 simple routing 角色，同样只持久化地址，不使用硬重启兜底。

PassWall2 和 HomeProxy 在“允许测速维护停服”关闭且服务正在运行时不会改动配置：PassWall2 会在测量前失败，HomeProxy 保持待更新状态。

### OpenClash

| 配置项 | 说明 | 默认值 |
| --- | --- | --- |
| 配置文件 | OpenClash YAML 路径 | `/etc/openclash/config/config.yaml` |
| 目标域名 | 需要优化的节点域名，可用逗号分隔多个 | — |
| 名称后缀 | 支持 `{n}` 序号和 `{ip}` 占位符 | ` [CF-{n}]` |
| 传输协议过滤 | 例如 `ws,grpc` | — |
| 备份数量 | 保留的 YAML 备份数 | `3` |

支持 `vless`、`vmess` 和 `trojan`；节点需要 `tls: true`，或使用 `ws`、`xhttp`、`grpc`、`h2`、`http` 等受支持网络类型。应用前会创建备份，并对管理的节点做意图映射回读。

### 候选来源

候选来源页支持 Cloudflare 官方网段、社区种子、历史优质 IP 和自定义 HTTPS 文本列表。自定义列表接受 IP、`IP:port`、IPv6、带括号的 IPv6 端口和 CIDR；域名会被拒绝，不会被 DNS 解析。

默认候选预算为 `128` 个唯一 IP，范围为 `100–512`。所有来源最终都会在本地合并、去重，并由一次 CFST 运行统一测速；来源数量不会无限扩大单次测速规模。

### Intelligence 与 Rill

Adaptive Measurement 是 Native 预探测调度层，默认 `shadow`，只消费测速前字段。`guarded` 只有在完整、兼容且未过期的审计证据达到召回率、安全性和节省阈值后才会生效；状态损坏、证据过期或探测失败会回退到完整 Native 流程。

Rill 默认关闭。普通用户不需要 Rill Runtime。只有希望使用 Candidate Rill Shadow / Assisted 时，才需要先安装主包，再从 [rill-openwrt-packages Releases](https://github.com/hello-yunshu/rill-openwrt-packages/releases) 安装与你的 OpenWrt 版本和 CPU 架构匹配的 `rill-runtime` Stable 软件包，然后在 LuCI Intelligence 页面启用 Rill。Rill 只作为候选辅助或 Shadow 观测，Native 排序和安全边界始终保留；Rill Runtime 不存在时页面会显示未安装状态，Native 模式仍可使用。

CFI 与 Performance Manager 共用 `rill-runtime` Stable 包。旧 `rill-runtime-preview` 会显示为迁移冲突；CFI 不会自动卸载它。请先在软件包管理器中明确卸载旧包，再安装 Stable 包。完整矩阵见 [RUNTIME_COMPATIBILITY.md](./RUNTIME_COMPATIBILITY.md)。

不要要求新用户手工安装 `luci-app-cloudflare-ip-rill`。它已进入兼容迁移阶段，仅用于已有安装的依赖兼容。

从 2.6.0-r2 或更早 Rill addon 升级：直接安装新的主包即可。旧 addon 不再是运行所需；升级成功后可以保留，也可以移除它。

### LAN Publisher

LAN Publisher 默认关闭，只允许绑定到 LAN 地址，拒绝 `0.0.0.0`。启用后可提供：

```text
/ip.txt
/best-ipv4.txt
/best-ipv6.txt
/result.json
```

它是可选的 LAN 兼容输出，不替代 PassWall/OpenClash 的直接更新。不要将其暴露到公网。

### 高级设置

常用高级项包括启动延迟、GitHub 镜像、下载重试次数、详细日志、工作目录、测速和恢复 deadline、候选预算、主动探测批次、来源策略及 sysupgrade 时保留 CFST。

脚本自更新已弃用。`auto_update=0` 是默认值；2.x 是多文件软件包，请通过经过校验的 IPK/APK 升级。UCI 配置、CFST、来源缓存、托管关系和有限历史会保留，运行临时文件可重建。

## 数据与故障排查

| 内容 | 路径 |
| --- | --- |
| UCI 配置 | `/etc/config/cf_ip` |
| 持久运行状态 | `/etc/cf_ip/status.json` |
| Rill 状态 | `/etc/cf_ip/rill-*.json` |
| 运行日志 | `/tmp/cf_ip/cf-ip-auto.log` |
| 核心命令 | `/usr/bin/cf-ip-auto` |
| RPC 调用 | `ubus call cf_ip <method>` |

常见问题：

- **看不到菜单**：刷新浏览器缓存，并执行 `/etc/init.d/rpcd reload`。
- **没有匹配节点**：确认目标域名与 PassWall 的 `address` 或 OpenClash 的 `server` 完全一致。
- **测速成功但应用失败**：检查目标域名的 SNI/Host、TLS/传输协议和代理服务状态；事务流程会尝试回滚。
- **CFST 下载失败**：检查设备时间、CA 证书、DNS、网络连接和 GitHub 镜像设置。
- **Rill 不可用**：确认 Stable `rill-runtime` 与路径 `/usr/bin/rill-runtime`；否则会自动使用 Native。

## 架构与安全边界

```text
LuCI 视图
    ↓ ubus / rpcd
cf_ip RPC 后端
    ↓
cf-ip-auto → 候选来源 → 一次 CFST 测速 → 目标域名主动探测
    ↓
Native Rank / 可选 Rill 辅助
    ↓ 事务化应用、回读、健康检查与回滚
PassWall 或 OpenClash
```

核心流程保持单一 Native 权威路径：候选来源和 Reuse 是确定性逻辑；Rill 只有一个 Candidate Learner，不能绕过目标域名探测、Native safe envelope 或回滚流程。候选不足时报告 degraded candidate count，不复制最快 IP 来伪造数量。

## 构建与验证

GitHub Actions 会执行 Shell/JSON/JavaScript 检查、Legacy 合约测试、2.x 主机合约测试、Docker replay 和 OpenWrt SDK 的 IPK/APK 构建。推送到 `main` 或提交 Pull Request 会触发 CI，也可在 Actions 页面手动运行。

Docker replay 证据会明确标记为 `replayed`，不能证明真实设备表现，也不能替代硬件矩阵或 soak。正式 prerelease 只由 `main` 上成功的 `workflow_run` 资格化结果晋级。

## 相关文档

- [发布审计索引](./audits/next-release-INDEX.md)
- [Stable Gate 门槛与评审流程](./STABLE_GATE.md)
- [Stable Gate 执行/决策清单](./STABLE_GATE_ACTION.md)
- [升级失败与 opkg status 恢复](./ROLLBACK_AND_RECOVERY.md)
- [release channel guard 说明](./RELEASE_CHANNEL_GUARD.md)
- [真实设备验证](./REAL_DEVICE_VALIDATION.md)
- [2.2 Adaptive Measurement](./2.2_ADAPTIVE_MEASUREMENT.md)
- [2.3–2.6 收口记录](./2.3_TO_2.6_CLOSEOUT.md)
- [默认 UCI 配置](../package/luci-app-cloudflare-ip/root/etc/config/cf_ip)
