# Changelog

## 3.2.2-4 — 升级备份保留策略（2027-01-01）

- 配置迁移脚本成功结束后会裁剪旧的 `pre-upgrade-*` 配置备份，只保留最近 3 份（可用 `CFIP_MIGRATION_BACKUP_KEEP` 调整为 1–99，非法值回退 3）；无需改动配置的迁移也会收敛历史遗留的超额备份，迁移失败回滚时不会清理旧备份，目录内其他文件不受影响。
- 同步更新回滚与升级文档，并补充默认值、非法值回退、无变更裁剪、失败不裁剪的回归测试。
- 同步提升两个软件包发布号至 `3.2.2-r4`。

## 3.2.2-3 — CFI 自适应候选与 Rill 延迟反馈修复（2026-12-31）

- 修复受保护候选合并把文件路径而非 JSON 内容传给 `merge-protected` 标准输入的问题，恢复 CFST 候选与 DNS Anchor 一起进入自适应计划；实机候选数由 1 恢复为 13，计划与复核覆盖全部候选。
- 修复 Rill 延迟反馈排队时记录主轮全候选池上下文的问题：改为按选中目标生成单目标作用域上下文，延迟复核不再因 `measurement_context_changed` 被必然拒绝；补充对应回归测试。
- 同步提升两个软件包发布号至 `3.2.2-r3`。

## 3.2.2-2 — 通用验证目标探测修复（2026-12-27）

- 修复通用验证目标粗筛阶段把候选文件路径误当作 `v-lines` 命令行参数的问题：改为从标准输入读取候选列表，并为后台探测任务隔离标准输入，避免并发探测吞掉后续候选；补充对应回归测试。
- 修复通用验证目标粗筛阶段未设置测量截止时间时直接引用 `CFIP_MEASUREMENT_DEADLINE` 导致 `set -u` 下报未绑定变量的问题，改为 `${CFIP_MEASUREMENT_DEADLINE:-0}`，恢复主机合约测试。
- Mark 测量执行文件架构矩阵扩展至 11 个架构。
- 同步提升两个软件包发布号至 `3.2.2-r2`。

## 3.2.2-r1 — 技术详情卡片统一与验证目标修复（2026-12-27）

- 统一 LuCI“技术详情”卡片与复制按钮，概览、诊断、设置和验证目标中的原始错误与诊断输出使用同一展示样式，并补充中英文错误提示本地化。
- 修复公网验证目标配置了 Hosts 绑定时被误拦截的问题：仅拒绝本地/保留域名与本地 Hosts 别名，公网域名继续使用上游 DNS 与 `--resolve` 固定候选地址验证；同步收敛验证目标暂存与边界校验。
- 更新相关回归测试，提升 `VERSION` 至 `3.2.2`，两个软件包发布号重置为 `3.2.2-r1`。

## 3.2.1-8 — 概览引导布局与自动检测提速（2026-12-26）

- 调整 CFI 概览页区块顺序为「状态块 → 迁移提示块 → 新手引导块」：升级迁移提示紧跟状态块并始终位于引导之前；新手引导显示期间状态块收为单行紧凑小板，引导收起或自动完成后恢复完整标题与说明状态块。
- 优化只读验证目标自动检测：总预算默认提升为 30 秒（`CFIP_VT_AUTODETECT_TOTAL_SEC` 可调 1～60 秒）；DNS A/AAAA 查询并发执行并按 IPv4 → IPv6 合并去重；DNS 53 路径证明对成功结果增加 30 秒短时缓存（`CFIP_VT_DNS_PROOF_CACHE_SEC` 可调 0～300 秒，失败不缓存）。
- 自动检测的 TCP 预检按最多 2 个地址分批并行、取满 2 个可达地址即停；后续探测改为分阶段限量并发，确认协议分支后立即早停其他分支；显式端口 HTTPS 握手失败时保留一次同端口明文 HTTP 回退。
- 第二个解析 IP 复核遇到预算耗尽或超时时，返回 `measurement_budget` 并标记不确定，不再误报为多 IP 结果不一致；同步更新 `docs/GENERIC_VALIDATION_TARGETS.md` 与 `tests/validation-targets-autodetect.sh`。
- 同步提升两个软件包发布号至 `3.2.1-r8`。

## 3.2.1-7 — 弹窗内错误反馈修复（2026-12-26）

- 修复 LuCI 确认弹窗和 Mark 组件修复弹窗的错误提示显示在页面层、被弹窗遮罩挡住的问题：弹窗打开时 `utils.noticeError()` 改为把错误横幅插入当前弹窗标题下方，并保留技术详情。
- 通用确认弹窗 `utils.confirmAction()` 不再在点击确认时立即关闭：执行期间禁用按钮，失败时保留弹窗、在弹窗内显示错误并恢复重试，成功后才关闭；异步拒绝且调用方未自行提示时显示兜底错误。
- Hosts 开关确认返回异步切换流程；Mark 修复弹窗重试前清除上一次弹窗内错误。
- 补充中英文“操作失败”文案、弹窗错误横幅样式和前端回归测试 `tests/luci-modal-errors.cjs`。

## 3.2.1-4 — 通用验证目标与智能筛选（2026-12-23）

