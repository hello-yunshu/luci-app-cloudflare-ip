# CFI 3.2.0 第二轮全量审计（只读）

- 仓库：`hello-yunshu/luci-app-cloudflare-ip`
- 分支：`yunshu/cfi-3.2.0`
- 审计对象：`d64e2e5d668937576b9d903a5a9afb7fa1096fd6`（`174dc40..d64e2e5` 快进，已确认 174dc40 是祖先）
- 审计方式：从零开始、只读、不按开发清单划边界。独立 worktree（`/tmp/cfi-321`，detached at d64e2e5），未改动主工作区、未 push、未在 PR 留言。
- 审计机：Linux x86_64，非 root；`jq`、`python3`、`node`、`shellcheck`、`gh`（已授权只读）；用 alpine musl 加载器 + `/tmp/rill-shim` 运行官方 x86_64 musl 二进制。
- 本轮变更面：17 文件，+411/−114。核心 `candidate-rill.sh`（+178）、`cf-ip-auto-v2`（+14）、`intelligence.js`（+10）、文档/README/CHANGELOG、PO/POT（各 −21）、测试 6 个（2 新增，`rill-context-migration-atomic.sh`、`rill-learning-state-derivation.sh`）。

## 0. 结论（先给判定）

| 项目 | 判定 |
|---|---|
| B1 迁移原子性（有序事务/中断/幂等/半迁移修复/资格独立性） | **通过**（5/6 子项） |
| B1 完成重新认证后能否恢复、是否永久锁死 | **不通过（阻断）** |
| N2 Runtime 错误回窗口与错误率门 | **通过** |
| N3 learningState 派生 | **通过**（后端 8 组合实跑；LuCI 侧代码核对一致） |
| N1 expired 递增来源 | **通过** |
| N5 队列丢弃全部归类 | **部分通过**（3 条仍只记 delayed 轴） |
| N6 文档两套机制 | **通过** |
| N7 safe_top_k 去重日志 | **通过**（代码核对） |
| N8 observedActionId | **通过**（已删净） |
| README / pot / i18n | **通过** |
| 五处根因仍成立、无回退 | **通过** |
| 本轮是否引入新回归 | **有（1 处，阻断，见 B-1/B-2）** |
| 测试真实性（无跳测试/改预期/伪造） | **通过** |
| Runtime 二进制 7,781,035 B / `stable-main-14fabff` | **通过（独立复核）** |
| 61 个 `rill-*.sh` 口径 | **通过**（56 快速 + 5 长时/真实二进制） |
| **是否具备进入发布验证阶段** | **不具备**：迁移路径会把已重新认证的资格在下一轮撤销，需先修 B-1/B-2 |

---

## 1. B1：迁移原子性

### 1.1 有序事务：先降资格、再提交新指纹 — 通过

`package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L288-L324`

```bash
cfip_rill_migrate_context_v2() {
    at="$(cfip_rill_now_seconds)"
    cfip_rill_downgrade_qualification_for_migration "$fingerprint" "$stored" "$at" || return 1
    jq ... '. + {..., contextMigrated:true, ...}' <<<"$meta" | cfip_atomic_write "$CFIP_RILL_STATE_META_FILE" || return 1
```

降级写在前、meta 指纹写在后，与注释声明的契约一致。降级函数带幂等早退：

```bash
if jq -e '.qualificationRevalidationRequired==true and (.revalidationBaselineAt|type)=="number"' <<<"$qualification"; then
    return 0
fi
```

### 1.2 中断后只剩旧指纹、可重新迁移 — 通过（实跑）

`tests/rill-context-migration-atomic.sh` 场景 1 真实调用降级函数模拟“降级已提交、指纹未提交”，断言 meta 仍是 legacy 指纹，再跑 guard 完成迁移。我另外独立复现同一状态：

命令：`bash /tmp/b1-repro.sh`（自写，构造 v2 指纹 + `guarded-assisted` + 两个标志为 null）

```
--- before guard: flags ---
{"state":"guarded-assisted","qualificationRevalidationRequired":null,"revalidationBaselineAt":null,"revalidationCompletedAt":null}
QUALIFIED(before guard)=false <-- PASS
--- after guard ---
{"state":"shadow","qualificationRevalidationRequired":true,"revalidationBaselineAt":1797593628}
QUALIFIED(after guard)=false <-- PASS
baseline before=1797593628 after=1797593628
```

