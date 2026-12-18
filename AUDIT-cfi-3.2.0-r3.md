# luci-app-cloudflare-ip 3.2.0 第三轮全量审计报告

- 审计对象：`hello-yunshu/luci-app-cloudflare-ip`，分支 `yunshu/cfi-3.2.0`
- 审计提交：`0747b3282ce70da553748d9f5f03223a2d6e848c`（2026-12-18 20:31:36 +0800）
- 审计方式：只读。独立 detached worktree `git worktree add --detach /tmp/cfi-audit-r3 0747b32`；未改代码、未 push、未留 PR 留言；审计结束后 worktree 已清理。
- 环境：Linux x86_64；bash 5.2.37、jq 1.7、node v22.23.4、Python 3.13.5、shellcheck 0.11.0；当前用户 uid 1000（非 root）；无真实 `rill-runtime` 二进制；无网络；无 `msgfmt`、无 `make`。

## 1. 结论

**B-1、B-2 均已独立复现并确认修复；未发现新的阻断项。**

- B-1：重新认证完成后连续多轮 guard 不再降级，`qualified=true`、`state=shadow-qualified`、`revalidationCompletedAt` 与 `revalidationBaselineAt` 均保持不变；迁移后、完成前的多轮 guard 也不会重置基线。
- B-2：真实上下文变化会清除 `contextMigrated`/`contextMigration`；新上下文下资格重建后即使没有 `revalidationCompletedAt` 也能正常恢复合格，连续 guard 不再被永久拒绝。
- 全仓复扫发现 10 项非阻断问题（2 项 P2、8 项 P3），集中在状态口径、Runtime 缺失时的队列丢弃、censored 原因持久化、文档/测试描述一致性和测试断言强度；不含模型训练、资格安全门或迁移原子性的新回归。
- 结论：**可以进入发布验证（Release Verification）**。发布验证仍必须覆盖真实 Runtime、`msgfmt`、`make` 版本面、OpenWrt 构建/QEMU/ImageBuilder、Release 资产/SHA256/qualification/签名链路。

## 2. B-1 复核：迁移修复分支不再重复降级

### 2.1 代码核对

修复条件位于 `package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh:353`：

```sh
if jq -e '(.qualificationRevalidationRequired!=true) and ((.revalidationCompletedAt|type)!="number")' <<<"$repair_q"
```

只有“未处于重新认证中”且“没有完成时间戳”的合格文件才会被降级；完成重新认证后 `revalidationCompletedAt` 为数字，条件为假，guard 不再改写资格。`cfip_rill_qualified` 的硬门在 `candidate-rill.sh:802-811`，要求 `qualificationRevalidationRequired!=true`，且迁移标记存在时 `revalidationCompletedAt` 必须是数字。

降级函数 `cfip_rill_downgrade_qualification_for_migration`（`candidate-rill.sh:288-303`）的幂等条件为：

```sh
if jq -e '.qualificationRevalidationRequired==true and (.revalidationBaselineAt|type)=="number"'
```

基线已存在时直接返回，不会重启重新认证时钟。

### 2.2 独立复现（不是只读声明、也不是只跑仓库测试）

用真实函数链复现：构造 3.0.0-r2 legacy 资格 → `cfip_rill_context_guard` 迁移 → 连续 5 次 guard → 再用 `cfip_rill_record_qualification` + `cfip_rill_record_evaluation` 真实写入 12 条 accepted 样本与 12 条 shadow 评估，使资格自然完成重新认证 → 再连续 3 次 guard。

原始输出：

```text
== C: migration, then five guards before re-verification ==
after migrate: state=shadow reval=true baseline=1797597391 qualified_rc=1 meta_migrated=true
after 5 guards: state=shadow reval=true baseline=1797597391 qualified_rc=1 same_baseline=yes
== A: real re-verification completion, then three guards ==
after 12 real samples: state=shadow-qualified reval=false completedAt=1797597411 validFeedback=92 evalCount=64 qualified_rc=0
after 3 guards: state=shadow-qualified reval=false completedAt=1797597411 same_completedAt=yes same_baseline=yes qualified_rc=0
```

结论：

- 完成前多轮 guard：`state=shadow`、`revalidationRequired=true`、基线不变、`qualified_rc=1`（正确拒绝）。
- 完成后多轮 guard：`state=shadow-qualified`、`revalidationRequired=false`、`completedAt` 与基线均不变、`qualified_rc=0`（正确放行）。
- 没有出现“每轮降级、基线重置”的循环。

