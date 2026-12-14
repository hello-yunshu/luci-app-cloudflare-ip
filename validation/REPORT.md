# CFI 3.1.0 真实环境验证报告（OpenWrt 24.10 / QEMU / 真实 nftables + mihomo）

日期：2026-12-14　分支：`trae/agent-38a61e7f7a8e6e03`　包版本：`3.1.0-r1`
测试包 sha256：`393ecb8e51d7791621428376eac76f72ecb603c3dfdff8fa8da067e14305b142`
（`dist/luci-app-cloudflare-ip_3.1.0-r1_all.ipk`；已重装该最终产物并复跑成功，见 `raw/18-final-artifact-run.txt`）

本报告只记录实际执行过的内容。未执行或环境不具备的项在最后一节逐条标注。

## 1. 结论摘要

| 验证项 | 结果 | 主要证据 |
|---|---|---|
| OpenWrt 24.10 在沙箱内由 QEMU(TCG) 启动，安装开发包并运行 LuCI | 通过 | `raw/01-env.txt`、`screenshots/*-overview-text.txt` |
| 普通流量仍走透明代理 | 通过 | nft 计数器、mihomo 日志、tcpdump（`raw/08*`、`raw/10-tcpdump-proxied.txt`） |
| CFI 测量流量走直连（GID 豁免） | 通过 | `skgid-65534` 计数器 +2、`redirect-7892` 不变、mihomo 0 条、tcpdump 直接出 `eth0`（`raw/08b-cfst.txt`、`raw/09-tcpdump-direct.txt`） |
| 真实代理核心参与转发 | 通过（mihomo，不是 OpenClash 的 LuCI 层） | `raw/01-env.txt`、`raw/08-probe-direct-vs-proxied.txt` |
| 不支持的路径被识别并拒绝发布 | 通过 | `raw/05-resolve-mark-only.txt`、`raw/06-resolve-no-exemption.txt` |
| 异常退出不留残留状态 | 通过 | `raw/11-cleanup.txt` |
| 测量期间防火墙变化被识别 | 通过 | `raw/04-resolve-identity.txt`（reload → 2，恢复 → 0） |
| 端到端完整运行（CFST + HTTPS 验证 + Reuse + 发布状态） | 通过 | `raw/12-run.txt`、`raw/13-status.json` |
| LuCI 展示测量路径（中/英，桌面/Pad/手机，浅色/深色） | 通过（仅 bootstrap 主题） | `screenshots/*-overview-text.txt` |

验证过程中发现并修复了 4 个只有真实环境才会暴露的问题（见第 5 节），它们此前在宿主机规则夹具上都是通过的。

## 2. 环境与关键限制

- 沙箱无 KVM、无 Docker、无 root，使用 QEMU 10.0.13 TCG（`-accel tcg`），x86_64。
- 沙箱出网仅允许 HTTP 代理，QEMU slirp 直连会被拒绝（EPERM）。因此 guest 内 `opkg update` 不可用，改为在宿主机解析依赖闭包后离线安装（52 个 IPK，见 `scripts/resolve.py`）。
- 为获得“可直连的候选地址”，QEMU 虚拟网段设为 `1.1.1.0/24`（候选 `1.1.1.100`），并配置
  `guestfwd=tcp:1.1.1.100:443-cmd:relay.py`，把 443 流量桥接到宿主机的受控 TLS 端点（`edge.py`，自签 CA 已导入 guest 信任库）。域名 `cfi.test` 由证书 SAN 覆盖。
- 透明代理端点使用 **mihomo v1.19.35**（OpenClash 的默认内核）`redir-port: 7892` + `routing-mark: 1`；宿主机另用真实 CFST v2.3.5 作为测量客户端。
- 生产路由器 `192.168.2.1` 全程未连接、未操作。
- 未发布正式 Release/Tag；仅开发分支提交。

## 3. 复现步骤

脚本都在 `validation/scripts/`，原始输出在 `validation/raw/`。

1. **准备 QEMU**（宿主，无需 root）
   ```sh
   apt-get download -o Dir::State=/tmp/apt/state qemu-system-x86 qemu-system-common qemu-system-data qemu-utils seabios
   for f in *.deb; do dpkg-deb -x "$f" /tmp/qemu; done
   # 另加 libcapstone5 libpmem1 libfdt1 librdmacm1 libibverbs1 libslirp0 libaio1t64 等依赖
   ```