即：上一轮的复现态（旧顺序半迁移）现在**不合格**，guard 会修复，重复运行不移动基线。

### 1.3 降级幂等、保留原基线 — 通过

同一次复现里连续跑 3 次 guard，`revalidationBaselineAt` 保持 `1797593628` 不变；`tests/rill-context-migration-atomic.sh` 场景 3 也断言 `cmp` 后 meta 完全不变。

### 1.4 guard 半迁移修复 — 通过（实跑）

`package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L340-L360`：指纹相等且 `contextMigrated==true` 时，若资格仍未置 `qualificationRevalidationRequired`，且状态为 `guarded-assisted`/`shadow-qualified`，立即调用降级。

### 1.5 `cfip_rill_qualified` 不依赖 guard — 通过

`package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L793-L812`：

```bash
[[ "$(jq -r '.qualificationRevalidationRequired // false' <<<"$current")" != true ]] || return 1
...
if jq -e '.contextMigrated==true' <<<"$meta" && \
   jq -e '(.state=="shadow-qualified" or .state=="guarded-assisted") and ((.revalidationCompletedAt|type)!="number")' <<<"$current"; then
    return 1
fi
```

复现中 guard 运行前即返回 `false`，证明不依赖 guard。

### 1.6 完成重新认证后恢复、不永久锁死 — **不通过（阻断）**

`tests/rill-context-migration-v2.sh` 只断言“12 条样本 + 12 条评估后 `cfip_rill_qualified` 为真”，**该用例之后没有再跑 guard**；而生产路径每一轮运行都会先跑 guard：

- `package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2#L1120` → `reconcile_committed_context` → `cfip_rill_context_guard`
- `package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L1311` → `cfip_rill_prepare_state` → `cfip_rill_context_guard`

而 guard 的修复分支条件只有“`contextMigrated==true` 且 `qualificationRevalidationRequired!=true` 且状态是合格态”，**没有排除 `revalidationCompletedAt` 已写入的情况**。于是“刚刚重新认证成功”的设备会被当成“半迁移文件”再次降级：

命令：`bash /tmp/reval-e2e.sh`（用仓库真实的迁移 → 反馈 → 评估 → guard 顺序）

```
revalidated: {"state":"shadow-qualified","qualificationRevalidationRequired":false,"revalidationCompletedAt":1797593865} qualified=true
next run guard: {"state":"shadow","qualificationRevalidationRequired":true,"revalidationBaselineAt":1797593872,"revalidationCompletedAt":null} qualified=false
```

影响：迁移设备在“重新认证完成”的下一轮就被撤销资格并**重置重新认证基线**，于是又从头累计样本；每完成一次就在下一轮被撤销，形成死循环，assisted 实际永远不会生效。手册里的“revalidationBaselineAt 不被重置”只在“未完成认证”期间成立，一旦完成就反被重置。

第二条锁死路径（同源）：`contextMigrated` 只被写入、从不被清除，真实上下文变更后资格文件被隔离重建，此后正常学习得到 `shadow-qualified` 但 `revalidationCompletedAt` 为 null，`cfip_rill_qualified` 的硬检查会永久返回不合格：

命令：`bash /tmp/lockout-repro.sh`（meta 保留历史迁移标记 + 上下文变更后正常再学习得到的资格）

```
state=shadow-qualified health=healthy revalRequired=false
cfip_rill_qualified=false  <-- LOCKOUT
```

结论：B1 的“事务顺序/中断/幂等/半迁移修复/资格独立性”都真实落地；但“重新认证后可恢复且不锁死”**不成立**，且是迁移路径（3.0.0-r2 → 3.2.0）的主路径。

### 1.7 `rill-context-migration-atomic.sh` 是否真跑、非空断言 — 通过（附口径）

三个场景都调用真实函数、真实 jq 断言，不是空断言：

```
== tests/rill-context-migration-atomic.sh: rc=0
```

但需要说明两点口径：
1. 场景 1 是**直接调用**降级函数来模拟中断，没有在 `cfip_rill_migrate_context_v2` 内部注入 meta 写失败，所以“两步顺序”本身没有被测试锁定（顺序被改回去仍可能通过场景 1，靠场景 2 的旧顺序半迁移状态兜底）。
2. 该用例没有覆盖“重新认证完成后再跑一次 guard”，正是 1.6 缺陷未被发现的原因。

