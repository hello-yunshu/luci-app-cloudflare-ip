# 测试参数与优选策略

这一页解释“一次优选为什么慢、为什么候选少、为什么没有重新跑 CFST”。先记住这条顺序：

```text
候选来源合并去重 → 一次 CFST 初筛/下载测速 → 对前若干名做真实 HTTPS 验证
→ Native 排序（Rill 只可在安全范围内辅助）→ 保存可信结果 → Hosts / LAN 分别发布
```

**CFST 延迟、下载速度和真实 HTTPS 资格不是一回事。** 初筛很快，不代表目标域名可用；HTTPS 验证通过，也不代表代理节点、特定业务或客户端连接一定达到同样质量。

首次使用建议先看 [入门指南](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Getting-Started.md)，Hosts 名称与验证域名的区别见 [Hosts 与 DNS](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Hosts-and-DNS.md)。本页所有“调整起点”都是保守的经验做法，不是实测最优解或产品承诺。

## 1. 先分清四个名字

| 名称 | 用途 | 示例/填写方式 |
| --- | --- | --- |
| 真实验证域名 | 每个候选都要通过的 HTTPS 目标，决定候选资格 | `<你实际使用且有权测试的有效 HTTPS 域名>`，只填主机名 |
| 节点连接域名 / server | 代理客户端实际解析并连接的名称 | 由代理软件和你的节点配置决定 |
| TLS SNI / servername | TLS 握手中的域名语义，可与连接名称不同 | 保留原节点的正确配置，不要盲目改成 Hosts 别名 |
| Hosts 别名 | 本机 `/etc/hosts` 中的地址映射键 | 可用 `cf-a.home.arpa` 这类本地名称 |

验证域名与 Hosts 别名可以不同。不要填 `https://`、路径、不存在的示例域名，也不要为了“变绿”换成无关站点。当前实现使用 curl 的 `--resolve` 固定候选地址，同时保留原域名的 HTTPS/TLS 语义，并继承系统正常证书校验；不要用关闭证书验证来排障。

当前探测在 HTTPS 传输成功且 HTTP 状态为 200–499 时记为成功。因此 4xx 也可能通过资格探测，但这不等于网页、API 或代理业务可用。

## 2. 三组使用方式

| 使用场景 | 较稳妥的起点 | 主要观察 |
| --- | --- | --- |
| 稳定优先 / 首次跑通 | 保持 IPv4、TCP、IP 数量等默认；验证域名只填必要且真实的目标；先从每别名 1 个地址开始 | 是否有可信结果、失败发生在 CFST 还是 HTTPS、Hosts 是否写入 |
| 日常使用 | 默认 6 小时调度，保留复用；按实际需要设置共享池和别名数量 | 最近成功时间、候选不足、DNS 抽样、质量回退 |
| 诊断性完整测速 | 手动运行；必要时临时关闭复用做一次完整对照；只改一个变量并记录原值 | CFST 输出、各域名错误类别、探测耗时、测量时间上限、路径干预 |

默认值可以作为起点，不需要为了“更快”一次调大所有并发、预算和探测数量。调整后至少观察一次完整运行及后续定时运行；网络波动时，单次排名不能说明长期优劣。

## 3. 基本设置与共享结果池

### 验证域名 `main.validation_domains`

- UCI 默认为空；**没有有效目标就不能完成候选资格验证，也不会发布新的可信结果**。
- 支持多个域名。当前实现要求进入候选验证的地址通过每一个目标；目标越多，通常耗时和失败机会越高。
- 多个名称可用逗号或空白分隔；LuCI 动态列表按条目填写。保存时只填主机名，不带协议、端口或路径。
- 修改验证域名会改变复用配置指纹和 Rill 学习上下文；旧结果不能被当作新目标的同等证据。
- 它不会从旧代理软件配置自动推导，也不会修改代理节点。

### IP 数量 `main.ip_count`

