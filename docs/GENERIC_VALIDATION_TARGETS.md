# 通用验证目标（Generic Validation Targets）

本功能把 CFI 原来固定的「HTTPS GET 指定域名」扩展为可组合的验证目标：HTTP/HTTPS、WebSocket、gRPC、TLS、TCP 五类探针，配合 DNS Anchor、上游 DNS resolver、只读自动检测、智能筛选/复核、每轮 CF-RAY colo 和低置信度回退。旧 `validation_domains` 配置继续兼容，并在界面上称为「验证域名」；`validation_targets` 称为「高级验证」。两者是互补关系：验证域名始终参与，高级验证作为追加规则；两边都配置时，所有验证域名和所有启用的高级验证都必须通过。只填验证域名时保留原来的 legacy 行为。

## 配置结构

`/etc/config/cf_ip` 的 `main` 段新增/使用三项：

| 选项 | 说明 |
| --- | --- |
| `validation_targets` | JSON 数组字符串，通用目标列表（可留空）。由 LuCI 保存或手工配置。 |
| `dns_resolver` | 可选上游 DNS 服务器 IP；留空表示使用 WAN DNS。支持 IPv4 和 IPv6；链路本地 IPv6 必须带接口作用域，如 `fe80::1%br-lan`。只向该 IP 显式查询，不回退系统 nameserver。 |
| `validation_domains` | 简单验证域名列表，按 HTTPS:443 GET / 逐域名检查。始终参与；只使用高级验证时可以为空。 |

单个目标标准字段（未写字段由归一化补默认值）：

```json
{
  "name": "api-ws",
  "enabled": true,
  "host": "api.example.com",
  "port": 443,
  "adapter": "wss",
  "ipFamily": "auto",
  "path": "/socket",
  "method": "GET",
  "httpVersion": "auto",
  "expectedStatus": [101],
  "expectContentTypePrefix": null,
  "expectHeader": null,
  "headers": {},
  "sni": "api.example.com",
  "alpn": ["http/1.1"],
  "subprotocol": "chat",
  "timeoutSec": null,
  "dnsAnchor": false,
  "auth": {"mode": "none"},
  "validationLevel": "ws-upgrade"
}
```

- `adapter`：`http`、`https`、`ws`、`wss`、`grpc`、`grpcs`、`tls`、`tcp`。
- 端口默认：http/ws/grpc 80；https/wss/grpcs/tls/tcp 443。`http://`/`https://` URL 输入仍会继续自动识别 WebSocket/gRPC。
- HTTP/HTTPS：检查状态码、方法、路径、Headers、HTTP 版本、可选响应头与 `Content-Type` 前缀。`expectedStatus` 默认 `200-499`，接受单个数字（如 `[400]`，字符串 `"400"` 会归一化为 `400`）、状态范围（如 `"200-499"`）和类别（如 `"2xx"`）；HTTP/HTTPS/WS/WSS/gRPC/gRPCs 至少需要一项，TCP/TLS 使用 `[]`。`httpVersion` 支持 `auto`、`1.1`、`2`。
- WS/WSS：要求 `101`、Upgrade/Connection 响应头正确，且 `Sec-WebSocket-Accept` 必须存在并与 RFC 6455 计算值完全一致，缺失或不匹配返回 `ws_accept_mismatch`。配置 `subprotocol` 时要求响应 `Sec-WebSocket-Protocol` 完全匹配，否则 `ws_subprotocol_mismatch`。收到 `101` 后立即受控结束，不进行帧收发。
- gRPC/gRPCs：强制 HTTP/2（TLS 时 ALPN `h2`），发送空 gRPC 帧，检查 `200` 与 `application/grpc`；`grpc-status` 非 0 不单独判失败；无响应头返回 `grpc_no_response`。缺少 HTTP/2 返回 `http2_unsupported`。需要 `cloudflare-ip-mark-exec` 包中的 `cfip-mark-curl` helper（该包为默认硬依赖，但 helper 运行时缺失仍 fail-closed）；helper 不存在时明确返回 `protocol_unsupported_in_mode`，并按整轮执行条件错误处理。
- TLS：SNI 与 ALPN 校验；证书与主机名校验始终开启，不提供 `-k`/`--insecure`。
- TCP：仅做 TCP 连接；mark 模式下没有可用的 mark TCP helper 时返回 `protocol_unsupported_in_mode` + `executorFailure:true`，不误报协议失败。
- `dnsAnchor:true` 的目标需要 DNS Anchor：用上游解析器解析目标域名，只把得到的公网地址加入候选保护集合；不再按 hosts 映射或旧结果取 IP。
- `auth.mode` 支持 `none`、`basic`、`digest`（凭据需手工配置且日志/状态中脱敏，界面不提供凭据输入）；不发送 Cookie、业务 payload 或 UUID；自定义 Header 仅允许非认证、非敏感用途。

