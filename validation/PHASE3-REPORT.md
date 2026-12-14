# CFI 3.1.0 · Phase 3 收敛验证报告

> 状态：**执行中，不是最终验收结论**。本文件随实际命令和证据更新；未执行/受阻项不会标记 PASS。

## 1. 基线与授权边界

- 日期：2026-12-15（UTC 2026-12-14 起）。
- 仓库：`hello-yunshu/luci-app-cloudflare-ip`。
- 开发分支：`trae/agent-cfi-phase3-convergence`，基于 `origin/trae/agent-38a61e7f7a8e6e03`。
- 审计基准 / 初始 HEAD：`68ad8f012d458c5be8af0d50ec1ca7f5e802f410`。
- `main`：`daf014d`，是上一轮分支的祖先；初始工作树干净。已 `git fetch origin --prune --tags`，无回退、无覆盖用户修改。
- 旧 CI run `49353833583`（SHA `68ad8f0`）：`host-contract=failure`、`qualification-guard/evidence-manifest=failure`。必需 `host-contract` 的首个已定位错误为 `cf-ip-auto-v2:239: CFIP_BYPASS_PROXY: unbound variable`；其后是否还有失败需完整复跑。
- 生产 `192.168.2.1` YunWrt 仅做 SSH 只读盘点：OpenWrt 25.12.6 r33311-981c978eff / x86_64。未安装实验包，未停止代理/Hosts，未修改 DNS、防火墙、路由或 UCI。
- 主要隔离构建机：`192.168.3.223`（SSH 别名 `windows-ubuntu`，Ubuntu 26.04.1，x86_64，sudo 免密，KVM）。大文件位于 `/mnt/storage/cfi-phase3-*`，未清理既有 `/mnt/storage/cfi-v3002-build` 或其他项目。
- `192.168.2.223` 不可达。`192.168.2.87` 不可达；`192.168.3.87` 在线且 RDP/22 端口开放，但现有 SSH 公钥未获授权，未尝试猜测密码，因此 Windows/Hyper-V 路线暂为访问受阻。

## 2. 已执行的基线修复与门禁

| 项目 | 实际结果 | 证据/边界 |
|---|---|---|
| `CFIP_BYPASS_PROXY` 未初始化 | 旧 SHA 在 Ubuntu 复现 `semantic-config-validation.sh` rc=1；增加默认值 `1` 后同一测试 rc=0 | 旧日志 `/tmp/cfi-tr1-red.log`（构建机），修复命令输出 `semantic configuration validation contract passed` |
| V2 host contract 前半段 | 在无 `.git` 的源码归档中执行至 `release-tag-immutability.sh` 前，命令最终因该测试需要 Git 元数据而 rc=1；此前项目逐项执行 | `/mnt/storage/cfi-phase3-convergence/tr1-host-full-umask022.log` 与 `/tmp/cfi-host-step-v2-host-contract-tests.log`；不得把整段记为 PASS |
| V2 host contract 后半段（完整 Git 工作树） | 从 `rpc-readonly-policy.sh` 之后继续至段尾，runner 记录 **rc=0 / 172.7s** | `/mnt/storage/cfi-phase3-convergence/tr1-host-tail.log`；属于修复后的基线候选，不是最终合并 SHA |
| tag/Rill evidence/RPC 分段 | `release-tag-immutability.sh`、Rill evidence/qualification/status、recovery、RPC 等 16 项逐项 rc=0 | 构建机 `/mnt/storage/cfi-phase3-convergence/git-tr1`，2026-12-14 |
| 真实 UCI CLI | `tests/build-real-uci.sh` 构建成功；`hosts-configure-readback.sh` 使用该 CLI rc=0 | `/mnt/storage/cfi-phase3-build/real-uci/uci-build/uci`、`/tmp/cfi-uci-readback.log` |
| i18n / CI inventory / jq data args | 本机 `i18n-contract.py`、dynamic contract + negative self-test、`ci-test-inventory.py`、`check-jq-data-arguments.py` 均通过 | i18n：848 JS/menu keys，POT 990 / zh_Hans 986 / en 986；测试文件 259，全部接入或有说明 |
| 首个中间 APK | OpenWrt SDK 25.12.6 实际构建 `luci-app-cloudflare-ip-3.1.0-r1.apk`，274,262 B，SHA256 `68fcd05a830b5359f1339b753c9321d60acc1b41e7e59647d221db2de4d67e9c`；`adbdump`、metadata 和 package-content contract 通过 | **仅为 TR1 中间源码，不能用于最终验收**；最终合并后必须重建 |

环境注意：构建机默认 `umask 002` 会使既有 source-cache 权限负例的目录模式前提不成立；按 GitHub Actions 常见 `umask 022` 复跑后越过该组测试。APK host-side `manifest` 检查需隔离 apk DB/root 或相应权限；以 package-content contract 的隔离流程为准。

## 3. 工作包状态