### 2.3 仓库用例复核

- `tests/rill-context-migration-atomic.sh` 场景 4：手工写入完成态后连续两次 guard，断言 `state=shadow-qualified`、`completedAt` 不变、`revalidationRequired=false`。通过。
- `tests/rill-context-migration-v2.sh` 第 2 段：用真实 `cfip_rill_record_qualification`/`cfip_rill_record_evaluation` 完成重新认证，再跑 guard 并断言仍合格。通过。
- 崩溃重试基线：先以 `at=12345` 执行降级（模拟两步之间崩溃），再跑完整迁移，基线仍为 `12345`：

```text
after crash-downgrade baseline=12345
after migrate baseline=12345
```

## 3. B-2 复核：真实上下文变化后不再永久拒绝

### 3.1 代码核对

真实上下文变化分支在 `candidate-rill.sh:420-421` 显式写入：

```sh
contextChanged:true, ..., contextMigrated:false, contextMigratedAt:null, contextMigration:null
```

同时该分支会把资格文件移入 quarantine，后续资格从零重建；`cfip_rill_qualified` 的迁移硬门只在 `contextMigrated==true` 时生效，因此重建后的健康资格可以正常使用。

### 3.2 独立复现

路径一：迁移完成并合格后，切换测量路径（`CFIP_BYPASS_PROXY=1 → 0`），再真实重建资格，再连续 3 次 guard。

```text
after context change: migrated=false scope=measurement_path changed=true qualification_file=quarantined
after rebuild: state=shadow-qualified reval=false completedAt=null validFeedback=12 qualified_rc=0
after 3 guards: state=shadow-qualified reval=false qualified_rc=0 migrated=false
```

路径二：迁移尚在重新认证中（`revalidationRequired=true`）时发生真实上下文变化，再重建：

```text
migrated: state=shadow reval=true
context change: migrated=false q_exists=no
rebuilt qualified rc=0 state=shadow-qualified reval=false completedAt=null
```

路径三：上下文切回原测量路径，再重建：

```text
after switching back: migrated=false scope=measurement_path qualified_rc=1
after second rebuild: state=shadow-qualified reval=false qualified_rc=0
```

结论：没有永久锁死；真实上下文变化后重建达标即可恢复；`contextMigrated` 标记不会残留到新上下文。

### 3.3 边界行为（非阻断）

如果迁移完成后**资格文件丢失/被重建**（而不是真实上下文变化），而 `meta.contextMigrated` 仍为 true，则重建出的 `shadow-qualified` 没有 `completedAt`，会被 `cfip_rill_qualified` 拒绝；下一次 guard 会再降级一次并要求重新认证。独立复现：

```text
rebuilt while migrated: state=shadow-qualified reval=false completedAt=null qualified_rc=1
after one guard: state=shadow reval=true completedAt=null baseline=1797597482 qualified_rc=1
```

这并非循环或永久锁死：补充新样本后可以恢复：

```text
after downgrade: state=shadow reval=true completedAt=null
recovered qualified rc=0 state=shadow-qualified completedAt=1797599702
```

该行为是 fail-closed 的合理边界，但建议在 `cfip_rill_qualified`/guard 注释中说明“资格文件重建也视为需要重新认证”，避免后续维护者误判为 B-1 复发。

## 4. 全仓复扫结果

### 4.1 迁移状态机

核对并通过：

- 写顺序：先降资格、后提交新指纹；两步之间崩溃会重新迁移，降级幂等且保留基线（`candidate-rill.sh:288-324`）。
- 旧顺序半迁移修复：`stored==fingerprint && contextMigrated==true` 时，仅对未完成的合格文件降级（`:342-367`）。
- `cfip_rill_qualified` 不依赖 guard 已运行，半迁移文件在 guard 之前就 fail-closed（`:802-811`）。
- 真实上下文变化会隔离状态/资格/历史/证据、轮换 lineage、标记 pending、清除迁移标记（`:378-421`）。
- 非材料配置变化不改变指纹，不会误触发迁移（`rill-context-nonmaterial-config-change.sh` 通过）。
- 迁移/上下文变化与 pending 队列的交互（`rill-context-pending-feedback-isolation.sh`、`delayed-feedback-lifecycle-contract.sh`）通过。

### 4.2 反馈计数与窗口

核对并通过：