- 新增通用验证目标：HTTP/HTTPS、WebSocket、gRPC、TLS、TCP 五类探针，支持端口、路径、方法、Headers、HTTP 版本、状态码、Content-Type、响应头、SNI、ALPN、超时与期望配置；旧 `validation_domains` 保留兼容，配置 `validation_targets` 后切换为通用目标。
- 新增设置页内嵌验证目标面板与只读自动检测（仅路由器后端执行，15 秒预算）：域名/路径/URL/显式协议前缀输入，多 IP 稳定性与随机路径 catch-all 检查，失败或不确定时给出最少回退选项；不新增页面或菜单。
- 新增 DNS Anchor 与 `dns_resolver`：显式上游 resolver 只向该地址做 UDP/TCP 53 查询，不使用系统解析或 hosts 映射；支持带接口作用域的链路本地 IPv6；443 与非 443 目标端口按候选 IP 逐一证明 TCP 路径；mark 模式缺少 DNS helper 时跳过 Anchor 并记录原因。
- 新增智能筛选：受保护候选（DNS Anchor/当前结果）进入 adaptive 计划前置且不被预算截断，超容量时整轮受控失败；每轮仅从成功 Anchor 的 `CF-RAY` 计算 colo（不写回 `speedtest_cfcolo`）；短名单优先受保护/延迟窗口/本轮 anchor colo；额外采样复核中位数、flaky、低置信度与未复核回退；显式 `speedtest_cfcolo` 保持硬约束。
- 执行器/协议不支持错误作为整轮错误处理并保留旧结果与 Hosts；reuse 校验目标指纹、resolver 与规则版本；adaptive/Rill 环境上下文纳入目标和 resolver，变化后旧特征与历史不再沿用。
- 新增文档 `docs/GENERIC_VALIDATION_TARGETS.md` 与测试 `tests/validation-targets-config.sh`、`tests/validation-targets-autodetect.sh`、`tests/validation-probes.sh`、`tests/validation-targets-filtering.sh`；CI 增加筛选测试与 `cfip-mark-curl` 编译检查。
- 更新 `cloudflare-ip-mark-exec` 的受限测量 helper `cfip-mark-curl`：支持响应头输出、收到响应头后提前结束（`--abort-after-headers`）、按状态码中止（`--abort-on-status`）、从环境变量读取认证信息（`--auth-env`）与通用写出版本，用于 WebSocket/gRPC 等协议验证；同步提升两个软件包发布号至 `3.2.1-r4`。

## 3.2.1 — IP 池刷新、Rill 反馈与直连检测修复（2026-12-20）

- 修复 fw4 连接状态映射和子链放行导致的测速误拦，检查出站链默认策略，保守处理无法完整解析的地址集合。
- 修复缺少可选 OpenClash 配置时 CFST 更新提前退出的问题，恢复 24 小时更新检查间隔。

- 按来源刷新 IP 池。DustinWin 每 12 小时检查一次，其他远程来源默认每 6 小时检查一次。页面显示最近成功时间、缓存状态和下次预计刷新时间。
- 定时维护独立处理 Rill 延迟反馈，并根据测速计划错开执行。测速请求到达时，维护任务处理完当前一项后让出写锁。
- 将“绕过代理”移入独立的“测量路径”分区，修正切页后的失败提示、OpenClash 识别和上次测速时间显示。
- 诊断页优先显示最近 10 次成功测速的时间及优选 IP，并补充反馈队列状态。
- 更新已通过资格验证的 Rill Runtime 依赖至 1.10.0-r2。

## 3.2.0-r2 — Rill 运行时升级（2026-12-19）

- 将共享运行时锁定到通过资格验证的 Rill 1.10.0-r1，保留现有选址逻辑和最低兼容版本。

## 3.2.0 — 自适应测量 v2（2026-12-18）

### Rill 全自动智能选址可靠性修复（3.2.0-r1）