兼容旧配置示例（不写 `validation_targets`）：

```
uci set cf_ip.main.validation_domains='example.com,www.example.com'
uci set cf_ip.main.validation_targets=''
uci set cf_ip.main.dns_resolver=''
```

验证域名与高级验证互补，配置后两者都会保留并全部参与验证：

```
uci set cf_ip.main.validation_targets='[{"host":"example.com","adapter":"https","path":"/"}]'
uci set cf_ip.main.dns_resolver='223.5.5.5'
```

## 自动检测规则与回退

自动检测只能由路由器后端 RPC 执行（浏览器不直接发探测请求），默认总预算 30 秒（可用 `CFIP_VT_AUTODETECT_TOTAL_SEC` 调整，范围 1～60 秒），输出不直接保存配置。

1. 输入可为域名、`domain/path`、完整 URL、带端口主机，或显式 `ws://`、`wss://`、`grpc://`、`grpcs://` 前缀；`http://`/`https://` 仍会继续识别 WS 与 gRPC。
2. 拒绝本地/保留域名和本地 Hosts 别名；公网域名即使同时配置了 Hosts 绑定也可作为验证目标（验证走上游 DNS 与 `--resolve` 固定候选地址，不读系统 Hosts）；带非法控制字符、换行或 Header 名非法的输入拒绝。
3. DNS 解析的 A 与 AAAA 查询并发执行，再按 IPv4 → IPv6 顺序合并去重；DNS 53 路径证明只缓存已证明成功的结果，默认 TTL 30 秒（可用 `CFIP_VT_DNS_PROOF_CACHE_SEC` 调整，范围 0～300 秒，0 关闭；失败结果不缓存，缓存键包含解析器、地址族、路径模式和绕过代理环境）。
4. 多 IP 检查按解析出的地址分批（每批最多 2 个）并行做 TCP 可达性检查，保留解析顺序，达到 2 个可达地址后不再检查后续地址；检测过程中不修改 Hosts 或 UCI。
5. 探测采用分阶段限量并发：TCP 预检后，第 1 阶段对选定 IP 并发最多 3 路探测 WebSocket Upgrade、HTTP/1.1 目标路径基线和 gRPC HTTP/2，先确认成功的协议分支立即早停其他分支；第 2 阶段只对确认的分支并发执行「随机缺失路径对照 + 第二解析 IP 稳定性确认」（仅一个解析 IP 时在同 IP 上重复确认），随后不再执行多余探测。TLS 是否可用由实际 HTTPS/WS/TLS 握手结果判定。目标路径与随机路径返回相同响应（如 catch-all 302/404/101/200 gRPC）时判为不确定，不保存误判结果。未强制协议且显式端口在 HTTPS 下握手失败时，仍可回退尝试一次同端口明文 HTTP。
6. gRPC 无响应头时，若普通 HTTP 也不成立，进入「不确定」回退，不把候选 IP 当业务失败；若普通 HTTP 稳定则保存普通 HTTP。
7. 不确定或失败时只展示最少回退选项：重新检测、仅 TLS 握手（明确提示只验证握手不代表业务路径）、手动配置。用户可见文案包括「检测结果不确定」「TLS 握手仅验证握手，不验证目标路径」等，并返回机器可读错误码。
8. 敏感请求头在结果中脱敏，不把响应头或 stderr 原文直接回显；所有输入通过结构化参数/数组传给 helper，不拼 shell 字符串。

## DNS 解析器与 DNS Anchor

