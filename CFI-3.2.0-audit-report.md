# CFI 3.2.0 全量审计报告（只读，无差别范围）

- 仓库：`hello-yunshu/luci-app-cloudflare-ip`
- 分支：`yunshu/cfi-3.2.0`
- 审计对象：`174dc409a100ff0a1d1fff0f30123bda533b186f`（基线 `9395921`）
- 审计方式：从零开始，仅复用原始证据；未修改代码、未 push、未在 PR 留言。审计在 `git worktree` 独立目录进行（`/tmp/cfi-320`），未改动主工作区。
- 审计机：Linux x86_64，非 root；`jq 1.7`、`python3`、`node`、`shellcheck`、`gh`（已授权只读 API）、`musl` 加载器（用于运行官方 aarch64/x86_64 musl 二进制的 x86_64 版本）
- 变更面：23 文件，+1,562/−104 行；核心为 `candidate-rill.sh`（+555）、`cf-ip-auto-v2`（+109）、`intelligence.js`（+25）、PO×3（各 +44）、14 个测试文件（其中 8 个新增，+715）、CI +7、CHANGELOG +10、文档 +32

## 0. 结论

| 判定 | 结论 |
|---|---|
| 五处根因修复 | 4.5 / 5 落地（第 5 处正常路径通过，但存在 1 个崩溃窗口缺陷，见 B1） |
| 反馈状态机 | 7 类真实区分；`expired` 计数不可达（N1）；幂等与 dead-letter 实测有效 |
| 安全边界 | 未发现放宽；反而收紧。但反馈错误率健康门被静默移除（N2），UI 状态可能失真（N3） |
| 测试真实性 | 未发现跳过/弱化断言；开发声明"187 通过 / 30 失败"可复现同量级（我实测 185/32，失败全部为环境/参数类） |
| Runtime 溯源 | 可校验且已校验通过（manifest / 包 / 二进制 sha256 全链路）；但"约 19MB""来自 v1.9.0 Release"两项声明不准确 |
| 是否可进入发布验证阶段 | **暂不具备**。需先修 B1、更正 3 处对外声明；真实 OpenWrt/LuCI/打包签名类项在发布验证阶段补齐（见 §6） |

---

## 1. 五处根因修复：逐项核查

### 1.1 决策/反馈对象错位（decisionId 与 runtimeSelectedActionId 不可变绑定）— 通过

代码：`package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2#L587-L613`

- `selected_action_id` 恒等于 `$rill_selected_action_id`（第 587 行），`authorityActionId` 单独承载 CFI 实际发布对象；决策 JSON 同时写出 `selectedActionId`、`runtimeSelectedActionId`（同值）、`rillSelectedActionId`、`CFI` 侧 `authorityActionId`，schemaVersion 升到 3。
- 反馈侧只读 `runtimeSelectedActionId`（`cfip_rill_feedback`，第 1545 行起），观测 IP 与它比对。
- 异议路径被显式记录：`assisted_selection_mismatch`、`runtime_selection_outside_safe_envelope` 会强制 `effective=shadow` 并把 `selectedOrder` 改写为 native 前缀（第 583–596 行），`shadowInvariant` 字段自校验。

实测（`tests/rill-feedback-attribution.sh`、`rill-real-runtime-attribution.sh`，后者用官方二进制）：

```
Real Rill Runtime 1.9.0 decision/feedback attribution contract passed (exploration observed)
```

### 1.2 无效反馈污染资格计数 — 通过

代码：`package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L877-L1000`

- 只有 `status=accepted` 才写入训练窗口并 `validFeedback+1`；`rejected / censored / attribution_failed / runtime_error / duplicate` 均不进窗口、不加 `validFeedback`。
- 旧状态通过 `cfip_rill_normalize_legacy_statistics`（第 694 行）做一次性迁移：`validFeedback` 收敛为 `min(原值, 窗口内已归因成功样本数)`（只降不升），并补齐各分类计数；该函数只在文件"没有 `feedbackAttempted` 字段"时执行，幂等。
- 实测 `/tmp/repro-deadletter.sh`：一次 `attribution_failed` 后 `validFeedback` 不变；`tests/rill-feedback-attribution.sh` 通过。