- 决策身份与反馈对象分离：`decisionId` 与 Runtime 的 `selectedActionId` 保持不可变绑定，另记 `runtimeSelectedActionId`、`runtimeTopScoredActionId`、`authorityActionId`（CFI 最终首选）和 `actionScope`。自动模式只把通过安全检查的候选交给 Runtime 决策，避免安全过滤事后改写选择后产生 `stateMismatch`。
- 反馈归因收紧：实际观测 IP 与 Runtime 决策动作不一致时记为 `attribution_failed` 并屏蔽，不发送请求、不计入有效反馈、不惩罚原始决策。`validFeedback` 只统计 Runtime 明确接受且成功归因的样本，新增 attempted/accepted/rejected/expired/censored/attributionFailed/runtimeError/duplicateSuppressed 计数。按 `decisionId` + 模型代次 + 状态代次建立幂等台账，重试、重启和重复消费不会重复训练；永久拒绝直接终止，可重试故障按退避重试，耗尽后移入 dead-letter 保留诊断。
- 安全候选证据收紧：缺失、`null`、非数字、负数、非有限值、明显越界的丢包率/吞吐量/连接/握手/首字节/总耗时视为证据不足，不再以 `0` 默认值当作“最快”。该校验用于 Rill 的安全候选范围与 assisted 发布前复核；Adaptive Guarded 仍是独立的预探测机制，不复用该校验器，也不是 Rill 的安全候选来源。无安全候选时恢复原生排序，且不把未实际参与的决策显示为 assisted/high。保留多 IP 自动补齐与原始候选元数据。
- 隔离恢复按 `decisionId`、血缘、环境指纹、模型代次和状态代次关联滚动窗口；允许合法的未完成延迟反馈存在，区分窗口自然淘汰、证据缺失与数据损坏；旧版匿名记录走严格保守的兼容路径。恢复前备份、失败可回滚、重复执行幂等，不删除有效模型、历史记录或待处理反馈。
- 新增环境指纹 schema v2 升级迁移：3.0.0-r2 升级且测量路径等价时保留模型、历史、证据和待处理反馈，仅将 Assisted/Guarded 资格降为 Shadow，并要求迁移后的接受样本与可比较评估重新验证；代理路径真实变化仍按测量环境变化隔离。
- LuCI 主页面新增「正在学习 / 智能选址已生效 / 暂时使用原生选址 / 正在自动恢复 / 需要处理」简明状态，高级诊断展示接受、拒绝、屏蔽等真实反馈计数；同步中英文翻译。
- 新增测试：`rill-safe-candidate-evidence.sh`、`rill-feedback-attribution.sh`、`rill-long-run-200.sh`、`rill-recovery-window-identity.sh`、`rill-context-migration-v2.sh`、`rill-real-runtime-attribution.sh`、`rill-real-runtime-autonomy.sh`；更新 `rill-guarded-assisted.sh`、`rill-decision-confidence.sh`、`rill-qualification-rolling.sh` 以覆盖新契约。
- 环境指纹迁移改为原子顺序：先降资格（Shadow + 重新认证基线），再提交新指纹。两步之间中断只会停在“未迁移”或“已完整迁移且需重新认证”，旧顺序留下的半迁移文件在下次 guard 运行时自动修复；`cfip_rill_qualified` 增加“重新认证未完成即不可用”的硬约束。
- 反馈 Runtime 错误重新进入滚动窗口（`error:true`、`attributed:false`），恢复 `training_errors`/错误率健康门与对应的降级用例；有效训练样本仍只统计 accepted。
- 队列丢弃不再静默：到期记为 `expired`（`feedbackExpired` 有真实递增路径），上下文/代次/分区/观测缺失与被屏蔽的 host 结果记为 `censored`，重复消费记为 `duplicateSuppressed`，同时保留 delayed 轴计数。
- `learningState` 按上次实际执行模式与实时健康派生：资格合格但上一轮回退原生、Runtime 不健康或资源紧张时显示「暂时使用原生选址」，不再误报「智能选址已生效」。
- 安全候选范围受 `safe_top_k`（默认 3）限制属于设计行为，低于请求 IP 数时写入一条去重日志说明原生结果补齐，避免看起来像静默停用。
- 迁移与合格判定修正：guard 的修复分支排除已写入 `revalidationCompletedAt` 的情况，重新认证通过后不会再被下一轮 guard 降级；真实上下文变化时清除 `contextMigrated` 标记，重建资格后可正常恢复合格，不会被旧标记永久拒绝。
- 反馈错误行按决策合并（同一 payload 的多次重试只记一条），避免瞬时故障把 40 条窗口的错误率推到 12.5%；队列剩余三条丢弃路径（测量路径干预、测量上下文变化、原始测量不可信）也改为 `censored` 计数。
- LuCI 不再重复派生学习状态，改由状态接口单一来源输出，避免两套判定漂移。
- 新增 `tests/rill-feedback-dead-letter.sh`；`rill-context-migration-atomic.sh` 增加指纹写入失败注入、重新认证后再跑 guard、真实上下文变化后重新合格三段用例。
- 纠正口径：有效反馈的「expired」现在有真实递增来源；本轮收紧的是证据校验与训练错误率健康门，资格门槛数值未下调；真实 Runtime 验证使用 `rill-openwrt-packages` v1.9.0-r1 包内二进制（x86_64 7.8 MB，构建源 `stable-main-14fabff`），不是 GitHub Release 直下的大体积产物。
- 状态接口与运行期判定同源：`learningState` 改为先走 `cfip_rill_qualified`（新增同名布尔字段 `runtimeQualified`），半迁移窗口（指纹已提交、资格未重新认证）不再显示「智能选址已生效」；资格看起来合格但无法证明时显示「暂时使用原生选址」+ `qualification_not_verified`。
- 运行环境缺失、被关闭或不可执行时，到期的待处理反馈不再被静默丢弃：计入 `feedbackCensored` 与 `delayedRejected` 两轴，原因记为 `runtime_unavailable`。
- `censored` 原因写入结构化证据：`feedbackEvents[].reason` 与 `feedbackLedger[].reason` 记录 `host_outcome_*`、`context_fingerprint_changed`、`runtime_unavailable` 等实际原因，不再只留一条日志。
- 真实 Runtime 验证留痕：在 `docs/verification/rill-runtime-1.9.0/` 保存 v1.9.0-r1 包内二进制的校验值与 4 个真实用例（attribution、full-lifecycle、feedback-integration、autonomy）的原始输出。
- 验证范围说明：浏览器级 UI E2E 已覆盖。`Real LuCI UI Gate` 在真实 OpenWrt 24.10.8 + LuCI 26.342 容器与 Playwright 中通过：交互断言 7/7（Hosts 表格新增/重置/保存并渲染已保存行、UCI 绑定、开关确认/取消与回读、来源刷新保留草稿、日志模态框、减少动态效果、RPC 错误态），以及 6 个主题 × 27 种视口 × 7 个页面（含根别名）共 1602/1602 项视觉矩阵全部通过。失败时门禁会打印当前 DOM 关键节点、console 错误与失败请求；Hosts 与 Candidate Sources 页补齐了 LuCI 26.x 不再自动注入的页面标题。

- Rill 只调整安全范围内的顺序，剩余名额按原生排名补齐。缺少有效决策时保留原生结果，不再将回退显示为高置信度辅助。
- 对已隔离旧快照并重新学习的设备，按模型代次、运行环境、决策和反馈核验新模型。通过后备份并重建资格记录，保留模型和原配置。
- 兼容未编译正则库的 OpenWrt 旧 JSON 过滤实现，修复自适应指纹和审计记录筛选。
- Rill 智能页改用「自动 / 仅观察 / 关闭」单选。自动模式复用原有辅助模式的逐轮资格与健康检查，保留已有配置，技术信息移入高级诊断。
- 自适应资格按当前配置独立计算指纹，按运行 ID 去重，指纹缺失时仅观察。状态查询与运行使用相同配置。新增可选的每周期审计次数，允许低频设备在不增加定时任务的情况下提高采样比例。
- 探索选择与固定审计周期解耦，内部调度器版本升至 3，旧版资格样本不参与新版决策。写入、状态查询及保护模式启用前逐条核对审计有效期，状态中增加采样需求。
- 运行健康统计排除未完成和已作废的审计。即使旧版可比较审计数量归零，也会清理过期的自适应告警，保留其他降级原因。
- 修复保护模式首批及扩展探测丢失 CFST 丢包率、吞吐量和来源字段导致的误回退。评分只读取允许的探测前特征，执行探测时按 IP 取回原始候选。
- 升级时隔离旧版漏选统计及缓存告警，保留运行失败和复验失败等独立指标。历史延迟按最近成功时间判断有效期。
- 调度器结合近 7 天的 HTTPS 延迟、失败记录、网段与机房成功率排序。近期样本不足时扩大部分小候选池的探测范围。默认观察模式仍完整验证候选。
- 修复小批量探索名额取整为零的问题。保留优先候选后，按配置比例向上取整分配探索名额。
- 区分漏选和严重漏选。漏选仍降低第一名召回率。替代 IP 的 HTTPS 总耗时增加至少 50 毫秒且慢至少 20%，或缺少可比较数据时，计为严重漏选。
- 修复状态页审计汇总为空的问题。升级后保留旧记录，按新版调度器和当前测量环境重新积累资格样本。保护模式重新达标前执行全量验证。
- 沿用 Rill Runtime 1.9.0-r1 集成基线，最低兼容版本保持 1.5.6。

