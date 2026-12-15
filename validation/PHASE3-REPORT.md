# CFI 3.1.0 · Phase 3 收敛验证报告

> 状态：**收敛实现、隔离验收与最终代码 CI 全部完成；未合入 main、未创建 Tag/Release。**
> 本报告只把实际执行过的命令记为通过；不同 SHA 的证据分别标注。未验证的插件、模式、主题、架构和网络条件见第 6 节。

## 1. 基线与授权边界

- 仓库：`hello-yunshu/luci-app-cloudflare-ip`；开发分支 `trae/agent-cfi-phase3-convergence`。
- 审计基准：`68ad8f012d458c5be8af0d50ec1ca7f5e802f410`；上一轮分支 `origin/trae/agent-38a61e7f7a8e6e03`。
- 主要提交：
  - `41c04808d197f8215342fff44f3b41bdb3c8c8f2`：Mark 执行、路径可信性、学习边界、UI 与首轮证据。
  - `c1e4b4dbda9c588e60414432c1fbaf4947a78c81`：修复 PATH 中 curl 被误判、Mark 干净 SDK 下载 404、测试宿主隔离及过时文档。
  - `c2a8364a05696bbda177d8fe1a7ac4cd75b5e8e6`：将被 `*.patch` 忽略的 SO_MARK 源码补丁纳入 Git，并固定补丁哈希。
  - `51e420ee3c3eab5277c78fd269a6c029d98132a1`：干净 CI 显式构建 feed Go host；归档代理摘要和最终证据。**本报告对应的最终代码/CI SHA。**
- 已 fetch 远程并保留既有修改；无回退、无覆盖用户工作。未合入 `main`，未创建正式 Tag/Release。
- 生产 `192.168.2.1` 只做过只读盘点；**未安装实验包、未停止代理/Hosts、未修改生产 DNS、防火墙、路由或 UCI**。
- 实际使用：MacBook Pro；Ubuntu `192.168.3.223`（`windows-ubuntu`）；其上的隔离 QEMU OpenWrt 24.10.8、25.12.6 与代理 VM。`192.168.3.87` 在线但 SSH 公钥未授权，Windows/Hyper-V 未使用；`192.168.2.223` 不可达。
- VM 镜像、私钥、测试密码、订阅和完整原始日志不进入仓库。环境路径见 [environment/README.md](phase3/environment/README.md)。

## 2. 工作包结论

| 工作包 | 结论 | 实际边界 |
|---|---|---|
| A. Mark-only 执行 | **原型 PASS；产品已实现并在 OpenWrt/PassWall2 代表场景验证；四组 CI 架构构建通过** | 隔离 Linux netns `24/24`；真实 CFST TCP/HTTPing/download 与 libcurl HTTPS，v4/v6、错误 Mark、EPERM 反例。OpenWrt 24.10.8/musl 的 CFST 与 curl 适配器预检 rc=0。PassWall2 特定 REDIRECT 模式完成真实 Mark 数据面验证。未覆盖所有代理、下载测速产品流程、conntrack-mark、复杂 fwmark 策略路由、PPPoE/多 WAN。 |
| B. nft / legacy / 路由 / 双栈 | **定向回归 PASS；真实代表规则通过** | 真实 JSON mangle、未知动作/条件、端口与身份、取反目的地址、legacy nat+mangle、双栈重算、候选 scope、UID/GID/Mark 路由和指纹均有反例。修复 BusyBox `ip route get ... mark` 把 mark 当第二目标及无 Oniguruma jq 的兼容性问题。不是完整 nft 模拟器；复杂隧道、多 WAN、真实 PPPoE 仍保守 unsupported。 |
| C. Reuse / Rill / Adaptive | **指定回归 PASS** | Reuse 在质量/学习提交前做权威路径检查；路径改变或不可用不写普通质量事件。Holdout/Shadow/延迟反馈逐项准备并重查目标路径，不可信观测被 censor，不形成普通样本或比较。修复 jq 优先级导致有效原始测量被误拒。真实 Rill Runtime 1.5.6 已安装；完整多日学习质量未评估。 |
| D. Hosts / Settings / UI | **定向契约 PASS；真实 LuCI 视觉部分通过** | Hosts 依据已知映射数、配置回读、DNS 清理状态和错误区分成功/残留/未知；未知不显示为零或清理成功。Settings 优先 `measurementPathCurrent`，分离 last-run 历史、已检查范围、当前配置和真实暂存状态；重新检查有旧响应/配置变更保护。Hosts 2×2 卡片、滑动开关、强调色及 ≤480px 密度保留。未覆盖所有失败/草稿/英文/缩放状态。 |
| E. 最终包与真实集成 | **24.10 IPK / 25.12 APK 最终 CI 包均已真实安装；四组 OpenWrt 构建成功** | `51e420e` 的 24.10.8 IPK 与 25.12.6 APK 均在隔离 VM 安装 rc=0、关键文件哈希匹配；25.12 的 Hosts/Status 新字段和 UI 哈希通过。`51e420e` 四组 24.10.5/24.10.8、25.12.0/25.12.6 包构建全部 success。真实 HTTPS 函数返回结构化公网 timeout，不记为 HTTP 成功；代理证据仍属于相同 `direct-path.sh` 的 `41c0480` 时期。 |