---

## 2. N2：Runtime 错误重回滚动窗口

### 2.1 代码 — 通过

`package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L1010-L1025` 新增 `runtime_error` 行：`evidenceType:"feedback_error"`、`attributed:false`、`error:true`；`accepted` 仍是唯一训练样本。健康门相应改为“非错误行必须全部已归因 + 错误率 ≤5%”：

```bash
training_healthy=false; ((count >= minimum && training_count > 0 && (training_count - training_errors) > 0 && training_attributed == (training_count - training_errors) && training_delayed * 100 >= training_count * 80 && training_errors * 100 <= (training_count*5))) && training_healthy=true
```

`post_training` 同步排除错误行（不影响重新认证计数）。

### 2.2 行为 — 通过（实跑）

命令：`bash /tmp/n2-repro.sh`（12 条 accepted + 12 条 runtime_error）

```
seeded: {"state":"shadow-qualified","validFeedback":12,"recentWindowErrors":0,"trainingHealth":"healthy"}
after 12 runtime errors:
{"state":"shadow","validFeedback":12,"attributedFeedback":12,"feedbackRuntimeError":12,"recentWindowErrors":12,"trainingHealth":"insufficient","errors":12,"windowLen":24,"errorRows":12}
```

`recentWindowErrors` 恢复、错误率健康门重新生效、`validFeedback` 不变（只计 accepted）。

### 2.3 降级用例恢复且有效 — 通过

`tests/rill-qualification-rolling.sh` 现在保留“rejected 不训练、不撤资格”（窗口 40、`validFeedback=40`、`errors=0`），并恢复“错误率降级”：4 条 runtime_error → 窗口 44、`recentWindowErrors=4`、`trainingHealth=insufficient`、`state=shadow`。实跑 `rc=0`。

### 2.4 文档口径 — 通过

`docs/wiki/Intelligent-Optimization.md` 与 CHANGELOG 均改为“3.2.0 没有下调任何资格门槛，只收紧了证据校验并恢复了训练错误率健康门”。

附注（非阻断）：每一条传输失败的**每次重试**都会各记一条 `runtime_error` 行，未按 `decisionId` 去重。一次持续失败的反馈（队列最多 5 次）可产生 5 条错误行，在 40 条样本里即 12.5%，足以触发降级。方向偏保守（退回 shadow），不是放宽，但对 5% 门较敏感，建议后续按 decisionId 去重或按“最终失败”计一次。

---

## 3. N3：learningState 派生

### 3.1 代码 — 通过

`package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L1201` 读取上一轮实际执行模式（`status.json` 的 `.decision.effectiveMode`，缺省回落 `$CFIP_RILL_BASE_DIR/status.json`，生产即 `/etc/cf_ip/status.json`，路径正确）；派生见 `package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L1249`：

```jq
elif $resourcePressure or ($health.healthy|not) or $mode=="off" then "native"
elif ($q.state=="shadow-qualified" or $q.state=="guarded-assisted") then
  (if $mode=="shadow" then "observe"
   elif $lastEffective=="assisted" then "assisted"
   else "native" end)
```

`learningReason` 也随之细分（`resource_pressure` / `runtime_unhealthy` / `automatic_disabled` / `last_run_not_assisted`）。`learningState` 只用于展示，不参与决策，不会形成“上一轮 native → 永远 native”的自锁。

### 3.2 8 组合用例 — 通过（实跑）

`tests/rill-learning-state-derivation.sh` 覆盖 8 种组合：assisted / 上轮 native / 无运行记录 / Runtime 不健康 / 资源压力 / 只观察 / 未合格 learning / 可恢复 recovering。实跑 `rc=0`。

### 3.3 与 LuCI 侧一致 — 通过（代码核对）

`package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/intelligence.js#L392-L399` 是冗余保护：`assisted` 且（`healthHealthy===false` 或上一轮 `effectiveMode!=="assisted"`）→ 改显示 native。`status.decision` 在 `status.json` 中真实存在（`decision:$decision`），`healthHealthy` 已包含资源压力。语义与后端一致。**但没有 JS 自动化用例**，只有代码核对。

---

## 4. N1 / N5 / N6 / N7 / N8 与文档