- 仅 `accepted` 进入训练窗口；`rejected`/`expired`/`censored`/`attribution_failed`/`runtime_error`/`duplicate` 分轴计数，`validFeedback` 不膨胀。
- Runtime 错误行以 `error:true, attributed:false` 进入滚动窗口，恢复错误率健康门；同一 `decisionId` 重试只保留一条错误行。
- `training_healthy` 要求非错误行全部 attributed、延迟比例 ≥80%、错误率 ≤5%；`validFeedback` 为累计值，窗口另有 64 条上限和训练新鲜度门。
- 过期项现在同时增加 `feedbackExpired` 与 `delayedExpired`；`delayed-feedback-lifecycle-contract.sh` 新增断言通过。

### 4.3 Dead-letter

- 重试耗尽后写入 `rill-feedback-dead-letter.json`（上限 64），从 pending 移除，`feedbackDeadLettered` 只加一次；后续资格重写不丢失。`rill-feedback-dead-letter.sh` 通过。
- 见 6.10 的两个持久化边界（写失败时仍计数/丢弃、最终 pending 写未检查返回码）。

### 4.4 学习状态派生

- `learningState` 由状态接口统一派生，UI 不再二次改写；`rill-learning-state-derivation.sh` 覆盖 assisted/native/recovering/attention/observe/learning 等路径，通过。
- 但半迁移窗口下状态接口未套用 `cfip_rill_qualified` 的迁移硬门，见 6.1。

### 4.5 i18n

- 删除的 8 组旧字符串（`Rill Runtime Consumer`、`Enable Rill Intelligence`、`Assisted (qualification-gated)`、`Current Authority`、`Guarded Assisted` 等）已无完全匹配引用；新字符串均在 POT/en/zh_Hans 中。
- 直接复用 `tests/i18n-contract.py` 的解析器做键覆盖检查：

```text
keys 1065 pot 1216 zh 1212 en 1212
missing_pot []
missing_zh []
missing_en []
fuzzy []
```

- `i18n-dynamic-contract.py` 通过。
- 本机无 `msgfmt` 且无法联网安装，PO 语法校验未能实跑；见第 7 节。

### 4.6 文档与证据一致性

- 版本面一致：`VERSION=3.2.0`，`PKG_RELEASE=1`，`contracts/rill-runtime.json` 的 `1.9.0` / `stable-main-14fabff` / `14fabff...` 与文档第 53 行基线一致。
- 62 个 `rill-*.sh` 计数准确；57 个本地套件 + 4 个真实 Runtime + 1 个慢速用例的划分可核对。
- 发现 3 处文字/证据错位，见 6.5、6.6、6.7。

### 4.7 测试真实性

- CI 硬接线：`rill-feedback-dead-letter.sh`、`rill-context-migration-atomic.sh`、`rill-learning-state-derivation.sh` 均以 `bash tests/...` 直接执行，无 `|| true`、无 `continue-on-error`。
- `ci-test-inventory.py` 通过：本地 292 个测试文件、273 个被 workflow 引用、26 个有文档化排除，无“只写在注释里”的测试。
- 新测试未发现跳过或空断言；但 `rill-feedback-attribution.sh` 有 6 处 `cmd || test $? -eq N` 的弱断言，见 6.8。
- 场景 1b 通过只读目录注入写失败，在非 root 下有效；在 root 下会失效，见 6.9。

### 4.8 新回归

未发现模型训练、资格安全门、迁移原子性或 Release 契约层面的新回归。发现的问题均为状态口径、可观测性、文档描述和测试强度类问题。

## 5. 阻断项

**无。**

第二轮两个阻断项均已闭环：

| 编号 | 复核结论 | 证据 |
| --- | --- | --- |
| B-1 | 已修复，不再每轮降级/重置基线 | 独立复现 + 5 次 guard 基线不变 + 真实完成路径 + 3 次 guard 完成时间不变；atomic 场景 4、migration-v2 第 2 段通过 |
| B-2 | 已修复，不再永久拒绝 | 真实上下文变化后 `contextMigrated=false`；重建资格 `completedAt=null` 仍 `qualified`；连续 3 次 guard 稳定；迁移中变化与切回路径均通过 |

## 6. 非阻断项与最小修复清单

### 6.1 P2：半迁移窗口内状态接口误报 assisted

- 证据：构造“meta 已是 v2 指纹 + `contextMigrated=true`，资格仍是 guarded-assisted 未重新认证”的旧顺序半迁移文件：