- UCI/引擎默认 `4`；LuCI 新输入范围 `1–20`。后端还要求 `probe_top_count >= ip_count`，且 `probe_top_count <= 32`。
- 它是**一个共享排序结果池保留多少个不重复地址**，不是“每个别名各跑一次测速”。
- 每个 Hosts 别名从同一池按自己的 `域名=数量` 取前 N 个。例如池中有 A/B/C/D，甲请求 1、乙请求 2，分别取 `[A]`、`[A,B]`，不会为乙再生成独立池。
- 双栈 `both` 时，N 是这个混合池的总条数，**不是 IPv4、IPv6 各取 N 个**。实际排序和资格决定两族各有多少。
- 池中只有 2 个合格地址而请求 4 个时，只保留 2 个并显示候选数量不足/降级；不会复制同一 IP 凑数。
- 后端接受的新绑定数量为 `1–32`；LuCI 下拉通常只列 `1–min(IP 数量, 20)`。无论填写什么，实际还受共享池容量限制；历史 `all` 保留，含义是取当前池全部地址。超过当前界面上限的历史值不会被暗改，需按提示修正。

普通使用可先让每别名请求 1 个地址，确认客户端确实使用该映射后再小幅增加。多地址不保证客户端轮询、顺序使用或故障切换。

### IP 类型 `main.ip_type`

- 默认 `ipv4`；可选 `ipv4`、`ipv6`、`both`。
- `ipv6` 或 `both` 前先确认路由器和测量路径有可用 IPv6。没有 AAAA 路由、DNS 或被策略干预时，失败增多并不一定是地址本身质量差。
- 改变地址族会使复用失效，并使相关学习上下文重新评估。

### 绕过代理 `main.bypass_proxy`

