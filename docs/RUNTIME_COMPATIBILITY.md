# Rill 运行环境兼容性

`luci-app-cloudflare-ip` 与 `luci-app-performance-manager` 都调用正式版软件包提供的 `/usr/bin/rill-runtime`。管理工具仍能识别旧预览版包，以便提示迁移冲突。

| 使用方 | 所需软件包 | 渠道标记 | 已安装正式版 | 已安装旧预览版 |
| --- | --- | --- | --- | --- |
| `luci-app-cloudflare-ip`（Rill 观察或辅助模式） | `rill-runtime` | `/usr/share/rill/runtime-channel` 内容为 `stable` | 支持 | 显示 `legacy-preview`，停用 Rill。手动移除旧包后才可安装正式版 |
| `performance-manager-rill` | `rill-runtime` | 同上 | 支持 | 软件包冲突，无法安装 |

1. `rill-runtime` 和 `rill-runtime-preview` 安装到同一可执行文件路径，并声明互相冲突。CFI 的运行环境管理工具会保留旧包，需由用户先明确移除旧预览版，再安装正式版。
2. 软件包在 `/usr/share/rill/runtime-channel` 写入 `stable` 或 `preview`。调用运行环境前先读这个标记。文件缺失或无法读取时，检查 apk 或 opkg 中的包记录。无法确定时显示 `unknown`。
3. CFI 只接受正式版渠道。旧预览版、来源未知或无软件包归属的运行环境会导致启用 Rill 时的运行或保存校验失败。升级迁移会关闭 `cf_ip.rill.enabled`，保留其余配置。原生模式仍可用。
4. `performance-manager-rill` 的依赖要求安装正式版 `rill-runtime`，只装了预览版的系统无法满足依赖。
5. 安装正式版后，需要在 LuCI 手动启用 Rill。

CFI 主包不会安装或依赖运行环境。旧兼容附加包 `luci-app-cloudflare-ip-rill` 现在指向 `rill-runtime`。协议仍沿用 `preview-serve` 和 `org.rill.preview.*` 能力标识，这些标识描述接口。

## 如何读状态字段

`--rill-self-check`、`--rill-diagnostics` 和 `status.json` 的 `intelligence` 段会分别报告软件包渠道和协议渠道。正式版软件包仍使用历史 `preview` 协议。

| 字段 | 含义 | 来源 | 对 Rill 的影响 |
| --- | --- | --- | --- |
| `packageChannel` | 软件包渠道，取值为 `stable`、`legacy-preview` 或 `unknown` | 渠道标记文件，读不到时查询 apk 或 opkg | 仅接受 `stable` |
| `protocolChannel` | 协议渠道，当前为 `preview` | 握手或运行环境检查响应 | 用于诊断 |
| `qualificationFreshness` | 最近可比评估的有效期状态，取值为 `fresh`、`stale`、`expired` 或 `none` | 资格时间窗口，参见 `evaluationFreshAt` | `expired` 或 `none` 时回到原生模式 |

未调用运行环境时，`protocolChannel` 为 `null`，例如 Rill 已禁用、运行环境未安装或握手被拒绝。旧的合并字段 `channel` 已移除。它记录的是协议值，曾导致 LuCI 和命令行把正式版显示成预览版。

## 资格如何计算

按每天运行三次估算，收集 30 个已归因样本约需十天。实际时间取决于运行频率与产生的有效反馈。

| 项目 | 旧规则 | 当前规则 |
| --- | --- | --- |
| 探测失败得分 | 任一探测失败即得 `-1` | 全部失败才得 `-1`。部分失败按失败占比扣分 |
| 评估健康 | 用平均得分差判断，个别失败可能撤销资格 | 用中位数判断。平均值仍用于监测，严重退化次数和胜负计数仍参与判定 |
| 训练健康 | 归因率 100%、延迟反馈至少 80%、错误不超过 5%。现有写入流程下几项指标缺乏区分度 | 近期回报中位数须非负，最新样本须在 `training_max_age_seconds` 内 |
| 证据有效期 | 到达 `evaluation_max_age_seconds`（24 小时）即撤销资格 | `fresh` 保持完整信心。`stale` 仍可辅助，信心降为 `medium` 并记录 `evaluation_stale`。到达 `evaluation_stale_seconds`（默认 7 天）后为 `expired`，回到原生模式 |
| 学习上下文变化 | 指纹变化时隔离状态、资格、证据和各类历史 | `ip_type` 变化隔离全部相关数据。协议改变还会清掉单 IP 延迟先验。域名或机房变化只重置模型及其证据，保留端点先验 |

辅助模式只可重排原生排名前 `safe_top_k` 中已经通过丢包率、首字节耗时、总耗时和连续失败检查的候选。每轮都会检查运行环境健康。条件不满足时会回到原生模式，并记录 `fallbackReason`。

`config rill` 下的新选项都可在 LuCI 设置，运行前会校验范围。

| 选项 | 有效范围 |
| --- | --- |
| `safe_top_k` | 1–8 |
| `min_feedback_samples` | 5–200 |
| `evaluation_max_age_seconds` | 3600–604800 秒 |
| `evaluation_stale_seconds` | 3600–2592000 秒，至少等于 `evaluation_max_age_seconds` |
| `training_max_age_seconds` | 1–2592000 秒 |