### 1.3 安全候选测量字段缺失仍判 high — 通过

代码：`package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L220-L285`

- 共享规则 `cfip_rill_evidence_jq_defs` 要求 `lossRate/downloadMBps/connectMs/tlsMs/ttfbMs/totalMs` 全部存在、为有限数、在合理区间，不再用 `// 0` 兜底；缺失直接给出原因（`loss_rate_invalid` 等）。
- `cfip_rill_safe_candidates_json` 只把"通过校验的 native 前 K 名"作为动作范围；`select_assisted_candidates` 必须"runtime 首选 ∈ 安全范围"才进入 assisted。

实测 `tests/rill-safe-candidate-evidence.sh`：

```
Rill safe candidate evidence and multi-IP completion contract passed
```

附注：`observe.sh:710` 仍保留 `// 0` 默认，但只用于批量探测的提前结束判断（`eligible` 为真时 `probeSummary` 字段必存在），不影响 high/assisted 判定。

### 1.4 恢复滚动窗口错位 — 通过

代码：`package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L766-L860`

- 采样时按 `decisionId==null` 区分身份行/匿名行；有身份行时要求匿名行为 0（混合窗口拒绝恢复）；要求 `runId` 唯一；未完成的 pending 决策允许存在但不计入证明；已完成的身份行必须逐个出现在证明里。
- 实测 `tests/rill-recovery-window-identity.sh`（含"资格写入被中断"用例）：

```
Rill recovery window identity, legal pending feedback and idempotency contract passed
```

补充：恢复路径是"先写资格、再写 meta、失败回滚"，有中断写入测试；迁移路径不是（见 B1）。

### 1.5 3.0.0-r2 环境指纹迁移 — 正常路径通过，中断路径不通过

代码：`package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L286-L304`

- `cfip_rill_context_legacy_equivalent` 要求"除 bypassProxyEnabled 外其余四维完全一致，且当前 bypass=默认 true"；v2 指纹 = sha256(规范化 JSON 含 bypass)，`CFIP_CONTEXT_SCHEMA_VERSION=2`。
- 迁移保留 model/state/训练窗口/评估窗口/history/prefix/colo/evidence/pending（`retained` 字段可审计），把 `guarded-assisted` 降为 `shadow`，并写入 `qualificationRevalidationRequired=true` + `revalidationBaselineAt`。
- 重新认证要求"迁移后接受样本 ≥ minimum 且可比较评估 ≥ 10"，由 `cfip_rill_record_qualification` 的 `revalidation_done` 分支落实。
- 实测 `tests/rill-context-migration-v2.sh`：

```
Rill 3.0.0-r2 context migration and re-authentication contract passed
```

**但**：迁移是"先写 meta（新指纹）→ 再写资格（降 Shadow）"。两步之间崩溃会让指纹已更新、资格仍为 `guarded-assisted`，重启后 guard 因"指纹相等"直接 early-return，永不降级。已复现（见 B1）。

---

## 2. 反馈状态机与计数

| 状态 | 是否有独立计数 | 是否可达 | 证据 |
|---|---|---|---|
| attempted | `feedbackAttempted` | 可达（含重复提交，属"尝试次数"口径） | 代码 877 起 |
| accepted | `feedbackAccepted` | 可达 | `rill-feedback-attribution` |
| rejected | `feedbackRejected` | 可达（永久性错误） | `rill-feedback-attribution` 用例 4/7 |
| expired | `feedbackExpired` | **不可达**（只会被初始化为 0，全仓无任何递增路径；队列过期只增 `delayedExpired`） | 实测见下 |
| censored | `feedbackCensored` | 仅"决策身份不全"可达；无直接用例覆盖 | 代码 `candidate-rill.sh:1557` |
| attributionFailed | `feedbackAttributionFailed` | 可达 | 用例 3（实测 `censored=0`） |
| runtimeError | `feedbackRuntimeError` | 可达 | 用例 8（传输超时） |
| duplicate | `feedbackDuplicateSuppressed` | 可达（ledger 前置拦截 + 记录时检测） | 用例 6 |

过期项实测（`/tmp/repro-deadletter.sh`）：

