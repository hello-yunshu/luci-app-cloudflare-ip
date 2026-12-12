# Native、Rill、Adaptive Measurement 与 Reuse

> 适用：开发分支 `codex/hosts-only-safety-fixes`（基线 `2ca8252`，后续源码可能继续变化）。最新正式 Release `v2.7.2-4` 可能仍是旧代理模式，功能、版本和阈值以实际安装包为准。

这四者不是四个必须同时开启的“加速器”：

| 功能 | 解决的问题 | 是否必需 | 是否改变最终候选 |
| --- | --- | --- | --- |
| **Native** | 来源合并、CFST、真实 HTTPS 资格、排序和安全门 | 必需，始终保留 | 是权威路径 |
| **Reuse** | 当前可信 IP 复验合格时跳过完整 CFST | 默认开启，可关闭 | 复用现有可信结果 |
| **Rill Candidate Intelligence** | 在 Native 安全范围内辅助观察/排序候选 | 可选，需单独 Stable Runtime | Shadow 不改变；Assisted 在合格时有限辅助 |
| **Adaptive Measurement** | 根据审计安排探测前候选数量和批次，减少不必要探测 | 独立可选，默认 Shadow | Shadow 不改变正式顺序；Guarded 合格后才调整探测 |

**不安装 Rill Runtime，也能完整完成 CFST、HTTPS 验证、Native 排序、Reuse、Hosts 和 LAN 发布。** 任何学习资格都不是使用 CFI 的前提。

## 1. Native：先把基本结果跑可信

Native 的安全链包括：

1. 候选来源合并、去重和预算；
2. 一次 CFST 初筛/下载测量；
3. 对排名靠前的候选执行真实目标 HTTPS 探测；
4. 按实际成功、丢包、延迟等既有规则排序；
5. 发布前再次复验并保存可信快照；
6. Hosts、DNS 和 LAN 作为独立输出，不把文件应用失败当成候选质量失败。

Rill 不能绕过真实目标验证，也不能突破 Native 的候选质量过滤和安全范围。路径干预、必需证据无效时，本轮不写新的正负奖励或资格证据，并保留旧可信结果。

新手应先用默认参数和 Native 跑通，再考虑智能功能。参数见 [测速参数](Test-Settings)。

## 2. Reuse：为什么没有重新跑完整测速

Reuse 默认开启。它从当前可信状态取得与 `ip_count` 相符的地址，在本轮实际候选集合确定后进行规则路径检查，再复验这些地址。满足硬门槛和质量阈值时直接复用，不执行完整 CFST，因此运行结果可能是 `reused:true`、`speedtestCompleted:false`。

### 常见回退原因

- 没有当前结果、当前数量不足或尚无完成的完整优化；
- 验证域名、IP 类型、TCP/HTTP 协议或来源策略改变；
- 距上次完整优化超过 `max_full_optimize_interval`（默认 86400 秒）；
- 上次复验失败、最近运行失败或当前质量退化；
- 手动关闭 Reuse。

普通复验失败或质量退化可按原策略回到完整优化。**明确的测量路径干预和无效/损坏的必需证据不同：它们会终止本轮，而不是被当成普通质量下降后继续 CFST 覆盖。**

Hosts/DNS/LAN 发布警告本身不会使可信候选变成“网络质量失败”。如果只是想诊断完整测速，可临时关闭 Reuse 做一次对照，结束后恢复；不要删除 `reuse-policy.json` 或学习记录来强迫刷新。

## 3. Rill：可选的候选辅助

### 3.1 安装前先区分三个概念

- **主包集成**：CFI 已包含 Rill consumer、UI 和协议调用逻辑，不等于安装了 Runtime。
- **`rill-runtime` Stable 包**：独立可选的统一 Runtime，CFI 与其他共享消费者使用同一路径和 channel 标记。
- **`rill-runtime-preview` 旧包**：可能被报告为 `legacy-preview` 迁移冲突。CFI 不会自动卸载它；与其他消费者确认后，需要管理员明确移除，再安装 Stable。