### 4.1 N1 expired 有真实递增来源 — 通过

`package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L1876` 队列到期时写 `status=expired`，`record_qualification` 中 `expired)` 同时递增 `feedbackExpired` 与 `delayedExpired`。`tests/delayed-feedback-lifecycle-contract.sh` 新增断言并实跑通过：

```
test "$(jq -r .feedbackExpired ...)" = 1
test "$(jq -r .feedbackAttempted ...)" = 2
test "$(jq -r .validFeedback ...)" = 1
test "$(jq -r .trainingWindow\|length ...)" = 1
```

### 4.2 N5 队列丢弃归类 — 部分通过

已归类：
- 到期 → `expired`（reason `expired_before_delivery`）
- 重复消费 → `duplicate`（reason `already_terminal`）
- `context_changed` / `invalid_partition` / 指纹变化 / 代次·schema / 血缘 / 状态代次 / 观测缺失 / 刷新判定为干预 → `censored` + `delayedRejected`（`cfip_rill_pending_censor`）
- host 结果被阻断 / 候选 unknown / 观测被屏蔽 → `censored`（`cfip_rill_feedback`，带 `host_outcome_*`、`candidate_outcome_unknown` 等 reason）

仍有 3 条只记 `delayedRejected`、不进 `censored` 生命周期计数（不静默，但高级诊断的“屏蔽”会少计）：
1. `cfip_probe_records_path_blocked` → `measurement_path_intervention`
2. `measurement_context_changed`
3. `untrusted_original_measurement`

### 4.3 N6 文档两套独立机制 — 通过

CHANGELOG 改为“该校验用于 Rill 的安全候选范围与 assisted 发布前复核；Adaptive Guarded 仍是独立的预探测机制，不复用该校验器，也不是 Rill 的安全候选来源”；wiki 第 70/118 行同口径。

### 4.4 N7 safe_top_k 去重日志 — 通过（代码核对）

`package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2#L1386-L1396`：`safe_envelope < CFIP_IP_COUNT` 时 `cfip_log_once rill_safe_envelope "shortfall:x/y" "..."`，否则 `cfip_log_reset`。`cfip_log_once/reset` 在 `package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh#L55-L68` 存在且签名匹配（本次未实跑抓日志）。

### 4.5 N8 observedActionId — 通过

全仓 `grep -rn observedActionId` 无任何命中（源码、测试、文档），决策 JSON 已删字段。

### 4.6 README / pot / i18n — 通过

- README 新增 Rill 自动模式说明（+2 行）。
- PO/POT 各 −21 行，逐条核对被删除的 msgid 在源码中已不存在（`Rill Runtime Consumer`、`Enable Rill Intelligence`、`Assisted (qualification-gated)`、`Current Authority`、`Guarded Assisted`、`Install/Update ... Rill Preview Runtime?` 等），属陈旧条目清理，不是丢译。
- 手工 i18n 校验（无 gettext）：pot 1173 条；en 无空译/fuzzy，zh_Hans 无空译/fuzzy、无重复；两种语言各有 3 条 pot 条目未翻译（`Run the background service ...`、`Stop Service Before Test`、`Use the final selected IPs ...`），非本轮引入。

---

## 5. 全仓复扫

### 5.1 五处根因是否仍成立 — 通过

本轮 diff 未触碰决策/反馈绑定、证据校验、恢复窗口身份校验的实现；改动集中在迁移、健康门、状态派生、反馈归类。抽查 `cf-ip-auto-v2#L610` 决策 JSON 仍保持 `decisionId`/`runtimeSelectedActionId` 不可变绑定与 `shadowInvariant`。

### 5.2 本轮引入的新回归 — 有（阻断）

见 §1.6：迁移设备重新认证完成后被下一轮 guard 撤销；以及 `contextMigrated` 永不清除导致真实上下文变更后永久不合格。两者同源（guard 修复条件与硬检查没有区分“已完成的重新认证”）。

### 5.3 门禁与测试真实性

