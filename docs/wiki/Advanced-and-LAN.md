# LAN 结果发布与高级功能

> 适用：开发分支 `codex/hosts-only-safety-fixes`（基线 `2ca8252`，后续源码可能继续变化）。最新正式 Release `v2.7.2-4` 可能仍是旧代理模式，实际字段以安装包为准。

## 1. LAN 结果发布是什么

LAN Publisher 是独立的只读结果输出。它把当前可信优选 IP/结果提供给局域网内的其他工具，**不负责把地址写入任何代理节点，也不保证已有消费者会自动使用**。

它与 Hosts 的关系：

```text
可信优选结果
   ├─ Hosts：按域名 Top-N 写入本机 CFI 托管 block
   └─ LAN：通过只读端点提供给其他 LAN 消费者
```

Hosts 关闭时仍可使用 LAN；LAN 关闭也不影响优选和 Hosts。

## 2. 启用边界

1. 在基本设置启用 **LAN Result Publisher**。
2. 只绑定可信 LAN 地址和明确端口；不要绑定 `0.0.0.0`、公网接口或把端口转发到互联网。
3. 确认局域网访问控制、防火墙和 reverse proxy。结果可能暴露你使用的域名/地址选择，不应对不受信网络公开。
4. `uhttpd` 不是主程序或 Hosts 更新的硬依赖；具体 HTTP 提供方式、init 脚本和现有 uhttpd 配置以当前包实现为准。
5. 启用后由消费者主动请求并验证数据。CFI 不承诺推送、自动更新第三方配置或兼容任意订阅格式。

默认端口为 `12345`，默认关闭。绑定地址、端口和防火墙应按你的 LAN 规划设置；本文不提供真实网络地址。

## 3. 输出与协议

当前参考实现提供以下路径（以实际安装版本和 [LAN_RESULT_PROTOCOL.md](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/docs/LAN_RESULT_PROTOCOL.md) 为准）：

```text
/ip.txt
/best-ipv4.txt
/best-ipv6.txt
/result.json
```

- 文本端点适合只需要地址列表的简单消费者。
- `result.json` 可包含更完整的运行状态和结果元数据；消费者应忽略未知字段并校验 IP 类型、数量和时间，不要把“有文件”当成“业务可用”。
- LAN 输出来自已保存结果，不代表消费者完成了真实 HTTPS、代理握手或 DNS 验证。
- 如果 HTTP 端点不可达，先检查绑定地址、端口、进程、防火墙和 URL 路径，不要先怀疑优选算法。

## 4. 高级设置只按需要调整

高级页包含下载重试、GitHub 镜像、详细日志、工作目录、测量/恢复 deadline、候选预算、探测批次、来源策略和 CFST 保留等。建议：

- 一次只改少量参数，并保留修改前值；
- 先解决明确的超时、空间、下载或来源问题，再考虑提高并发/预算；
- 低性能路由器不要盲目提高线程、并发和最大探测数；
- 镜像只改变下载来源，不会提高候选质量，也不应绕过哈希/身份校验；
- 详细日志可能包含域名、地址或路径，公开分享前先脱敏。

每项含义见 [测速参数](Test-Settings) 和 [技术参考](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/docs/REFERENCE.md)。

## 5. 诊断入口与有用证据

排障时优先收集：

1. LuCI 运行状态与最近错误；
2. `/etc/cf_ip/status.json`（只读查看，注意脱敏）；
3. `/tmp/cf_ip/cf-ip-auto.log` 或当前实际 `CFIP_LOG_FILE`；
4. 本次 `run-*` 目录中的 `transaction.json`、`decision.json`、探测/审计文件；
5. Hosts 状态中的 `applyState`、`recoveryState`、`dnsState`、mapping fingerprint 和冲突列表；
6. 若是 Rill 问题，单独记录 package channel、protocol channel、资格新鲜度和 fallback reason；
7. 若是代理问题，记录实际解析器、代理核心/版本和脱敏后的连接日志。

不要把完整状态、订阅 URL、节点凭据、私网 IP 或 token 发到公开 issue。

## 6. 这些操作不属于 CFI

- 不自动安装/配置 MosDNS、SmartDNS、AdGuard Home 或其他 DNS；
- 不自动修改 OpenClash/Mihomo/PassWall/PassWall2/HomeProxy 节点；
- 不自动重启代理、清空 fake-IP 或断开所有长连接；
- 不提供 TPROXY、策略路由等复杂防火墙万能识别或修复；
- 不自动停服、修改防火墙或绕过组织网络控制。

测量路径检查只覆盖现有轻量解析器能够可靠判断的 OUTPUT REDIRECT/DNAT 与地址排除。复杂 TPROXY、策略路由、未知集合、IPv6 表达式等可能保持“未知/可能干预”；没有发现规则也不等于证明端到端路径绝对直连。相关说明见 [代理配合](Proxy-Integration) 和 [排障](Troubleshooting)。

## 7. 相关技术文档

- [配置与排错参考](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/docs/REFERENCE.md)
- [LAN 结果协议](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/docs/LAN_RESULT_PROTOCOL.md)
- [Rill 运行时兼容](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/docs/RUNTIME_COMPATIBILITY.md)
- [回滚与恢复](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/docs/ROLLBACK_AND_RECOVERY.md)
- [RPC 失败契约](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/codex/hosts-only-safety-fixes/docs/RPC_FAILURE_CONTRACT.md)