- 默认开启；它只控制测量直连层，不是代理类型选择器。
- 开启时，CFI 在候选池就绪后分析本机 OUTPUT 规则，按 **Native → 安全 UID/GID Identity → Mark** 选择；CFST、HTTPS 验证、Reuse、Adaptive 和 Rill 主动测量都走同一执行上下文。UID/GID 必须有实际规则和专用用途依据，不能把 65534、9911、9912 或任意高数值当成通用白名单；`root + GID` 也不是降权沙箱。
- Mark 执行器 `cloudflare-ip-mark-exec` 是主包的默认硬依赖，随主包安装；`cfip-mark-curl` 和 `cfst-mark` 随包提供，但运行时缺失或不匹配仍 fail-closed。已安装时显示已安装/版本/预检状态，不显示可选安装按钮；仅缺失、损坏或不兼容时提供修复提示（可信修复路径仍保留 token、签名、ABI、架构、路径绑定、并发和回滚校验，不绕过包管理器）。修复不重启代理/路由器、不自动开始完整测速，也不提交未应用的 UCI 草稿；安装本身不代表直连证明通过。
- 无法建立可信直连路径（例如旧 xtables 重定向、无法可靠判定或 Mark 条件不足）时，本轮停止发布并保留上一份结果，不会把网络问题算成 IP 质量下降。缺包只有在静态 Mark 路径已验证且匹配组件可用时才是可安装条件；详见 [Mark 组件生命周期](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md#106-mark-组件安装升级与卸载)。
- 关闭后使用普通套接字，仍清除代理环境变量并验证 HTTPS 目标；透明代理可能影响结果。
- 该开关不会停止代理、改写代理节点或添加防火墙规则；候选来源下载、CFST/Rill Runtime 更新和 LAN 发布也不因此改走直连。原因码与兼容范围见 [Proxy Integration](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md#10-测量路径干预与代理使用的关系)。
- 开关下方的状态区展示当前直连机制、IPv4/IPv6 就绪情况、最近检查时间和诊断原因。**重新检查**只调用只读状态接口，不启动测速；显示“设置尚未应用”时先保存并应用，再重新检查。状态区分“本机直连条件已通过”和“本轮测量已有证据”，不要混为一谈。

## 4. CFST 初筛、机房和下载测试

| 参数 | 实际默认值 | 当前校验/界面范围 | 调整影响 |
| --- | --- | --- | --- |
| 测速协议 `speedtest_protocol` | `tcp` | `tcp` / `http` | HTTPing 才支持机房筛选；TCPing 不支持 |
| 机房 `speedtest_cfcolo` | 空 | 仅 HTTPing 生效 | 逗号分隔，如 `HKG,NRT,LAX`；只筛机房，不保证延迟、距离或业务质量 |
| 下载测试数 `speedtest_dn` | `8` | LuCI `1–100`；引擎接受 `0–100` | 进入下载测速的 IP 数；越多通常越久、流量越大 |
| 每 IP 下载秒数 `speedtest_dt` | `6` | `1–60` 秒 | 每个入围 IP 的下载测量时间；增大增加耗时和流量 |
| 线程 `speedtest_threads` | `200` | `1–1000` | CFST 测量并发，不是候选预算，也不是 HTTPS 探测并发 |
| Ping 次数 `speedtest_ping_count` | `3` | `1–20` | 每候选延迟采样数；增多可能提高稳定性观察，也增加时间 |
| 平均延迟下界 `speedtest_tll` | `40` ms | LuCI `0–1000` ms；引擎未见同范围校验，手工 UCI 需保证 CFST 接受 | 低于该平均延迟的地址会被 CFST 排除；不是“越低越好”的必调项 |
| 平均延迟上界 `speedtest_tl` | 空 | LuCI `1–9999` ms；留空不设上限；引擎未做同范围校验 | 过低会大量淘汰候选，过高则失去筛选作用 |

注意：`speedtest_dn` 的输入框 placeholder 是 `10`，但随包 UCI 与脚本默认是 `8`。判断当前值应以已保存 UCI、状态 JSON 或实际命令参数为准，不要把灰色提示当成生效配置。

CFST 参数由脚本转换为 `-n`、`-t`、`-dn`、`-dt`、`-tll`，HTTPing 时增加 `-httping`，有机房条件时增加 `-cfcolo`，仅在延迟上界非空时传 `-tl`。下载速度参与原生模式排序的后置比较，但不是唯一依据；不要把下载测试当成真实业务测速。

**低性能路由器：** 不要盲目把线程、Ping 次数、下载数和 HTTPS 并发同时拉高。若出现 CPU 占满、内存不足、时间上限或大量超时，可先把 CFST 线程从 200 小幅下调，例如作为试验先试 `50`，再按设备表现调整；这不是所有型号的推荐值。每次只改一项，并保留原值。

## 5. HTTPS 验证次数与时间上限

这些项目主要在“高级设置”和“候选来源”页面；部分后端项目没有单独的常规输入框。

| 参数 | 默认值 | 范围/约束 | 含义 |
| --- | --- | --- | --- |
| 候选预算 `candidate_budget` | `128` | `100–512` | 合并去重后交给一次 CFST 的最大唯一 IP 数；来源多不等于无限扩大测速 |
| 探测前候选 `probe_top_count` | `8` | `1–32`，且 `>= ip_count`、不超过预算 | CFST 结果中取多少名做真实目标 HTTPS 验证 |
| 最大探测数 `max_probe_count` | 随 `probe_top_count`，配置文件为 `8` | `>= ip_count` 且 `<= probe_top_count` | 分批探测的上限 |
| 探测批大小 `probe_batch_size` | `4` | `1–16` | 每批处理的候选数 |
| HTTPS 并发 `probe_concurrency` | `4` | `1–16` | 同时进行的候选探测并发；每个候选还可能依次检查多个域名 |
| 单域名探测超时 `probe_timeout` | `8` 秒 | `1–30` 秒 | 受全局测量时间上限限制，不是无限等待 |
| 测量时间上限 `measurement_timeout` | `180` 秒 | `20–300` 秒 | 覆盖停止、CFST、探测、发布和正常重启等测量流程 |
| 恢复时间上限 `recovery_timeout` | `30` 秒 | `10–120` 秒 | 回滚、恢复状态和健康检查的独立安全时限 |

“探测前候选”和“最大探测数”不是一回事；确定性早停 `early_stop_enabled` 默认开启（`1`），自适应测量也可能在达到条件时不再探测完所有候选。若 `probe_top_count < ip_count`，脚本会把前者提升到 `ip_count`；但 `max_probe_count` 必须显式满足 `>= ip_count`。把 IP 数量调到 9–20 时，要同时核对这两个上限，不能只改 IP 数量。若最终数量不足，先看 `candidate_count`、`eligible_count`、`requested_ip_count` 和 `degraded_candidate_count`，不要只增大 Hosts 每别名数量。

保守调整方法：

1. **CFST 无结果或延迟过滤过严：** 先核对 `tll`、`tl`、IP 类型和机房；每次只放宽一个条件。
2. **CFST 有名次但 HTTPS 全失败：** 优先检查验证目标和测量路径，不要先加线程或预算。
3. **探测超时/测量时间上限：** 若日志明确是超时，可小幅增加 `probe_timeout` 或测量时间上限；同时评估路由器负载。全局时间耗尽时，单纯提高并发未必有效。
4. **候选覆盖不足：** 先检查来源状态和缓存，再考虑把预算从 128 小幅提高；预算增大可能增加耗时与资源使用。
5. **网络波动：** 可增加 Ping 样本或稍后复测，不要因一次结果频繁改动全部阈值。

## 6. 定时与启动

- `main.enabled` 默认 `0`，即不启用自动优选。
- `cron_interval` 默认 `6h`。界面还提供 `1h`、`30m`、`15m`、每天 03:00、每天 03:00/15:00、每 6 小时整点及自定义。
- 自定义可写 `15m`、`6h` 或五字段 cron；脚本对 `m`/`h` 形式另做整除校验，不能写任意分钟间隔。
- 保存并应用调度不等于“立即跑一次”。概览页的 **Run Speed Test** 才请求手动运行；Hosts 页的 **Sync current optimized result** 只同步已有可信结果，不启动测速。
- 低性能设备或按流量计费环境不建议直接使用 15/30 分钟频率；可从 6 小时或每日调度开始，结合复用观察实际开销。
- `startup_delay` 用于避免启动时立即竞争资源。随包默认为空；HEAD 引擎对空值不额外等待，`random` 为 0–300 秒随机上界，正整数 N 为 0–N 秒，`0` 不等待。HEAD 高级页说明则写“空/random = 0–300 秒”，两者对空值不一致；从 LuCI 保存前应留意，实际以已安装版本和日志为准。手动 RPC 运行使用 `--no-delay` 跳过该延迟。
- `cfst_persist` 默认 `1`，表示 sysupgrade 时保留 CFST；它不控制测速并发或结果质量，也不能代替升级前备份。

## 7. 为什么本次复用了原来的 IP

复用默认开启（`reuse_enabled=1`）。如果当前可信结果仍满足硬门槛，CFI 会只复验现有地址，而不重新执行完整 CFST。因此手动运行也可能显示 `speedtestCompleted:false`、`reused:true`。

以下情况会回到完整优化，具体原因可在 Intelligence 页的 **复用 / Full Optimize** 或状态 JSON 的 `reusePolicy.reason` 查看：

- `reuse_disabled`：手动关闭复用；
- `current_ip_missing` / `current_ip_count_insufficient`：没有当前结果，或数量不足 `ip_count`；
- `configuration_changed`：真实验证域名、地址族、TCP/HTTP 协议或来源策略变化；
- `no_completed_full_optimize`：尚无完成的完整优化；
- `full_optimize_interval_expired`：距上次完整优化超过上限；
- `previous_validation_failed` / `recent_run_failed`：上次复验或最近运行不满足继续复用条件；
- `current_validation_failed`：当前地址 HTTPS 复验失败；
- `current_quality_regression`：复验达到传输成功条件，但质量阈值不达标；
- `measurement_path_intervention` / `probe_evidence_invalid`：路径受干预或证据无效。这两类会终止本次运行，**不会被当成普通质量下降后偷偷跑 CFST 覆盖**。

相关默认值和范围：

| UCI 键（`main` 段） | 默认值 | 范围/含义 |
| --- | --- | --- |
| `max_full_optimize_interval` | `86400` 秒（24 小时） | `300–604800`；超过后必须安排完整优化 |
| `reuse_validation_timeout` | `5` 秒 | `1–30`；整段复用复验的初始时间预算，每次探测还受剩余时间限制 |
| `reuse_loss_limit` | `0.25` | `0–1`；允许的丢包率上限 |
| `reuse_ttfb_limit` | `3000` ms | 正数；TTFB 上限 |
| `reuse_total_limit` | `5000` ms | 正数；请求总耗时上限 |

质量检查要求探测成功且丢包、TTFB、总耗时满足这些阈值。Hosts/DNS 或 LAN 发布警告不等于候选质量失败，已有验证结果仍可用于复用。

当前 HEAD 的常规 LuCI 表单没有全部复用阈值输入项，需要人工修改 UCI 时应先备份并只改理解的键。日常不建议为“每次都看到 CFST”而关闭复用；诊断对照时可临时设 `reuse_enabled=0`，结束后恢复。不要删除 `reuse-policy.json`、恢复记录或学习状态作为常规排障手段。

## 8. Rill 与自适应测量

- **不安装 Rill 运行环境也能完整使用原生模式优选。** Rill 不是 CFST、HTTPS 验证或 Hosts 写入的前提。
- Rill 默认关闭，模式默认 `shadow`。观察模式只观察；辅助模式还要求正式版运行环境、有效资格和每轮安全门，失败会回退原生模式。详见 [智能优选](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Intelligent-Optimization.md)。
- 自适应测量默认开启且为 `shadow`，独立于 Rill。观察模式记录反事实审计，不改变正式探测顺序；保护模式只有在新鲜、完整、真实审计证据合格后才可能生效。
- 页面里的 “回放估算的探测节省量” 是回放估算，不是已经节省的路由器时间或一定提升的速度。
- 资格不足时不必强开辅助模式或保护模式，也不要手工伪造反馈或反复重置学习状态。

## 9. 保存前的简短检查表

1. 验证域名真实、可访问，且没有协议、路径或拼写错误。
2. IP 类型与实际网络一致；双栈数量按混合池总数理解。
3. 每别名数量没有超过共享池；候选不足时接受真实数量。
4. 没有为了排障关闭证书校验、引入无关代理或盲目放宽所有延迟阈值。
5. 保存并应用后，分别查看候选结果、Hosts 写入和 DNS 抽样，不把它们混为一个状态。
6. 需要排错时保留日志和状态，按 [故障排查](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Troubleshooting.md) 的只读步骤定位。

升级、回滚和 LAN 输出分别见 [升级与恢复](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Upgrade-and-Recovery.md) 与 [高级与 LAN](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Advanced-and-LAN.md)。代理客户端如何使用别名见 [代理配合](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md)。

## 当前条件与历史证据

设置页“绕过代理”下方只显示**当前**条件摘要（代理环境、直连机制、IPv4、IPv6）；当前无法证明直连时显示“暂无法建立可信直连路径”，不会用上一次成功记录覆盖。折叠的“诊断详情”里会注明最近一次实际运行的机制和时间，并明确它不是当前条件的证据。

- “重新检查”只做有边界的只读检查，不启动 CFST、不改规则，也不影响已保存的排名或表单草稿。
- 修改“绕过代理”或“IP 类型”但尚未保存应用时，状态显示“设置未应用”，不复用旧结论。
- 绕过代理关闭时收起详细状态，只保留简短提醒。
- 权威提交契约：开启绕过代理后，若权威阶段不能得到 `proven=true`，本次运行不会生成新排名、学习样本或 Hosts 映射；上一份可信结果保持不变。
- IPv6 单独测量或双栈时，身份豁免按实际地址族提取；仅有 IPv4 豁免不再被当成双栈已通过。