| 检查 | 结果 |
|---|---|
| `shellcheck -x -S error`（改动脚本） | rc=0 |
| `bash -n`（candidate-rill.sh / cf-ip-auto-v2 / 新测试） | 全部 OK |
| `node --check intelligence.js` | OK |
| `python3 -B tests/ci-test-inventory.py` | `291 local / 272 wired / 26 exclusions`，全 wired 或已记录 |
| 快速 Rill 套件（61 − 5 个长时/真实二进制 = 56） | **56/56 通过**。批量跑（每例 240s 上限）为 55 通过 + `rill-long-run-200.sh` 撞 240s 审计机超时（rc=124）；单独放宽到 600s 重跑该例 `LONG200_RC=0`，输出 `Rill 200-decision rolling window and feedback accounting contract passed` |
| 4 个真实 Runtime 用例 | **4/4 通过**（用官方 1.9.0 musl 二进制 + shim） |
| 新增用例 | `rill-context-migration-atomic` rc=0、`rill-learning-state-derivation` rc=0 |
| 跳测试/改预期/伪造 | 无。diff 中唯一“删除”的是 `rill-outcome-attribution.sh` 两条旧断言，已替换为更严格的 rc + 计数 + 不训练断言；`rill-qualification-rolling.sh` 由“error 降级”改为“rejected 不降级”并**新增**错误率降级用例 |

### 5.4 Runtime 二进制与来源 — 通过（独立复核）

- `contracts/rill-runtime.json`：`tag: stable-main-14fabff`、`upstreamCommit 14fabff...`、`openwrtPackage.commit 6e43182b26aa`、`qualification.runId 49893844268`、`manifestSha256 74cc4a7c...`。
- `gh api repos/hello-yunshu/rill-openwrt-packages/actions/runs/49893844268` → `conclusion: success`、`head_sha: 6e43182b26aa...`（与契约一致）。
- 下载官方 `v1.9.0-r1` 的 `rill-runtime-v24.10.8-x86_64.ipk`（3,293,894 B，sha256 `16edd6b4...`）解开：

```
-rwxr-xr-x 7781035 d/usr/bin/rill-runtime
d31700e53a9c9e3ca630c930290cf85f97f7c69c3b989f192e5ea2880eaa8f87  d/usr/bin/rill-runtime
```

`--version` → `rill-runtime 1.9.0`。与声明“7,781,035 B、构建源 stable-main-14fabff”一致（“7.8 MB”为十进制口径）。

### 5.5 61 个 `rill-*.sh` 口径 — 通过（一处措辞需改）

`ls tests/rill-*.sh | wc -l` = **61**；其中需要真实二进制/长时的 5 个与文档列表一致。但文档写“另外 5 个……在 CI 中由独立的 runtime job 执行”不准确：`.github/workflows/ci.yml` 里 `rill-context-requalification-lifecycle.sh` 在**主 job**（第 223 行），只有 `rill-feedback-integration`、`rill-real-runtime-{attribution,autonomy,full-lifecycle}` 在 runtime job（1090-1094 行）。属文档瑕疵，非门禁问题。

本次实跑（本机 musl shim）：

```
rill-real-runtime-attribution      rc=0  Real Rill Runtime 1.9.0 decision/feedback attribution contract passed (exploration observed)
rill-real-runtime-full-lifecycle   rc=0  Actual packaged Runtime full lifecycle, restart, inspect, delayed feedback, and context isolation passed
rill-feedback-integration          rc=0  shell outcome to compiled Rill Runtime feedback integration passed
rill-real-runtime-autonomy         rc=0  Real Runtime bounded autonomous lifecycle passed (assisted=true downgrade=true recovery=true unavailable=1 accepted=79 censored=0)
```

`rill-real-runtime-autonomy.sh` 是 80 次决策循环，在 500s 内跑不完（无输出即被杀），放宽到 1500s 后通过；属长时用例，不是失败。

---

## 6. 问题清单

### 6.1 阻断级

**B-1（阻断）重新认证完成后被下一轮 guard 立即撤销，并重置重新认证基线**

- 位置：`package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L340-L360`（guard 修复分支缺少 `(.revalidationCompletedAt|type)!="number"` 条件）
- 复现：`bash /tmp/reval-e2e.sh` → `revalidated ... qualified=true` → `next run guard ... state=shadow, revalidationBaselineAt 重置, qualified=false`
- 影响面：所有从 3.0.0-r2 迁移的设备。每完成一次重新认证，下一次运行开始（`cf-ip-auto-v2:1120` / `candidate-rill.sh:1311` 的 guard）就撤销，assisted 实际永不生效，UI 长期停在“正在学习”。
- 建议最小修复：guard 修复分支加 `and ((.revalidationCompletedAt|type)!="number")`，与 `cfip_rill_qualified` 的判据保持一致；并补“重新认证完成 → 再跑 guard → 仍合格”的用例。