## 3. 关键实现与反例

### Mark 执行

- 新增可选 `cloudflare-ip-mark-exec`，不进入主包硬依赖，不修改第三方防火墙。
- CFST 固定 upstream `XIU2/CloudflareSpeedTest` **v2.3.5**，使用一个 `-so-mark` 参数、一个 Dialer helper 和 TCP/HTTPing/download 三个调用点的最小补丁；禁用自更新路径，附带 GPL-3.0 LICENSE、补丁和版本 sidecar。
- 受限 HTTPS 适配器只接受固定测量参数，保留证书校验、`--resolve`、`--noproxy '*'`，通过 libcurl sockopt 设置 `SO_MARK`。
- `probe-exec` 只允许 Mark 模式启动 `cfst|cfst-mark` 或 `cfip-mark-curl`；其他子进程、非法/零 Mark、权限失败均以 125 失败关闭。
- resolver 只有在执行包和两个预检、Mark/掩码语义、完整规则路径及同 Mark 候选路由均成立时才报告 `mode=mark / proven=true`。检测到 Mark、拒绝启动或单次 curl 成功均不单独等于执行能力。
- 原型复现、固定上游哈希、命令与 24 项结果见 [mark-prototype/RESULTS.md](phase3/mark-prototype/RESULTS.md)、[final-verification.json](phase3/mark-prototype/final-verification.json) 和 [SHA256SUMS](phase3/mark-prototype/SHA256SUMS)。
- **PCAP_PARTIAL**：多数自动抓包只有 24 字节头；仅 slow curl 案例有 8 个可解码包。路径结论主要来自真实端点记录、nft 计数器、路由与代理日志，不把空 pcap 当作证据。

### 规则与路由可信性

- 未知条件、未知 action、无法证明的 Mark 写入不再被当作“不匹配”或可忽略；`sport` 保持未知，`dport`/L4 协议/身份比较按可证明子集处理。
- `mangle` 不再被忽略；legacy 覆盖 IPv4/IPv6 的 nat/mangle，并区分无命令、空输出和读取失败。nft JSON 成功时不把 nftables 兼容的 `iptables-save` 重复当 legacy 证据。
- 每个候选按最终 UID/GID/Mark 查询实际路由，核对回复目标、dev/via/table/src 与相关 `ip rule`；查询失败、候选缺失、结果不一致或隧道/混合出口不证明。
- 启动、关键测量边界和提交前比对规则、执行上下文、候选 scope 与路由指纹。**前后指纹相同只覆盖检查点，不能证明两次检查之间从未变化。**
- 新增 unknown cgroup/mangle、negated dport redirect、dual IPv6 blocked、ct-state invalid、scope normalization、BusyBox mark 误解析等反例。没有扩展为完整 nft 模拟器。

### 提交与学习边界