当前分支的兼容矩阵要求 **Stable channel**，最低版本见随包 `rill-runtime-compat.json`，本基线为 **1.5.6**。不要只凭“版本号较新”判断兼容，也不要把旧 Preview 包当成 Stable。具体下载源、OpenWrt 版本和 CPU 架构以 [Rill Runtime Releases](https://github.com/hello-yunshu/rill-openwrt-packages/releases) 与 [运行时兼容文档](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/docs/RUNTIME_COMPATIBILITY.md) 为准。

Stable 包仍可能使用名为 `preview-serve` / `org.rill.preview.*` 的**协议表面**。`packageChannel=stable` 与 `protocolChannel=preview` 不矛盾；不要把协议字段误判为安装了 Preview 软件包。

### 3.2 推荐启用顺序

1. 先让 Native 成功运行，确认真实验证域名和结果稳定。
2. 在 **Intelligence / Rill Intelligence** 查看 Runtime Package Target、包类型和架构，安装匹配的 Stable `rill-runtime`。
3. 确认 **Runtime Package Status**、`packageChannel`、路径 `/usr/bin/rill-runtime` 和自检结果。
4. 保持 **Enable Rill Intelligence** 关闭时，Native 不受影响；需要观察时再启用，并选择 **Shadow**。
5. 查看有效反馈、延迟待处理、资格状态、证据新鲜度、Current Authority 和 fallback reason。
6. 只有资格、样本、新鲜度、资源和每轮安全门都满足时，才考虑 **Assisted**。

安装 Runtime **不会自动开启 Rill**，开启 Rill 也不等于自动获得 Assisted 资格。

### 3.3 Shadow、Assisted 与回退

- **Off**：不启用该 Rill consumer。
- **Shadow**：记录候选比较、反事实和奖励证据，不改变 Native 最终决定。
- **Assisted**：只允许在 `safe_top_k` 等既有 Native 安全范围内辅助排序；Runtime 超时、协议/channel 不兼容、资格不足、证据过期、上下文变化或资源不安全时回退 Native。

`safe_top_k` 默认 `3`，只是允许辅助的 Native 头部范围，不是“Rill 可以选择任意 IP”。`min_feedback_samples` 默认 `30`；在每 6 小时一次、且样本都能有效归因的理想条件下约为十天。**这只是时间估算，不是固定训练期、收益承诺或“十天后一定合格”。** 资格还受评价完整性、中位数/回归信号、训练新鲜度、上下文和其他门槛影响。

不要伪造反馈、手工修改资格 JSON 或反复点击“重置学习状态”来提前开启 Assisted。重置会丢弃用于判断的证据，并不能保证更好的结果。

### 3.4 状态阅读

- **Current Authority = Native**：本轮由 Native 决定。
- **Shadow**：Rill 仅观察。
- **Guarded Assisted**：当前 Assisted 安全门通过并实际参与有限排序。
- **Fallback / reason**：说明为什么请求模式没有生效；先处理对应 Runtime、资格、上下文或资源问题。
- **qualificationFreshness**：`fresh`、`stale`、`expired` 或 `none`。stale/expired 的具体权限取决于当前实现，不能把它们都理解为同一种“完全不可用”。

## 4. Adaptive Measurement：独立于 Rill 的探测调度

Adaptive Measurement 只安排测速前探测，不需要 Rill Runtime，也不是第二个学习器。

- **Off**：关闭自适应审计/调度。
- **Shadow**：记录完整审计和反事实选择，不改变生产探测顺序。
- **Guarded**：只有新鲜、完整、兼容且达到召回率、安全性和节省条件的真实审计证据才允许生效；资格不足、证据损坏、探测失败或扩展无法满足要求时回退完整 Native 流程。

默认 `adaptive_measurement_enabled=1`、模式 `shadow`、审计周期 `20` 次运行（以随包 UCI 为准）。页面中的 **Replay Probe Savings** 是根据审计回放估算的探测节省，**不是实际已经节省的时间，也不是网络提速**。

Adaptive Guarded 与 Rill Assisted 不等价：前者决定“探测多少/哪些候选”，后者决定“在安全范围内如何辅助排序”。Guarded 资格不足不代表 Rill 故障；Rill 未安装也不影响 Adaptive Shadow 审计。

## 5. Holdout 与延迟反馈

- **Holdout**：为独立评价保留对照观察，避免只在被辅助选择的候选上证明自己正确。它不是第二个候选学习器。
- **延迟反馈**：某些业务结果需要等待后再观测。队列会检查上下文、血缘、版本、有效期和实际观测路径；路径干预或无效证据会被排除，不写入本次正负奖励。
- 因此不是每次运行都会立即增加训练样本，也不是所有历史结果都能用于当前上下文。

## 6. 如何理解“已应用”字段

当前 Adaptive/事务 JSON 中：

- `transactionApplied` / `appliedCandidates`：可信优化决定是否被接受及对应候选；
- `hostsApplyState`：`disabled`、`waiting`、`cleaned`、`no_targets`、`applied`、`partial`、`conflict`、`failed` 等 Hosts 文件结果；
- `hostsRecoveryState`：`not_attempted`、`not_required`、`verified`、`unknown`、`failed` 等恢复证据；
- `dnsState`：独立的 DNS 抽样状态，不等于客户端已生效。

所以 `transactionApplied=true` **不表示 Hosts 一定写入成功**；`hostsApplyState=applied` 也不表示 DNS 或代理已经使用新地址。可信快照保存、候选质量、Hosts 文件、DNS、LAN 发布和恢复状态必须分别判断。

## 7. 推荐使用路径（非强制）

1. Native + 默认真实目标验证先跑通；
2. 需要时使用 Reuse 减少重复完整测速；
3. 想观察 Rill 时先 Shadow，查看真实资格和 fallback，再决定是否 Assisted；
4. Adaptive 可保持默认 Shadow，理解审计与估算后再考虑 Guarded；
5. 不为“AI”“节省比例”或固定样本数牺牲证据质量，不修改资格公式和安全门。

状态异常时转到 [排障](Troubleshooting)；参数含义见 [测速参数](Test-Settings)。