**B-2（阻断）`contextMigrated` 永不清除，真实上下文变更后永久不合格**

- 位置：`contextMigrated` 仅在第 319/300 行写入 true，上下文变更分支（`cfip_rill_context_guard` 隔离路径）不清除；而 `package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh#L806-L809` 对所有“历史迁移过 + 无 `revalidationCompletedAt`”的合格态一律拒绝。
- 复现：`bash /tmp/lockout-repro.sh` → `state=shadow-qualified health=healthy revalRequired=false` → `cfip_rill_qualified=false`
- 影响面：迁移设备此后任何一次真实上下文变更（改验证域名/协议/代理路径）都会永久失去 assisted；且 guard 会把它再次降级并重置基线，与 B-1 形成循环。
- 建议：上下文变更（隔离/重建）时清除 `contextMigrated`/`contextMigratedAt`，或把硬检查绑定到“迁移基线之后仍未完成”的明确标记。

### 6.2 非阻断

1. **N5 残留**：3 条队列丢弃（`measurement_path_intervention`、`measurement_context_changed`、`untrusted_original_measurement`）只记 `delayedRejected`，不进 `feedbackCensored`，高级诊断的“屏蔽”计数会偏低。
2. **错误行未按 decisionId 去重**：同一决策的重试失败各记一条 `runtime_error`，5 次重试即可把 40 样本窗口的错误率推到 12.5%，触发降级。方向保守，但可能造成无谓回退。
3. **`rill-context-migration-atomic.sh` 未锁定“写顺序”**：场景 1 直接调用降级函数模拟中断，未注入 meta 写失败；顺序被改回 meta-first 时该用例仍可能通过（靠场景 2 兜底）。
4. **`rill-context-migration-v2.sh` 缺“重新认证后再跑 guard”断言**：正是 B-1 逃逸的原因。
5. **文档措辞**：“5 个长时用例都在独立 runtime job”与 CI 实际不符（`rill-context-requalification-lifecycle` 在主 job）。
6. **LuCI 派生死代码无自动化用例**：`intelligence.js` 的 assisted→native 兜底只有代码核对。
7. **dead-letter 仍无用例**（上轮 N4，本轮未补）。

### 6.3 无法验证

1. 真实 OpenWrt 设备上的 LuCI 渲染与 UCI 落盘（本审计机无 OpenWrt rootfs，非 root）。
2. CI 全量 291 个测试：本次跑了 61 个 Rill 用例 + 2 个直接受影响的非 Rill 用例，其余未跑（本轮改动不涉及那些路径）。
3. 长时间稳定性/真实 Router 上的 6 小时调度行为。
4. `safe_top_k` 去重日志的实际输出（仅代码核对，未捕获运行日志）。

---

## 7. 运行记录（命令与原始输出摘要）

