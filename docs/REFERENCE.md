# Cloudflare IP 配置与排错参考

[返回项目首页](../README.md)

## 页面与配置

### 基本设置

| 配置项 | 说明 | 默认值 |
| --- | --- | --- |
| 启用 | 开启定时自动优选 | 关 |
| 真实验证域名 | 每个候选 IP 必须通过 HTTPS 验证的目标；支持逗号或空白分隔的多个域名 | — |
| IP 数量 | 共享结果池保留的优选 IP 数量，也是 Hosts 每域名可请求数量的容量参考 | `4` |
| IP 类型 | `ipv4`、`ipv6` 或 `both` | `ipv4` |
| 测速协议 | `tcp` 或 `http` | `tcp` |
| 运行调度 | `6h`、`30m` 或五字段 cron | `6h` |

代理专用页面、运行时节点写入、自动停服和第三方代理适配已经移除。升级时，旧 `passwall` / `passwall2` / `openclash` / `homeproxy` 模式即使成功迁移目标也会暂停一次自动优选；用户自行确认节点连接域名、检查 `main.validation_domains` 后再显式启用。重复执行迁移不会再次暂停已重新启用的新配置。旧 `none` 模式没有有效目标时同样等待/暂停，本来禁用的 schedule 不会被打开。CFI 不修改第三方代理配置。

### Hosts 域名绑定

Hosts 页的 `cf_ip.hosts.binding` 使用 `域名=数量` 列表，每项独立请求共享结果池的前 N 个地址；IPv4/IPv6 共用该数量，历史 `all` 保留。Hosts 别名是本机 `/etc/hosts` 的名称，不必等于真实验证目标。

只允许修改 `# BEGIN CFI MANAGED HOSTS` 与 `# END CFI MANAGED HOSTS` 之间的 CFI 自有记录；外部同名条目、其他 hosts 行和外部编辑不会被覆盖。读取失败、结构损坏、所有权不明或并发修改会显示“映射状态未知”并停止写入，不会被当成空列表。明确删除全部行并保存只清理 CFI block；全空白行不是清空指令。

历史数量若超过当前 1–32 的新输入上限，会保留原值并提示修正，实际生成时按共享结果池容量截取，不会生成巨大下拉列表或暗改 UCI。旧 `hosts.domains` + `hosts.ip_count` 仅作只读/迁移兼容；混合非法 token、超过 32 个唯一域名或异常 count 会阻止无损迁移并保留旧字段与升级备份。

### DNS 检查范围

DNS 状态来自本机解析器的抽样查询，最多检查原有预算内的域名，只比较实际存在的映射和对应 A/AAAA 记录。没有期望地址的新域名不计入“已检查”，查询失败/未完成比较不算通过，冲突域名不查询也不显示为已验证。全局抽样徽标不代表每一行均已验证；IPv4-only 映射不声称 AAAA 已验证。映射变化后旧 DNS 样本失效，“最近操作”也不等于“最近成功同步”。

CFI 只识别并重载使用 `/etc/hosts` 的本机 dnsmasq（包括 ujail 包装），不接管 MosDNS、OpenClash 或其他 DNS 缓存。DNS 不一致时 Hosts 文件仍可能已正确写入，需要用户确认实际 DNS 链。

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

它是可选的 LAN 结果输出，与 Hosts 文件应用相互独立。不要将其暴露到公网。

### 高级设置

常用高级项包括启动延迟、GitHub 镜像、下载重试次数、详细日志、工作目录、测速和恢复 deadline、候选预算、主动探测批次、来源策略及 sysupgrade 时保留 CFST。