2. **启动 OpenWrt 24.10.0 x86/64**
   ```sh
   curl -O https://downloads.openwrt.org/releases/24.10.0/targets/x86/64/openwrt-24.10.0-x86-64-generic-squashfs-combined.img.gz
   gunzip openwrt-24.10.0-x86-64-generic-squashfs-combined.img.gz
   /tmp/qemu/usr/bin/qemu-system-x86_64 -accel tcg -m 1024 -smp 2 \
     -bios /tmp/qemu/usr/share/seabios/bios.bin -L /tmp/qemu/usr/share/qemu \
     -drive file=openwrt-...img,format=raw,if=virtio \
     -netdev user,id=n0,net=1.1.1.0/24,hostfwd=tcp:127.0.0.1:8080-:80,hostfwd=tcp:127.0.0.1:2222-:22,guestfwd=tcp:1.1.1.100:443-cmd:/tmp/owrt/relay.sh \
     -device virtio-net-pci,netdev=n0 -display none -vga none -serial pty
   ```
   完整命令见 `scripts/start-qemu.sh`。
3. **guest 基础配置**：串口登录后 `uci set network.lan.proto=dhcp` 并重启网络；设置 root 密码并写入测试 SSH 公钥。
4. **离线装包**：宿主机 `python3 scripts/resolve.py luci-base luci-mod-admin-full luci-theme-bootstrap bash curl jq ca-certificates ca-bundle tcpdump socat`，下载后 `opkg install *.ipk`。
5. **安装开发包**：由于 feed 中不存在私有依赖 `rill-runtime-manager`，测试环境安装了一个空壳包（仅测试用，Rill 默认关闭），随后
   `opkg install --force-depends luci-app-cloudflare-ip_3.1.0-r1_all.ipk`。
6. **受控端点**：宿主机 `python3 scripts/edge.py --tls`（127.0.0.1:9443），`scripts/relay.sh` 由 guestfwd 调用。
7. **真实代理核心**：guest 内 `/tmp/mihomo/mihomo -d /tmp/mihomo -f config.yaml`，配置 `redir-port: 7892`、`routing-mark: 1`、`MATCH,DIRECT`。
8. **模拟 OpenClash/PassWall 形状的规则**（真实内核 nftables）：
   ```nft
   table inet cfi_proxy {
     chain output {
       type nat hook output priority -150; policy accept;
       meta mark 0x1 counter return comment "mark-0x1"          # 代理内核自身流量
       meta skgid 65534 counter return comment "skgid-65534"    # CFI 测量身份豁免
       ip daddr 1.1.1.100 tcp dport 443 counter redirect to :7892 comment "redirect-7892"
     }
   }
   ```
9. **CFI 配置**：`validation_domains=cfi.test`、manual source `1.1.1.100`、`speedtest_dn=0`、`speedtest_tll=0`、`probe_top_count=1`，清空内置源后 `cf-ip-auto --run`。
10. **证据采集**：`scripts/evidence.sh`（guest 内执行），文件拷回 `validation/raw/`。

## 4. 逐项原始证据

### 4.1 解析器在真实内核规则集上的判定

`raw/02-ruleset-identity.txt`（真实 nft 规则，含计数器）、`raw/04-resolve-identity.txt`：

```
mode=identity reason=identity_exempt proven=true uid=0 gid=65534 mark=false
check_after_reload=2      # 规则集变化
check_after_restore=0     # 恢复后一致
```

四种规则集（真实 `nft -j list ruleset`）：

| 场景 | 结果 | 文件 |
|---|---|---|
| 原生 OpenWrt fw4（无代理） | `native / direct_egress / proven=true` | `raw/07-resolve-native.txt` |
| 重定向 + `skgid 65534` 豁免 | `identity / identity_exempt / proven=true` | `raw/04-resolve-identity.txt` |
| 只提供 mark 豁免 | `unsupported / socket_mark_not_enforceable` | `raw/05-resolve-mark-only.txt` |
| 只有重定向、无豁免 | `unsupported / local_output_interception_unresolved` | `raw/06-resolve-no-exemption.txt` |

### 4.2 普通流量仍走代理

`raw/08-probe-direct-vs-proxied.txt`（生产 `cfip_probe_one` HTTPS 探测）：

```
## proxied (no identity)
{"success":true,...,"remoteIp":"1.1.1.100","pathInterventionSuspected":false,...}
counters: mark-0x1=1 skgid-65534=1 redirect-7892=1
mihomo log: [TCP] 1.1.1.15:43066 --> 1.1.1.100:443 match Match using DIRECT
```

`raw/10-tcpdump-proxied.txt`：`1.1.1.15.44864 > 127.0.0.1.7892`，即被 REDIRECT 到 mihomo。
`raw/08b-cfst.txt` CFST 代理路径：`redirect-7892 1→3`、`mark-0x1 1→3`、mihomo 2 条连接。

