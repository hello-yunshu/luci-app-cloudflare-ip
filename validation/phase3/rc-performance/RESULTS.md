# CFI RC §7 轻量性能对比

- 日期：2026-12-15（UTC）。
- 结论范围：**同一 x86_64 Ubuntu 宿主上的确定性 fixture、宿主 Bash 函数/CLI 测量**。不是真实路由器、真实 ubus/RPC、浏览器首屏或网络测速。
- Baseline：`b80f490e56445e3e4761cf5aa89f23a7ccd6463c`。
- Final：上述 baseline 之上的 **2026-12-15T19:02Z 未提交工作区快照**，不是新 commit。测试后 `mark-install.sh` 有并行修改，仅涉及 APK 仓库/安装流程，不在本次 resolver/status 耗时路径；本报告不声称覆盖其后的全部工作区变化。
- 访问边界：未访问生产 `192.168.2.1`；未运行真实 CFST、真实下载/测速或外部网络。`ip`/`uci` 为只读确定性替身，NFT 为仓库公开 fixture，候选为完整 RFC2544 地址池。

## 1. Resolver 完整解析

口径：一次 `cfip_dp_capture authoritative`，含 scope 读取后的完整规则编译、逐候选路由、执行器/身份预检、最终复核；final 另含 Mark 静态分析。`capture` 为函数内 monotonic 计时；`wall/RSS` 为 `/usr/bin/time -v` 对同一 Bash 宿主进程的整进程测量，包含 source 与序列化，二者不可逐毫秒等同。每格 **n=3**，全部通过模式、proven、scope 校验；表格为中位数 [最小–最大]。

| 场景 | 池 | Baseline capture s | Final capture s | final/base | Baseline RSS MiB | Final RSS MiB |
|---|---:|---:|---:|---:|---:|---:|
| Native (`daddr_scope`) | 128 | 4.64 [4.59–8.75] | 5.23 [4.25–7.13] | 1.13× | 8.51 | 8.95 |
| Native | 512 | 24.79 [17.08–29.40] | 23.32 [17.49–27.68] | 0.94× | 8.54 | 9.02 |
| Identity (`openclash`, GID 65534) | 128 | 5.36 [4.18–7.57] | 10.64 [9.78–14.43] | **1.98×** | 9.06 | 9.44 |
| Identity | 512 | 22.23 [18.10–34.78] | 44.77 [42.69–49.76] | **2.01×** | 9.05 | 9.75 |
| Mark (`mark_only`, 354/32) | 128 | 5.89 [5.17–6.10] | 11.30 [9.62–12.87] | **1.92×** | 9.14 | 9.35 |
| Mark | 512 | 23.23 [20.89–28.02] | 42.66 [41.46–42.79] | **1.84×** | 9.13 | 9.60 |

说明：

- 宿主为 i7-6700HQ、6 CPU、约 10 GiB RAM，测试期间 load average 一度约 11；样本范围较大。Native 的 1.13×/0.94× 不应解释为优化或稳定回归；Identity/Mark 的约 2× 与调用量增加一致。
- CPU 百分比中位数约 86–99%（GNU time），表示宿主进程 CPU 占用，不是路由器 CPU 使用率。user/sys 逐次值见 `summary.json` 与 `raw/`。
- final Mark 两次池均为 `candidate_verified`，`checkedCount=totalCount=128/512`；这是静态防火墙+精确路由分析，**不是真实 SO_MARK 数据面证明**。
- final 新增 PassWall2 GID 9912 的资格链已用合成 upstream/passwd fixture 实测：`identity/proven=true/role=passwall2/scopeCount=128`，见 `raw/identity9912-result.json`；它不是 baseline 的等价比较项，也不是真实 PassWall2 数据面验证。

### 子进程调用（单次 `strace -f -e execve`）

成功 `execve` 计数；同一 key 的重复 pilot trace 在摘要中保留最后一条，原始 JSONL 不删行。`route get` 不含 `rule show`。