`cf_ip.main.bypass_proxy`（界面“绕过代理”，默认 `1`）控制测量直连层：启用时 CFI 在候选池就绪后分析本机 OUTPUT 规则并选择 `native` / `identity` / `unsupported` 等机制，所有 CFST、HTTPS、Reuse、Adaptive 与 Rill 主动测量共用同一执行上下文；关闭时使用普通套接字，但仍清除代理环境变量并验证 HTTPS 目标。该开关不是代理类型选择器，不会写入代理节点、停止代理或修改第三方防火墙。诊断状态见概览“Measurement path”，原因码见 [Proxy Integration 第 10 节](wiki/Proxy-Integration#10-测量路径干预与代理使用的关系)。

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
- **候选全部失败**：检查 `main.validation_domains` 是否为真实可访问的 HTTPS 目标；该域名与 Hosts 别名互不替代。
- **测速成功但 Hosts 应用失败**：查看 Hosts 状态中的具体错误、文件权限、外部编辑/冲突和恢复 journal。可信结果快照与 Hosts 应用分开报告；回滚失败时不要假定文件未改变。
- **提示测量路径干预或暂无法建立可信直连路径**：CFI 观察到实际连接地址与固定候选不一致，或结构化规则分析显示本机 OUTPUT 链会拦截测量流量且找不到可用的身份豁免。3.1.0 会优先复用规则中已存在的 UID/GID 豁免；只按 mark 放行、旧 xtables 重定向或无法可靠判定的路径会报告具体原因。请自行检查透明代理、策略路由和防火墙；CFI 不会自动停服、改规则、添加旁路或伪造标记。缺少 `remote_ip` 证据只表示无法确认路径，不等于已证实直连。原因与处理见 [排障第 12 节](wiki/Troubleshooting#12-测量路径被干预或证据无效)。
- **CFST 下载失败**：检查设备时间、CA 证书、DNS、网络连接和 GitHub 镜像设置。
- **Rill 不可用**：确认 Stable `rill-runtime` 与路径 `/usr/bin/rill-runtime`；否则会自动使用 Native。

## 架构与安全边界

```text
LuCI 视图
    ↓ ubus / rpcd
cf_ip RPC 后端
    ↓
cf-ip-auto → 候选来源 → 一次 CFST 测速 → 真实目标 HTTPS 探测
    ↓
Native Rank / 可选 Rill 辅助 / Adaptive / Reuse / Holdout
    ↓ 可信 hosts-result.json 与 Hosts 文件应用分别报告
共享结果池 → 每域名独立 Top-N → CFI managed hosts block + DNS 抽样
    ↘ 独立 LAN 结果发布
```

核心流程保持单一 Native 权威路径：候选来源和 Reuse 是确定性逻辑；Rill 只有一个 Candidate Learner，不能绕过目标域名探测、Native safe envelope 或资格门。候选不足时报告 degraded candidate count，不复制最快 IP 来伪造数量。Hosts/DNS 应用失败不等于候选质量失败。

当前 Adaptive 记录中的 `transactionApplied` / `appliedCandidates` 表示**可信优选决定已被接受**，不等同于 Hosts 文件写入成功；独立的 `hostsApplyState` 表示 `disabled`、`waiting`、`cleaned`、`no_targets`、`applied`、`partial`、`conflict` 或 `failed` 等文件应用结果，`hostsRecoveryState` 表示回滚/恢复证据。DNS 状态与告警另行记录，不能凭 `hostsApplyState=applied` 声称 DNS 或客户端已经生效。Adaptive 审计在写入资格 evidence 前携带同一组 Hosts 状态；路径干预或必需证据无效时不写正负奖励。

## 构建与验证

GitHub Actions 会执行 Shell/JSON/JavaScript 检查、Legacy 合约测试、2.x 主机合约测试、Docker replay 和 OpenWrt SDK 的 IPK/APK 构建。推送到 `main` 或提交 Pull Request 会触发 CI，也可在 Actions 页面手动运行。

Docker replay 证据会明确标记为 `replayed`，不能证明真实设备表现，也不能替代硬件矩阵或 soak。正式 prerelease 只由 `main` 上成功的 `workflow_run` 资格化结果晋级。

## 相关文档

- [升级、回滚与恢复](./ROLLBACK_AND_RECOVERY.md)
- [CFST 安装与恢复](./CFST_INSTALL_RECOVERY.md)
- [离线发布预检](./RELEASE_PREFLIGHT.md)
- [软件包标识与资产契约](./PACKAGE-IDENTITY-CONTRACT.md)
- [默认 UCI 配置](../package/luci-app-cloudflare-ip/root/etc/config/cf_ip)