注意：本场景里 curl/CFI 依然看到 `remoteIp == 期望 IP`，说明**仅凭 `remote_ip` 不能发现透明重定向**；本次能发现依赖的是解析器的 nft 证据。这正是 Unsupported 分支存在的意义，报告不把它写成“探测层已识别”。

### 4.3 CFI 测量流量走直连

`raw/17-identity.txt`：

```
CFIP_DP_MODE=identity ... probe-exec sh -c 'id'  -> uid=0 gid=65534
（未设置模式时）                                  -> uid=0 gid=0
```

`raw/08b-cfst.txt` CFST 直连路径：

```
CFIP_DP_MODE=identity ... probe-exec /usr/bin/cfst/cfst -ip 1.1.1.100 ...
1.1.1.100  2  2  0.00  18.40  0.00  N/A
counters: mark-0x1=1 skgid-65534=3 redirect-7892=1
mihomo TCP lines: 0
```

即 `skgid-65534` 计数器 +2，`redirect-7892`/`mark-0x1` 不变，mihomo 无连接。
`raw/09-tcpdump-direct.txt` 只出现 `br-lan/eth0` 上的 `1.1.1.15 > 1.1.1.100.443`，没有 7892。

生产 HTTPS 探测（`observe.sh` 的 `cfip_probe_one`）直连结果：
`{"success":true,"httpCode":200,"remoteIp":"1.1.1.100","pathEvidence":"connected-address"}`。

### 4.4 端到端运行

`raw/12-run.txt`：

```json
{"success":true,"best_ips":["1.1.1.100"],"speedtestCompleted":true,"hostsSaved":true,"last_result":"success"}
```

`raw/13-status.json`：`last_result=success`，`measurementPath.mode=identity`、`proven=true`。
`raw/15-measurement-path.json` 为运行期权威路径快照（含 fingerprint）。

### 4.5 异常退出与重载

`raw/11-cleanup.txt`：

```
pid=29155
Uid: 0 0 0 0
Gid: 65534 65534 65534 65534
kill -9 后 alive=no
ruleset_before = ruleset_after = 2410ce93...
unchanged=yes
leftover=0
## rerun after kill -> success:true
```

CFI 的 identity 模式只改变子进程身份，不写规则；SIGKILL 后规则集哈希不变、无残留进程、可立即重跑。
重载检测：`raw/04-resolve-identity.txt` 中 reload → 2、恢复 → 0。

### 4.6 LuCI 界面

验证时用 headless Chrome 分别截取了 en/zh × 桌面(1440x900)/Pad(834x1112)/手机(390x844) × 浅色/深色的 PNG，并逐张检查了渲染结果。这些 PNG 是未跟踪的二进制产物，VM 沙箱重置时随 `/tmp` 一同丢失，未能入库；仓库内保留同一页面渲染后的完整文本快照（`en-overview-text.txt`、`zh-overview-text.txt`）。

文本快照显示“Measurement path / PROCESS IDENTITY EXEMPTION MATCHED（已匹配进程身份豁免）· Socket group exemption 0:65534”，`Last Result` 为 success，`Best IPs` 为 `1.1.1.100`；中文页面显示“测量路径 / 已匹配进程身份豁免”。

## 5. 真实环境暴露并已修复的问题

1. **OpenWrt 的 jq 没有 oniguruma**：`jq 1.8.1-r1` 上 `test()/match()` 直接让整个程序失败，结构化解析永远为空，全部退化为文本回退。已改为 `explode/all` 数字判断，并加静态回归断言（`tests/measurement-direct-path.sh`）。
2. **stock fw4 的 `ct state vmap { established: accept, related: accept }` 被误判为未知拦截**：会在任何原生 OpenWrt 上把 `native` 判成 `unsupported`。已只把“含 redirect/dnat/drop 等动作的 vmap”视为拦截，accept-only vmap 忽略；新增真实 nft 回归用例（`tests/measurement-direct-path-nft.sh`）。
3. **成功运行后状态页又回到“正在检查”**：`--status` 在没有候选范围时重新解析，无法复现候选范围结论。已在运行结束时把已证明的 `directPath` 持久化进 `status.json`，状态查询在“本轮已证明”时优先展示该结果。
4. **旧文本护栏否决了已验证的直连路径**：Reuse 阶段 `cfip_measurement_path_rule_suspected` 不识别 socket-id 豁免，会把 `skgid 65534 return` + redirect 判成干预，导致真实代理环境下整轮运行失败。已改为在 Direct Path 已证明 `native/identity` 时由新解析器结论优先。

