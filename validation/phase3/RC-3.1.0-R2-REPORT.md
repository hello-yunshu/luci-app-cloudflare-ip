# CFI 3.1.0 RC 纯云端定向收尾 R2 报告

日期：2026-12-17（Asia/Shanghai）。执行依据：`CFI-3.1.0-RC-cloud-closure-R2.md`。

## 0. SHA 与范围

| 仓库 | 审计基准 | 本续跑起点 | 当前结论 |
|---|---|---|---|
| `luci-app-cloudflare-ip` | `f1c49d8febba66767fea3ae2ddd99b9a9a837d5d` | `a25fe354956c1ed1e062ce89e2a63da86c783b79` | 代码候选固定为 `06488134b41c8119611041dbfef7e35760a01a10`；最终证据提交 `f88f4b75019fcbbd6ca0d23d85a0c9e8809dfbd4` 已推送，其后仅回填本 SHA |
| `yun-openwrt-packages` | `093caa5de08c28b9f6249451f5d9054c3e7a34dc` | `3cff13c67c66beb7a443537e056f0d370aa0c696` | `46746cbd614e896213ca4e0f4ef6f2c3cf3112c7`，已推送；主包与 Mark 均锁 `0648813`，并修复 APK 索引验收假通过 |

代码候选 `0648813` 包含 B1–B4 修复。本轮新增真实运行、签名与 qualification 证据，没有改变产品代码，因此无需重建候选。未合并 `main`、未打 tag、未发布版本或生产源、未使用生产私钥、未修改生产信任根或扩大 RPC 权限。

## 1. 总结

| 项目 | 状态 |
|---|---|
| B1 诊断缓存误判/范围一致性 | PASS：修复与单变量回归通过 |
| B2 安装任务终态覆盖/并发 | PASS：终态禁转、幂等、所有权及真实并发回归通过 |
| B3 浏览器验收假通过 | PASS：判定模块 16 用例通过；真实失败运行均非零退出，最终成功运行才记通过 |
| B4 403 / `uci/get -32002` | PASS：定位为测试脚本重启 rpcd 后旧会话失效，未放宽 ACL |
| A3a 正式包 + HomeProxy/sing-box | PASS：真实安装、代理对照、LuCI 全任务 CFST+HTTPS、持久化终态均完成 |
| A3b 隔离测试签名源 | PASS_TEST_TRUST：真实 LuCI 安装闭环、反例、刷新及全任务主动测速完成 |
| A3c 生产源 | NOT_RUN：按规格固定，等待正式发布授权 |
| 24.10.8 IPK x86_64 | PASS：构建、签名、全新安装、真实升级、复检和运行 |
| 25.12.6 APK x86_64 | PASS：构建、包级/索引签名、签名源真实安装和预检；无合法旧 APK，升级 NOT_RUN |
| 24.10.8 / 25.12.6 aarch64_cortex-a53 | cross-build only：交叉构建、元数据、依赖与签名校验通过；未做 ARM 真实安装 |
| Rill Full/Reuse/绕过关闭/不可证明路径 | PASS：只回归既有路径 |
| qualification 静态检查 | PASS：锁、版本、支持矩阵和 102 个必需行检查通过 |
| 完整 feed 装配/发布资格 | PENDING：其余五种支持架构制品缺失，`assemble_feed.py` 按设计失败关闭 |

## 2. B1–B4 修复与断言

### B1 — PASS

根因包括 `jq //` 吞掉 `false`、缓存缺少严格 schema/时间/范围校验，以及读写 scope 规范化不一致。修复位于 `direct-path.sh`、`candidate-scope.sh`、`cf-ip-auto-v2` 和设置页：严格区分缺失/null/false/类型错误，拒绝未来时间、过期、配置不符、缺组件和不完整 scope；新失败不会回退旧成功，子集/Reuse 不覆盖完整池。

回归：`mark-path-evidence.sh`、`mark-scope-selection.sh`、`measurement-path-status.py`、`v2-candidate-scope-path-counterexample.sh`、`measurement-direct-path.sh`、`phase3-ui-settings.cjs`、`i18n-contract.py` 均 rc=0。普通 status/终态轮询保持轻量只读。

### B2 — PASS

`mark-install.sh` 在同一锁内核对 taskId/generation/phase，`canceled/failed/complete/done/recheck_failed` 终态禁止互转，同终态幂等回读，`state` 由 `phase` 唯一派生。下载期间已由其他任务安装时，先回读真实版本和当前路径，再一次性写最终状态。

