# 故障排查

按“症状 → 只读检查 → 下一步 → 恢复条件”定位。先区分四件事：**CFST 初筛、真实 HTTPS 资格、可信结果保存、Hosts/DNS/客户端生效**。前一步成功不代表后一步成功。

## 先从页面上的现象找原因

| 你看到的现象 | 先在路由器后台做什么 | 详细步骤 |
| --- | --- | --- |
| 没有插件菜单，或残留已废弃的 OpenClash/PassWall 入口 | 先正常刷新一次；CFI 页面会清理自己的旧菜单缓存。仍异常时再看菜单排障 | [菜单或服务状态异常](#14-菜单rpc-或服务状态异常) |
| 点了测速，提示 CFST 不可用 | 在概览查看测速核心是否已安装 | [CFST 安装问题](#1-没有-cfst无法运行或安装包不匹配) |
| 跑完没有合格 IP | 检查 **基本设置 → 验证域名**，确认路由器能访问对应站点 | [候选验证失败](#2-候选全部失败或没有合格-ip) |
| 设置页显示“等待候选范围确认”“暂无法确认直连”或“需要直连兼容组件” | 展开诊断详情区分范围未定、未知规则、缺少组件和预检失败；确认代理/防火墙规则后点 **重新检查**。该操作不启动测速，也不改规则；只有明确需要组件时才获取安装信息 | [测量直连层](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md#10-测量路径干预与代理使用的关系) · [Mark 安装](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md#106-mark-组件安装升级与卸载) |
| Hosts 显示未应用或只应用一部分 | 在 Hosts 页顶部卡片查看映射状态与异常提示，再展开诊断详情 | [数量不足](#4-没有新的可信结果或结果数量不足) · [域名冲突](#5-部分或全部-hosts-冲突) |
| Hosts 已写入，但 DNS 返回别的地址 | 确认出问题的设备实际使用的是哪个 DNS | [DNS 检查](#6-dns-结果不一致或尚未验证) |
| 代理还是连旧 IP | 看节点的连接地址填的是直接 IP 还是 Hosts 别名 | [代理仍用旧 IP](#7-更新后节点仍旧-ip) |
| 升级后定时任务停了 | 查看验证域名和迁移提示，再手动运行一次 | [旧版迁移](#9-旧模式迁移后暂停或无损迁移被拒绝) |

## 需要进一步定位时

不要把删除 CFI 恢复记录、清空托管块、忽略证书错误、清除全部 DNS 缓存、重置学习状态或重启生产路由器当成通用修复。旧映射和恢复记录往往是回滚依据。以下命令以 OpenWrt 常见的 root SSH 只读环境为例；`curl` 是主包依赖，`ucode` 由主包安装，`nslookup`、`ip`、`nft`、`iptables-save` 等是否存在取决于固件，缺失时改用 LuCI 状态页，不要为排障盲目升级或替换系统组件。CFI 不再依赖或探测外部 JSON 工具；下面直接运行 `cf-ip-auto` 查看完整 JSON，并按注释关注相应字段。输出中的域名、地址、镜像 URL 和订阅信息在公开分享前应脱敏。

### 收集版本、状态和日志

```sh
cf-ip-auto --version
# 状态关注字段：package_version、enabled、scheduleState、schedulingHealthy、last_result、error、phase、active_run、last_completed_run_at、requested_ip_count、candidate_count、eligible_count、ip_count、degraded_candidate_count、validationDomains、cfst_installed、cfst_version、reusePolicy、transaction、migration、hostsHealth
cf-ip-auto --status
# Hosts 关注字段：state、applyState、error、recoveryState、conflicts、mappingCurrent、dnsCurrent、dnsState、dnsCheckedDomains、dnsTotalDomains、dnsUnmappedDomains、lastSuccessAt、canSync、dnsIntegration、dnsDropinPresent、dnsProjectionPresent、dnsRuntimeState、dnsJailReadback
cf-ip-auto --hosts-status
# 配置校验关注字段：valid、cron_interval、cron_custom、cron_expression、validation_domains、hosts_enabled
cf-ip-auto --validate-config
tail -n 120 /tmp/cf_ip/cf-ip-auto.log
logread 2>/dev/null | grep -Ei 'cf_ip|cf-ip' | tail -n 80
```

主状态文件在 `/etc/cf_ip/status.json`，运行日志在 `/tmp/cf_ip/cf-ip-auto.log`，Hosts 状态与恢复记录由 CFI 分别保存。`last_result` / `error` 保留最近一次测速或发布运行的历史结论；`hostsHealth` 和 `--hosts-status` 描述当前映射及 DNS 投影。之后一次手动同步成功不会改写历史运行警告，也不应让该警告继续充当“当前 DNS 故障”。`mappingCurrent=true` 只说明当前 Hosts 映射仍是同一代，`dnsCurrent=true` 才说明 DNS 抽样属于同一代映射；`dnsRuntimeState=missing/stale` 表示运行时投影或 jail 回读异常。`last_result=warning` 可能表示候选验证成功但 Hosts/DNS/LAN 有警告；不要只看页面上的红色或黄色。

## 1. 没有 CFST、无法运行或安装包不匹配

**症状：** `CloudflareSpeedTest is not runnable`、下载/安装失败、`cfst_installed:false`、版本无法读取，或提示架构/包格式不兼容。

**只读检查：**

```sh
uci -q get cf_ip.main.work_dir
ls -l /usr/bin/cfst/cfst 2>/dev/null || true
# 关注字段：cfst_installed、cfst_version、error
cf-ip-auto --status
date -u
df -h / /tmp
```

若把工作目录改到 `/usr/share/cf-ip`，上述二进制位置也相应变化；当前只允许这两个受管目录。检查下载失败前后的 DNS、HTTPS、设备时间、CA、GitHub 镜像和剩余空间。CFST 是独立下载的二进制，应核对其与路由器架构匹配；CFI 的 IPK/APK 则要与实际 OpenWrt 包管理器和发行版匹配，不要强制忽略架构或签名。

**下一步：** 在概览页使用 **Download CFST / Update CFST**；网络受限时检查自己的可信镜像设置（必须是 HTTPS 且以 `/` 结尾）。包管理器仍忙时不要反复安装。已有二进制在更新失败时应保持不变。

**恢复条件：** `cfst_installed=true` 且版本可读取，下一次完整优化能启动 CFST。复用成功时可以不调用 CFST，这不代表 CFST 已修复；需要一次完整运行验证。

## 2. 候选全部失败或没有合格 IP

**症状：** `no valid CloudflareSpeedTest candidates`、`NoEligibleCandidate: every target-domain probe failed`、`candidate_count=0`、`eligible_count=0`。

**只读检查：** 先看错误发生在 CFST 还是 HTTPS 阶段，再看验证域名、IP 类型、延迟上下界、HTTP 机房筛选和来源状态：

```sh
# 关注字段：error、validationDomains、ip_type、speedtest_protocol、candidate_count、eligible_count、measurement_input_count、sources
cf-ip-auto --status
uci -q get cf_ip.main.speedtest_tll; uci -q get cf_ip.main.speedtest_tl
uci -q get cf_ip.main.speedtest_cfcolo
```

可用普通网络请求检查目标本身是否可访问，但这不是“固定每个候选”的证明；不要加 `-k`：

```sh
curl -4 -sS -o /dev/null --connect-timeout 8 --max-time 8 \
  -w 'code=%{http_code} remote=%{remote_ip}\n' \
  'https://<你实际使用的有效 HTTPS 域名>/'
```

IPv6 改用 `-6`。若 CFST 就无候选，重点查过严的 `tll/tl`、机房、IPv6 可达性和来源；若 CFST 有结果而 HTTPS 全失败，重点查真实目标、TLS/网络阻断、超时和测量路径。目标应是你有权测试且真实可访问的 HTTPS 域名，不是 Hosts 别名或不存在的示例域名。

**下一步：** 每次只修正一个明确原因，例如移除不适用的机房限制、放宽过严延迟上界、修正验证域名或恢复 IPv6 连通。不要通过关闭证书校验、填写无关域名或伪造结果让状态变绿。

**恢复条件：** `eligible_count>0` 且选定地址通过发布前复验。少于 `ip_count` 时仍可能是可信的降级结果；系统不会复制 IP 凑数。

## 3. 测速长期很慢或频繁超时

**症状：** 运行时间超过预期、`measurement timeout`、大量 `timeout/measurement_budget`、设备负载高或内存不足。

**只读检查：** 看当前阶段、时间上限、输入数、CFST 候选数和探测指标；再用 `uptime`、`free`（若有）及 LuCI 进程/负载页观察资源。确认是否同时有手动任务和定时任务、下载测试数是否很大、是否配置了很多验证域名。

**下一步：** 先区分“网络慢”和“路由器并发过高”。低性能设备可逐项小幅降低 CFST 线程、Ping 次数、下载 IP 数/秒数或 HTTPS 探测并发；若日志明确是探测超时，再小幅增加单域名超时或测量时间上限。每次只改一项，不要同时提高预算、线程、并发和下载时长。参数含义见 [测试参数与优选策略](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Test-Settings.md)。

**恢复条件：** 任务在测量/恢复时限内结束，状态不再停在 `running`，没有新的资源耗尽或连续超时；候选数量仍能满足实际需要。放宽超时后若只是更久地失败，应回到网络或路径检查。

## 4. 没有新的可信结果，或结果数量不足

**症状：** 页面仍显示旧 IP、`last_result=failed`、`degraded_candidate_count=true`，或保存 Hosts 后一直等待兼容结果。

**只读检查：**

```sh
# 关注字段：active_run、jobRunning、last_result、error、last_completed_run_at、runId、requested_ip_count、ip_count、eligible_count、degraded_candidate_count、transaction
cf-ip-auto --status
```

若 `active_run=true`，先看阶段和日志，不要重复启动任务。若 `reusePolicy.actualPolicy=REUSE_CURRENT` 且运行成功，本次本来就不需要新 CFST。若失败发生在发布前探测、证据无效或路径干预，CFI 会有意不接受新结果并保留旧可信历史。

**下一步：** 按具体 `error` 处理；等待锁释放或当前任务结束，不要删除运行目录和状态文件。候选不足时检查来源、CFST 过滤和 HTTPS 失败原因，而不是提高 Hosts 请求数量。Hosts 保存本身不会启动测速；可在概览页手动运行，或在已有兼容结果时使用 **Sync current optimized result**。

**恢复条件：** 新运行完成，`runId`/完成时间更新，且有通过真实目标验证的地址；或者明确显示复用复验成功。`ip_count` 小于请求值但没有重复地址，属于真实的候选不足。

## 5. 部分或全部 Hosts 冲突

**症状：** `partial`、`conflict`、页面列出外部同名条目；某些别名显示 **External conflict**，其余别名可能已写入。

**只读检查：**

```sh
# 关注字段：state、conflicts、error、recoveryState、mappedKnown
cf-ip-auto --hosts-status
sed -n '/# BEGIN CFI MANAGED HOSTS/,/# END CFI MANAGED HOSTS/p' /etc/hosts
```

冲突指 CFI 托管块**之外**已有同名映射。CFI 不会覆盖它，也不会把冲突域名计入 DNS 通过样本。部分成功表示无冲突别名可按计划处理，冲突别名保留外部条目；全部冲突时不会强行接管。

**下一步：** 为 CFI 选择独立、正确的别名，或通过外部条目的实际维护者/软件协调同一名称。不要手工删除不明来源的外部记录，也不要删除 CFI 恢复记录来“消除”冲突。若提示托管标记损坏、块所有权不明、外部编辑、并发修改或回滚失败，停止反复写入，按 [升级与恢复](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Upgrade-and-Recovery.md) 检查备份和恢复恢复记录。

**恢复条件：** 冲突名称已由其维护者明确处理，下一次同步不再列出冲突；相关行显示实际映射数量。`partial` 的所有原因均消除后，才可能转为完整写入。

## 6. DNS 结果不一致或尚未验证

**症状：** Hosts 显示 **Written; DNS differs** 或 **Not verified**，但 `/etc/hosts` 中可能已经有正确记录。

**只读检查：** 查看抽样数量、未映射行数、失败原因和 `/etc/resolv.conf`；通过路由器实际使用的本机 DNS 查询同一个别名。下面的 loopback 仅适用于本机 DNS 监听 `127.0.0.1` 的常见情况，否则应替换为实际本机 DNS 地址：

```sh
nslookup cf-a.home.arpa 127.0.0.1
# 关注字段：dnsState、dnsCheckedDomains、dnsTotalDomains、dnsCompletedDomains、dnsUnmappedDomains、dnsCheckedAt、dnsIntegration、dnsProjectionPresent、dnsJailReadback
cf-ip-auto --hosts-status
# 找到真实 dnsmasq 守护进程后，可只读比较主机与 jail 内的 CFI 投影：
# cmp /tmp/dnsmasq.*/cf_ip-hosts/hosts /proc/<dnsmasq-pid>/root/tmp/dnsmasq.*/cf_ip-hosts/hosts
```

`mismatch` 表示已完成的抽样比较得到不同答案；`unverified` 可能是查询失败、答案不完整、缺少 `nslookup`、解析器不在本机、映射变化使旧样本失效，或只完成了部分比较。CFI 最多抽样原有预算内的域名，默认最多 8 个；未映射和冲突域名不算通过。IPv4-only 映射也不会声称 AAAA 已验证。

**下一步：** 确认实际 DNS 链：dnsmasq 是否读取 `/etc/hosts`，是否由 MosDNS、OpenClash、其他转发器、上游缓存或虚拟 IP（fake-IP） 接管。CFI 3.0.0-r2 在受管的唯一 OpenWrt dnsmasq 实例上使用独立 conf-dir 投影，日常更新只需 SIGHUP；它不会统一刷新 MosDNS、OpenClash 或其他 DNS 缓存。

若主机 `/etc/hosts` 已更新而 `/proc/<pid>/root/etc/hosts` 仍旧，且 mountinfo 出现 `/etc/hosts//deleted`，这是 ujail 持有旧单文件 inode 的典型迹象。不要把“每次优选后重启 dnsmasq”当长期方案，也不要直接照搬临时补丁。升级到包含目录投影的版本并执行一次 **Sync current optimized result**，让 CFI 首次安装 drop-in；该首次切换可能重启一次 dnsmasq，进行前应确认家庭网络可接受短暂 DNS 中断。之后日常更新不应改变 dnsmasq PID。`dnsJailReadback=stale`、多个 dnsmasq 实例或 `unmanaged` 时，保留证据并按实际拓扑处理，不要删除其他插件的 conf 文件或盲目重启路由器。详见 [Hosts 与 DNS](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Hosts-and-DNS.md#61-openwrt-2512-ujail-与-etchosts-旧-inode) 和 [代理配合](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md)。

**恢复条件：** 同一映射版本下，抽样的 A/AAAA 记录与托管地址一致，状态变为抽样通过；或你已明确确认由其他解析链负责并自行完成验证。抽样通过仍不保证每个客户端都使用该映射。

## 7. 更新后节点仍旧 IP

**症状：** Hosts 已更新，但代理连接日志、客户端或测试仍连旧地址。

**只读检查：** 依次确认：节点 `server` 是否真的是 Hosts 别名而不是直接 IP；客户端实际由系统解析器、核心 DNS 还是独立域名服务器解析；是否仍有旧长连接、连接池、DNS 缓存或虚拟 IP（fake-IP）；代理日志中的解析和连接地址是什么。`nslookup` 成功只证明所查询的 DNS 对该次查询的回答，不证明代理核心或客户端使用了它。

**下一步：** 保留原节点的端口、协议、TLS SNI/servername、证书校验及必要的 HTTP Host/WS/gRPC 字段。直接 IP 的 `server` 不会因 Hosts 改变；改成别名前先确认客户端解析路径，并保留可立即切回的原配置。缓存或重连操作应按对应代理软件官方方式，针对该客户端/节点进行，不必重启整台路由器。

**恢复条件：** 同一解析链返回新地址，新建立的授权测试连接实际连到预期地址，且原有 TLS 与业务验证正常。若仅 DNS 改变而长连接未重建，不能据此认定映射无效。

## 8. Hosts 配置读回未确认

**症状：** 页面提示 saved list could not be read back、同步按钮被锁定，或要求重新加载确认。

**只读检查：**

```sh
uci -q get cf_ip.hosts.binding
logread 2>/dev/null | grep -Ei 'cf_ip|hosts|uci' | tail -n 60
df -h /overlay / 2>/dev/null || df -h
```

**下一步：** 先重新加载 Hosts 页并对照刚提交的行。读回失败不等于一定没保存，也不等于可以安全地再删除或覆盖一次。若 UCI 中已是目标列表，页面确认后再同步；若不一致或提交失败，先检查存储空间、UCI 错误和后端状态，必要时使用升级前备份恢复。不要凭表单草稿断定持久配置。

**恢复条件：** 重新读取到的已提交列表与预期一致，页面解除未确认状态，之后同步返回明确结果。配置保存成功与 Hosts 文件应用成功仍要分别确认。

## 9. 旧模式迁移后暂停，或无损迁移被拒绝

**症状：** 升级后定时优化变为停止；日志提示 retiring old proxy mode、set the real verification domains，或 Hosts bindings migration paused/refused。

**只读检查：**

```sh
uci -q get cf_ip.main.enabled
uci -q get cf_ip.main.validation_domains
uci -q get cf_ip.hosts.binding
uci -q get cf_ip.hosts.domains
logread 2>/dev/null | grep -Ei 'cf_ip|migration|backup' | tail -n 100
```

**下一步：** 旧 `passwall` / `passwall2` / `openclash` / `homeproxy` 模式退役时，即使迁移成功，原来启用的计划也会暂停一次。CFI 不修改第三方代理配置。请自行确认节点连接域名与真实验证目标，再到概览点击 **Confirm and resume**，或到基本设置显式启用。暂停通知由 `/etc/cf_ip/migration.json` 保存，但**不需要也不应手工删除**：重复迁移不会因为看到 `enabled=1` 就提前清除它，只有启动校验、cron 安装和初始状态写入成功后，init 才会清除。启动失败时通知保留。原本禁用的计划不会被打开。

混合非法 Hosts token、超过 32 个唯一域名、异常历史 count 等会使无损迁移中止并恢复 UCI 快照；旧字段和现有托管块保留。此时不要手工删除旧字段冒充迁移成功，应按 [升级与恢复](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Upgrade-and-Recovery.md) 修正报告项或使用备份流程。旧 APK 第一次升级还需独立预检，后续 hook 无法追溯保护；完整步骤也在该文档。

**恢复条件：** 迁移成功日志给出备份目录，新 `binding` 列表可完整读回，旧字段仅在成功后移除；随后由你显式启用并完成一次有效运行。若迁移拒绝，原配置与映射保持可核对状态本身就是保护结果。

## 10. Rill 运行环境不可用或辅助模式或保护模式资格不足

**症状：** 运行环境未安装、legacy 预览版冲突、channel unknown、self-check 回退原生模式，或资格为 `insufficient/none/expired/stale`。

**只读检查：** 看 Intelligence 页的运行环境软件包状态、当前生效模式、Qualification、Fallback 和最近原因；也可运行：

```sh
cf-ip-auto --rill-self-check
cf-ip-auto --adaptive-status
# adaptiveMeasurement 关注字段：requestedMode、effectiveMode、qualificationState、evidenceCount、lastFallbackReason
[ -x /usr/bin/rill-runtime ] && echo 'runtime executable present' || echo 'runtime executable absent'
cat /usr/share/rill/runtime-channel 2>/dev/null || true
```

**下一步：** 不安装运行环境也可继续使用原生模式。需要 Rill 时，通过页面或可信统一源安装与系统匹配的正式版 `rill-runtime`。旧 `rill-runtime-preview` 不会被自动卸载；它与其他共享消费者可能冲突，应先评估再由你显式移除。包管理器忙时等待其结束。正式版包仍使用 legacy `preview` **协议**，这不等于安装了预览版包。

辅助模式需要有效资格、新鲜/未过期证据和每轮安全门；默认最少 30 个归因反馈样本，按 6 小时一次运行估算约十天，但这只是估算，不是收益承诺。自适应测量的观察模式和保护模式与 Rill 是两套机制，保护模式不足不代表 Rill 故障。不要为了提前开放而伪造样本或反复重置学习状态。详见 [智能优选](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Intelligent-Optimization.md)。

**恢复条件：** 运行环境渠道为正式版、自检可完成、当前生效模式符合请求；资格不足时明确回退原生模式且没有候选发布失败。只有对应资格和安全门实际通过，辅助模式或保护模式才可能生效。

## 11. 复用旧 IP、改为完整测速或停止运行

**症状：** 手动运行没有 CFST、`reused:true`，或相反每次都完整优化；状态中出现 `configuration_changed`、`current_quality_regression`、`full_optimize_interval_expired`、`measurement_path_intervention` 等原因。

**只读检查：**

```sh
# 关注字段：reusePolicy、speedtestCompleted、last_result、error、best_ips
cf-ip-auto --status
```

**下一步：** `validated_current_ip` 表示现有地址复验通过；`configuration_changed` 对应验证域名、地址族、TCP/HTTP 协议或来源策略变化；达到 `max_full_optimize_interval`、当前数量不足、最近失败或质量回退会重新完整优化。Hosts/DNS 警告本身不会使可信候选失效。

若原因是路径干预或证据无效，本次会停止且不进入 CFST 兜底；先处理第 12 项。不要通过删除 `reuse-policy.json`、状态或学习文件强迫刷新。诊断时可临时关闭复用做一次对照，之后恢复；阈值与默认值见 [测试参数与优选策略](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Test-Settings.md)。

**恢复条件：** 普通质量回退后完整优化产出新结果；到期回退后重新计算完整优化时间；路径/证据问题则需先获得可信测量证据，再完成复验或完整运行。

## 12. 测量路径被干预或证据无效

**症状：** `measurement_path_intervention`、`measurement_path_changed`、实际 `remote_ip` 与固定候选不一致、概览显示“暂无法建立可信直连路径”，或 `probe_evidence_invalid`。此时旧结果和旧映射会保留，不发布新排名或学习奖励。

3.1.0 会先分析本机 OUTPUT 规则，再决定测量路径。概览中的原因码对应：

| 原因 | 含义与处理 |
| --- | --- |
| `candidate_scope_pending` / `scope_incomplete` | 尚无完整实际候选范围，不能提前断定需要 Mark。先取得合法候选池并完成权威范围检查；不要为消除提示而自动测速、伪造候选或安装组件。 |
| `local_output_interception_unresolved` | 本机规则重定向测量流量，但没有找到适用的 UID/GID 豁免。检查代理软件的“本机/透明代理”设置，或改用仍保留身份豁免的模式。 |
| `socket_mark_not_enforceable` | 可能存在 mark 豁免，但当前没有可用执行能力或预检未通过。先看 `markCapability`：`cloudflare-ip-mark-exec` 是默认硬依赖，正常应已安装；只有组件确实缺失、损坏或不兼容且可信匹配包可用时才按修复提示处理，已安装或规则/路由未知时不要盲目重装。也可改用已证明的 UID/GID 豁免、关闭本机透明代理后测量。不要把“检测到 mark”当成已直连。 |
| `legacy_iptables_interception` | 检测到旧 xtables 本机重定向。CFI 不修改这些规则，请自行调整代理软件或豁免测量身份。 |
| `family_unusable` | 所选 IPv4/IPv6 没有可用直连路由；可先只测另一侧。 |
| `identity_enforcement_failed` | 规则给出的身份无法实际用于测量子进程，本轮按失败关闭处理。 |
| `measurement_path_changed` | 测速期间代理或防火墙规则变化，本轮结果被丢弃；确认代理稳定后重试。 |
| `firewall_inventory_unavailable` / `rule_inventory_unreadable` | 无法读取规则清单，本轮只标记为“未验证”，不会宣称已直连。 |

**只读检查：** 查看状态错误和日志中的 expected/remote 地址；按你的系统是否安装相应工具，只读检查规则与路由：

```sh
command -v nft >/dev/null && nft -j list ruleset 2>/dev/null | head -c 4000 || true
command -v nft >/dev/null && nft list ruleset 2>/dev/null | grep -Ei 'hook output|skuid|skgid|mark|dnat|redirect|tproxy' || true
command -v iptables-save >/dev/null && iptables-save 2>/dev/null | grep -E 'DNAT|REDIRECT|443' || true
command -v ip >/dev/null && ip route show table all 2>/dev/null | head -n 80 || true
```

没有发现规则或缺少 `remote_ip`，**不能证明路径直连**；策略路由、透明代理和其他重定向可能位于不同表或设备。反过来，看到任意 mark、DNAT 或 TUN 设备也不代表它一定影响候选测量流量，CFI 会尽量区分无关规则。

**下一步：** 在你自有或获授权的网络中，检查本机透明代理、策略路由、防火墙和上游网关，按对应软件官方方法确认或调整测量环境。CFI 不会自动停代理、改防火墙、添加临时规则或添加旁路，也不应指导绕过组织安全控制。证据文件缺失/不可读时，同样不要把它解释成“IP 质量差”。

如果正在处理缺失、损坏或不兼容的 Mark 组件（默认硬依赖）：

- `trust_anchor_invalid` / `source_signature_invalid`：核对 Yun 源配置、系统时间和信任密钥；不要关闭签名校验或改用任意 URL 包。
- `no_matching_package` / `abi_incompatible` / `platform_unsupported`：当前 release、架构、格式或 ABI 没有匹配资产；保留手动诊断并等待适配，不要强制安装。
- `source_unavailable` / `download_failed` / `package_hash_mismatch` / `package_signature_invalid`：先检查可信源连通性、时间和包状态；哈希或签名失败的包必须拒绝，不能跳过校验重试。
- `insufficient_space` / `busy` / `package_manager_failed` / `installed_version_mismatch`：先处理空间、包管理器锁或真实事务错误并回读状态；CFI 不保证自动回滚，也不要在事务中反复强制终止包管理器。
- `path_not_proven` / `mark_execution_not_proven`：包可能已安装，但执行预检或当前路径仍未通过。此时安装成功不等于直连成功，不要盲目卸载重装；查看实际权限、版本、规则和路由原因。

**恢复条件：** 固定候选的探测连接地址与预期一致、规则检查不再有无法排除的干预，且探测 JSON 完整有效；随后重新运行可产生新的可信结果。旧映射在确认前保持，不要为了继续测速而关闭证书校验。

## 13. LAN 结果端点不可用

**症状：** `/ip.txt`、`/result.json` 等无法访问、发布器状态失败或端口冲突。

**只读检查：** `cf-ip-auto --publisher-status`，再核对 `cf_ip.lan.enabled`、`bind_address`、`port` 和 LuCI 状态。`0.0.0.0`、公网地址绑定会被拒绝；端口范围为 `1024–65535`，默认 `12345`。

**下一步：** 只在可信 LAN 启用，使用自动检测或明确的 LAN 绑定，并确认发布器所需的 uhttpd 运行时及端口占用。不要为了排障暴露到公网，也不要在 nginx/lighttpd 系统上盲目再装一套 Web 服务。多文件一致性与 generation 校验见 [高级与 LAN](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Advanced-and-LAN.md)。

**恢复条件：** 发布器状态成功，从同一可信 LAN 能完成本地 HTTP 读回；Hosts 是否写入与此独立，LAN 输出存在也不表示已有客户端消费它。

## 14. 菜单、RPC 或服务状态异常

**只读检查：**

```sh
cf-ip-auto --version
cf-ip-auto --status >/dev/null && echo 'status RPC backend readable'
cf-ip-auto --hosts-status >/dev/null && echo 'hosts backend readable'
logread 2>/dev/null | grep -Ei 'rpcd|cf_ip|cf-ip' | tail -n 80
```

**下一步：** `3.0.0-r2` 起，CFI 页面会检查自身菜单树中已废弃的 `openclash` / `passwall` / `passwall2` / `homeproxy` 入口。发现旧会话菜单时，只调用 LuCI 官方 `ui.menu.flushCache()` 并自动重载一次；有未保存表单时不自动刷新，已经重载一次仍失败则停止，避免循环。该逻辑只使用 CFI 自己的 session 标记，不清空全部 storage，也不退出登录。若旧书签仍指向已删除页面，应手动打开 CFI 概览或新的 Hosts 页面并更新书签；CFI 不会恢复旧代理配置页。

若仍无菜单，可查看 rpcd、CFI init 状态及系统日志。确需重载 rpcd 时，应在理解对当前 LuCI 会话的影响后按你的固件方式操作，不要把它等同于重启路由器。若配置校验失败，先运行只读的 `cf-ip-auto --validate-config` 查看具体键，再回到设置页修正，不要让所有选项静默回退成默认值。

**恢复条件：** 能重新读取 `status` / `hosts-status`，菜单和设置页显示与 UCI 一致；若涉及升级或包数据库异常，则以对应恢复流程的验证结果为准。

需要升级、回滚、ENOSPC、opkg/apk 状态或首装预检时，直接使用 [升级与恢复](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Upgrade-and-Recovery.md)，不要在故障中途强制覆盖软件包。

## 新增状态与处理

- **规则语义不确定（`rule_semantics_uncertain`）**：防火墙里存在无法判定是否会影响测量流量的规则（未知条件跳转、Mark 写入、取反或部分候选豁免等）。CFI 会停止发布。用只读方式检查 `nft list ruleset` 与 `iptables-save -t nat`，确认没有影响本机 HTTPS 的 REDIRECT/TPROXY；不要为了“让它通过”而删除不理解的规则。
- **直连条件已通过但历史运行被阻断**：设置页主状态只代表当前条件；折叠的“诊断详情”里的最近一次测量是历史证据，二者不一致是正常的。需要重新确认当前条件时使用“重新检查”。
- **PPPoE 用户看到“出口不可用”**：确认默认路由的 `dev` 是 `pppoe-wan`/`pppN` 还是 TUN/WireGuard。普通 PPPoE 已按正常出口处理；若仍失败，检查是否有策略路由把测量流量送入隧道。
- **Mark-only 代理显示“组件缺失”或“不支持”**：先区分“静态 Mark 路径已验证但安装确实缺失/损坏”和“规则/路由/执行条件无法证明”。前者在核对 release、架构、ABI 与 Yun 签名源后从可信 feed 修复固定包；后者即使安装也不能保证解决，不应反复重装。可以改用已证明的 Native/Identity 模式，或关闭“绕过代理”接受普通测量语义（不宣称直连）。安装与卸载边界见 [Mark 组件生命周期](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md#106-mark-组件安装升级与卸载)。
- **身份 GID 不能照抄**：65534、9911、9912 只是 OpenClash、PassWall、PassWall2 特定上游实现的专用线索，不是通用高 UID/GID 白名单；版本、安装脚本、账户用途、实际规则或路由不符时不会使用。`root + GID` 仍保留 root 能力，不是降权沙箱。
- **Hosts 开关与保存互斥**：开关请求未完成时保存按钮不会执行，等待状态刷新后再操作；不要连续点击开关。

## 第一次测速前提示缺少 Mark，怎么办？

1. 在设置页点击 **检查候选范围**。这一步只检查当前网络条件，不会开始测速或更新 Hosts。
2. 如果显示 Native 或 Identity 可用，直接手动测速即可。如果提示需要组件，按[安装说明](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md#106-mark-组件安装升级与卸载)核对固件、架构和签名源。
3. 安装后查看复检结果。若显示已安装但复检失败，先检查代理模式和路由变化，再点击 **重新检查**，无需反复安装。
4. 复检通过后回到概览，点击 **立即测速**。安装组件不会自动更新优选结果。