## 3.1.0 — 测量直连能力（2026-12-17 发布）

以下为 3.1.0 各开发阶段的记录，正式版见 [v3.1.0-1](https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/tag/v3.1.0-1)。

- 新增统一的 Measurement Direct Path 层（`usr/libexec/cf-ip/direct-path.sh`）：在测量前用 `nft -j list ruleset` 的结构化结果判断本机 OUTPUT 链是否会影响候选地址的 HTTPS/TCP 流量，优先复用防火墙中已经存在的进程身份豁免，而不是假设某个固定 GID 或链名。
- 直连结果分为 `native` / `identity` / `mark` / `combined` / `unsupported` / `disabled`，并记录 `proven` 与具体原因（如 `socket_mark_not_enforceable`、`local_output_interception_unresolved`）。无法建立可信直连路径时停止发布新结果，保留上一份可信结果与 Hosts 映射。
- `probe-exec` 重写为统一执行器：继续清除代理环境变量，`identity` 模式下通过 `start-stop-daemon` 切换测量子进程的 UID/GID，并校验最终身份；身份格式非法或降权失败时以 125 失败关闭，不再静默以普通路径测速。
- CFST、HTTPS 候选验证、Reuse 复验、Adaptive Measurement、Rill 采样与 Holdout 验证统一经由同一执行器；候选来源下载、CFST/Rill Runtime 更新和 LAN 发布保持原有网络路径。
- 运行生命周期增加指纹校验：候选池就绪后记录权威规则指纹，发布前若直连机制或规则集变化则拒绝发布，并复用现有 `measurement_path_intervention` / `measurement_path_changed` 状态契约。
- LuCI 概览将“Measurement protection”行升级为“Measurement path”，显示当前机制、IPv4/IPv6 就绪状态与简明原因；保留“绕过代理”开关（默认开启），不增加代理类型选择器。更新中英文翻译。
- 兼容旧 `probeGuard`（`standard`/`exempt`/`openclash`/`blocked`/`off`）的状态读取与 Reuse 策略；无防火墙清单时按“未知不等于直连”继续，而不以检测到任意规则为由拒绝测速。
- 新增规则夹具与测试：`tests/measurement-direct-path.sh`、`tests/measurement-direct-path-nft.sh`，重写 `tests/measurement-proxy-guard.sh`。规则 JSON 由真实 nft 在隔离网络命名空间生成；真实代理软件的实机集成验证不在本阶段范围内。
- 本条目为开发线记录，不创建正式 Release/Tag，也不代表已经通过各代理软件的实机验证。

### 第二阶段补强（开发中，未发布）

- 规则判定修复：未知条件不再被当作“不匹配”跳过。未知条件上的 `jump`/`goto`、Mark 写入、无法建模的动作现在保守返回 `uncertain`，由 `rule_semantics_uncertain` 拒绝发布；`ip daddr !=` 取反、多个目的地址条件的交集、CIDR/前缀以及“仅部分候选命中”均按真实语义处理。
- 多候选与部分豁免：某个候选被 socket 豁免不再代表整个候选池安全。只有完整覆盖本次候选范围的豁免才能用于 `identity`，否则停止发布，避免误放行。
- 提交契约：绕过代理开启时，权威阶段必须得到 `proven=true` 才允许继续；防火墙不可读、规则无法判断或候选范围待定都不再进入 CFST、排名、学习或 Hosts 发布。关闭绕过代理时保留普通测量语义。
- Reuse 先建立候选范围再重新做权威判定，不再信任启动初查的 `proven`。
- 状态分离：`--status` 新增 `measurementPathCurrent` 与 `measurementPathLastRun`；当前条件失败不再被历史 `proven=true` 覆盖，设置页主状态只读当前条件，历史测量证据单独标注。
- IPv6 与 PPPoE：身份豁免候选按实际地址族提取（不再固定 IPv4）；`pppoe-wan`/`pppN` 视为普通 WAN 出口，只有 TUN/WireGuard 等明确隧道设备才拒绝。
- Hosts 页面：恢复轨道+滑块的滑动开关，移除冗余启用文字；启用/停用、域名保存、手动同步共用同一写操作互斥；保留未保存草稿；诊断折叠改名为“检查详情”。
- 设置页：绕过代理保留原生 `form.Flag`，状态区固定为代理环境、直连机制、IPv4、IPv6 四项，其余放入折叠诊断；未识别代理品牌显示“未识别”，不按机制猜测。
- **Mark-only 已提供可选实现**：新增独立 `cloudflare-ip-mark-exec` 包，包含固定 CFST v2.3.5 的最小 `SO_MARK` 补丁和受限 HTTPS 适配器。隔离 Linux netns 24/24 与 OpenWrt 24.10.8/musl 预检通过；只有执行包、Mark/掩码、完整规则路径及同 Mark 候选路由均获证明时才进入 `mode=mark`。未安装或证据不足时仍安全报告 `socket_mark_not_enforceable` / `mark_execution_not_proven` / `route_evidence_uncertain`。真实插件只完成 PassWall2 特定 REDIRECT 模式和 OpenClash 身份模式的代表验证，不代表所有品牌、下载阶段、PPPoE 或复杂策略路由均已兼容；详见 `validation/PHASE3-REPORT.md`。

### 模拟直连 harness（本地验证，未发布）