`mark-install-security.sh`、`mark-client-separation.sh`、`path-check-needs-component.sh` 均 rc=0；覆盖迟到 worker、取消后新任务、令牌重放、同终态重试、写/锁失败、拒绝路径包管理器零调用和真实并发时序。

### B3/B4 — PASS

`install-verdict.cjs` 与 16 个判定用例覆盖复检失败、伪成功文案、缺哈希证据、错任务和错版本。真实浏览器成功相位为 `install_verified`，哈希反例为 `hash_variant_rejected`；旧会话 403/-32002 在重新登录后消失，ACL 未变。

新增的全任务测速脚本 `browser-speedtest.cjs` 不只等待终态：必须出现新 runId、`phase=done`、`last_result=success`、`speedtestCompleted=true`、受控候选进入 `best_ips`、`cfst_last_run.rc=0/accepted=true`、`executor.kind=cfst-mark`、最终 Mark path proven，否则非零退出。A3b 的 `family_unusable` 和后续 `NoEligibleCandidate` 两次失败都实际返回 rc=1，原始日志已归档。

## 3. 环境、候选与签名制品

- QEMU TCG x86_64；OpenWrt 24.10.8（kernel 6.6.144）与 25.12.6（kernel 6.12.112，apk-tools 3.0.5）。
- HomeProxy 0.261216.68823、sing-box 1.12.22；真实 fw4/nftables、ubus/rpcd/UCI/LuCI。
- 代理对照使用宿主逐请求 NDJSON HTTPS 端点。最终全任务测速改用隔离 guest 内真实 `uhttpd` TLS 服务：仅在 guest loopback 配置受控公网地址 `45.67.89.10`，测试证书 SHA-256 `02c042d5305485fbd675e203fab590f7266ad3a2ed81be37a53ac8d599bb8b17`。这是受控本地 TCP/TLS 测量，不宣称互联网吞吐；CFST `-dn 0`。
- 临时 APK/usign 私钥仅在临时工作目录和隔离 guest 中使用，未入库；仓库只保留公钥与验证输出。

| 制品 | SHA-256 |
|---|---|
| 正式主包 IPK `luci-app-cloudflare-ip_3.1.0-r1_all.ipk` | `f9f3937cf7258d47ad64a43ae69793705557fcf937bf76f4c53e3fbfa712ba6c` |
| 正式 Mark IPK x86_64 | `04d362aeb20d1940c5864c7ad94717fd768b1dedd8fdce305fea585e283f40e2` |
| 正式 Mark IPK aarch64_cortex-a53 | `7e6fa9b7ffd05a7c4064c76295343b369d8e4be71f7adf6ad5f4f3c8f345284c` |
| 测试签名主包 APK（noarch，两架构相同） | `b2323c7578abc19b86639d07a430b55b41733ab4b3485c47dfb08a2f162b8741` |
| 测试签名 Mark APK x86_64 | `74b36fcad345536d43a8922e1d625089b6bc9f9d4e30b223c576ff2de012d037` |
| 测试签名 Mark APK aarch64_cortex-a53 | `fc528614d243869dc39527eee011041981a262a9e6c401e086c6732b6c40dbe2` |
| 测试签名 rill-runtime-manager APK x86_64 | `07863c2699f183e8a8c2dcaee758b3addac3bf9e0444be214c622f83029e6fac` |
| x86_64 `packages.adb` | `613384673f1a8877e84c20a3c9b565a25d08c062ae9b57f7faa6ca2be046138a` |
| aarch64 `packages.adb` | `2ef1349e716f7a7962ebfefc34e5f527494cc53a7156776233bded216ae353ff` |

APK 测试公钥 SHA-256：`c0e68e81fdb18c766c032a0e14629f61af13a9a0e2f126e7a7b002b23de643c3`。IPK 测试 key id `f7a73897605689e4`，错误 key id `d9ad1a6fa92a6bbe`。

## 4. A3a 正式候选包 — PASS

环境、正式包安装与代理原始证据见 `a3a/raw/`。主包和 Mark 均为 3.1.0-r1，来自上述正式 IPK，不是 TEST_ONLY 件。