```
--- after an expired item ---
{"feedbackExpired":0,"delayedExpired":1,"feedbackAttempted":0}
```

结论：`expired` 分类未真正落地（N1）。`attempted == accepted+rejected+expired+censored+attributionFailed+runtimeError+duplicate` 之所以恒成立，是"每次调用恰好落一个终态"所致，不能反证 expired 可用。

**幂等**：以 `decisionId` 为键（`feedbackLedger` 60 条 FIFO）；`decisionId` 重复时记 `duplicate` 并返回 14。用官方二进制验证"同 requestId、不同 decisionId"可被接受（不存在 requestId 级误去重）：

```
A rc=0 → {validFeedback:..., feedbackAccepted:1}
B rc=0 → ...（第二条未被误判为重复）
```

**dead-letter**：`CFIP_RILL_FEEDBACK_MAX_ATTEMPTS=1` + 永久 runtime 错误，一条尝试后：

```
pending: 0   dead-letter: 1   {"feedbackDeadLettered":1,"feedbackRuntimeError":1}
```

功能有效，但同仓无任何测试覆盖（N4）。

**被拒绝不训练、不撤资格**：`tests/rill-qualification-rolling.sh` 由旧"error=true → 期望降级 shadow、窗口 45"改为"status=rejected → 期望 `shadow-qualified`、窗口 40"，并新增 3 条断言（`validFeedback=40`、`feedbackRejected=5`、`errors=0`）。属新契约，但同一改动也**删除了原本唯一覆盖"错误率自动降级"的用例**（配合 N2）。

---

## 3. 安全边界

| 检查项 | 结论 | 证据 |
|---|---|---|
| 是否放宽原生安全条件 | 否，反而收紧（新增安全动作范围、发布前实测、assisted 一致性硬绑定） | `build_decision` / `select_assisted_candidates` |
| 默认零值替代缺失指标 | 新规则中已消除；仅剩 `observe.sh:710` 的提前结束判断（不影响判定） | `cfip_rill_evidence_jq_defs` |
| 未验证候选进入 Hosts/LAN | 否：`CFIP_SELECTED_FILE` 先经 `cfip_post_apply_probe` 校验，失败则记录失败反馈且不发布 | `cf-ip-auto-v2:1407` 起 |
| 未参与的 Rill 决策标 assisted/high | 决策层已阻断（发布首选 ≠ runtime 首选即 shadow）；**但 UI 层有失真风险** | 见 N3 |
| 反馈错误率门 | **已被静默移除**：训练窗口只收 accepted 行（error 恒 false），`training_errors` 永远 0，旧的"错误率 >5% 降级"不再生效 | 见 N2 |

N2 实测（`/tmp/repro-error-gate.sh`）：12 条 accepted 后再来 12 条 `runtime_error`：

```
after 12 runtime errors: {...,"recentWindowErrors":0,"feedbackRuntimeError":12,"validFeedback":12}
```

旧实现（`9395921`）会把 error 行写入窗口并触发 `training_healthy=false` 降级；新实现不会。文档第 7 节写的是"不修改资格公式与安全门"，与此不符。

---

## 4. 测试真实性

### 4.1 关键用例复跑（全部实跑，非引用结论）

| 用例 | 结果 | 耗时/备注 |
|---|---|---|
| `rill-safe-candidate-evidence.sh` | PASS | 新增 |
| `rill-feedback-attribution.sh` | PASS | 新增 |
| `rill-long-run-200.sh` | PASS | 3 分钟级 |
| `rill-recovery-window-identity.sh` | PASS | 新增 |
| `rill-context-migration-v2.sh` | PASS | 30s |
| `rill-recovery-window-identity` 中断用例 | PASS | 同上 |
| `rill-context-requalification-lifecycle.sh` | PASS | **5m28s**（`Production-equivalent run_v2 context requalification ... passed`） |
| `rill-real-runtime-autonomy.sh` | PASS | 用官方二进制；`assisted=true downgrade=true recovery=true accepted=79 censored=0` |
| `rill-real-runtime-attribution.sh` | PASS | `exploration observed` |
| `rill-real-runtime-full-lifecycle.sh` | PASS | 重启/inspect/延迟反馈/上下文隔离 |
| `rill-feedback-integration.sh` | PASS | shell 结果 → 编译 Runtime |
| `adaptive-run-v2-lifecycle.sh` | PASS | 需 >60s，Luci 回读类断言全绿 |
| `rill-assisted-continuous-qualification.sh` | PASS | 160s；`60+ Assisted decisions retain qualification through evaluation holdouts` |