- 新增 `tests/simulation/` 四层 harness：A 用真实 nft 规则夹具驱动解析器，B 验证 `probe-exec` 执行契约，C 用真实 `run_v2` 发布门禁验证成功/失败关闭与 Reuse 拒绝，D 在一次性 user+network namespace 中用真实内核验证 redirect 与 socket-group 豁免。
- 夹具由真实 nftables 载入后 `nft -j list ruleset` 导出，覆盖 OpenClash `skgid`、PassWall `skuid`、PassWall2 掩码 mark、HomeProxy 多 hook/TPROXY/IPv6 的代表性形态；唯一手写夹具 `unknown_cgroup_mark` 在文件内说明原因，生成脚本会拒绝来源不明的 JSON。
- 本机恢复 nftables/tcpdump 后，D 层实测：OUTPUT redirect 命中假代理、`skgid 65534` 直连同一地址、早链 `return` 不豁免晚链、规则计数器增长、解析器对实时规则集给出 `identity/proven`。同时记录 OUTPUT redirect 对 `getpeername` 不可见，直连只能由应答端点、计数器与规则共同证明。
- 四层全部通过（A 17、B 9、C 6、D 13 项），原始证据保存在 `tests/simulation/evidence/`。该记录属于早期规则级与内核级验证；后续真实插件与 Mark 执行证据以第三阶段报告为准，不把早期夹具数量当作最终实机兼容结论。


## 3.0.0-r2 — 候选修复，尚未发布

- 修复自定义 `cron_interval` 因配置读取语句缺少分隔符而始终回退为 `6h` 的问题；预设与自定义表达式共用同一解析器，CLI、RPC、迁移和实际 cron 校验结果一致，非法配置不再被静默接受。
- 修复 OpenWrt 25.12 ujail 中 `/etc/hosts` 单文件绑定在原子替换后仍持有旧 inode 的问题。CFI 在受管 dnsmasq 实例的已挂载 `conf-dir` 中使用独立 drop-in 与目录内 Hosts 投影；首次启用允许一次 dnsmasq 重启，日常更新只原子替换投影并发送 `SIGHUP`，不重启 OpenClash，也不修改 `/etc/config/dhcp`。
- `/etc/hosts` 继续同步供 OpenClash、Mihomo 和其他直接读取系统 Hosts 的组件使用；DNS 投影来自同一份已提交内容，写入失败会回滚，运行时目录丢失或重启后由 CFI 恢复。禁用 Hosts 或卸载只清理 CFI drop-in、投影和托管块。
- 升级迁移会持久化暂停原因、旧代理模式、验证域名是否迁入及备份路径，并在概览提供检查与确认恢复入口。旧代理模式仍会暂停自动优化，不会重新启用代理节点写入。
- 概览区分调度健康、最近一次测速/发布结果与当前 Hosts/DNS 健康；`--status` 同时校验只读运行配置，cron 存在但配置无效时不会误报健康。手动同步成功后保留当前 DNS 指纹与抽样结论，历史运行警告仍保留在历史/最近结果中；conf-dir 未就绪会触发一次有界启动重试，禁用时即使 drop-in 已丢失也只清理投影，不会重新激活。
- Hosts 页补充 OpenClash/Mihomo 使用别名、SNI/Host 保留、`use-hosts` / `use-system-hosts`、共享池 Top-N 与“第 N 个地址”的区别，以及只读 DNS/ujail 回读诊断。
- 增加通用测量路径风险提示：清除代理环境变量和 `curl --noproxy` 不等于证明 CFST 未经过透明 DNAT/TUN；不停止代理、不修改第三方防火墙或代理配置。
- LuCI 增加 CFI 专属菜单结构版本检测，清理已废弃代理页面的旧会话菜单缓存；只在无未保存表单时刷新一次，不清空全部 storage、不退出登录。
- 增加 v3.0.0-2 配置/迁移/Hosts 事务回归、真实 dnsmasq 连续更新与 PID 稳定性测试、旧菜单缓存测试。实机与正式发布资格以对应验证记录为准，本条目本身不表示已经发布或全部环境通过。

## 3.0.0-r1

- **不兼容变更**：移除 OpenClash、PassWall、PassWall2 和 HomeProxy 的节点写入功能。依赖自动更新代理节点的用户请先确认替代方案，再升级。LAN 结果发布仍可选用。
- Hosts 支持为每个域名单独指定优选 IP 数量，显示实际映射，并按域名和地址族检查 DNS 结果。
- 升级时将旧版域名和数量迁移为逐域名绑定，将原目标域名迁移到验证域名列表。升级前请备份配置，升级后请核对绑定和验证域名。
- 加强 Hosts 配置写入后的回读、异常恢复和测速路径校验，避免复用与当前候选 IP 不匹配的结果。
- 更新中英文说明和中文界面翻译，明确 Rill 诊断失败后的重试操作。

## 2.7.2-r4

- 同步 Rill Runtime 限定契约：稳定线仍为 1.5.6，限定构建从 `stable-main-a2fb93a` 前进到 `stable-main-50175cd`，OpenWrt 包为 `78ba109` 的 `1.5.6-r11`，对应 `qualify.yml` 运行 `45984125953` 通过（schema 4）。包内兼容声明 `minVersion` 仍为 1.5.6，无需改动。
- 该变更只影响发布校验所依据的运行时身份，不改变 Cloudflare IP 主包功能；按仓库规则随一个 release 发布，以确保 tag、限定清单与包复用同一份契约。

## 2.7.2-r3

- 修复 OpenWrt 25.12 上 Hosts 的 DNS 校验始终显示「DNS 尚未验证」：dnsmasq 运行在 ujail 沙箱里，`pidof dnsmasq` 会同时列出沙箱外壳和守护进程，旧逻辑把它当成两个实例而跳过校验与 `SIGHUP` 重载。现在按进程自身的 argv[0] 识别真正的 dnsmasq 并排除外壳，重载照常发出。
- dnsmasq 配置文件同时支持 `--conf-file=` 与 procd 实际使用的 `-C` 形式，`no-hosts` 检查对两者都生效。
- 新增 ujail 场景回归用例，覆盖「外壳排在前面时仍只向守护进程发一次 HUP」。

## 2.7.2-r2