1. **真实代理对照**：HomeProxy `redirect_tproxy/global`，真实 sing-box SOCKS `127.0.0.1:11082`，上游 direct `routing_mark=100`。普通 HTTPS 到受控端点后，上游新增 inbound+outbound 连接；`SO_MARK=100` 后新增 0 条。对应 nft 拦截计数增加，Mark return 计数增加（`a3a-proxy-proof-rerun.txt`）。
2. **真实 LuCI 全任务**：浏览器登录 Overview 并点击 Run Speed Test，runId `1797462388-14956-14197`。最终 `phase=done`、`last_result=success`、`speedtestCompleted=true`、输入/候选/合格均为 1，`best_ips=[45.67.89.10]`。
3. **CFST 与 HTTPS**：持久化 `cfst_last_run` 为 `rc=0/accepted=true/candidateCount=1`，executor 为 `cfst-mark v2.3.5-cfi-mark`。CFST 发送/接收 2/2、丢包 0%、平均 2.92 ms；HTTPS 200，`remoteIp=expectedIp=45.67.89.10`，connect 1.255 ms、TLS 87.093 ms、总耗时 138.556 ms。发布前 outcome 再次 HTTPS 200。
4. **路径与前后指纹**：范围检查、last-run 和最终 current 三处 fingerprint 均为 `9a4b3be49cf52513fc5079d019a8c1861c3df96a658ef42c7f168ed84bc7771c`，`mode=mark/proven=true/mark=100/scopeComplete=true`。
5. **事务与 Hosts**：`transaction.success=true`、`snapshotSaved=true`、`hostsApplyState=no_targets`、`recoveryState=not_required`。`/etc/hosts` 前后 SHA-256 均为 `c1a978d90673437b35fa9494e0a54294062c152bb653d490b718052ab88447fd`。

最终 JSON、任务 input/probed/selected/outcome/transaction、桌面与窄屏截图分别在 `a3a/raw/` 和 `a3a/screenshots/`。早期 `a3a-measure-rerun.txt` 仅作执行器级补充，不再用它替代任务级结论。

## 5. A3b 隔离测试签名源 — PASS_TEST_TRUST

全新 24.10.8 guest 无历史、无 Mark；临时 usign 源使用 HTTPS、系统包管理器和测试 CA。TEST_ONLY 主包自动 diff 仅允许测试源地址、公钥/key id/哈希、测试 CA/标识变化，白名单 diff 与摘要已保存。

- 真实 LuCI 依次完成范围检查、确认、下载、验签、安装、复检和刷新恢复；task `5f9ba2fc3e3970daa57dc734`，安装 3.1.0-r1，`pathProven=true`。
- 错误签名在 `mark-info` 阶段以 `source_signature_invalid` 拒绝；索引签名正确但包哈希置零时，任务 `failed/package_hash_mismatch/installed=false`，随后恢复正确包并成功。
- 最终范围检查 `public-path-check-final.json` 后，再次从 LuCI 发起全任务，runId `1797462771-10352-10849`，`done/success/speedtestCompleted=true`，受控候选入选。
- CFST 2/2、丢包 0%、平均 1.97 ms，持久化 `cfst_last_run.rc=0/accepted=true`、executor `cfst-mark`；HTTPS 200，`remoteIp=expectedIp=45.67.89.10`，connect 1.512 ms、TLS 95.978 ms、总耗时 139.920 ms。
- stored/last-run/current fingerprint 均为 `f2b257ce377befaae8cb9843f447e45b4e2c863a862ceefa2e6100a6b7144926`；事务 `success=true/snapshotSaved=true/hostsApplyState=no_targets/recoveryState=not_required`。

测试 fixture 调试没有改产品代码：初次 `family_unusable` 来自 guest 缺默认路由，启动阶段固定 `1.1.1.1` 路由预检先于真实候选池；单独 path-check 使用真实 scope，因而结果不同。补默认路由后 CFST 已运行，但 QEMU `guestfwd` 出现“首条 HTTPS 200、第二条超时”的虚拟转发问题，故最终改用 guest 内真实 uhttpd，多请求稳定，未放宽产品超时或浏览器断言。

本项只记 **PASS_TEST_TRUST**，不代表生产 Yun 源或生产信任根通过。截图、RPC、反例、任务 JSON 与测速结果见 `a3b/`。

## 6. A3c 生产源 — NOT_RUN

生产源未发布，不索取生产私钥。发布后新 guest 步骤固定为：生产索引验签 → `mark-info` → 一次性确认令牌 → 下载/验签/安装 → 当前范围复检 → 刷新恢复 → 主动测速 → 卸载回滚。

## 7. 四项矩阵与签名验证

| 系统/架构 | 已完成 | 未执行 |
|---|---|---|
| 24.10.8 IPK x86_64 | 构建、索引签名正/反例、全新安装、3.0.0-r2→3.1.0-r1 真实升级、复检、A3a 运行 | 无规格内缺口 |
| 25.12.6 APK x86_64 | 构建、24 包签名索引、包级签名、错误公钥拒绝、签名源真实安装与预检 | 无合法旧 APK，升级 NOT_RUN；卸载/重装不冒称升级 |
| 24.10.8 IPK aarch64_cortex-a53 | 主包+Mark 交叉构建、元数据/依赖、索引签名正/反例 | ARM 真实安装 NOT_RUN，标 cross-build only |
| 25.12.6 APK aarch64_cortex-a53 | 主包+Mark 交叉构建、元数据/依赖、包级签名、错误公钥与中间字节翻转反例、签名索引 2 包加载 | ARM 真实安装 NOT_RUN，标 cross-build only |