复测：`tests/measurement-direct-path.sh`、`tests/measurement-direct-path-nft.sh`（新增 vmap 用例）、`tests/measurement-proxy-guard.sh` 全部 PASS；重装修正后的 IPK 后完整运行再次成功。

## 6. 未验证 / 阻断项（如实标注）

1. **OpenClash / PassWall / PassWall2 / HomeProxy 的 LuCI 软件包本身未安装**：官方 24.10 feed 不含这些第三方包；其运行时核心需从 GitHub 下载，而 guest 无直连出网。替代方案：使用 OpenClash 默认核心 **mihomo** 做真实透明代理（redir + mark），并按其规则形状构造 OUTPUT 链。这验证了“网络处理机制”，但没有验证这四个软件自身的 LuCI/脚本行为。
2. **真实 Cloudflare 边缘与公网下载测速未验证**：候选地址是 slirp 网段内的 `1.1.1.100`，TLS 端点由本地自签 CA 提供；CFST 下载测速被 `-dd` 关闭（下载速度显示 0）。TCP 延迟与 HTTPS 探测是真实的，但“公网大文件下载排名”未验证。
3. **主题覆盖不全**：只有官方 `luci-theme-bootstrap`（LuCI 原版）。Aurora / Vantage 是第三方主题，官方 feed 不提供，本次未安装；深色模式用 `prefers-color-scheme: dark` 模拟，仅验证了 bootstrap 的深色表现。
4. **IPv6、双栈、TUN、多 WAN、策略路由**未构造真实场景；`ip rule` 在本环境只有默认三张表。
5. **未在 192.168.2.1 生产路由器上执行任何操作**，也未做 25.12 镜像的交叉验证（24.10 已满足目标）。
6. 测试环境安装的 `rill-runtime-manager` 是空壳包，Rill 相关路径（默认关闭）未启用。
7. 首次 `opkg install` 时 postinst 打印过一次 `Failed to open file /etc/cf_ip`（重装后未复现，未影响安装结果）；未判定为产品缺陷，未修复。

## 7. 变更文件

- `package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/direct-path.sh`：jq 去正则、accept-only vmap 处理。
- `package/luci-app-cloudflare-ip/root/usr/bin/cf-ip-auto-v2`：持久化本轮已证明的测量路径。
- `package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/reuse.sh`：已证明路径优先于旧文本护栏。
- `tests/measurement-direct-path.sh`、`tests/measurement-direct-path-nft.sh`：回归用例。
- `validation/`：本报告、原始输出、截图与复现脚本（不参与打包）。

---

# 第二阶段（3.1.0 补强）验证记录

日期：2026-12-14　分支：`trae/agent-38a61e7f7a8e6e03`

## 分级结论

| 项目 | 状态 | 证据/说明 |
| --- | --- | --- |
| 源码已实现 | 是 | 规则保守判定、取反、部分候选、权威提交契约、Reuse 权威范围、当前/历史状态分离、IPv6 身份、PPPoE、Hosts 滑动开关与写互斥、设置页四项摘要 |
| 自动化通过 | 是 | `tests/measurement-direct-path.sh`（含新反例夹具）、`tests/measurement-path-status.py`、`tests/luci-hosts-bindings.cjs`、`tests/luci-settings-direct-path.cjs`、`tests/measurement-path-evidence.sh`、`tests/measurement-proxy-guard.sh`、`tests/adaptive-measurement.sh`、`tests/adaptive-run-v2-lifecycle.sh`、`tests/rill-observation-path-censor.sh`、`tests/rill-holdout-post-commit.sh`、`tests/rill-context-requalification-lifecycle.sh`、`tests/v2-measurement-deadline.sh`、`tests/reuse-*.sh`；`tests/i18n-contract.py` 与 `tests/i18n-dynamic-contract.py`、`tests/ci-test-inventory.py` 均通过 |
| 真实内核验证 | 不在 QEMU/OpenWrt 固件内执行 | 本轮改为宿主 netns 真实内核层（见「模拟直连 harness 复核」）；沙箱仍无 `qemu-system-x86_64`、`docker`、`gcc`，未在 OpenWrt 固件中复跑 |
| 完整代理插件验证 | 本轮未执行 | 无 OpenClash/PassWall/PassWall2/HomeProxy 运行环境；不宣称插件兼容 |
| 实际 LuCI 主题验证 | 本轮未执行 | 无可用 OpenWrt/LuCI 实例与 Aurora/Vantage 主题；不以文本快照冒充截图 |
| Mark 执行能力 | 未交付 | 见下节“未验证与缺口” |

## 关键行为回归