- 错误面板中「技术详情」折叠块与紧随其后的「重试」等操作按钮之间按主题间距变量留出上边距，复制按钮不再与操作按钮贴边；间距只作用于相邻按钮，不再影响日志页独立的技术详情布局。
- Hosts 页把状态区与表单拆成两张独立卡片，不再嵌套在同一张卡里靠横线分隔；移除原本就不显示的重复 `h2` 标题（页面标题由顶部标签栏提供），避免部分主题下出现多余大标题。
- Hosts 页底部改回 LuCI 原生保存栏（保存并应用 / 保存 / 重置），不再自定义按钮容器和样式；手动同步保留为表单里的原生 `cbi-value` 行，关闭 Hosts 或无可用结果时禁用。
- 手动同步按钮补充表单标签关联，并统一未保存修改分支的返回类型。
- 重新构建中文 LMO，修复 Hosts 页「目标域名」说明在设备上仍显示英文的问题。

## 2.7.2-r1

- 大型历史、诊断和日志数据改由文件或标准输入传给外部 JSON 过滤器。状态和证据写入先验证 JSON，CI 检查常见的高风险参数传递写法。
- 升级时补齐 Hosts 和局域网发布配置。局域网发布移到「设置」，IP 复用时也按发布开关处理监听。
- 服务模式支持「无」，可独立测速并按设置同步 Hosts 或发布结果。Hosts 的 IP 数量选项跟随保留数量，并简化填写提示和按钮布局。

## 2.7.1-r1

### 变更

- 新增「Hosts 优化」：设置页提供默认关闭的开关，并新增独立 Hosts 页面，可查看同步状态、DNS 作用域与错误，执行保存、重置与手动同步。启用后只在 CFI 事务成功复用或提交后，把已验证的结果写入 `/etc/hosts` 的标记块，支持 Top-1 / Top-N / 全部、IPv4/IPv6、域名规范化与 punycode；保留块外内容，检测块外同名冲突与手工改动，原子替换并回读校验，失败自动回滚。Hosts 失败不影响优化事务本身。

### 修复

- 非 root 环境（如 CI runner）写入 Hosts 回滚快照时不再强行 `chown 0:0`：仅 root 设置 root 属主，非 root 保持当前属主与 `0600` 权限，修复 V2 host contract 测试在 CI 中必然失败的问题。

## 2.7.0-r3

- 日志诊断与 OpenClash 备份按需加载，优化智能优选布局，并修复 watchdog FIFO 描述符生命周期。

## Unreleased — shared Runtime management (package release 2.7.0-r2)

### 变更

- 修复安装/修复/更新/卸载后「上次检查」仍显示旧结论的问题：动作成功后用包管理器返回的新状态重写当前标签页里的检查结论（例如更新完成后从「有更新」变为「已是最新版本」）；状态查询失败时清除旧结论，页面加载时也会用当前包状态校正旧结论，避免继续提示已装好的更新。
- 修复慢速 `opkg` 触发的「XHR request timed out」被误报为更新失败：软件包操作现在临时把 LuCI 的 RPC 客户端超时由默认 20 秒放宽到 120 秒；若仍超时，页面会继续查询包管理器状态并在确认空闲后刷新，期间保持按钮禁用，避免第二次点击把仍在执行的安装/更新排成重复事务。
- 智能优选页按「普通用户优先」的信息架构重排：第一节 `Rill 概览` 放启用开关、模式、一句话运行状态、运行环境软件包状态（含版本）和「当前生效」——用户进页最先要判断的「是什么 / 开没开」全在这一屏；第二节 `Rill Runtime` 放「上次检查」结论行、紧随其后的「检查更新」按钮，以及安装 / 修复 / 更新 / 卸载等软件包操作，所有包管理动作收在同一节；第三节是「决策结论 / 学习情况」；测量策略、自适应设置与读数、运行健康、运行参数、实时状态收进「显示高级设置」，`Product Intelligence Summary` 仍是独立小节、不随折叠隐藏。所有原字段都保留，只是换了阅读顺序；多个同名 `anonymous` 段仍写回同一 UCI 段，保存行为不变。
- 修复「检查更新」被高级折叠吞掉的问题：折叠锚点原本用 `cbi-cf_ip-rill-_state`，而 `_state` 是 `Rill Runtime` 软件包区的第一行，导致整个软件包区（含「检查更新」）默认藏在「显示高级诊断」里。现在折叠只针对测量策略、自适应设置与读数、运行健康、运行参数、实时状态六段，首屏四段始终可见。
- Rill 状态查询不再反复探测 `sleep` 是否支持小数秒，也不再为每个配置项各起一次 `uci` 进程。握手、健康、检视三次调用原本各在自己的子 shell 里重新探测一次（支持小数秒的设备上每次 100 ms），现在由外层探测一次并导出给三者；`load_config` 读到的七十余个选项改由一次 `uci show` 快照提供，遇到不输出段落行的 `uci`（测试替身、异常安装）仍回退到逐项读取。容器内 `cfip_rill_status_json` 由 790 ms 降到 364 ms，`load_config` 由 434 ms 降到 73 ms，`--rill-self-check` 由 1.55 s 降到 0.55 s，`--rill-diagnostics` 由 1.46 s 降到 0.63 s；三处输出与改动前逐字节一致。
- 中文把共享组件的译法由「运行时」改为「运行环境」，与性能管理器同名。此前的译法两头都不占：中文界面把 `Runtime` 当英文专名留着（软件包状态、协议、通道等 55 处），少数几处又写成「运行时」；而「运行时」在中文里首先读作「正在运行的时候」，放在「运行时健康状态」「运行时通道」里会被当成时间状语。现在全站统一为「运行环境」，`Stable` / `Preview` / `Native` 仍保留英文专名；「上次运行时间」「下次运行时间」这类真正表示时刻的文案不受影响。
- Rill 软件包操作行的行标题不再重复按钮文字。安装/修复/更新/卸载四行的行标题原本与按钮一字不差（「安装 Rill 运行时」压着「安装 Rill 运行时」按钮），既没说出对象也没多给信息；现在行标题写对象（`运行环境软件包`、`CFI 软件包`），按钮写动作，与性能管理器同名同位置。
- 智能优选页的 Rill Runtime 软件包管理（检查更新/安装/修复/更新/卸载/更新 CFI）从「实时状态」里抽出来，独立成节放在 Rill 区块最前面；「实时状态」只保留只读遥测，调参项仍留在「Rill Runtime 接入」。
- 「检查更新」所在行的行标题由「Runtime 软件包管理」改为「软件源索引」，和性能管理器同名同位置：这一行做的是刷新统一软件源的索引，再顺带报告运行时有没有更新，用「软件包管理」当标题会让人以为它要改装什么。按钮文字与下面的说明保持原样。
- 同一节新增「上次检查」一行：点「检查更新」后把结论（`发现可用更新` / `已是最新版本`）和时间一起存进当前标签页，重载后以主题徽标显示；未查过时明写「本次会话尚未检查」。此前检查完只弹一次通知就刷新，通知被冲掉，「刚查过、是最新」和「根本没查」在页面上分不出来。结论放在这个有标题的事实行里，按钮区不带徽标；包状态行只保留版本与真正待更新的提示，不再重复「已是最新版本」，与性能管理器 Runtime 卡片采用同一拆分。结论只存在当前会话，关标签页即清。
- 单目标域名探测默认超时由 5 秒放宽到 8 秒（`probe_timeout`，可 1..30）：设备实测成功样本已到 3.3 秒，5 秒余量过薄，一次正常的慢握手就会被判失败并回滚整笔事务。
- 增加统一软件源 Runtime 管理器交互，提供 Runtime 状态、安装、更新及受限的同版本修复；Runtime 仍为 CFI 可选能力，Native 模式不受影响。
- 环境检测仅列出已检测到的代理软件；没有支持的软件时显示一次未检测到提示。
- 包构建、签名 feed 发布、干净安装与设备升级资格仍待验证；此条目不表示已发布。