Rill 专项实际文件数 **59**（不是 54）：`tests/rill-*.sh` 共 59 个，其中 4 个需要真实 Runtime 二进制（`rill-real-runtime-{autonomy,attribution,full-lifecycle}`、`rill-feedback-integration`）。CI 中 59/59 全部被 `tests/ci-test-inventory.py` 收录（该脚本本地通过）。"54/54"的具体计数口径无法复现，但可复现"Rill 全量通过"。

### 4.2 全仓 shell 测试（217 个）

```
pass=185 fail=32 total=217
```

32 个失败全部可归因环境/参数，无断言级失败：

| 类别 | 数量 | 例 |
|---|---|---|
| 需要位置参数（发布资产/包路径/SDK 等） | 9 | `release-asset-contract.sh: release directory required` |
| 需要真实 UCI | 2 | `FAIL: real uci required in CI (set UCI_REAL_BIN ...)` |
| 非 root（写 `/etc/**`） | 3 | `mkdir: cannot create directory '/etc/cf_ip': 权限不够` |
| 需要 OpenWrt runtime/docker/dnsmasq/ruby | 8 | `missing host command: docker`；`Ruby/Psych is required`；`/lib/functions.sh missing` |
| 需要真实 Runtime 二进制（已用官方二进制单独跑通） | 4 | `compiled rill-runtime binary required` |
| 审计机 60s 超时（加长后全部通过） | 4 | `rill-context-requalification-lifecycle` 5m28s、`rill-assisted-continuous-qualification` 160s、`rill-long-run-200`、`adaptive-run-v2-lifecycle` 均 PASS |
| 缺 `make` | 1 | `FileNotFoundError: 'make'` |
| 缺 git tag（补拉 tag 后通过） | 1 | `release-tag-immutability.sh` |

因此"187 通过 / 30 失败且均为环境限制"**方向属实**（187+30 恰等于 217，说明开发机是全量跑的）：我得到 185/32；其中 9 项在补齐条件后即通过（4 个二进制用例改用官方二进制、4 个超时用例加长、1 个 tag 用例补拉 tag），剩余 23 项为本审计机环境限制。与开发机的 30 项相比属同量级，具体集合无法逐项对齐（U4）。

### 4.3 是否跳过/改预期/弱化断言

- 测试 diff 中无 `skip`/`xfail`/`|| true` 式放水。
- `rill-qualification-rolling.sh`：期望由"error→降级 shadow"改为"rejected→不降级"，属新契约，并新增断言。
- `rill-guarded-assisted.sh`：把旧行为"Runtime 选到安全范围外仍生效"改成"降级 shadow + native 首选"，是加严。
- `rill-auto-fallback.sh`/`rill-decision-confidence.sh`/`rill-holdout-post-commit.sh`/`rill-context-requalification-lifecycle.sh`：仅补新规则要求的安全字段（否则用例本身不成立），未降低阈值。
- `delayed-feedback-lifecycle-contract.sh`：为每条反馈补不同 `decisionId`，否则会被新幂等规则判为重复——符合预期，不是放水。

---

## 5. Runtime 1.9.0 二进制来源与校验

`contracts/rill-runtime.json` 记录了 qualification 运行 `49893844268/attempt 1` 与 `openwrtPackage.commit 6e43182b26aa`，但**本仓确实没有直接记录二进制 sha256**；sha256 在上游 qualification manifest 中，本仓通过 `manifestSha256` 锁定。

我用 `scripts/qualified_rill_artifacts.py`（内部只读 `gh api`）实际拉取并校验：