| 工作包 | 状态 | 说明 |
|---|---|---|
| A Mark-only 真实执行 | 原型 PASS；产品集成待包验收 | Linux netns 24/24；OpenWrt 24.10.8/musl 的 CFST TCP/HTTP、curl v4/v6、计数器、错误 Mark 与 EPERM 反例通过。已接入独立可选执行包与 resolver；正式 IPK/APK、真实代理策略路由和下载/取消仍未验收 |
| B nft/legacy/路由/指纹 | 定向回归 PASS；最终包待验 | 真实 `mangle`、未知动作、端口/身份、legacy、双栈与候选路由修复完成。A 层 17/17、resolver/proxy-guard 通过；发现并修复 BusyBox 把 `mark` 误当第二目标地址的伪成功，增加目标一致性和 fwmark 策略反例 |
| C Reuse/Rill/Adaptive | 指定回归 PASS | 18 个学习/复用/Adaptive 脚本在候选工作树通过；最终 Mark 上下文后复跑 phase3-learning-boundaries 9/9、rill-context-requalification、adaptive-run-v2、reuse-fresh 均 RC=0。修复了真实的 jq 优先级误拒；真实 Rill Runtime 包级验收待做 |
| D Hosts/Settings | 定向契约与 Vantage 视觉通过 | Hosts 回读/残留/未知状态、当前/历史/暂存范围与 stale response 反例通过；Vantage 1.3.8 明暗 1440、Hosts/Settings 及 375 截图已归档。最终 IPK 后补 Bootstrap/Aurora 与更多状态 |
| E OpenWrt/代理/主题 | 进行中 | OpenWrt 24.10.8 隔离 KVM 可用；Vantage 已实际验证，Aurora 内容可见但存在主题 `String.format` 异常；真实代理兼容与最终 IPK/APK 安装尚在执行 |
| Windows/Hyper-V | BLOCKED | `192.168.3.87` 可达但 SSH 公钥未授权；需用户后续提供授权，不猜测密码 |

## 4. 实际构建与环境证据（提交前候选）

| 产物/验证 | 实际结果 |
|---|---|
| 主 IPK，OpenWrt 24.10.8 x86_64 SDK | `luci-app-cloudflare-ip_3.1.0-r1_all.ipk`，SHA256 `fdc69ca76459a1e88f00b3f2644c7cb7374d71573b71b06807a3066902161cfa`；`package-content-contract.sh ipk base` PASS；已在 ui2410 真实安装/重装 rc=0，UCI 保留 |
| Mark IPK | `cloudflare-ip-mark-exec_3.1.0-r1_x86_64.ipk`，SHA256 `06c271a2be70f62e766954df6c4e6c1dbb50c8ab0a62021b0ba93f625f00e829`；包含 CFST v2.3.5-cfi-mark、受限 curl 适配器、版本 sidecar、GPL 许可证与补丁；已在 ui2410 安装，两个 `--cfip-preflight` 均 rc=0 |
| Rill 真实依赖 | `rill-runtime-manager_1.0.0-r4_all.ipk` 与 `rill-runtime 1.5.6-r11` 正常安装；`rill-runtime --version` = 1.5.6；未用空壳 runtime 代替 |
| OpenWrt Mark resolver | 在 ui2410 一次性 `inet cfi_mark_test` 表（`meta mark 42 return` + 443 redirect）中得到 `mode=mark / reason=socket_mark_exempt / proven=true / value=42 mask=4294967295 / ip4 direct`；验证后已删表，只剩原 fw4。**这是隔离表，不是真实插件或完整 fw4 兼容结论** |
| OpenWrt jq 兼容性 | 发现无 Oniguruma jq 使候选 scope `gsub` 失败，已改为 `explode/select/implode` 并增加范围规范化反例；另修复 BusyBox `ip route get 1.1.1.1 mark 42` 把 42 当第二目标的伪成功，增加回复目标一致性与 fwmark 策略规则反例 |
| 真实代理 | PassWall2：真实 REDIRECT、Mark 255/GID 9912 直连、普通/错误 Mark 254 进 Xray；最新 HTTPS Mark 请求 rc=0、HTTP 200、受控端点记录 `/retest-mark`，真实 CFST 输出一行，后续 `cfip_dp_check=0`。OpenClash：mihomo v1.19.35 数据面与 GID 65534 直连通过；最新完整实时规则为 `identity/openclash_exempt_identity/proven=true`，identity HTTPS rc=0/HTTP 200、CFST 出一行结果、前后 `cfip_dp_check=0`，普通请求经 mihomo/local-socks。HomeProxy：真实多 hook/sing-box 启动，数据面未完成；PassWall 因缺 chinadns-ng/dns2socks 未安装。证据：`windows-ubuntu:/mnt/storage/cfi-phase3-proxy/RESULTS.txt`、`retest-latest/RESULTS-UPDATE.txt` 与 `retest-latest/SHA256SUMS.txt`。**拓扑限制：权威路由 scope 是可经 eth1 路由的 `203.0.113.3`，实际 HTTPS/CFST 目标是本机 lo 别名 `203.0.113.2`；因此 `check=0` 不是对 `.2` 的精确同范围路由证明。CFST 使用 `-dd`，未验证下载测速、公网 Cloudflare、WAN/PPPoE 或端到端公网直连。HomeProxy 最新仍为 intercept/unsupported，PassWall 未完成安装** |
| 真实 LuCI | ui2410 OpenWrt 24.10.8 / LuCI 26.342.72844；Bootstrap 中文 Hosts/Settings 1440 与 Hosts 375 无登录后页面异常；Vantage 1.3.8 明暗 Hosts/Settings 1440 与 Hosts 375 共 5 张有效截图；Aurora 1.4.0 内容可见但有 `String.format` 异常，只记 PARTIAL |

截图位于 `validation/phase3/screenshots/`，索引含每张 PNG 的 SHA256。大包、pcap、原始 nft/日志在外部证据目录，未提交 VM 镜像、密钥或订阅信息。

## 5. 最终 SHA 与证据索引

最终提交 SHA 待 commit 后回填。截图、包和大体积原始证据计划归档到工作树外：

- Ubuntu：`/mnt/storage/cfi-phase3-artifacts/`
- 本机：GitHub 工作区外的 `.cfi-phase3-evidence/`（最终路径与 manifest 待填写）

仓库内只保留可复核的文本证据、索引、哈希和必要的小型测试夹具；最终报告必须逐项区分：已实现、单元/夹具、真实内核、真实插件、真实 LuCI 视觉、未完成/受阻。
