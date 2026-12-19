# 原生模式、复用旧 IP 与智能优选

这四者不是四个必须同时开启的“加速器”：

| 功能 | 解决的问题 | 是否必需 | 是否改变最终候选 |
| --- | --- | --- | --- |
| **原生模式** | 来源合并、CFST、真实 HTTPS 资格、排序和安全门 | 必需，始终保留 | 是权威路径 |
| **复用** | 当前可信 IP 复验合格时跳过完整 CFST | 默认开启，可关闭 | 复用现有可信结果 |
| **Rill Candidate Intelligence** | 在原生模式安全范围内辅助观察/排序候选 | 可选，需单独正式版运行环境 | 观察模式不改变；辅助模式在合格时有限辅助 |
| **自适应测量** | 根据审计安排探测前候选数量和批次，减少不必要探测 | 独立可选，默认观察模式 | 观察模式不改变正式顺序；保护模式合格后才调整探测 |

**不安装 Rill 运行环境，也能完整完成 CFST、HTTPS 验证、原生模式排序、复用、Hosts 和 LAN 发布。** 任何学习资格都不是使用 CFI 的前提。

## 1. 原生模式：先跑出通过验证的 IP

原生模式的安全链包括：

1. 候选来源合并、去重和预算；
2. 一次 CFST 初筛/下载测量；
3. 对排名靠前的候选执行真实目标 HTTPS 探测；
4. 按实际成功、丢包、延迟等既有规则排序；
5. 发布前再次复验并保存可信快照；
6. Hosts、DNS 和 LAN 作为独立输出，不把文件应用失败当成候选质量失败。

Rill 不能绕过真实目标验证，也不能突破原生模式的候选质量过滤和安全范围。路径干预、必需证据无效时，本轮不写新的正负奖励或资格证据，并保留旧可信结果。

新手应先用默认参数和原生模式跑通，再考虑智能功能。参数见 [测速参数](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Test-Settings.md)。

## 2. 复用旧 IP：为什么跳过了完整测速

复用默认开启。它从当前可信状态取得与 `ip_count` 相符的地址，在本轮实际候选集合确定后进行规则路径检查，再复验这些地址。满足硬门槛和质量阈值时直接复用，不执行完整 CFST，因此运行结果可能是 `reused:true`、`speedtestCompleted:false`。

### 常见回退原因

- 没有当前结果、当前数量不足或尚无完成的完整优化；
- 验证域名、IP 类型、TCP/HTTP 协议或来源策略改变；
- 距上次完整优化超过 `max_full_optimize_interval`（默认 86400 秒）；
- 上次复验失败、最近运行失败或当前质量退化；
- 手动关闭复用。

普通复验失败或质量退化可按原策略回到完整优化。**明确的测量路径干预和无效/损坏的必需证据不同：它们会终止本轮，而不是被当成普通质量下降后继续 CFST 覆盖。**

Hosts/DNS/LAN 发布警告本身不会使可信候选变成“网络质量失败”。如果只是想诊断完整测速，可临时关闭复用做一次对照，结束后恢复；不要删除 `reuse-policy.json` 或学习记录来强迫刷新。

## 3. Rill：可选的候选辅助

### 3.1 安装前先区分三个概念

- **主包集成**：CFI 已包含 Rill consumer、UI 和协议调用逻辑，不等于安装了运行环境。
- **`rill-runtime` 正式版包**：独立可选的统一运行环境，CFI 与其他共享消费者使用同一路径和 channel 标记。
- **`rill-runtime-preview` 旧包**：可能被报告为 `legacy-preview` 迁移冲突。CFI 不会自动卸载它；与其他消费者确认后，需要管理员明确移除，再安装正式版。

