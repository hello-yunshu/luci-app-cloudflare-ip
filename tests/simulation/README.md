# CFI 测量直连模拟 harness

这个目录是一套可重复的验证装置，用来回答两个问题：

1. 规则解析器读到 OpenClash / PassWall / PassWall2 / HomeProxy 形态的规则时，
   是否会得出正确的直连结论，并在不能证明直连时失败关闭（fail-closed）；
2. `probe-exec`、Reuse 校验、发布门禁和内核层面的 `skgid` 豁免，是否真的按
   声明工作。

它**不是**真实代理插件集成测试：本机没有安装四种代理软件，也不连接任何路由器。
所有"真 / 模拟"的边界在最后一节逐条列出，报告和提交说明必须保持同样的区分。

## 运行

```bash
bash tests/simulation/run.sh
```

依赖：`bash`、`python3`、`openssl`、`setpriv`、`nft`、`tcpdump`、
无密码 `sudo`（用于创建带 `gid 65534` 映射的 user+network namespace），以及
可用的 `unshare -Urn`。

- 退出码：`0` 表示没有层失败（含跳过时总体为 `DEGRADED`），`1` 表示有失败。
- 环境不具备时，D 层输出 `SKIP` 并写明原因，不会用模拟结果冒充实机结果。
- `SIM_SKIP_KERNEL=1` 可显式跳过 D 层（例如无 sudo 的 CI），用于只跑 A/B/C。
- 每次运行会重建 `evidence/`（已被 `.gitignore` 忽略，不入库）。

单独重跑某一层：

```bash
bash tests/simulation/layer-a-fixtures.sh
sudo -n env SIM_OUT=/tmp/cfi-b bash tests/simulation/layer-b-executor.sh
bash tests/simulation/layer-c-lifecycle.sh
bash tests/simulation/layer-d-kernel.sh
```

重新生成夹具（真实 `nft`，`--check` 只比较不写入）：

```bash
bash tests/simulation/generate-fixtures.sh
bash tests/simulation/generate-fixtures.sh --check
```

## 四层结构

| 层 | 脚本 | 验证内容 |
|---|---|---|
| A 夹具 | `layer-a-fixtures.sh` | 用真实 `nft -j` dump 驱动 `cfip_dp_capture`：native / identity / mark / 未知规则、GID/UID、掩码 mark、TPROXY、IPv4/IPv6、多 hook、候选范围待定、绕过开关；并回归既有 `tests/measurement-direct-path.sh`、校验夹具可复现 |
| B 执行器 | `layer-b-executor.sh` | `probe-exec` 契约：清除代理变量；identity 模式用真实 `setpriv` 降权到 `0:65534`；客户端确实以该身份运行；dropper 失败/不降权/非法身份都在客户端启动前以 125 失败（`/bin/false` 保留其自身退出码，但客户端同样不运行） |
| C 生命周期 | `layer-c-lifecycle.sh` | 真实 `run_v2` 流程 + 真实发布门禁：native/identity 成功会发布结果与 Hosts；mark-only、未知 goto、未知 mark 在探测前失败关闭，Hosts 与已发布结果不被覆盖；Reuse 在权威候选范围下发现拦截时拒绝复用，不改 Hosts、不写学习证据、不消费延迟反馈 |
| D 内核 | `layer-d-kernel.sh` | 真实 netns + nftables + tcpdump：OUTPUT redirect 命中假代理、`skgid 65534` 豁免直连同一地址、早链 `return` 不豁免晚链、两个地址族之外的多链行为、解析器读取实时规则集得到 `identity/proven`、指纹稳定、坏 dropper 被拒 |

C 层替换的是文件/系统边界（CFST、探针执行体、Hosts/LAN 写入），不是决策本身：
直连解析、权威重解析、Reuse 硬门禁、`fail_run`、事务/状态写入都是真实代码。

## 夹具

`fixtures/sources/*.nft` 在一次性 user+network namespace 中由真实 nftables 载入，
再用 `nft -j list ruleset` 导出为 `fixtures/*.json`。导出时只做两件规范化：
删除内核分配的 `handle`、把计数器归零；表/链/hook/priority/表达式结构保持原样。
`manifest.json` 描述每个夹具的形态、来源与期望结论，A 层据此断言。