```text
qualified_rc=1
qualificationState guarded-assisted
learningState assisted
learningReason qualified
assisted_ready_rc=0
```

- 影响：`cfip_rill_qualified` 正确拒绝，但状态接口（`candidate-rill.sh:1252-1261`）只按 `q.state` 与上次 effectiveMode 派生，未套用 `contextMigrated && completedAt` 硬门；页面在该窗口可能显示“智能选址已生效”，直到下一次 guard 修复。实际运行路径先查 `cfip_rill_qualified`（`cf-ip-auto-v2:557`），因此不会真的用未验证模型选址。
- 最小修复：在状态派生中增加与 `cfip_rill_qualified` 相同的迁移门（`$m.contextMigrated==true && qualified-state && revalidationCompletedAt 非数字` 视为 learning/native），并让 `cfip_rill_assisted_ready` 复用该结果；补一条“半迁移状态接口不得报 assisted”的断言。
- 定位：`candidate-rill.sh:1252-1261`、`:913-918`、`:802-811`。

### 6.2 P2：Runtime 缺失/关闭时 pending 队列被静默丢弃

- 证据：`CFIP_RILL_ENABLED=true`、`CFIP_RILL_RUNTIME` 指向不存在的文件，due 队列 1 条：

```text
before pending=1 q_exists=no
rc=0 after pending=0
no qualification file
```

- 原因：`cfip_rill_feedback` 在 Runtime 不存在/未启用时直接 `return 0`（`candidate-rill.sh:1620`）；`cfip_rill_process_pending_feedback` 把 rc=0 当作终态并移除队列项（`:1985-1992`），既不 `censored`/`expired`，也不进 dead-letter。
- 影响：Runtime 包升级、临时缺失或关闭 Rill 期间，最多 24 小时内的待处理反馈被丢弃；与本轮“丢弃不再静默”的口径不一致。非 0747b32 引入，属于既有残余。
- 最小修复：在 `cfip_rill_process_pending_feedback` 入口增加 `[[ "$CFIP_RILL_ENABLED" == true && -x "$CFIP_RILL_RUNTIME" ]] || return 0`，不消费队列；或让 `cfip_rill_feedback` 返回独立 rc 并在循环中保留。
- 定位：`candidate-rill.sh:1618-1620`、`:1985-1992`。

### 6.3 P3：censored 原因未持久化到结构化证据

- 证据：调用 `cfip_rill_pending_censor dec-1 context_fingerprint_changed` 后：

```json
{
  "feedbackCensored": 1,
  "delayedRejected": 1,
  "feedbackEvents": [
    {"decisionId":"dec-1","status":"censored","candidateOutcome":"","delayed":false,"reward":null,"at":1797598254}
  ],
  "feedbackLedger": {
    "dec-1": {"status":"censored","at":1797598254,"modelGeneration":2,"stateGeneration":null,"reward":null}
  }
}
```

- 原因：`reason` 被放进第 8 个参数的 identity JSON，但 `cfip_rill_record_qualification` 只提取 `decisionId/stateLineage/contextFingerprint/stateGeneration/runtimeSelectedActionId`（`:954-958`），`feedbackEvents`/`feedbackLedger` 没有 `reason` 字段（`:1007-1009`）。原因只存在于日志行。
- 影响：事后审计只能查日志，不能从资格文件直接回答“为什么被 censored”。
- 最小修复：在 ledger/events 中增加 `reason`（或 `censorReason`）字段并补断言；保持 64/256 上限不变。
- 定位：`candidate-rill.sh:954-958`、`:1007-1009`、`:1784-1787`。

### 6.4 P3：状态/冷启动字段不一致

- `candidate-rill.sh:718` 的 cold 资格模板没有 `feedbackDeadLettered`（首次反馈写入后才出现）。
- `candidate-rill.sh:1267` 的 incompatible/unavailable 状态分支缺 `feedbackDeadLettered` 与 `contextMigratedAt`；available 分支（`:1261`）有。
- 影响：UI 目前用 `//0` 兜底，不崩溃，但状态契约与字段可发现性不一致。
- 最小修复：三处补齐字段，并在状态契约测试中覆盖 unavailable 分支。

### 6.5 P3：README 称计数细节在“高级诊断”，但 UI 只显示部分