| 场景 | 池 | Baseline route / AWK / JQ | Final route / AWK / JQ |
|---|---:|---:|---:|
| Native | 128 | 128 / 644 / 10 | 128 / 646 / 14 |
| Native | 512 | 512 / 2565 / 10 | 512 / 2566 / 15 |
| Identity | 128 | 128 / 647 / 10 | **256 / 1290 / 17** |
| Identity | 512 | `NOT_RUN`（trace 超时/终止；capture 与 RSS 已测） | `NOT_RUN`（同左） |
| Mark | 128 | 128 / 649 / 10 | **256 / 1290 / 19** |
| Mark | 512 | `NOT_RUN`（trace 超时/终止；capture 与 RSS 已测） | `NOT_RUN`（同左） |

已定位热点（只报告，未改代码）：

1. Identity 候选选择阶段先对完整 scope 查一轮路由，最终复核再查一轮：[direct-path.sh:1205](file:///Users/yunshu/Documents/GitHub/luci-app-cloudflare-ip/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/direct-path.sh#L1205) 与 [:1287](file:///Users/yunshu/Documents/GitHub/luci-app-cloudflare-ip/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/direct-path.sh#L1287)。
2. Mark 最终复核与新增静态分析各查一轮：[:1287](file:///Users/yunshu/Documents/GitHub/luci-app-cloudflare-ip/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/direct-path.sh#L1287)、[:954](file:///Users/yunshu/Documents/GitHub/luci-app-cloudflare-ip/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/direct-path.sh#L954)、[:1336](file:///Users/yunshu/Documents/GitHub/luci-app-cloudflare-ip/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/direct-path.sh#L1336)。
3. 每个候选还重复启动 `sed` 规范化和多次 `awk` 提取 dev/via/table/src：[:562–574](file:///Users/yunshu/Documents/GitHub/luci-app-cloudflare-ip/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/direct-path.sh#L562-L574)。128→512 时 AWK 数约 5×，是主要用户态开销之一。
4. 单次诊断（n=1，仅分解，不进入上表）：Native 128 scope 规范化约 0.10 s，NFT→JQ 编译约 0.04–0.06 s，而 capture 约 5.5–6.3 s；规则编译不是主要热点。

## 2. `status` CLI / 宿主函数级

入口为真实 `cf-ip-auto-v2 --status`，每格 **n=5**，同一 Native 规则。空历史无 `status.json`；完整历史由 final `write_status` 生成，含完整候选、selected、decision、adaptive/operational 字段及 100 条 run-history。**不是 ubus/RPC 实测，不含 rpcd、uhttpd、LuCI JS、浏览器渲染或 UCI RPC 时间。**

| 历史 / budget | Baseline wall s 中位 [范围] | Final wall s 中位 [范围] | Baseline RSS MiB | Final RSS MiB | 响应字节 base→final |
|---|---:|---:|---:|---:|---:|
| 空 / 128 | 0.38 [0.34–0.47] | 0.50 [0.45–0.63] | 8.82 | 8.87 | 1,221→2,645 |
| 空 / 512 | 0.36 [0.35–0.44] | 0.52 [0.44–0.54] | 8.74 | 8.87 | 1,221→2,645 |
| 完整 / 128 | 5.22 [4.44–5.29] | 5.01 [4.55–5.45] | 8.84 | 8.93 | 18,142→22,436 |
| 完整 / 512 | 8.93 [8.47–10.79] | **19.64 [17.98–21.74]** | 8.80 | 9.23 | 42,382→55,780 |

路由范围（execve trace）：

- 空历史：两版均为 **1 次**初步路由，不做全量查询。
- 完整 128：两版均为 **128 次**。
- 完整 512：baseline 实测 **256 次**，因为旧实现截断到 256；final 的完整 trace 在 180 s 超时，留下的部分 trace 已有 **511 次完成的 route-get execve**，故只能记 `≥511（未完成片段）`，完整总进程数 **NOT_RUN**。
- 因此完整 512 的约 2.2× wall 差异主要是**证明范围不同**：final 处理完整池，baseline 只处理旧上限 256；不能当作同范围回归。final 输出保留全部 512 项，baseline 输出也保留历史数组，截断只发生在 resolver 输入。

## 3. OpenWrt ui2410 补充（x86_64，非 ARM）

环境：OpenWrt 24.10.8、Bash 5.2.37、jq 1.8.1、约 750 MiB RAM；仅在 VM `/tmp` 解包和运行，未安装包、未改 UCI/防火墙。每格 **n=1**，`/proc/uptime` 粒度 10 ms；无 GNU time `-v`，故 **RSS/CPU NOT_RUN**。

| 128 场景 | Baseline s | Final s | route get base→final |
|---|---:|---:|---:|
| Native | 35.83 | 36.45 | 128→128 |
| Mark | 35.78 | 66.92 | 128→256 |

另完成 Identity/Mark 的零耗时尝试因 BusyBox `date +%s%N` 不支持纳秒而作废；其模式、proven 和路由计数有效：Identity 128→256，Mark 128→256，均为 baseline→final。上述秒数受 VM 与宿主机负载影响，**不能外推真实 ARM/MIPS 路由器，也不能作为所有路由器的绝对性能结论**。

## 4. SHA 与原始证据

- Baseline 源码归档：`83d2557a07d8a4b8bb36b7d1e0319dc196d51d284bb2749f7e44acf76dd3eaed`。
- Final 快照归档：`c5d09937e9f8bd712eb6aeb29b0692d052561b515c758ddc74155e13d1ae3846`。
- Final `direct-path.sh`：`7358561fefd7c4e8515a83bf85f5f0d270348e42544a60e951a3a7f439d2e0f0`。
- Final `cf-ip-auto-v2`：`383fd294a0b2bc99c78670909032dbe89674e949f10d3756da0aa981908b2e43`。
- 完整运行时清单：`raw/baseline-runtime-files.sha256`、`raw/final-runtime-files.sha256`；清单文件 SHA 见 `raw/runtime-manifest-sha256.txt`。
- 候选池、完整历史与 run-history 的 SHA 统一记录于 `raw/fixture-sha256.txt`。
- 逐次测量：`raw/resolver-measurements.jsonl`（36/36 有效）、`raw/status-measurements.jsonl`（40/40 有效）。
- Trace 计数：`raw/resolver-traces.jsonl`、`raw/status-traces.jsonl`；远端完整 trace 位于 Ubuntu `/tmp/cfi-perf-results/{formal1/traces,status-traces1}`，路径也在 JSONL 的 `trace` 字段。
- 复现脚本：`scripts/`；环境：`raw/environment.txt`。

## 5. 未完成 / 限制

- **真实 ubus/RPC、rpcd/uhttpd、设置页首次加载、概览轮询浏览器时延：NOT_RUN。** 本报告只有宿主 CLI/函数级数据。
- **完整优选、Reuse、必要 Rill、真实 CFST/HTTPS 附加开销：NOT_RUN。** 未运行完整测量或网络测速，因此没有“无 Mark 用户额外下载/预检”的完整产品耗时数据；本 fixture 中 Native 不启动 Mark 执行器。
- **真实 ARM/MIPS、真实路由器、低资源 cgroup 限额：NOT_RUN。** 仅 x86_64 Ubuntu 与 x86_64 OpenWrt VM。
- 512 Identity/Mark 的完整 execve trace、未完成的 Mark/512 阶段分解未取得完整数据；这些格记 `NOT_RUN`，不把由代码路径推断的 1024 次路由写成实测。512 的 capture、wall 和 RSS 均有 3 个有效样本。没有用少量 IP 抽样代替完整池，也没有把推断写成实测。
- 一轮 status pilot 因临时目录权限和错误 Rill override 导致 `configValid=false`，已整轮作废，不计入 n=5；修正后 40/40 有效。