```
manifestSha256 74cc4a7c903bd9215981c5eb08b2d6894fac32b3bd3b4a0e1353d3d67efec140
contract       74cc4a7c903bd9215981c5eb08b2d6894fac32b3bd3b4a0e1353d3d67efec140   ← 一致
aarch64_cortex-a53  binarySize 5835379  binarySha256 66209583557f5d04...
x86_64              binarySize 7781035  binarySha256 d31700e53a9c9e3c...
```

再下载 `24.10.8/x86_64/ipk` 解包，取出的二进制：

```
d31700e5...  rill-runtime   (7,781,035 bytes)
$ ./rill-runtime --version
rill-runtime 1.9.0
```

再用**这个校验过字节的二进制**跑通了 4 个 real-runtime 用例（§4.1）。结论：**能校验，且已验证通过**（包字节 → 二进制字节 → 契约 manifest 三层闭合）。

关于"签名包流程"：本仓**不存在发布者签名链路**，且这一点是如实声明的——`scripts/package_identity.py:34` 与 `.github/workflows/release.yml:241` 明确写"HTTPS + 精确 run/SHA 绑定 + SHA-256 校验只保证获取一致性，不构成发布者签名或可信 feed 准入，不声称具备该签名/准入"。因此"签名"项按设计不可验证（不是缺陷），可验证的是"精确 run + manifest sha256 + 包/二进制 sha256"这条链。

但两项声明不准确：

1. **"约 19MB"**：OpenWrt 包的二进制实际 5,835,379 B（aarch64）/ 7,781,035 B（x86_64）；19.1MB 是 `rill-ml` Release 里 `linux-x86_64` 独立发行包，不是本仓打包进 ipk 的产物。
2. **"来自 rill-ml v1.9.0 Release"**：`v1.9.0` tag 指向 `b870180`，而契约锁定的是 `stable-main-14fabff`；`gh api compare/v1.9.0...14fabff` → `{"status":"ahead","ahead_by":4}`。即它来自 **v1.9.0 之后 4 个提交的 main 快照**（版本号仍为 1.9.0），不是 v1.9.0 Release 产物。

---

## 6. 阻断级 / 非阻断 / 无法验证

### 6.1 阻断级（建议修复后再进入发布验证）

**B1｜迁移非原子：meta 先写、资格后写，崩溃后永久跳过 Shadow 重新认证**

- 位置：`package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L296-L300`
- 机制：第 298 行先把 `contextFingerprint` 改为新值并写 `contextMigrated:true`；第 300 行才把资格降为 `shadow` 并置 `qualificationRevalidationRequired`。若进程在第 298 与 300 之间中断（掉电/被杀），重启后 `cfip_rill_context_guard` 因"已存指纹 == 当前指纹"直接 early-return（约第 322 行），**再也不会降级**。
- 影响：升级后 `state` 仍为 `guarded-assisted`、无 `qualificationRevalidationRequired`，`cfip_rill_qualified` 返回真 → Assisted 可在未做任何 Shadow 重新认证的情况下直接生效；与 CHANGELOG/文档"资格降 Shadow 并重新认证""可重复执行与中断重试"直接冲突。
- 复现（只读，未改代码）：构造 3.0.0-r2 等价环境（legacy 指纹 + `guarded-assisted` + 80 条窗口），让 `cfip_atomic_write` 在写资格文件时"崩溃退出"：

```
--- meta after crash ---
{"contextSchemaVersion":2,"contextMigrated":true,"stored":"<新指纹前12位>"}
--- qualification after crash ---
{"state":"guarded-assisted","qualificationRevalidationRequired":null,"validFeedback":80}
post-restart guard rc=0
--- qualification after restart ---
{"state":"guarded-assisted","qualificationRevalidationRequired":null,"validFeedback":80}
RESULT: qualified=TRUE -> assisted may run without Shadow re-verification
```

- 建议最小修法：把资格写入放到 meta 之前（与 `cfip_rill_recover_quarantine` 一致，后者已有"中断写入"测试）；或在 guard 的 early-return 分支补一条自检：`contextMigrated && state∈{guarded-assisted,shadow-qualified} && !qualificationRevalidationRequired` → 重新降级。修完请补一条 `rill-context-migration-interrupted` 用例。

### 6.2 非阻断