```text
# 目标确认
git fetch origin yunshu/cfi-3.2.0        -> FETCH_HEAD d64e2e5d668937576b9d903a5a9afb7fa1096fd6
git merge-base --is-ancestor 174dc40 HEAD -> FASTFORWARD_FROM_174dc40: yes
git diff --stat 174dc40 d64e2e5           -> 17 files, +411/-114

# 本轮新增/改动用例
bash tests/rill-context-migration-atomic.sh      rc=0
bash tests/rill-context-migration-v2.sh          rc=0
bash tests/rill-learning-state-derivation.sh     rc=0
bash tests/rill-qualification-rolling.sh         rc=0
bash tests/rill-feedback-attribution.sh          rc=0
bash tests/rill-outcome-attribution.sh           rc=0
bash tests/delayed-feedback-lifecycle-contract.sh rc=0
bash tests/rill-recovery-window-identity.sh      rc=0
bash tests/evaluation-freshness.sh               PASS
bash tests/multi-ip-diversity-contract.sh        PASS

# 快速 Rill 套件（56 例，排除 5 个长时/真实二进制）
pass=55 fail=1   # 唯一失败 rill-long-run-200.sh rc=124（240s 审计机超时）
bash tests/rill-long-run-200.sh (600s) -> rc=0  Rill 200-decision rolling window and feedback accounting contract passed

# 真实 Runtime（官方 v1.9.0-r1 x86_64 ipk 内二进制 + musl shim）
bash tests/rill-real-runtime-attribution.sh    /tmp/rill-shim -> rc=0
bash tests/rill-real-runtime-full-lifecycle.sh /tmp/rill-shim -> rc=0
bash tests/rill-feedback-integration.sh        /tmp/rill-shim -> rc=0
bash tests/rill-real-runtime-autonomy.sh       /tmp/rill-shim -> rc=0 (assisted=true downgrade=true recovery=true accepted=79)

# 门禁
shellcheck -x -S error <改动脚本>                -> rc=0
bash -n candidate-rill.sh / cf-ip-auto-v2 / 新用例 -> OK
node --check intelligence.js                     -> OK
python3 -B tests/ci-test-inventory.py            -> 291 local / 272 wired / 26 exclusions
python3 -B scripts/check-jq-data-arguments.py    -> 通过（无输出）

# 二进制溯源
gh api .../actions/runs/49893844268 -> conclusion=success head_sha=6e43182b26aa...
curl v1.9.0-r1/rill-runtime-v24.10.8-x86_64.ipk -> 3,293,894 B sha256 16edd6b4...
  d/usr/bin/rill-runtime -> 7,781,035 B  sha256 d31700e53a9c9e3c...
  /tmp/rill-shim --version -> rill-runtime 1.9.0

# 自写复现（不改仓库）
bash /tmp/b1-repro.sh        -> 半迁移态：guard 前 false / guard 后 false，基线不变
bash /tmp/lockout-repro.sh   -> 上下文变更后 shadow-qualified+healthy 但 cfip_rill_qualified=false
bash /tmp/reval-e2e.sh       -> 重新认证 qualified=true；下一轮 guard 后 state=shadow、基线重置、qualified=false
bash /tmp/n2-repro.sh        -> recentWindowErrors=12 / trainingHealth=insufficient / state=shadow / validFeedback=12
```


---

## 附录：可复现脚本（审计时用 `/tmp` 运行，未写入仓库）

前提：`git worktree add /tmp/cfi-321 d64e2e5` 后设置 `ROOT=/tmp/cfi-321`，并 `source` 包的 `common.sh` 与 `candidate-rill.sh`。

### A. B-1：重新认证完成 → 下一轮 guard

```bash
set -euo pipefail
ROOT=/tmp/cfi-321; TMP="$(mktemp -d)"
export CFIP_STATUS_DIR="$TMP" CFIP_RILL_STATE="$TMP/state.json" CFIP_RILL_ENABLED=true CFIP_RILL_MODE=assisted
export CFIP_TARGET_DOMAINS=one.example CFIP_LOG_FILE="$TMP/log" CFIP_RILL_MIN_FEEDBACK_SAMPLES=10
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh"
legacy_context='{"bypassProxyEnabled":null,"cfColoRestriction":"","ipType":"ipv4","normalizedTargetDomains":["one.example"],"speedtestProtocol":"tcp"}'
legacy_fp="$(printf '%s' '{"cfColoRestriction":"","ipType":"ipv4","normalizedTargetDomains":["one.example"],"speedtestProtocol":"tcp"}' | sha256sum | awk '{print $1}')"
printf '%s\n' '{"formatVersion":1,"partitions":[]}' > "$CFIP_RILL_STATE"
jq -n --arg fp "$legacy_fp" '{state:"guarded-assisted",validFeedback:80,attributedFeedback:80,feedbackAttempted:80,feedbackAccepted:80,
  trainingWindow:[range(1;81)|{decisionId:("legacy-"+tostring),attributed:true,delayed:true,error:false,reward:0.5,at:1}],
  evaluationWindow:[range(1;81)|{decisionId:("legacy-"+tostring),comparisonResult:"win",rewardDelta:0.2,at:1}],
  evaluationHealth:"healthy",evaluationFreshAt:(now|floor)}' > "$CFIP_RILL_QUALIFICATION_FILE"
printf '%s\n' '{}' > "$CFIP_RILL_HISTORY_FILE"; printf '%s\n' '[]' > "$CFIP_RILL_EVIDENCE_FILE"
jq -n --arg fp "$legacy_fp" --argjson ctx "$legacy_context" '{lineageId:("a"*64),featureSchemaVersion:2,
  contextFingerprint:$fp,currentContextFingerprint:$fp,contextSummary:($ctx|del(.bypassProxyEnabled)),
  contextChanged:false,resetRequired:false,at:(now|floor)}' > "$CFIP_RILL_STATE_META_FILE"
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard
for i in $(seq 1 12); do
  jq -cn --arg id "post-$i" '{decisionId:$id,effectiveMode:"shadow"}' > "$TMP/decision.json"
  jq -cn '{candidateOutcome:"success",hostOutcome:"success",reward:0.6,nativeCounterfactualReward:0.5,
    rillShadowReward:0.6,rewardDelta:0.1,disagreement:true,observedIp:"1.1.1.1",decisionActionId:"1.1.1.1"}' > "$TMP/outcome.json"
  cfip_rill_record_qualification success true true false 0.6 "" accepted "{\"decisionId\":\"post-$i\",\"stateGeneration\":$i}" >/dev/null
  cfip_rill_record_evaluation "$TMP/decision.json" "$TMP/outcome.json" >/dev/null
done
jq -c '{state,qualificationRevalidationRequired,revalidationCompletedAt}' "$CFIP_RILL_QUALIFICATION_FILE"
cfip_rill_qualified && echo "qualified=true"
CFIP_BYPASS_PROXY=1 cfip_rill_context_guard      # 下一轮运行的 guard
jq -c '{state,qualificationRevalidationRequired,revalidationBaselineAt,revalidationCompletedAt}' "$CFIP_RILL_QUALIFICATION_FILE"
cfip_rill_qualified || echo "qualified=false"
```