- `README.md:39` 称“拒绝、过期、被屏蔽、归因失败和运行错误分别计数，细节在高级诊断”。
- 实际 `intelligence.js:926` 只显示 accepted、rejected、censored（且 censored 合并了 `feedbackAttributionFailed`）；`expired`、`feedbackRuntimeError`、`feedbackDuplicateSuppressed`、`feedbackDeadLettered` 在 UI 中没有独立展示（数据在状态接口里）。
- 最小修复：要么在高级诊断补这些计数行，要么把 README 改为“计数保存在状态接口/日志，页面展示 accepted/rejected/censored 摘要”。

### 6.6 P3：文档“五状态”与测试实际覆盖不一致

- `docs/wiki/Intelligent-Optimization.md:176` 称 `rill-learning-state-derivation.sh` “派生五状态”。
- 该测试第 6 例断言 `observe`；状态接口实际有 6 个值：`learning`、`assisted`、`native`、`recovering`、`attention`、`observe`。README 的“五种状态”限定在 Auto 模式可成立，但测试表描述不准确。
- 最小修复：改为“六状态（含仅观察）”，或明确“Auto 模式五种 + Observe 模式一种”。

### 6.7 P3：测试表把 expired 覆盖错位

- `docs/wiki/Intelligent-Optimization.md:169` 把“过期”列在 `tests/rill-feedback-attribution.sh` 的覆盖描述中。
- 实际该文件没有 `expired`/`feedbackExpired` 用例（grep 为空）；expired 由 `tests/delayed-feedback-lifecycle-contract.sh:44-52` 覆盖。
- 最小修复：把“过期”移到后者的描述，或在 attribution 测试中补 expired 用例。

### 6.8 P3：弱断言 `cmd || test $? -eq N`

- `tests/rill-feedback-attribution.sh` 第 87、96、108、128、136、163 行使用 `cfip_rill_feedback ... || test $? -eq 13/14/9`。当命令意外返回 0 时，`||` 右侧不执行，断言被跳过。
- 后续计数器断言通常能兜底，但退出码契约本身未被严格锁定；`rill-real-runtime-attribution.sh` 也有 2 处同类写法。
- 最小修复：统一改为
  ```sh
  rc=0; cfip_rill_feedback "$decision" "$outcome" || rc=$?
  test "$rc" -eq 13
  ```

### 6.9 P3：atomic 场景 1b 依赖非 root

- `tests/rill-context-migration-atomic.sh:64` 用 `chmod 500` 目录注入写失败；root 不受权限位限制，测试会失效或反向失败。
- CI 以非 root 运行，因此当前有效；本地/容器以 root 运行时会失去证明力。
- 最小修复：在测试头部检测 `EUID==0` 时显式说明限制，或改用可注入失败的 `cfip_atomic_write` 包装（不依赖权限位）。

### 6.10 P3：dead-letter / 最终 pending 写入的持久化边界

- `candidate-rill.sh:1998-2002`：`cfip_rill_dead_letter_queue` 写失败只记日志，随后仍 `feedbackDeadLettered++` 并把 item 从 `remaining` 移除；若最终 pending 写成功而 dead-letter 写失败，item 丢失且计数声称已入 dead-letter。
- `candidate-rill.sh:2013`：最终 `printf '%s\n' "$remaining" | cfip_atomic_write` 未检查返回码；失败时旧队列保留，已处理的 `censored` 项可能被再次处理并重复计数（accepted/rejected/expired 有 ledger 终态保护，censored 不在终态）。
- 最小修复：dead-letter 写成功后才计数/丢弃，否则保留并标记 `dead_letter_write_failed`；最终 pending 写失败时记录并保留可重试状态。

## 7. 无法验证项（环境限制，非代码结论）

| 项目 | 原因 | 需要什么才能闭环 |
| --- | --- | --- |
| 4 个真实 Runtime 用例：`rill-real-runtime-attribution.sh`、`rill-real-runtime-autonomy.sh`、`rill-real-runtime-full-lifecycle.sh`、`rill-feedback-integration.sh` | 本机无 `/usr/bin/rill-runtime`，无网络下载；仓库内无二进制 | 在 CI `rill-runtime-integration` job 或提供 `rill-openwrt-packages` v1.9.0-r1 包内二进制后复跑 |
| 提交信息中的真实 Runtime 断言（探索动作、80 次决策 79 accepted、0 rejected、0 censored 等） | 同上，无法独立复算 | 真实 Runtime 日志/证据产物 |
| PO 语法（`msgfmt -c`） | 本机无 `msgfmt`，`apt-get` 无网络 | 在 CI i18n job 或安装 gettext 后复跑 `tests/i18n-contract.py` |
| `package-release-bump-contract.sh` 的 make 版本面 | 本机无 `make`；8 个子测试中 7 个通过，1 个 `FileNotFoundError: make` | 安装 make 后复跑 |
| OpenWrt SDK 构建、APK/IPK 资产、QEMU/ImageBuilder、签名与 SHA256/qualification.json | 无 SDK、无构建产物、无签名密钥、无网络 | 在 release/openwrt CI job 与发布验证环境执行 |
| LuCI 真实浏览器渲染 | 未启动 uhttpd/LuCI 实例 | 在 real-luci-ui job 或真机验证 |