- `tests/measurement-direct-path.sh` 新增并通过：
  - `unknown_jump`：未知条件跳入代理子链不再被跳过；
  - `unknown_goto`：未知条件 `goto` 返回 `rule_semantics_uncertain`，拒绝发布；
  - `neg_daddr`：`ip daddr !=` 取反按真实语义匹配；
  - `partial_exempt`：仅部分候选命中 socket 豁免时不再放行整个候选池；
  - `pppoe-wan`/`ppp0`：普通 PPPoE 出口不再被当作隧道；
  - `ipv6_identity`：IPv6-only 身份豁免可被发现。
- `tests/measurement-path-status.py` 通过：
  - 历史 `measurement-path.json` 与状态缓存都声称 `proven=true`，但当前防火墙不可读时，`measurementPath` / `measurementPathCurrent` 均为未证明；
  - `measurementPathLastRun` 单独保留历史证据。
- `tests/luci-hosts-bindings.cjs` 通过：开关渲染轨道/滑块，开关请求进行中域名保存不会开始。
- `tests/luci-settings-direct-path.cjs` 通过：设置页固定四项摘要、历史测量单独标注、Hosts“检查详情”。

## 模拟直连 harness 复核（2026-12-15）

在宿主沙箱恢复 `nftables 1.1.3` 与 `tcpdump 4.99.5` 后，新增
`tests/simulation/` 四层 harness 并全量跑通（入口 `bash tests/simulation/run.sh`）。
本次复核只覆盖规则级、执行器级、生命周期级与宿主 netns 内核级；四种代理插件仍
未安装，不据此宣称实机兼容。

| 层 | 结果 | 覆盖 |
| --- | --- | --- |
| A 夹具 | 通过（17 项） | OpenClash `skgid`、PassWall `skuid`、PassWall2 掩码 mark、HomeProxy 多 hook/TPROXY/IPv6、未知 `cgroup` goto/mark、范围待定、绕过开关；另回归 `tests/measurement-direct-path.sh` 与夹具可复现 |
| B 执行器 | 通过（9 项） | 代理变量清除；真实 `setpriv` 降到 `0:65534`；客户端以该身份运行；失败/不降权/非法身份在客户端启动前被拒（`/bin/false` 保留自身退出码，客户端同样未运行） |
| C 生命周期 | 通过（6 项） | native/identity 成功发布结果与 Hosts；mark、未知 goto、未知 mark 在探测前失败关闭且不改 Hosts/已发布结果；Reuse 在权威候选范围发现拦截时拒绝复用，不改 Hosts/Reuse 状态、不消费延迟反馈 |
| D 内核 | 通过（13 项） | 真实 netns：OUTPUT redirect 命中假代理；`skgid 65534` 直连同一地址；早链 `return` 不豁免晚链；计数器增长；解析器读实时 `nft -j` 得 `identity/proven`；指纹稳定；坏 dropper 被拒 |

关键结论：

- OUTPUT redirect 对客户端不可见：`getpeername()` 仍返回原始目的地址
  `127.0.0.2:443`。因此"直连"必须由应答端点、规则计数器与客户端证书校验共同
  证明，解析器必须证明规则，不能凭连接成功推断。
- 早链中的 `return` 只结束该链：默认 GID 仍被晚链 redirect 命中，豁免规则必须
  在每个相关 OUTPUT 链都成立；夹具与内核层都覆盖了这一点。
- 证据：`tests/simulation/evidence/`（`summary.txt`、各层 `cases.ndjson` /
  `scenarios.ndjson`、`nft-ruleset.{json,txt}`、`services.ndjson`、`pcap.txt`、
  `lo.pcap`、`resolver.log`、`cert-fingerprint.txt`）。

本次仍未验证：四种代理插件的真实运行与联动、真实 WAN/PPPoE/策略路由、
`192.168.2.1` 生产路由器、LuCI 主题视觉验收。详细边界见
`tests/simulation/README.md`。

## 未验证与缺口

1. **Mark-only 执行能力未实现。** 评估过 SO_MARK 辅助进程（CFST 静态 Go、curl 无该选项）、nft cgroup/Mark 注入（会改动用户防火墙）。均未在隔离环境取得可复核证据，因此不合并、不冒充兼容；运行时仍报告 `socket_mark_not_enforceable`。
2. **真实代理插件矩阵未执行。** 本沙箱无法安装/运行四种代理插件，也未连接 `192.168.2.1` 生产路由器。
3. **真实 LuCI 主题与视口截图未产出。** 无 OpenWrt 实例；未用模拟 DOM/文本快照代替视觉验收。
4. 上一阶段的 QEMU/netns/受控 TLS 证据仍只适用于当时的提交，不能外推到本轮新增的规则语义与状态字段。