输出：

```
{"state":"shadow-qualified","qualificationRevalidationRequired":false,"revalidationCompletedAt":1797593865}
qualified=true
{"state":"shadow","qualificationRevalidationRequired":true,"revalidationBaselineAt":1797593872,"revalidationCompletedAt":null}
qualified=false
```

### B. B-2：上下文变更后永久不合格

```bash
# meta 保留“曾经迁移”的标记（生产上该字段永不清除），资格是上下文变更后正常再学习得到的
jq -n --arg fp "cafebabe" '{lineageId:("a"*64),featureSchemaVersion:2,contextFingerprint:$fp,
  currentContextFingerprint:$fp,contextMigrated:true,contextMigratedAt:(now|floor),
  contextChanged:true,contextChangedAt:(now|floor),resetRequired:false}' > "$CFIP_RILL_STATE_META_FILE"
jq -n '{state:"shadow-qualified",validFeedback:40,attributedFeedback:40,feedbackAttempted:40,feedbackAccepted:40,
  trainingWindow:[range(1;41)|{decisionId:("d-"+tostring),attributed:true,delayed:true,error:false,reward:0.5,at:(now|floor)}],
  evaluationWindow:[range(1;11)|{decisionId:("e-"+tostring),comparisonResult:"win",rewardDelta:0.2,at:(now|floor)}],
  evaluationHealth:"healthy",evaluationFreshAt:(now|floor),qualificationRevalidationRequired:false,
  revalidationBaselineAt:(now|floor),revalidationCompletedAt:null}' > "$CFIP_RILL_QUALIFICATION_FILE"
cfip_rill_qualified || echo "qualified=false"
```

输出：`qualified=false`（状态与健康都合格，仅因 `contextMigrated` 永真被拒）。

### C. N2：Runtime 错误回到窗口

```bash
# 种子：12 条 accepted + 健康评估 -> 再写 12 条 runtime_error
for i in $(seq 13 24); do
  cfip_rill_record_qualification success false false true 0.5 "" runtime_error "{\"decisionId\":\"e-$i\"}"
done
jq -c '{state,validFeedback,feedbackRuntimeError,recentWindowErrors,trainingHealth,errors,
  windowLen:(.trainingWindow|length),errorRows:([.trainingWindow[]|select(.error==true and .attributed==false)]|length)}' "$CFIP_RILL_QUALIFICATION_FILE"
```

输出：

```
{"state":"shadow","validFeedback":12,"attributedFeedback":12,"feedbackRuntimeError":12,
 "recentWindowErrors":12,"trainingHealth":"insufficient","errors":12,"windowLen":24,"errorRows":12}
```