| 编号 | 问题 | 证据/影响 |
|---|---|---|
| N1 | `feedbackExpired` 只会被初始化/重置为 0，没有任何路径递增；队列过期只增 `delayedExpired`，expired 分类形同虚设 | `{"feedbackExpired":0,"delayedExpired":1}`；CHANGELOG"新增 …/expired/… 计数"与文档"过期…分别计数"不成立 |
| N2 | 反馈 runtime 错误不再进入滚动窗口 → `training_errors` 恒 0，错误率健康门失效；与文档"不修改资格公式与安全门"冲突；`rill-qualification-rolling.sh` 同时删掉了原"错误率自动降级"用例，当前无任何用例覆盖该门 | §3 实测；建议改为"rejected 不入窗口，runtimeError 入窗口但不计 validFeedback"，并恢复降级用例 |
| N3 | 主页面 `learningState` 只由 `qualificationState+mode` 推导，不看 `healthHealthy` 与上次 `effectiveMode`；且其判断早于健康分支返回 | 资格为 shadow-qualified 时，即使上次运行因 Runtime 不可用回退 native，仍显示"智能选址已生效"（`candidate-rill.sh:1190` 起，`intelligence.js:392` 起）；且无任何测试覆盖 learningState |
| N4 | dead-letter 功能实测有效但零测试覆盖；`feedbackDeadLettered` 未在 UI 展示 | `grep -r dead-letter tests/` 无命中 |
| N5 | 队列丢弃路径（上下文变化/分区不符/过期）只计 `delayedRejected`/`delayedExpired`，不计入新分类计数；`hostOutcome!="success"`/`candidateOutcome=unknown`/`censored=true` 时 `cfip_rill_feedback` 直接 `return 0`，条目被静默丢弃且不计数——而 `process_pending_feedback` 的 `0)` 分支注释写的是"计数已在 cfip_rill_feedback 内记录"，与实现不符 | 计数口径与实际丢弃不一致（`candidate-rill.sh:1555`、`:1882`） |
| N6 | CHANGELOG 称"Rill Assisted、Adaptive Guarded 共用同一规则"，实际仍是两套实现：`adaptive-measurement.sh` 的 `subset_safe_count` / `cfip_adaptive_safe_count` 用 `// 1e18`、`// 1` 手写同阈值，但不校验 connect/tls/吞吐量，也不做负值/有限性检查（行为上"缺失=不安全"一致，负值口径不同） | 建议把 `cfip_rill_evidence_jq_defs` 抽成共享定义，或改文档措辞 |
| N7 | 安全范围只取 native 前 K（`rill.safe_top_k`，默认 3，上限 8）：若前 3 名任一指标越界（如移动网络 `totalMs>5000`），Assisted 直接禁用，不会向后寻找可测量候选 | 保守但可能"静默不生效"；`skipReason=no_safe_candidate` 只进决策 JSON，不上面板 |
| N8 | 死字段/死数据：决策 `observedActionId` 恒 null；`feedbackEvents` 只写不读（且含 `evaluation` 噪声） | `cf-ip-auto-v2:613`；`grep feedbackEvents` 无消费者 |
| N9 | 文档与配置遗留不一致：README 仍写 3.1.0；`adaptive_evaluation_max_age_seconds` 文档示例 2592000 vs 默认 604800；pot 有 3 条已删除源码串（陈旧） | 非本轮引入，建议随手清理 |
| N10 | 本轮新增用例未覆盖 dead-letter、expired、learningState 三个新增/变更点 | §4 |

### 6.3 无法验证（附原因）

| 编号 | 项 | 原因 |
|---|---|---|
| U1 | 真实 OpenWrt 设备端到端（ipk 安装、procd/uhttpd 回读、dnsmasq/Hosts 生效、opkg 状态机、sysupgrade 保留） | 审计机非 OpenWrt root，无 opkg/procd/uhttpd/dnsmasq；对应 6 个用例分别报 `UNAVAILABLE` 或权限不足 |
| U2 | LuCI 真实浏览器渲染与新状态文案 | `real-luci-ui-provision.sh` 需 docker，审计机无 |
| U3 | 打包与发布链路（`make` 渲染、SDK/ImageBuilder、Release 资产命名与校验） | 无 `make`/SDK/签名密钥；按要求不 push、不触发 CI。另：本仓按设计**没有发布者签名**，只有 SHA-256/精确 run 绑定（项目已如实声明） |
| U4 | 开发声明"187 通过 / 30 失败"的逐项对齐 | 只能复现同量级（185/32）与失败类别，无法证明失败集合完全一致 |
| U5 | "Rill 专项 54/54" 的计数口径 | 实际 `rill-*.sh` 为 59 个（4 个需真实二进制），无法还原 54 的分母 |