唯一的手写夹具是 `unknown_cgroup_mark.json`，文件内 `_cfipSimulation` 说明了原因：
nft 1.1.3 把 `meta mark set` 序列化为 `mangle` 语句，而解析器契约建模的是
`meta` 语句形态；该夹具用于钉住"未知条件 + mark 改写必须 `rule_semantics_uncertain`"。
`generate-fixtures.sh --check` 会拒绝既无 `.nft` 源、又无该说明的 JSON。

夹具覆盖的形态：

| 夹具 | 形态 | 期望 |
|---|---|---|
| `native` | 无 OUTPUT 拦截 | native / proven |
| `openclash_gid` | jumped 链中 `skgid 65534 return` 在 redirect 之前 | identity 0:65534 / `openclash_exempt_identity` |
| `passwall_uid` | `skuid 65534 return` | identity 65534:0 / `identity_exempt` |
| `passwall2_mark_mask` | `mark & 0xff == 1 return` | unsupported / `socket_mark_not_enforceable` |
| `homeproxy_multi_hook` | prerouting + route output mark + nat output | identity / 多 hook 下仍可豁免 |
| `homeproxy_identity_both_hooks` | filter output 与 nat output 都有豁免 | identity |
| `homeproxy_ipv6` | ip6 nat output 豁免 | IPv6 identity；IPv4-only 时为 native |
| `homeproxy_tproxy_identity` | prerouting TPROXY + OUTPUT 豁免 | identity（本地流量不经 prerouting TPROXY） |
| `homeproxy_tproxy` | TPROXY + 无豁免 redirect | unsupported / `local_output_interception_unresolved` |
| `unknown_cgroup_goto` | 未知 `cgroup` 条件 goto 拦截链 | unsupported / fail-closed |
| `unknown_cgroup_mark` | 未知 `cgroup` 条件改写 mark（手写） | unsupported / `rule_semantics_uncertain` |
| `daddr_scope_redirect` | 目的地址范围 redirect | 无候选范围时 pending；范围命中时 unsupported |

## 假端点与证据

- `fakes/services.py`：TLS 假代理 / 假上游，响应体标明端点身份，逐连接写 ndjson。
  同一张自签 CA 证书既作服务端证书又作客户端信任锚，客户端仍校验链与主机名。
- `fakes/probe-client.py`：按候选地址发起 TLS 请求，输回答端点、证书 CN、
  `getpeername()` 结果。
- `fakes/fake-cfst.sh`：CFST 替身，只记录身份与代理环境，不做任何测量声明。
- `fakes/dropper*.sh`：start-stop-daemon 兼容的真实 `setpriv` 降权器，以及失败/不降权
  两种反例。

D 层刻意记录 `getpeername()`：OUTPUT redirect 对客户端不可见，`getpeername()`
仍然返回原始目的地址。因此"直连/被拦截"只能由**应答端点 + 规则计数器 + 客户端
证书校验**共同证明，不能只看客户端看到的地址。这也是解析器必须证明规则而不是
猜测路径的原因。

`evidence/` 下保留每次运行的原始输出：各层 `cases.ndjson` / `scenarios.ndjson`、
D 层的 `nft-ruleset.{json,txt}`、`services.ndjson`、`pcap.txt`、`lo.pcap`、
`resolver.log`、`cert-fingerprint.txt`，以及 `summary.txt` 与环境信息。

## 真 / 模拟 / 仅实机

| 类别 | 内容 |
|---|---|
| 真实 | nftables 规则装载与报文行为、`skgid` 豁免、TLS 校验、`setpriv` 降权、`probe-exec`、解析器、`run_v2` 生命周期与发布门禁、Reuse 拒绝路径、现有测试回归 |
| 模拟 | 四种代理软件本身未安装；其规则形态用真实 nft 夹具代替；代理/上游/CFST/Hosts/LAN 写入是本地替身；C 层的探针执行体是身份回显桩，真实降权在 B/D 层验证 |
| 仅实机 | 与已安装 OpenClash/PassWall/PassWall2/HomeProxy 的联动、真实 WAN/PPPoE/策略路由、生产 `192.168.2.1`、LuCI 主题视觉验收（原版/Aurora 浅深/Vantage） |

`evidence/` 中的任何结果都不得被引用为"某代理插件已实机验证"。实机缺口在
`validation/REPORT.md` 与 `CHANGELOG.md` 中单独标注。