- Reuse 最终路径检查位于网络操作之后、解释探测 rc 和质量结果之前；`measurement_path_changed` 与 unavailable 分别记录，不写普通质量成功/失败。
- Rill shadow、holdout、post-commit 和 delayed feedback 使用逐项候选 scope；路径或原始测量上下文不可信时延迟、censor 或拒绝，不回滚此前已提交的主结果。
- `CFIP_DP_MARK/MASK` 纳入测量上下文等价性；缺少基线或当前指纹不再由空值比较放行。
- 新增 [phase3-learning-boundaries.sh](../tests/phase3-learning-boundaries.sh) 9/9；相关 Reuse、Rill、Adaptive 定向套件在候选树通过。`holdout-multidomain-complete` 旧桩已补充可检查路径证据，原有“第二域名失败必须 unavailable”断言保留。

### Hosts / Settings

- Hosts 新增 `hostsEnabledKnown`、`managedMappingCount`、`dnsCleanupState` 等只读状态；停用清理只有在已知配置、实际映射数、适用 DNS 状态和错误/回滚均支持时才报成功。
- Settings 的 `currentMeasurementPath` 优先于兼容字段；显式 `null` 不回退伪造成功。`measurementPathLastRun` 只作历史证据。
- 明确区分 **Checked candidate scope / Current configuration / Future candidates**；路径相关 UCI 暂存变化与其他未保存编辑分开，检查期间配置变化会使旧响应失效。
- 新增 [phase3-ui-settings.cjs](../tests/phase3-ui-settings.cjs) 和 [phase3-ui-hosts-status.sh](../tests/phase3-ui-hosts-status.sh)；既有 Hosts/Settings/状态契约通过。

## 4. 真实环境证据

### 4.1 包与安装

| 产物 | SHA256 / 结果 |
|---|---|
| `51e420e` 主 IPK（CI run 49417922383，24.10.8） | `97f6ae532740da75b526894b06e72afa5a914df2adad86a257b69bb1f8b91ff4`，290,147 B；CI 包内容/metadata 检查通过；ui2410 强制重装 rc=0，`observe.sh` 哈希匹配。本地 `c1e4b4d` 重建 IPK 另为 `5078c681…006a6`，不与 CI 字节混同 |
| `c1e4b4d` `observe.sh` | `e847d33573eb7447964a5d2c816a7a9e14f34ba54f1c5ecf5ae4c673a8b06560`；包内与安装后一致 |
| `41c0480` 主 IPK | `fdc69ca76459a1e88f00b3f2644c7cb7374d71573b71b06807a3066902161cfa`；早前真实安装与文件哈希通过，**不是最终 SHA** |
| `41c0480` 主 APK（同一 SHA 的 CI artifact） | `0f878afd73d6be2f44678c5b3cf84c44f425664aa554bc0b69ea431fc6e3c0fb`；包内容契约 PASS；apk2512 安装 rc=0，21 个包（含真实依赖）成功，未使用 `--force-depends` |
| `51e420e` 主 APK（CI run 49417922383，25.12.6） | `87b4e21f5eaa2b2f8b4fa5078c88d71311a2f59cee4fcd5df9ee6f274236d5fb`；CI 包内容检查通过；apk2512 同版本替换 rc=0，`observe.sh` 哈希匹配。早前 `c1e4b4d` APK `0d2ee417…d21c` 已完成真实 `cfip_probe_one`：经 `command -v curl` 返回结构化 timeout（公网 TLS 超时，非 HTTP 成功），第二次无 stderr |
| Mark IPK | `06c271a2be70f62e766954df6c4e6c1dbb50c8ab0a62021b0ba93f625f00e829`，3,017,353 B（重建后的实际文件大小；哈希不变）；CFST/curl 预检 rc=0。`c2a8364` 前的干净 CI 还因 `*.patch` 忽略规则漏掉 SO_MARK 补丁，已修正并纳入 Git；最终多架构结果以新 CI 为准 |
| Rill | `rill-runtime-manager 1.0.0-r4` 与真实 `rill-runtime 1.5.6-r11` 安装；`rill-runtime --version` = 1.5.6。APK manager SHA256 `3c756e14dc5c10730c73e0d9e5f7377d5ee0684db4a04d9f04f24ef9e747633e` |