---

## 7. 其他全仓项

| 项 | 结论 |
|---|---|
| 安装/迁移 | 无新增 UCI 选项，`migrate-managed-config` 无需改动；`keep.d` 覆盖 `/etc/cf_ip`，dead-letter/pending 可跨 sysupgrade 保留；`/etc/cf_ip` 下状态文件 0600（`cfip_atomic_write` 统一写入） |
| LuCI 前后端 | schemaVersion 3 新字段被状态输出透传；UI 改用 `authorityActionId ?? selectedActionId`；rpcd 无需新增 ACL（纯字段增量）；`node --check` 通过 |
| i18n | 新增 11 条 msgid（5 条引导句、`accepted/rejected/censored`、`Automatic state/Recovering/Needs attention`）在中英 PO 均存在且非空；全量 PO 无空译、无 fuzzy、无重复 msgid；pot 有 3 条陈旧条目（N9） |
| 打包与 CI | 59 个 Rill 测试全部入 CI；`ci-test-inventory.py` 通过；`shellcheck -S error` 对两个改动脚本无错误；`bash -n` 通过 |
| 权限与文件边界 | 文件模式 100755/100644 正确；diff 未改 chmod/chown/umask；无新增越界写入 |
| 文档与 CHANGELOG | CHANGELOG 3.2.0 章节与实现大体一致，但 §N1/N2/N6 三处声明不实；README 仍为 3.1.0 |
| 历史遗留缺陷 | 未发现本轮引入的回归；发现的历史问题：pot 陈旧条、文档默认值不一致、`observedActionId` 死字段 |
| 未跟踪文件/凭据 | 审计对象工作树 `git status` 干净；全仓正则扫描未发现私钥/Token/云 AK；`.github/workflows` 中仅测试用口令占位 |

---

## 8. 原始命令摘要（可复跑）

```bash
# 1) 审计对象
git fetch origin yunshu/cfi-3.2.0
git worktree add /tmp/cfi-320 174dc409a100ff0a1d1fff0f30123bda533b186f

# 2) 新增/关键用例
for t in rill-safe-candidate-evidence rill-feedback-attribution rill-long-run-200 \
         rill-recovery-window-identity rill-context-migration-v2; do bash tests/$t.sh; done

# 3) 用官方校验过的二进制跑真实 Runtime 用例
bash tests/rill-real-runtime-autonomy.sh /tmp/rill-out/rill-runtime-shim
bash tests/rill-real-runtime-attribution.sh /tmp/rill-out/rill-runtime-shim
bash tests/rill-real-runtime-full-lifecycle.sh /tmp/rill-out/rill-runtime-shim
bash tests/rill-feedback-integration.sh /tmp/rill-out/rill-runtime-shim

# 4) 二进制溯源
python3 - <<'PY'  # 打印 manifestSha256 并与 contracts/rill-runtime.json 比对
...
PY
sha256sum /tmp/rill-out/rill-runtime   # d31700e5...  7781035 bytes
/tmp/rill-out/rill-runtime-shim --version   # rill-runtime 1.9.0

# 5) 全仓 shell 测试（每个 60s 上限，结果见 /tmp/suite-results.txt）
for t in tests/*.sh; do timeout 60 bash "$t"; done
# → pass=185 fail=32 total=217

# 6) B1 复现
bash /tmp/repro-crash-migration.sh
```

## 9. 发布验证准入建议