## 8. 实跑证据汇总

### 8.1 Rill 全量本地套件

- 仓库共 62 个 `tests/rill-*.sh`；本轮跳过 4 个需要真实二进制的用例，实跑 58 个（57 个常规定义 + `rill-context-requalification-lifecycle.sh`）。
- 第一次以 120 秒/用例运行：55 通过，3 个超时（`rill-assisted-continuous-qualification.sh`、`rill-context-requalification-lifecycle.sh`、`rill-long-run-200.sh`）。
- 对 3 个超时用例单独放宽时限复跑：

```text
rill-long-run-200.sh                     rc=0 seconds=239
rill-assisted-continuous-qualification.sh rc=0 seconds=149
rill-context-requalification-lifecycle.sh rc=0 seconds=300
```

**结果：58/58 通过；4 个真实 Runtime 用例未运行。**

### 8.2 自适应/运维相关回归

```text
adaptive-*.sh + operational-*.sh: 22 个
第一次 21 通过，adaptive-run-v2-lifecycle.sh 在 180 秒超时；
单独复跑 rc=0 seconds=250。
最终 22/22 通过。
```

### 8.3 静态与契约检查

```text
bash -n candidate-rill.sh / cf-ip-auto-v2              PASS
python3 scripts/check-jq-data-arguments.py             PASS
shellcheck -x -S error candidate-rill.sh / cf-ip-auto-v2 PASS
python3 tests/ci-test-inventory.py                     PASS
  local test files: 292 / referenced: 273 / exclusions: 26
python3 tests/build-version-policy.py                  PASS
tests/release-channel-contract.sh                      PASS
tests/immutable-tag-contract.sh                        PASS
tests/v2-prerelease-workflow-contract.sh               PASS
tests/release-asset-binding.sh                         PASS
tests/package-release-bump-contract.sh                 7/8 PASS，1 项因缺少 make 阻塞
```

### 8.4 关键用例

```text
rill-context-migration-atomic.sh      PASS  (4s)
rill-context-migration-v2.sh          PASS  (25s)
rill-feedback-attribution.sh          PASS  (16s)
rill-feedback-dead-letter.sh          PASS  (3s)
rill-qualification-rolling.sh         PASS  (42s)
rill-learning-state-derivation.sh     PASS  (3s)
```

## 9. 是否可进入发布验证

**可以。**

理由：

1. 第二轮两个阻断项 B-1、B-2 已用独立复现证明闭环，不是只读声明；没有新的循环、基线重置或永久锁死。
2. 迁移状态机、反馈计数/窗口、dead-letter、学习状态、i18n 键覆盖、测试接线均已完成复扫；58 个本地 Rill 用例和 22 个自适应/运维用例实跑通过。
3. 未发现会阻止进入发布验证的代码缺陷。

进入发布验证后仍需完成的硬性门：

- 用 pinned `rill-openwrt-packages` v1.9.0-r1 二进制跑完 4 个真实 Runtime 用例，并保留原始输出与 qualification 证据。
- 在具备 `msgfmt` 的 CI 环境跑完整 `tests/i18n-contract.py`（本轮只验证了键覆盖）。
- 在具备 `make` 的环境跑 `package-release-bump-contract.sh` 的 make 版本面。
- 执行 OpenWrt SDK 构建、APK/IPK 资产命名、SHA256/qualification.json、签名链路与 Release 资产绑定核对。
- 建议在最终发布前处理 6.1（半迁移状态误报 assisted）与 6.2（Runtime 缺失时队列丢弃）；两项都不影响进入验证，但直接关系到“状态不误报”和“丢弃不静默”的对外口径。

---

审计边界声明：本报告只基于提交 `0747b32` 的只读 worktree、上述环境与实跑输出；未修改仓库代码，未推送，未创建 PR 评论。临时 worktree 已清理。