Mark 包在 ui2410 还完成一次真实卸载/重装：卸载 rc=0 后两个二进制均删除，`cfip_dp_mark_enforcement_ready` rc=1，主包版本保持正常；重装 rc=0，CFST 预检恢复 rc=0。该测试未改动第三方防火墙或代理规则。

`c1e4b4d` 的 Mark 源码归档已在**空下载目录**由 24.10 SDK 实际下载成功：

- URL：`https://github.com/XIU2/CloudflareSpeedTest/archive/refs/tags/v2.3.5.tar.gz`
- SHA256：`50cdb7fe8fba26b5e2564772605860a5b8843b797b7f8ab58626d5e1a493b00f`

这修复了干净 CI 中 `PKG_SOURCE_URL` 与 `PKG_SOURCE_URL_FILE` 拼接导致的 404；本地旧缓存曾掩盖该问题。

### 4.2 真实代理矩阵

完整文本与 85 项文件哈希： [proxy/RESULTS-UPDATE.txt](phase3/proxy/RESULTS-UPDATE.txt)、[proxy/SHA256SUMS.txt](phase3/proxy/SHA256SUMS.txt)。该轮 resolver 为 `0b5ee3e9…f131`，与最终 `direct-path.sh` 相同，但通过 `/tmp` 加载，**不能说成最终整包在代理 VM 安装验收**。

| 环境 | 实际结果 |
|---|---|
| PassWall2 26.12.1 + Xray，特定 REDIRECT | **代表模式 PASS**：普通/错误 Mark 254 进 Xray，Mark 255 与 GID 9912 直连；最终 resolver `mode=mark / reason=socket_mark_exempt / proven=true / mark=255 mask=255`；真实 HTTPS `/retest-mark` HTTP 200，CFST 一行 `203.0.113.2 1/1`，前后 `cfip_dp_check=0` |
| OpenClash 0.48.002 + mihomo 1.19.35 | **代表模式 PASS**：GID 65534 身份直连；完整历史与实时规则均为 `identity/openclash_exempt_identity/proven=true`；identity HTTPS `/retest-identity` HTTP 200、CFST 一行、前后 check=0；普通请求经 mihomo/local-socks。此前 `ct state invalid` 误阻断已修正 |
| HomeProxy + sing-box 1.12.22 | **特定 redirect_tproxy 模式代表 PASS**：Mark 100/32 直连、普通流量命中 `redirect to :5331`；精确 `10.0.2.2` scope `proven=true`，HTTPS/CFST 与前后 check 通过，临时规则变化 `check=2`。详见 [HOMEPROXY-RESULTS.md](phase3/proxy/HOMEPROXY-RESULTS.md) |
| PassWall 26.12.13 + Xray 26.11.9 | **特定 REDIRECT 模式代表 PASS**：依赖与 dnsmasq 变体冲突已在隔离 VM 解决；普通 HTTPS 200 且命中 `redirect to :1041`，Mark 255/255 与执行器 HTTPS 200、CFST 1/1，精确 scope 前后 check=0。详见 [PASSWALL-RESULTS.md](phase3/proxy/PASSWALL-RESULTS.md) |

**拓扑限制分两类**：较早 PassWall2/OpenClash 的权威 scope 是 `203.0.113.3`，实际目标是 lo 别名 `203.0.113.2`，所以其 `check=0` 不是对 `.2` 的精确同 scope 证明。新完成的 HomeProxy/PassWall 使用 `10.0.2.2`，权威 scope 与实际目标一致，路由经 eth1/main；但仍是 QEMU 受控端点，不是 WAN/PPPoE。所有 CFST 均使用 `-dd`，未验证下载测速、公网 Cloudflare 或端到端公网直连。

### 4.3 真实 LuCI 视觉

共 14 张可复核 PNG（原 8 张 Bootstrap/Vantage + Aurora 修复版 6 张），见 [screenshots/README.md](phase3/screenshots/README.md) 与 [aurora/README.md](phase3/aurora/README.md)（含每张 SHA256、主题版本、viewport、actual dark DOM 和宽度）：