1. **必须先修 B1**（迁移写入顺序或 early-return 自检），并补一条中断迁移用例；否则"升级后强制 Shadow 重新认证"这条安全承诺在崩溃窗口内不成立。
2. **必须更正 3 处对外声明**：`expired` 计数（N1）、"不修改资格公式与安全门"（N2）、"约 19MB / 来自 v1.9.0 Release"（§5）。
3. N2/N3 建议在发布验证阶段前给出结论（是"有意设计"还是"漏改"），因为它决定 Assisted 在持续反馈失败时是否仍保持生效、以及主页面文案是否如实。
4. 真实 OpenWrt/LuCI/打包签名类（U1–U3）在发布验证阶段用对应环境补齐；Runtime 字节链路已在本轮闭环，可复用本次结论。

---

## 附录 A：B1 最小复现脚本（只读，约 30 行）

> 审计结束后审计 worktree 已清理；复跑前先按 §8 第 1 步重建 `/tmp/cfi-320`。本脚本已在审计机实跑，输出与 §6.1 一致。

```bash
set -euo pipefail
ROOT=/tmp/cfi-320            # 审计对象 worktree
TMP="$(mktemp -d)"
export CFIP_STATUS_DIR="$TMP" CFIP_RILL_STATE="$TMP/state.json"
export CFIP_RILL_ENABLED=true CFIP_RILL_MODE=assisted CFIP_TARGET_DOMAINS=one.example
export CFIP_LOG_FILE="$TMP/log" CFIP_RILL_MIN_FEEDBACK_SAMPLES=10
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"

# 3.0.0-r2 等价环境：legacy 指纹（4 维、无 bypass）+ guarded-assisted + 80 条窗口
legacy_context='{"cfColoRestriction":"","ipType":"ipv4","normalizedTargetDomains":["one.example"],"speedtestProtocol":"tcp"}'
legacy_fp="$(printf '%s' "$legacy_context" | sha256sum | awk '{print $1}')"
printf '%s\n' '{"formatVersion":1,"partitions":[]}' > "$CFIP_RILL_STATE"
jq -n --arg fp "$legacy_fp" '{state:"guarded-assisted",validFeedback:80,attributedFeedback:80,
  feedbackAttempted:80,feedbackAccepted:80,
  trainingWindow:[range(1;81)|{decisionId:("legacy-"+tostring),attributed:true,delayed:true,error:false,reward:0.5,at:1}],
  evaluationWindow:[range(1;81)|{decisionId:("legacy-"+tostring),comparisonResult:"win",rewardDelta:0.2,at:1}],
  evaluationHealth:"healthy",evaluationFreshAt:(now|floor)}' > "$CFIP_RILL_QUALIFICATION_FILE"
printf '%s\n' '{"203.0.113.1":{"successCount":5}}' > "$CFIP_RILL_HISTORY_FILE"
printf '%s\n' '[]' > "$CFIP_RILL_EVIDENCE_FILE"
jq -n --arg fp "$legacy_fp" --argjson ctx "$legacy_context" '{lineageId:("a"*64),featureSchemaVersion:2,
  contextFingerprint:$fp,currentContextFingerprint:$fp,contextSummary:$ctx,
  contextChanged:false,resetRequired:false,at:(now|floor)}' > "$CFIP_RILL_STATE_META_FILE"

# 在"写资格"这一步模拟崩溃（meta 已写、资格未写）
real_write="$(declare -f cfip_atomic_write | sed '1s/^cfip_atomic_write/orig_cfip_atomic_write/')"; eval "$real_write"
cfip_atomic_write() {
  [[ "$1" == "$CFIP_RILL_QUALIFICATION_FILE" ]] && exit 137
  orig_cfip_atomic_write "$@"
}
( CFIP_BYPASS_PROXY=1 cfip_rill_context_guard ) || true
unset -f cfip_atomic_write
eval "${real_write/orig_cfip_atomic_write/cfip_atomic_write}"   # 恢复真实写入函数

# 重启后再跑一次 guard：指纹已相等 → early-return，资格永不降级
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard && echo "second guard rc=0"
jq -c '{state,qualificationRevalidationRequired,validFeedback}' "$CFIP_RILL_QUALIFICATION_FILE"
cfip_rill_qualified && echo "RESULT: qualified=TRUE（未做 Shadow 重新认证）"
```