### 修复

- 定时任务与 OpenClash 订阅更新/规则重建撞车不再误报「core or local controller is unhealthy」：预检健康检查首次失败后，若检测到 OpenClash 正在重载（`openclash_subs.lock` / `openclash_jobs.lock` 被占用，或核心 PID 在探测期间变化），先等待重载稳定（上限 `CFIP_OPENCLASH_RELOAD_SETTLE_SECONDS`，默认 30 秒）再复查一次；核心稳定但确实不健康时仍按原路径立即失败，不影响既有 fail-fast 语义与截止时间。
- 应用后校验的 settle 预算不再写死 30 秒：改为按 `探测数 × 探测超时 × 2 + 退避（2+4+8）` 计算（下限 30、上限 120，仍受全局 measurement 截止时间约束）。原先 2 个 IP × 2 个域名 × 8 秒一轮最坏 32 秒，预算连一整轮都不够，重试名存实亡；现在剩余预算不足以跑完整轮时不再启动重试，避免 `cfip_probe_one` 把最后几个探测截断成假超时。`outcome.json` 的 `serviceSettling` 同时记录 `roundBudgetSeconds`。
- `tests/v2-observation.sh` 的 settle 断言此前是 `case` 分支里的裸 `[[ ]]`，在 `set -e` 下失败不会中断脚本，等于永远通过；改为显式 `exit 1` 并在负向用例中确认会真的失败，`short_budget` 语义同步为「预算不足时不启动重试」（1 轮 / 4 次探测）。
- 应用后校验失败不再只留一句 `post-apply validation failed`：运行错误会带上失败探测数与首个失败的目标（如 `1/4 probes failed: 103.31.4.56 -> assets.hey.run (timeout) (limit 8s)`），概览页同时说明「新节点未通过实际访问校验、已自动回滚、旧节点仍在工作、可调大探测超时」，技术详情保留原始原因；结果徽标在真的回滚时标注「已回滚」。
- Rill Runtime 调用的 stderr 不再原样追加进 `cf-ip-auto.log`：三处 `2>>"$CFIP_LOG_FILE"` 改为有界捕获 + 单行摘要（`cfip_stderr_summary`，跳过 `bash -x` 的 `+` 追踪行并截断）。设备上的日志曾出现单次 1164 行追踪输出，占全文件 1185 行中的 98%，真实历史被埋掉；现在一次失败只留一行带时间戳的记录，且同类失败用 `cfip_log_once` 去重，成功后自动解除。

已发布条目只记录可由 exact-SHA CI 复现的用户可见变更；`Unreleased` 明确表示尚未发布或资格验证的候选。历史版本详情以对应 GitHub Release 的 `qualification.json` 与 Release notes 为准。

## v2.6.2-1 — 2026-11-13

### 修复

- 内置来源多选在无法完整显示选中项时折叠为「已选 N 项」，避免原生 MultiValue 第 4 项起只留 `···`、长标签被硬裁切；展开面板仍可看到全部勾选项，控件高度保持该主题原生高度（aurora 36.75px / bootstrap 30px）。
- 折叠样式直接作用于 `.cfi-source-picker`，不依赖正常渲染路径下并不存在的 `.cfi-form-map`；spacing 变量补 `.25rem` 兜底；隐藏原生 `···` 占位需要压过主题 `.cbi-dropdown[multiple][more] > .more` 的 `!important` 规则。

## v2.6.1-1 — 2026-11-13

### 修复

- Makefile 在 po2lmo 缺失时直接失败，不再静默生成空 lmo；去掉 msgid 首尾空白，使 `_()` 的 trimws 能命中翻译。
- 按钮组/操作列按主题 spacing 变量留间距，同页表格首列统一 `min-width:9rem` / 左对齐。
- 页脚容器改为 `div` 并移除自身 `border-top`，避免 bootstrap 裸 `footer` 选择器再次画出横线。

## v2.6.0-14 — 2026-11-13

### 修复

- 恢复被删掉的统一版本条 `.ys-tool-footer`：四仓共用同一段结构与样式，仅项目名、仓库链接与版本号按仓取值；窄屏（≤600px）隐藏标题与文字标签，只保留图标。
- 表格回归原生契约（`.tr/.th/.td` + `data-title`），窄屏堆叠交给主题；补齐页面加载失败时的错误兜底，避免空白页。

## v2.6.0-13 — 2026-11-10