IPK 验证以未压缩 `Packages` 为准：x86_64 与 ARM 均 `positive_rc=0`、`wrong_key_rc=1`，每个索引两个包哈希一致（`verify-ipk.log`）。

APK 包级 `apk verify` 正例均 OK，错误公钥 rc=1；ARM 中间字节翻转得到 `file integrity error`。正确索引分别加载 x86_64 24 包、ARM 2 包；错误公钥均加载 0 包。关键反例是 `apk update` 在错误公钥下仍可能 `index_bad_rc=0`，所以 yun 工作流新增“输出必须包含精确完整包数”的断言，不再只看退出码。

### 25.12.6 x86_64 签名源真实安装

早期本地 APK 安装曾需要 `--allow-untrusted`，该证据已被本轮签名源安装超越，不再作为最终签名结论。最终在干净 25.12.6 guest 禁用官方 distfeeds 干扰，仅使用隔离测试源：

- 错误信任根：`UNTRUSTED signature`，最终隔离重试 `wrong_update_rc=1`。
- 正确测试公钥：`good_update_rc=0`，`OK: 206 distinct packages available`（182 基线 + 24 测试源）。
- 未使用 `--allow-untrusted`，系统 `apk add luci-app-cloudflare-ip cloudflare-ip-mark-exec` 返回 `install_rc=0`。
- 主包、Mark、Rill 均 `[installed]`；`cf_ip` RPC/status、`mark-info`、`executorAbi=1`、`cfst-mark v2.3.5-cfi-mark` 预检通过。

`guest-signed-install.log` 保留早期官方源网络失败和 cache 目录失败；最终有效段从 `isolated wrong trust root retry` 开始。测试传输为隔离 HTTP，签名信任结论不依赖传输加密；A3b 的 24.10.8 LuCI 源则使用 HTTPS。

主包依赖不含 Mark 硬依赖；Mark 仍提供 `cfip-mark-exec-abi-1`。

## 8. 真实升级

24.10.8 x86_64 使用生产已发布的合法旧包 `luci-app-cloudflare-ip 3.0.0-r2`（SHA-256 `aae62e57be15ecd05838b7c29ce27b4ee90ee056f393d6c3cc5eb422fc1a6a17`），经 `opkg` 升级至 3.1.0-r1，`upgrade_rc=0`；`uci export cf_ip` 前后逐字节一致，`/etc/cf_ip` 保留，rpcd/uhttpd/LuCI 恢复，Mark 复检和 HTTPS 通过。

25.12.6 没有合法旧 APK 可供升级，故该项 NOT_RUN；真实卸载/重装只证明回滚和再次安装，不计升级。更旧的 24.10 版本也没有可用来源，未伪造版本。

## 9. Rill 与 RPC 实测

既有回归结果：

| 测试 | 结果 | 本轮耗时 |
|---|---|---|
| `rill-context-requalification-lifecycle.sh`（Full/Reuse/不可证明路径及上下文） | rc=0 | 416 s |
| `reuse-fresh-lifecycle.sh` | rc=0 | 7 s |
| `reuse-loss-semantics.sh` | rc=0 | 4 s |
| `path-check-needs-component.sh` | rc=0 | 8 s |
| `measurement-direct-path.sh`（含绕过关闭/不可证明分支） | rc=0 | 35 s |

真实 LuCI 安装成功相位共 10 次 `cf_ip` 调用：`status` 2 次（3.03/2.84 s）、`mark-info` 1 次（3.71 s）、`mark-install` 1 次（3.24 s）、`mark-task-status` 6 次（0.75–2.80 s），墙钟约 26 s。只有一个 taskId、一次下载、一次安装和一次复检，轮询未重复触发重操作。

命令行样本各 20 次：宿主构建争用时 status 63 s、mark-task-status 56 s；空闲时分别 48 s、47 s（约 2.4/2.35 s 每次）。`mark-path-check` 单次 8–9 s，是每轮一次重操作；普通 status 和 mark-task-status 不解析全量规则、不逐候选查路由、不访问远端索引。刷新保留未保存设置，复检失败不诱导重装。

## 10. 锁文件、qualification 与 dry-run

yun 提交 `46746cb` 实际修改：