- 解析器优先级：显式 `dns_resolver` > WAN DNS（ubus/`/tmp/resolv.conf.auto`）> 空。
- 拒绝 loopback（`127.0.0.0/8`、`::1`）、unspecified（`0.0.0.0`、`::`）、multicast（`224.0.0.0/4` 等）、非法格式；私网 WAN DNS 允许。无作用域的 `fe80:*` 拒绝，带合法接口作用域的链路本地 IPv6 接受并规范化。
- DNS 查询为只读：只向指定 resolver 发起 UDP 53 与 TCP 53 查询；查询前先证明对应地址族和路径模式（native/identity/mark）的 DNS 53 直连路径。`dnsAnchors` 不使用系统解析，不读取 hosts/dnsmasq/fake-ip/代理结果。
- 指定 resolver 查询失败或超时时不回退其他解析器；记录超时、NXDOMAIN、全部私网过滤等分类错误。
- mark 模式下若缺少专用 DNS mark helper，记录 `dns_mark_executor_unavailable` 并跳过 DNS Anchor；本轮 CFST 和普通目标仍继续执行。
- 443 与非 443 目标端口的 TCP 路径在探测前按候选 IP 逐一验证；任一路径无法证明时整轮报错并保留旧结果/Hosts，不降级。
- DNS 查询 JSON 记录 `queryTransport:"udp+tcp"`、`transportVerified:["udp","tcp"]`、`queryExecutor:"nslookup"`、`transportProof:"udp53_direct+tcp53_direct_same_mode"`；即先分别证明 UDP/TCP 53 同模式直连，具体单次查询传输由 nslookup 选择（已知限制）。

## 智能筛选、复核与保护

流程：

1. 候选池构建后读取受保护候选：DNS Anchor 本轮解析结果（标记 `dnsAnchor:true, origin:"dns-anchor"`）和当前已选结果。受保护候选进入 adaptive 计划前置名单，不因 `candidate_budget`、CFST 排序或 `probe_top_count` 被截断。
2. Adaptive 计划：若受保护数量超过 `adaptive_max_probe_count`（且超过池大小限制），整轮受控失败 `protected_candidates_unplaced`，不静默截断；若只超过计划 k 则扩大有效 k 到受保护数量（`protectedExpanded:true`），普通候选按来源分层轮转补位，不再让单一来源占满。
3. 粗测：对所有计划内目标并行探测，多目标任一失败即淘汰，延迟按最慢目标聚合。瞬时超时/传输错误重试一次；明确失败立即停止其余目标；按适配器成本排序（TCP → TLS → HTTP/HTTPS → WS/WSS → gRPC/gRPCs）。全部启用目标都通过才 `eligible:true`。
4. 每轮 colo：只从本轮成功探测的 DNS Anchor 候选的 `CF-RAY` 后缀提取并去重大写（`CFIP_ANCHOR_COLOS_JSON`）；每轮开始时清空，不读取旧 status、历史 colo、Rill 或 keep-alive。自动 colo 只影响排序，不写回 `speedtest_cfcolo`。
5. 短名单：大小 `min(max(2*ip_count,4),6)`。排序优先级：受保护优先 → 延迟窗口（`worst*1.15+30ms`）内优先 → 窗口内匹配本轮 anchor colo 优先 → 最差总耗时 → TTFB → IP。窗口外不会因 colo 压过明显更快的 IP。
6. 复核：短名单候选额外采样 `CFIP_VT_REVIEW_EXTRA`（默认 2，共 3 个样本），计算中位数 `connectMs/tlsMs/ttfbMs/totalMs`、最差 `totalMs/ttfbMs`、失败率与离散比（默认阈值 0.35）。
   - 任一样本失败 → `eligible:false, reviewed:true, flaky:true, selectionState:"review_failed"`。
   - 全部通过但离散超阈值 → `flaky:true`，仍保留资格，排序降级。
   - 启动复核前剩余预算不足一个 `timeout`，或额外采样中途预算耗尽 → 保留粗测结果并标记 `reviewed:false, lowConfidence:true, selectionState:"low_confidence"`，不当作失败淘汰。
   - 未进入短名单的通过候选保留为 `reviewed:false, lowConfidence:true, selectionState:"unreviewed"`，作为低置信度补足来源。
   - 旧 `speedtest_cfcolo` 非空时作为硬过滤，只保留匹配 colo 的候选，并关闭自动 anchor colo 偏好。
7. Native 排序（generic 模式）：`reviewed stable` → `reviewed flaky` → `unreviewed/lowConfidence`，再按自动 colo 窗口、anchor colo、最差总耗时、TTFB、失败率、下载速度、IP；legacy 模式保持原排序。

## Reuse / Rill 边界