当前分支的兼容矩阵要求 **正式版渠道**，最低支持 **1.5.6**，当前集成验证锁定 **1.9.0-r1**。不要只凭“版本号较新”判断兼容，也不要把旧预览版包当成正式版。具体下载源、OpenWrt 版本和 CPU 架构以 [Rill 运行环境 Releases](https://github.com/hello-yunshu/rill-openwrt-packages/releases) 与 [运行时兼容文档](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/RUNTIME_COMPATIBILITY.md) 为准。

正式版包仍可能使用名为 `preview-serve` / `org.rill.preview.*` 的**协议表面**。`packageChannel=stable` 与 `protocolChannel=preview` 不矛盾；不要把协议字段误判为安装了预览版软件包。

### 3.2 开启自动模式

1. 在「Rill 智能」页确认已安装正式版 Rill 运行环境。未安装时可使用页面上的安装按钮。
2. 将「工作方式」设为「自动（推荐）」，点击「保存并应用」。之后无需切换模式或调参。

CFI 在完整测速时自动检查学习证据、运行环境和资源状态。刚启用时先按原生结果选址，积累足够反馈并通过检查后才采用 Rill 建议。条件不满足时恢复原生排序，后续测速会重新判断。未安装正式版运行环境时，请先安装或关闭 Rill，否则启用校验无法通过。

### 3.3 三种工作方式

- **自动**（`enabled=1`、`mode=assisted`）在原生排序的安全候选内自动切换观察和辅助，无需手动授权每次切换。
- **仅观察**（`enabled=1`、`mode=shadow`）只记录反馈，不参与选址。
- **关闭** 使用原生排序。安装运行环境不会自动启用 Rill。升级保留原有选择。

「当前状态」显示上次运行结果或需要处理的问题。版本、候选比较、资格、运行历史和调参选项都在高级诊断中。自适应测量独立于 Rill，开启自动模式不改变探测数量或审计频率配置。

`safe_top_k` 默认 `3`，只是允许辅助的原生模式头部范围，不是“Rill 可以选择任意 IP”。当通过证据校验的候选少于请求的 `ip_count` 时会写入一条去重日志，剩余名额仍由原生排名补齐，这不是 Rill 被静默停用。`min_feedback_samples` 默认 `30`；在每 6 小时一次、且样本都能有效归因的理想条件下约为十天。**这只是时间估算，不是固定训练期、收益承诺或“十天后一定合格”。** 资格还受评价完整性、中位数/回归信号、训练新鲜度、上下文和其他门槛影响。

Rill 只对通过额外检查的候选排序。需要 4 个地址而安全范围只有 3 个时，剩余名额按原生排名去重补齐。原生合格地址本身不足时不会补入未通过验证的地址。缺失、损坏或不完整的排序结果会触发原生回退。没有安全候选时仅观察。

若旧快照因 `invalid_or_legacy_snapshot` 被隔离，系统会在新模型成功生成排序后核验当前环境、模型代次、决策记录和已完成的延迟反馈。仅在新模型独立满足训练与评估要求、运行环境健康时恢复资格。原资格和元数据备份在 `/etc/cf_ip/rill-recovery.*`。模型、待处理反馈和用户选择不变。证据不足或其他重置原因仍保留保护措施。升级时若测量环境指纹改变，须在新环境重新积累证据。

不要伪造反馈、手工修改资格 JSON 或反复点击“重置学习状态”来提前开启辅助模式。重置会丢弃用于判断的证据，并不能保证更好的结果。

### 3.4 状态阅读

- **当前生效模式 = 原生模式**：本轮由原生模式决定。
- **观察模式**：Rill 仅观察。
- **保护模式辅助模式**：当前辅助模式安全门通过并实际参与有限排序。
- **Fallback / reason**：说明为什么请求模式没有生效；先处理对应运行环境、资格、上下文或资源问题。
- **qualificationFreshness**：`fresh`、`stale`、`expired` 或 `none`。stale/expired 的具体权限取决于当前实现，不能把它们都理解为同一种“完全不可用”。

## 4. 自适应测量：调整每轮验证的次数

自适应测量只安排测速前探测，不需要 Rill 运行环境，也不是第二个学习器。

- **Off**：关闭自适应审计/调度。
- **观察模式**：记录完整审计和反事实选择，不改变生产探测顺序。
- **保护模式**：只有新鲜、完整、兼容且达到召回率、安全性和节省条件的真实审计证据才允许生效；资格不足、证据损坏、探测失败或扩展无法满足要求时回退完整原生模式流程。

调度器 v2 结合 CFST 排名和近 7 天的 HTTPS 延迟、失败记录、网段及机房成功率。候选池不超过 32 个、计划至少探测 8 个且不到一半候选有近期延迟时，计划数量可提高到候选数的 80%（向下取整，受配置上限约束）。例如 12 个候选会从 8 个扩大到 9 个。有剩余名额时，正探索比例向上取整。当只有一个探索名额且入选边界两侧的评分相差不超过 1 分时，调度器从环境指纹和运行序号的哈希值中分别取值，决定是否优先探测刚落选的候选以及从哪里开始轮换。周期审计不再固定命中同一探索策略。历史延迟以最近一次成功时间为准，近期失败不会延长旧延迟的有效期。

保护模式按计划中的 IP 从本轮原始候选取回测速数据，首批和扩展批次都保留丢包率、吞吐量和来源信息。升级后重新累积资格证据，运行健康度也会排除旧调度器的漏选记录，保留独立的运行与复验失败统计。

漏掉第一名仍计入召回率。审计用保留候选中原生排名最好的 IP 与全量第一名比较 HTTPS 总耗时，增加至少 50 毫秒且至少慢 20% 时记为严重漏选。缺少可比较结果时按严重漏选处理。

同一次运行只计一条样本。验证域名、IP 数量、候选预算或调度参数改变后，旧环境的样本不能用于新环境。无法确认当前环境时保留观察模式。每次写入审计、读取自适应状态和进入保护模式前，按当前环境、版本和时间窗口核对完整审计。时间戳缺失、时间在未来、已经过期或被标记无效的记录不参与资格计算。运行健康统计排除不完整和已作废的审计，仍保留该轮独立的运行结果。

`cf-ip-auto --adaptive-status` 的 `samplingRequirements` 显示采样要求。默认 7 天内需要 50 条有效审计，按每 20 次运行审计一次估算，需要约 1000 次顺利进入测量阶段的运行。每天运行 3 次，即使每次都审计也无法达标，系统将维持观察模式。不要为获取资格而重复执行测速。

**可选的低频采样配置**。如果每天有 3 次完整测量，可以在 `cf_ip.main` 中设置以下三项。每 3 轮审计 2 轮，轮换跳过的时段，30 天内理论上可获得 60 条样本。此配置不增加定时任务，但会增加全量探测次数。

```uci
option adaptive_audit_interval '3'
option adaptive_audits_per_interval '2'
option adaptive_evaluation_max_age_seconds '2592000'
```

复用或失败可能减少有效样本，延长窗口也会纳入更早的网络状况。

默认 `adaptive_measurement_enabled=1`、模式 `shadow`、审计周期 `20` 次运行（以随包 UCI 为准）。页面中的 **回放估算的探测节省量** 是根据审计回放估算的探测节省，**不是实际已经节省的时间，也不是网络提速**。

自适应测量保护模式与 Rill 辅助模式不等价：前者决定“探测多少/哪些候选”，后者决定“在安全范围内如何辅助排序”。保护模式资格不足不代表 Rill 故障；Rill 未安装也不影响自适应测量观察模式审计。

## 5. 对照样本与延迟反馈

- **留出验证**：为独立评价保留对照观察，避免只在被辅助选择的候选上证明自己正确。它不是第二个候选学习器。
- **延迟反馈**：某些业务结果需要等待后再观测。队列会检查上下文、血缘、版本、有效期和实际观测路径；路径干预或无效证据会被排除，不写入本次正负奖励。
- 因此不是每次运行都会立即增加训练样本，也不是所有历史结果都能用于当前上下文。
- **决策身份不可变**：Runtime 返回的 `decisionId` 与 `selectedActionId` 是一对不可变绑定。安全范围、多 IP 补齐或多样性策略改变 CFI 最终发布的首选 IP 时，本轮只做观察，不把另一个 IP 的测量结果记到 Runtime 决策上。
- **反馈对象**：只有实际观测到的 IP 与 Runtime 决策动作一致时才提交反馈。不一致时记为 `attribution_failed`（已屏蔽），不发送请求、不增加有效反馈，也不惩罚原始决策。
- **计数口径**：`validFeedback` 只统计 Runtime 明确接受并成功归因的样本；尝试、接受、拒绝、过期、屏蔽、归因失败、运行错误和重复提交分别计数。被拒绝或重复的反馈不会训练模型，也不会撤销已经获得的资格。
- **幂等**：按 `decisionId`、模型代次和状态代次记录终态。重试、进程重启或重复消费同一条队列记录都不会重复计数；已接受或已被永久拒绝的决策不会再次提交。
- **可重试与永久拒绝**：超时、传输失败等可重试故障按退避重试；`unknownDecision`、动作不匹配等永久拒绝直接终止。重试次数耗尽后，记录移动到 `/etc/cf_ip/rill-feedback-dead-letter.json` 保留诊断，不静默删除待处理反馈。
- **丢弃原因可追溯**：凡是被屏蔽的样本（`censored`），原因都会写入结构化的 `feedbackEvents[].reason` 与 `feedbackLedger[].reason`（例如 `host_outcome_blocked`、`context_fingerprint_changed`、`runtime_unavailable`），不只留在日志里。运行环境缺失、被关闭或不可执行时，到期的待处理反馈同样记为 `censored` + `delayedRejected`，不会静默消失。

### 5.1 安全候选与自动恢复

安全候选要求 `eligible`、丢包率、吞吐量、连接/握手/首字节/总耗时等证据完整且合法。缺失、`null`、非数字、负数、非有限值或明显越界一律视为“证据不足”，不再用 `0` 代替。没有安全候选时恢复原生排序，并把本轮标记为观察而不是辅助。

隔离恢复使用 `decisionId`、血缘、环境指纹、模型代次和状态代次关联窗口记录；合法的未完成延迟反馈可以存在，不会造成窗口错位。未知决策、混合新旧格式或证据不一致时保守放弃恢复。恢复前备份资格与元数据，失败可回滚，重复执行幂等。

### 5.2 升级迁移

环境指纹在 3.2.0 增加 `bypassProxyEnabled`。从 3.0.0-r2 升级且其余配置不变、代理路径仍为默认开启时，模型、历史、证据和待处理反馈原样保留，只把 Assisted/Guarded 资格降为 Shadow 并要求重新验证；新增的接受样本和可比较评估达到门槛后自动恢复资格。若代理路径确实改变，仍按测量环境变化隔离旧模型，不能通过忽略新字段绕过。

### 5.3 状态字段口径

状态接口里三个字段各司其职，不要混用：

- `qualificationState`：资格文件里**记录**的状态（`cold`、`learning`、`shadow`、`shadow-qualified`、`guarded-assisted`、`reset-required`）。
- `runtimeQualified`：运行期判定 `cfip_rill_qualified` 此刻的结果，同时校验重新认证标记、迁移完成性、评估健康与新鲜度。它与真正决定本轮是否辅助的判定同源；`learningState` 也由它派生，因此半迁移窗口（指纹已提交、资格尚未重新认证）不会显示“智能选址已生效”。
- `learningState` / `learningReason`：给操作者看的一句话状态。资格看起来合格但 `runtimeQualified=false` 时显示「暂时使用原生选址」并给出 `qualification_not_verified`；迁移或重新认证未完成时显示「正在学习」并给出 `context_migration_revalidation`。

## 6. 如何理解“已应用”字段

当前 Adaptive/事务 JSON 中：

- `transactionApplied` / `appliedCandidates`：可信优化决定是否被接受及对应候选；
- `hostsApplyState`：`disabled`、`waiting`、`cleaned`、`no_targets`、`applied`、`partial`、`conflict`、`failed` 等 Hosts 文件结果；
- `hostsRecoveryState`：`not_attempted`、`not_required`、`verified`、`unknown`、`failed` 等恢复证据；
- `dnsState`：独立的 DNS 抽样状态，不等于客户端已生效。

所以 `transactionApplied=true` **不表示 Hosts 一定写入成功**；`hostsApplyState=applied` 也不表示 DNS 或代理已经使用新地址。可信快照保存、候选质量、Hosts 文件、DNS、LAN 发布和恢复状态必须分别判断。

## 7. 推荐使用路径（非强制）

1. 原生模式 + 默认真实目标验证先跑通；
2. 需要时使用复用减少重复完整测速；
3. 想观察 Rill 时先观察模式，查看真实资格和回退，再决定是否辅助模式；
4. 自适应测量可保持默认观察模式，理解审计与估算后再考虑保护模式；
5. 不为“AI”“节省比例”或固定样本数牺牲证据质量。3.2.0 没有下调任何资格门槛，只收紧了证据校验（缺失/非法/越界指标不再按 `0` 参与比较）并恢复了训练错误率健康门；这两项都会让降级更容易发生，而不是更少。

状态异常时转到 [排障](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Troubleshooting.md)；参数含义见 [测速参数](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Test-Settings.md)。

## 8. 测试说明（开发）

以下测试覆盖本次可靠性修复，可在仓库根目录直接运行（真实 Runtime 用例需传入 `rill-runtime` 二进制）：

| 测试 | 覆盖内容 |
| --- | --- |
| `tests/rill-safe-candidate-evidence.sh` | 缺失/null/非法/负数/越界指标不算安全候选；请求 4 个 IP、安全范围 3 个时的补齐 |
| `tests/rill-feedback-attribution.sh` | 决策动作不可变、观测不一致屏蔽、接受/拒绝/过期/归因失败/运行错误/重复计数与幂等 |
| `tests/rill-long-run-200.sh` | 64 条滚动窗口、第 65/100/200 次决策、拒绝反馈不训练、负奖励正常训练 |
| `tests/rill-recovery-window-identity.sh` | 合法未完成延迟反馈、未知决策保守失败、混合格式、重复恢复幂等与备份 |
| `tests/rill-context-migration-v2.sh` | 3.0.0-r2 指纹升级、分层保留与 Shadow 重新认证、真实路径变化隔离 |
| `tests/rill-real-runtime-attribution.sh <bin>` | 真实 Runtime 的 scoped decide、探索动作与评分第一名不同、动作绑定、动作不一致拒绝、重复确认与超时 |
| `tests/rill-real-runtime-autonomy.sh <bin>` | 真实 Runtime 的冷启动→辅助→降级→恢复与不可用回退完整生命周期 |
| `tests/rill-context-migration-atomic.sh` | 迁移两步之间的中断（含指纹写入失败注入）、旧顺序半迁移修复、重复执行幂等且不重置重新认证基线、重新认证通过后不再被降级、真实上下文变化清除迁移标记并恢复合格 |
| `tests/rill-learning-state-derivation.sh` | 8 个状态派生场景：健康且上次辅助、已回退原生、尚无运行、运行环境不健康、资源紧张、仅观察、未合格、隔离恢复，另加半迁移窗口、重新认证完成后恢复、评估硬过期三类，均要求与 `cfip_rill_qualified` 同源 |
| `tests/rill-state-and-delayed.sh` | 状态迁移与延迟反馈：到期重观测、队列损坏隔离、运行环境缺失时到期样本记为 `censored` + `delayedRejected` 并带 `runtime_unavailable` 原因 |
| `tests/rill-qualification-rolling.sh` | 拒绝反馈不训练、Runtime 错误进入滚动窗口并触发错误率降级 |
| `tests/rill-feedback-dead-letter.sh` | 重试预算耗尽的反馈进入 dead-letter、计数一次且后续写入不丢失 |

`tests/rill-guarded-assisted.sh`、`tests/rill-decision-confidence.sh` 已同步到新契约：安全范围外的 Runtime 选择只观察不宣称辅助。

口径说明：仓库共有 62 个 `rill-*.sh`。其中 57 个可在无真实 Runtime 的快速套件中运行；另外 5 个需要真实 Linux 二进制或长时运行：`rill-real-runtime-attribution.sh`、`rill-real-runtime-autonomy.sh`、`rill-real-runtime-full-lifecycle.sh`、`rill-feedback-integration.sh` 在独立的 runtime job 执行，`rill-context-requalification-lifecycle.sh` 在主 job 的慢速用例中执行。本轮真实 Runtime 验证使用 `rill-openwrt-packages` v1.9.0-r1 包内二进制（x86_64 7.8 MB，构建源 `stable-main-14fabff`），与本文件第 53 行的集成基线一致；4 个真实用例的原始输出与制品校验值保存在 `docs/verification/rill-runtime-1.9.0/`。这些记录只证明 Runtime 协议与 CFI 消费逻辑，不含 OpenWrt 实机或签名验证。