### 修复

- 删除工具页页脚上方的 1px 分隔线：移除 `.ys-tool-footer` 的 `border-top` 及仅供其使用的 `--cfi-footer-border` 变量。设备实测该线由本项目声明（命中 `.ys-tool-footer`），Aurora 原生 `footer` 无边框；删除后 `.ys-tool-footer` 的 computed `border-top-width` 为 `0px`（深色/浅色均如此），页脚下方由 LuCI 原生 `.cbi-page-actions` 提供的分隔线保持不变。

### 备注

- v2.6.0-12 为这条线所做的 `--hairline` 配色调整随声明一并失效。回退：在 `.ys-tool-footer` 中恢复 `border-top: 1px solid var(--cfi-footer-border);` 并在 `:root` 恢复 `--cfi-footer-border: var(--hairline, var(--border-color, #d9e0e7));`。

## v2.6.0-12 — 2026-11-09

### 修复

- 页脚分隔线颜色改用主题 `--hairline`（`--cfi-footer-border: var(--hairline, var(--border-color, #d9e0e7))`）：Aurora 不定义 `--border-color`，旧 fallback 让 1px 分隔线固定为 `rgb(217,224,231)`，深色下对比度约 11.4:1；改用原生 hairline 后深色约 1.25:1，浅色与 Aurora 原生分隔线一致。无 `--hairline` 的主题仍按 `--border-color` → `#d9e0e7` 回退。

### 备注

- 仅 CSS token 变更，未改包内容契约；upnp / nginx 的同类缺失 fallback 另行对齐。

## v2.6.0-11 — 2026-11-09

### 变更

- UI 主题复用收敛（`99fd613`）：删除遮蔽 Aurora 原生 `.cbi-value` 网格、输入框宽度、表格边框/圆角/padding 与窄屏按钮缩放的 158 行自定义覆盖，修复深色表格亮边、设置页子项错位和移动端按钮拥挤；只保留原生样式覆盖不到的横幅、徽标对比度、徽标/统计卡几何与功能版式规则。
- Rill Runtime 依赖契约推进（PR #32）：`contracts/rill-runtime.json` 将 OpenWrt 包 pin 更新到 `0567336375f4cd3cae29c013699ca9279d0ace52`，qualification run `42169166493`（PASS，attempt 1），`manifestSha256` 同步为 `2b98f49d3154a3388876181f6ced9a923870a2e528061f36abf5b3fda0ae2517`；该候选的 consumer CI 21 个 job 全部通过。

### 备注

- 本版本在 `d0455c2` 的干净工作树上产出，未打 tag、未发布；`release-channel.json` 保持 `stable` 不变。

## v2.6.0-9 — 2026-11-05

### 修复

- LAN Result Publisher 就绪检查在 OpenWrt 24.10.8 当前 feed 的 `curl 8.22.0-r1` 上恒失败：`--max-time 1` 被 curl 以 `remaining timeout of 999 too small to resolve via SIGALRM method` 拒绝。就绪/端点检查改为 `--connect-timeout 2 --max-time 2`，发布器可在当前 curl 上进入 ready（P1-06）。
- publisher 测试改为使用真实 procd/uhttpd：uhttpd fixture 使用 shipped UCI 基线并隔离 rill state；procd fixture 断言注册的 interface trigger 并执行真实 reload。两者纳入 CI `publisher-runtime`。

### 文档

- 新增升级失败与 ENOSPC 回滚流程（`docs/ROLLBACK_AND_RECOVERY.md`），包含 `/usr/lib/opkg/status` 备份/原子恢复与 `opkg install --force-reinstall` 步骤。
- Stable Gate 维持 **NOT READY**：物理设备、多架构、24h soak、PassWall 真实网络、真机触控、真机断电/ENOSPC 仍未覆盖。

### 验证

- 真实 24.10.8 容器：两个 publisher fixture 与其余 7 个 publisher 测试全部 PASS；`tests/opkg-status-recovery.sh` PASS。
- 21 项 CI job 全绿（含新增 `publisher-runtime`）；Real LuCI UI Gate success。

## v2.6.0-8 — 2026-11-04

### 修复

- OpenClash 备份删除只在 `success === true` 时提示成功；失败时保留错误与备份文件，不再假成功刷新。
- RPC 失败与“未安装/空数据”分离：OpenClash、Sources、PassWall、Settings 的失败显示人类可读说明 + 可展开/可复制的技术详情。
- Sources 刷新不再整页 reload，保留未保存的自定义来源/预算草稿。
- Rill reset 成功后重新读取并反映状态；修复 LuCI `form.Button` 的 `ev.currentTarget` 事件参数导致的 busy 态缺失。
- 简体中文补齐：516 keys（JS 507 + menu 9），POT/zh_Hans/en 各 552 条；动态状态码与 raw error 进入语言门禁。

### 变更

- legacy 自更新下线：`AUTO_UPDATE=false`、`SELF_UPDATE_URL=""`；`--self-update` 返回失败（rc 1），自动运行路径不再 fetch 或替换脚本。
- Advanced 的弃用字段 `self_update_url` 改为只读；保留 UCI 字段以避免升级丢配置。
- `uhttpd` 从硬依赖移除，仅 LAN Result Publisher 在运行时探测；nginx/lighttpd 系统不会被动安装第二套 Web 服务。
- 统一错误呈现与动态状态映射；深色配色只由 LuCI/Aurora `data-darkmode` 决定。

### 验证

- 51 点七态矩阵：357 个状态单元，121 PASS / 236 N/A / 0 FAIL；覆盖算法 `PASS/(PASS+FAIL)=121/121=100%`。
- 真实 Chrome 125%/150%/200% 页面缩放 + 320 reflow：8 页 × 3 档 0 横向溢出、0 文字截断、0 主内容焦点环缺失；zh_cn 375/1280 共 16 页 0 英文残留、0 msgid 泄漏、0 截断。
- 本地测试盘点：254 个脚本，247 在 CI，7 个登记理由排除，0 遗漏；`tests/ci-test-inventory.py` 在 CI `workflow-lint` job 强制检查。