- `metadata/source-lock.json`：Mark 从旧 `f1c49d8` 修正为 `06488134b41c8119611041dbfef7e35760a01a10`。
- `src.lock`：补上原先缺失的 `cloudflare-ip-mark-exec` 行，与主包同指 `0648813`。
- `.github/workflows/build.yml`：APK 索引验证增加完整包数断言，修复错误公钥下 `rc=0/0 packages` 的假通过。

本地 `python3 -m unittest tests.test_build_matrix tests.test_update_source_lock`：25 tests OK；工作流 YAML 解析 OK。以下真实命令均 rc=0，输出见 `downstream/qualification-checks.log`：

```sh
python3 scripts/validate_mainstream_support.py
python3 scripts/build_matrix.py --show-pending
python3 scripts/build_matrix.py --scope all-required --counts
python3 scripts/verify_source_lock_versions.py
```

结果：`proposedBuildRows=106`、`lockedBuildRows=102`、`pendingSourceLocks=[]`、all-required=102，主包和 Mark 版本解析均 OK。四矩阵 8 份 build-evidence 均 `sourceRef=0648813`，见 `downstream/qualification/`。

对真实完整支持矩阵执行 `assemble_feed.py` 的 dry-run 返回 `full_scope_rc=1`，缺少 `aarch64_cortex-a72/aarch64_cortex-a76/aarch64_generic/arm_cortex-a7_neon-vfpv4/mipsel_24kc` 两版制品。该结果是失败关闭证据，不是 qualification PASS；未缩减正式元数据、未修改验证器、未触发发布。远端 GitHub Actions 的新提交结果不在本地测试中冒称通过。

## 11. 剩余项与发布资格

1. A3c：NOT_RUN，等待正式发布授权。
2. 完整 feed：PENDING，缺其余五种主流架构制品；因此当前**不具备完整下游发布资格**。
3. ARM 两版：cross-build only；规格只要求交叉构建、元数据、依赖与签名，未把缺少 ARM 实机冒充失败或通过。
4. 25.12.6 真实升级：NOT_RUN，无合法旧 APK；ImageBuilder 的 `openwrt:section` 问题已由官方 generic-ext4 guest 真实安装路径绕过，未修无关工具链。
5. 更旧 IPK 升级：来源只有 3.0.0-r2，未覆盖更早版本。
6. 新 yun 提交需由远端 CI 自行运行；本报告只声明本地 25 项测试与静态 qualification 已通过。

分别回答：

- **代码修复是否完成**：是，B1–B4 已修复并有能判失败的回归。
- **云端定向 RC 是否通过**：是，A3a PASS、A3b PASS_TEST_TRUST、四矩阵规格内项目完成；A3c 按规格 NOT_RUN。
- **下游是否具备发布资格**：四矩阵候选交付证据已齐，但完整支持矩阵 feed 仍 PENDING，不具备完整发布资格。
- **还缺何种外部条件**：其余架构真实构建制品、合法旧 APK（若要补升级）、正式发布授权后的 A3c；均不通过虚报或放宽检查消除。

## 12. 复现与证据索引

全任务浏览器脚本：`validation/phase3/rc-r2/browser-speedtest.cjs`。在对应隔离 guest 上使用真实密码运行，示例：

```sh
NODE_PATH=/workspace/rc-r2/ui/node_modules \
CFIP_UI_BASE=http://127.0.0.1:8082 \
CFIP_LUCI_PASSWORD='<isolated-guest-password>' \
CFIP_SSH_PORT=2224 CFIP_CANDIDATE=45.67.89.10 \
CFIP_SPEEDTEST_OUT=/workspace/rc-r2/a3b/reproduced \
node validation/phase3/rc-r2/browser-speedtest.cjs
```

- `a3a/raw/`、`a3a/screenshots/`：正式包环境、代理对照、run `1797462388-14956-14197` 全任务证据。
- `a3b/raw/`、`a3b/screenshots/`：TEST_ONLY 安装与反例、run `1797462771-10352-10849` 全任务证据；失败测速日志另存以证明脚本会失败。
- `downstream/verify-ipk.log`、`verify-x86-apk.log`、`verify-aarch64-apk.log`：签名正反例、包数与最终哈希。
- `downstream/guest-signed-install.log`：25.12.6 真实签名源安装；以最终 retry 成功段为准。
- `downstream/artifacts-SHA256.txt`：原始构建与测试签名制品哈希，路径区分二者。
- `downstream/qualification-checks.log`、`qualification-full-scope.log`、`qualification/`：静态通过、完整装配失败关闭及 8 份构建证据。
- `ui-speedtest-SHA256SUMS.txt`：最终桌面/窄屏截图哈希。