- LuCI Bootstrap light：Hosts/Settings 1440、Hosts 375。
- Vantage 1.3.8：light/dark Hosts/Settings 1440，light Hosts 375。
- 所有入选截图均无登录后未捕获页面异常，`scrollWidth == viewport.width`；1440 图展开检查详情。
- **Aurora 1.4.0：原异常已定位为主题缺陷；1.4.4 修复后 PASS（1440 明暗）**。1.4.0 漏载 `cbi.js` 导致 `String.format` 未定义；升级到 1.4.4-r20261209 后，登录及 CFI Hosts/Settings 明暗均登录/渲染成功、`formatErrors=0`，共 6 张 PNG。详见 [aurora/README.md](phase3/aurora/README.md)。
- 截图取自 `41c0480` 安装候选；`c1e4b4d` 未改变 `hosts.js`、`settings.js`、`hosts.sh` 或 CSS。未覆盖英文长文案、125%/200% 缩放、所有失败/残留/草稿/已填充状态，也未选定 Bootstrap 768/320 最终图。

### 4.4 测试与构建

- Mark Linux netns：`verify-cases.py` **24/24 true，FAILED=0**。
- 规则：A 层夹具 17/17；`measurement-direct-path.sh`、`measurement-path-evidence.sh`、`measurement-proxy-guard.sh`、`measurement-path-status.py` 通过。真实 netns D 层 13 项通过；Ubuntu 非特权 netns 跳过项明确记 SKIP，不冒充执行。
- 学习：`phase3-learning-boundaries` 9/9；Reuse/Rill/Adaptive 相关定向套件通过；完整 26 个 Adaptive T3 组合及 S2 状态通过。
- UI/i18n：`phase3-ui-settings`、`luci-settings-direct-path`、`luci-hosts-bindings`、`phase3-ui-hosts-status`、`luci-status-observation` 通过；POT/zh_Hans/en 与动态 i18n 契约通过。
- 测试清单：262 个本地测试文件，243 个被 workflow 引用，26 个有文档化排除；“all executable tests are wired or documented”。
- `c1e4b4d` 源码树在 Ubuntu `umask 022` 下串行复跑了 host-contract 主体：前 200 项中仅 `release-tag-immutability.sh` 因源码归档无 `.git` 失败；该测试在完整 Git 工作树另行验证。末尾 `managed-path-policy`、`legacy-start-status`、`runtime-channel-matrix` 直接在普通 Ubuntu 用户下因 `/var/lock` 权限失败，改在真实 OpenWrt rootfs 容器按 CI 前置执行后 **3/3 rc=0**；Docker replay 两项 jq 断言属于独立 `docker-replay` job，该 job 在 `c2a8364` CI 已成功。提取器误收的 `bash "$test"` / SDK helper 行不是测试用例，不计入结果。默认 `umask 0002` 会使 source-cache 权限负例前提失效；`022` 下相关 6 项均 rc=0。
- `41c0480` CI：Build LuCI UI 成功；CI 的 host-contract 曾暴露 `observe.sh` 的真实 `raw: unbound variable`，四条 openwrt-package 任务暴露 Mark 源码 404。两者均在 `c1e4b4d` 修复。`evidence-manifest` / `qualification-guard` 因必需任务失败及精确 attempt 产物缺失而失败，不能单独当作证据内容通过。
- `51e420e` CI run [`49417922383`](https://github.com/hello-yunshu/luci-app-cloudflare-ip/actions/runs/49417922383)：**completed / success，30 个 job 全部 success，0 skipped、0 failed**。四组 openwrt-package、真实 IPK/APK migration、24.10.8/25.12.6 package drill、Same-release generic Runtime integration、evidence-manifest 和 qualification-guard 均通过。摘要见 [ci-run-49417922383.json](phase3/ci-run-49417922383.json)。
- `c2a8364` CI run `49415358860`：**host-contract 已完整 PASS**；rootfs-contract、docker-replay、legacy-contract、i18n-contract、rpc-luci-contract、publisher-runtime、workflow-lint、real-cfst-smoke、Startup race 等也已 success。其四组 package 构建暴露 Go host 未构建，已由 `51e420e` 修复。
- `c1e4b4d` CI run `49413041468` 因后续推送被取消；其 LuCI APK run `49413041493` 已成功，产物用于上述真实安装。`c1e4b4d` 的四条 package 构建曾定位到 SO_MARK 补丁未跟踪；由 `c2a8364` 修复，不把取消 run 记为通过。

### 4.5 体积与性能边界

- OpenWrt 24.10.8 x86_64 实际文件：`cfst-mark` 7,382,712 B（`du` 约 7.2 MB），curl 适配器 14,176 B；Mark IPK 约 3.0 MB。
- 原型 Ubuntu 观察：CFST 短 TCP 约 7.3 MB RSS、并发约 7.8 MB、下载约 11.0 MB，curl 约 14.5 MB；**这些不是路由器 RSS 或完整运行耗时基准**。
- 未取得 Native/identity 完整优选的可靠同机耗时对比，因此不宣称性能提升或无回归。解析器只针对候选 scope 和相关规则，避免每候选扫描完整规则集；实际大规模并发开销仍需后续测量。

## 5. 证据索引与外部归档

仓库内：

- Mark 原型脚本、补丁、固定验证结果与哈希：[phase3/mark-prototype/](phase3/mark-prototype/)。
- 真实代理文本摘要与文件哈希：[phase3/proxy/](phase3/proxy/)。
- 环境清单：[phase3/environment/README.md](phase3/environment/README.md)。
- PNG 与 SHA256：[phase3/screenshots/](phase3/screenshots/)。

仓库外（构建机 `192.168.3.223`）：

- `/mnt/storage/cfi-phase3-artifacts/`：测试包、APK 验收文本、最终 IPK 与哈希。
- `/mnt/storage/cfi-phase3-proxy/retest-latest/`：代理 guest 证据、nft、CFST、HTTPS/TLS 与路由日志。
- `/mnt/storage/cfi-phase3-mark/evidence/`：Mark netns 原始证据。
- `/mnt/storage/cfi-phase3-convergence/`：测试工作树和 host-contract 日志。

外部证据不承诺与仓库同生命周期；需要长期保留时，应将脱敏后的小文件纳入 CI artifact 或正式证据存储，而不是提交 VM 镜像、密钥、订阅或大体积 pcap。

## 6. 未解决项 / 不得外推的结论

1. **Mark 不是全插件兼容证明**：HomeProxy/PassWall 仅完成上述代表 REDIRECT 模式；未验证所有 Xray/sing-box/mihomo 模式、TPROXY/UDP/IPv6、conntrack-mark、fwmark+mask 复杂策略、真实 PPPoE、多 WAN、源路由和 IPv6 公网策略。
2. **受控本地 TLS 不是公网 Cloudflare 测速**：没有可靠的下载速度、公网延迟或端到端直连结论；拓扑 `.3/.2` scope 差异需后续用同 scope 可路由端点消除。
3. **规则分析是保守子集**：未知规则会失败关闭，不保证识别所有防火墙形态；legacy 自定义链、复杂 TUN/多 WAN 仍可能 unavailable。
4. **Rill 未做多日/全量学习效果评估**：本轮证明的是提交与证据污染边界及指定生命周期，不证明模型收益或长期资格。
5. **视觉矩阵不完整**：Aurora 修复版仅覆盖 1440 明暗；英文、缩放、若干异常/草稿状态及更多断点未保存最终 PNG。
6. **架构覆盖有限**：真实包安装仅 x86_64；CFST arm64/ARMv7 只完成交叉编译，未在对应硬件运行。Windows/Hyper-V 因 SSH 未授权 BLOCKED。
7. **构建不等于全架构运行**：`51e420e` 四组 x86_64 SDK 构建及主包迁移/演练通过；Mark 包在各矩阵完成编译，但 workflow 未单独上传 Mark 包，实际安装/预检仅覆盖 x86_64 24.10.8 IPK。arm64/ARMv7 只有早期交叉编译，未在对应硬件运行。

## 7. 发布控制

本分支仅用于开发验证。没有合入 `main`、没有创建 Tag/Release，也没有修改长期发布机制或推送其他仓库。测试包不得作为正式 Release 资产。