- Reuse 校验目标配置指纹、全局 `dns_resolver`、适配器/自动检测规则版本；任一变化使旧复用结果失效。
- `validation-targets-status.json` 写入当前目标配置指纹；汇总时指纹缺失或与当前配置不一致会把 `lastValidation` 置为 `null`，避免旧目标数量和旧结果被当作当前配置的验证结果展示。
- 执行条件/协议不支持错误（`protocol_unsupported_in_mode`、`http2_unsupported`、`executorFailure`）视为整轮错误：写 `reuse-unsupported` 事件，中止本轮，保留旧结果和 Hosts，不记为候选质量失败。
- Rill 只能参与探索与排序，不能绕过「所有启用目标通过」、受保护候选名额和显式 `speedtest_cfcolo` 硬约束。
- `cfip_adaptive_context_fingerprint` 已升级 `version:2`，包含 `targets`（目标指纹）、`resolver`、`validationMode`；Rill 的 `cfip_rill_context_json` 在 generic 模式下也包含目标指纹与 resolver，旧 Rill 特征/历史不会再被沿用。

## 安全边界与已知限制

- 不发送 UUID、token、Cookie、认证头或业务 payload；仅做握手、必要非认证 HTTP 首包、空 gRPC 帧和 WS Upgrade；Header 值在日志/状态/错误中脱敏。
- 不提供 `-k`/`--insecure`、代理覆盖或原始 curl 参数；所有 TLS 探测保持证书与主机名校验。
- WS/gRPC/自动检测依赖 `cloudflare-ip-mark-exec` 包提供的 `cfip-mark-curl` helper；该包随主包默认安装，但 helper 运行时缺失或不可执行时仍明确报 `protocol_unsupported_in_mode` 并整轮中止，不会静默降级为普通 HTTP 或误报候选失败，也不表示直连证明通过。
- 链路本地 IPv6 resolver `fe80::1%iface` 已通过配置校验与测试，但尚未在所有 OpenWrt/busybox nslookup 版本上做实机验证。
- 当前 DNS 查询记录的是「UDP/TCP 53 均先证明 + nslookup 选择传输」，未强制或记录单次实际使用的传输协议。
- 自动化测试覆盖 Node 语法检查、后端/夹具/前端纯函数与 i18n 文案契约；真实浏览器、窄屏和主题下的渲染仍需在每次发布前复核。
- 自动检测规则版本（当前 `rulesVersion:1`）变化时应递增该版本，使目标指纹与 Rill/adaptive 上下文一起失效。

## 后续扩展适配器

1. 在 `validation-probes.sh` 的适配器分支增加探针执行函数，保持结构化参数（host/IP/port/path/SNI/ALPN/超时等）通过数组传入，并输出标准记录（`probeTargets` 的 aggregate 字段、`failure`、`executorFailure` 语义）。
2. 在 `validation-targets.sh` 的归一化/校验白名单加入新 `adapter` 及默认端口/默认期望值；必要时递增 `rulesVersion`。
3. 在自动检测中仅在证据明确时识别新协议，并保留 catch-all 与不确定回退规则。
4. 给探针夹具和 `tests/validation-probes.sh`、`tests/validation-targets-filtering.sh` 添加成功、失败、超时、不支持与 catch-all 用例；核心候选池、排序和状态流程无需修改。

## 测试命令

```sh
docker run --rm -v "$PWD":/repo -w /repo idleleo-e2e:24.04 bash tests/validation-targets-config.sh
docker run --rm -v "$PWD":/repo -w /repo idleleo-e2e:24.04 bash tests/validation-targets-autodetect.sh
docker run --rm -v "$PWD":/repo -w /repo idleleo-e2e:24.04 bash tests/validation-probes.sh
docker run --rm -v "$PWD":/repo -w /repo idleleo-e2e:24.04 bash tests/validation-targets-filtering.sh
cc -Wall -Wextra -Werror -DSO_MARK=36 package/cloudflare-ip-mark/src/cfip-mark-curl.c -lcurl -o /tmp/cfip-mark-curl-test
node tests/luci-validation-domains.cjs
python3 -B tests/ci-test-inventory.py --self-test
python3 -B tests/ci-test-inventory.py
python3 -B tests/mark-package-contract.py
bash tests/json-runtime-portability.sh
```

旧回归（无外网夹具）：`tests/v2-observation.sh`、`tests/measurement-direct-path.sh`、`tests/measurement-direct-path-nft.sh`、`tests/adaptive-run-v2-lifecycle.sh`、`tests/adaptive-guarded-run-lifecycle.sh`、`tests/adaptive-shadow-no-influence.sh`、`tests/adaptive-off-no-side-effect.sh`、`tests/mark-client-separation.sh`、`tests/v2-executor-contract.sh`、`tests/luci-staged-validation.sh`。
