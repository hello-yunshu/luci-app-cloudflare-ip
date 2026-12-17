# Hosts 域名绑定与 DNS

## 第一次绑定

先完成一次[手动测速](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Getting-Started.md)，确认已有通过验证的 IP。然后打开 **Hosts** 页，在顶部的 **Hosts 映射** 卡片启用 Hosts 并等待状态刷新。

Hosts 的启用开关现在只在 Hosts 页出现，设置页不再提供第二个入口。停用会移除 CFI 托管的映射，但保留已配置的域名；重新启用后会再次应用兼容的可信结果。定时优选与 Hosts 映射是独立功能，关闭定时优选不会停用 Hosts。

顶部卡片中的 **绑定域名** 是已保存的有效绑定数量，不包含正在编辑但未保存的空行；**当前映射记录** 是 Hosts 托管块里实际的 IP—域名记录条数，不是唯一 IP 数。映射无法读取时会显示“—”，不会伪装成 0。开关独立生效，不需要页面底部的 Save & Apply；修改域名列表仍使用原有的保存方式，切换开关不会提交或丢弃未保存的域名草稿。若停用后卡片仍提示托管映射存在，说明清理未完成，请查看错误后重试，不要把它当作已经停用。

1. 打开 **Hosts** 页，新增一行。例如把本地名称填成 `cf-a.home.arpa`，请求 IP 数量填 **1**。
2. 保存并应用。页面显示**等待当前结果**时，先确认测速已生成与当前配置匹配的结果。有结果后也可点击 **同步现有优选结果**，直接重新应用已保存的结果。
3. 在 Hosts 页确认实际映射里出现了刚填的名称和 IP，再看 DNS 检查。若要让另一台设备或代理使用它，还要在那台设备或代理实际使用的 DNS 路径上验证。

删除绑定时，直接删掉相应行后保存。删掉所有行并保存会清理 CFI 管理的全部映射。文件中由其他工具或手工维护的条目会保留。

DNS 返回旧地址或不同地址时，先查[故障排查](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Troubleshooting.md)。需要代理使用这个名称时，继续看[代理软件配合](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md)。

## 1. 共享池与逐域名数量

CFI 每轮优选产生一个共享、已排序的可信地址池。Hosts 页的每一行是：

```text
本地别名 = 该域名请求的 IP 数量
```

例如池中依次有 A、B、C、D 四个地址，`cf-a.home.arpa=1` 取 A，`cf-b.home.arpa=2` 分别取 A、B。两个域名不会各自启动测速，也不是两个独立 IP 池。

**这里的 N 是“取共享池最前面的 N 个地址”，不是“只取第 N 个地址”。** 因此不同别名很可能得到相同的首个 IP，不能据此假设它们会分散到不同节点。若必须让某个别名只使用池中特定位置的地址，应在发布结果或独立管理的 Hosts 中明确控制该地址；CFI 3.x 不提供“每个域名自动跳过前 N-1 个”的隐式分配。

- IPv4/IPv6 共用这个数量：如果池同时有 IPv4 和 IPv6 两种地址，实际按同一个结果列表取前几名。填 2 时，可能取到同一种类型的两个地址。
- 实际可用地址不足时只写真实存在的地址，并显示数量不足/映射不足；不会复制同一个 IP 凑数。
- 新输入数量受 LuCI 当前范围和共享池容量约束；历史超限值或 `all` 可以保留显示，实际生成仍受池大小限制。不要把某个旧版的固定上限当成所有版本的协议。
- 多地址不提供客户端负载均衡、顺序、故障切换或健康检查保证。客户端可能只使用第一个地址、缓存地址或自行重试。

## 2. 各种域名分别填在哪里

| 概念 | 作用 | 修改影响 |
| --- | --- | --- |
| 真实验证域名 | 决定候选 IP 的 HTTPS 资格 | 应使用真实可访问目标；不是本地别名 |
| Hosts 别名 | 决定 `/etc/hosts` 中的映射键 | 只影响实际使用系统 Hosts 的名称解析 |
| 代理节点 `server` / 连接域名 | 告诉代理客户端连接哪里 | 只有你明确改为别名，且解析链尊重 Hosts，才会使用优选地址 |
| TLS SNI / `servername` | TLS 证书与服务端语义 | 应按原节点/服务配置保留；不要因为别名不同就随意替换 |

特别是：**节点 `server` 本来是直接 IP 时，增加一个 Hosts 别名不会改变这条 IP 连接。** 也不应为了使用 CFI 而关闭证书校验、改变端口或重写未知的传输字段。

## 3. 保存、应用、同步有什么区别

- **保存并应用**：提交域名/数量 UCI 配置，并在有当前可信结果时尝试更新 Hosts。
- **同步现有优选结果**：把当前可信结果重新应用到已保存的域名列表；它不会启动 CFST 或重新测速。
- **立即测速 / 定时优选**：发起一次优选；开启复用且现有 IP 复验通过时，可能跳过完整测速。
- **删除所有行并保存**：这是明确的空列表清理指令，只删除 CFI 管理的映射。
- **Hosts 总开关关闭**：不代表删除全部配置；如果存在 CFI 托管块、所有权或待恢复事务，禁用流程仍可能执行必要清理。

配置刚提交但 UCI 读回失败时，界面会保留已提交的输入并标记“未确认”，同时禁用可能覆盖基线的保存、重置、添加、删除和同步。此时应刷新页面让真实 UCI 重建草稿，而不是继续凭旧状态操作。

## 4. 冲突、过期结果与未知状态

- **外部同名冲突**：同一名称已存在于 CFI block 之外时，CFI 不覆盖外部条目。
  - 部分可写：其他域名仍可能更新，状态为部分应用；
  - 全部被阻挡：显示未应用/外部冲突，而不是“部分写入成功”。
- **等待当前结果**：没有兼容的可信快照时，不允许用旧全局池随意重建；删除已移除域名等安全清理仍可能执行。
- **映射未知**：Hosts 文件不可读、结构损坏、所有权不明或发生并发修改时，不把“读不到”显示成“零条映射”，也不会盲目清空。
- **回滚状态**：`verified` 表示回滚已读回验证；`failed` 表示回滚失败或存在冲突；`unknown` 表示无法确认。此时不要假定文件保持原样，应保留恢复记录并按 [升级与恢复](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Upgrade-and-Recovery.md) 检查。

## 5. DNS 状态应该怎样读

Hosts 文件写入、DNS 应答和客户端使用是三层证据：

1. **文件已写入**：CFI 读回了受管 block，状态可能是 `applied`、`partial`、`cleaned` 等。
2. **本地 DNS 抽样**：CFI 用本机解析器查询部分有实际映射的域名，并比较 A/AAAA 答案。
3. **客户端实际生效**：需要在代理或客户端的真实解析/连接日志、授权业务连接中确认。

以下情况不能混为一谈：

- `dnsState=mismatch`：查询到的地址与当前期望映射不一致；**文件写入本身可能成功**。
- `dnsState=unverified`：查询不可用、未完成、覆盖不足或无法确认；不代表失败，也绝不是“已验证通过”。
- 全局“抽样通过”不代表每个域名、每种 address family 或每个客户端都通过。
- 映射变化后，旧 DNS 样本不再属于当前 mapping fingerprint，界面会避免把旧结论显示为新结果。
- `hostsApplyState=applied` 不等于 DNS 已验证；自适应测量的 `transactionApplied` 也只表示可信优选决定被接受，不等于 Hosts 写入成功。

## 6. 常见解析链

```text
代理/客户端查询别名
   │
   ├─ 直接通过系统解析器 / libc / dnsmasq → 可能读取 /etc/hosts
   ├─ 转发给 MosDNS → 可能有自己的 hosts、缓存和上游
   ├─ 由 Mihomo/OpenClash 核心 DNS 处理 → 可能使用 hosts、fake-IP 或独立 DNS 服务器
   └─ 由 sing-box/Xray 内置解析器处理 → 可能绕过系统 Hosts
```

### 6.1 OpenWrt 25.12 ujail 与 `/etc/hosts` 旧 inode

OpenWrt 25.12 的 dnsmasq 可能运行在 ujail 中。若 jail 对 `/etc/hosts` 做的是**单文件绑定**，CFI 用临时文件加 `mv` 原子替换 `/etc/hosts` 后，jail 仍可能持有已删除的旧 inode；此时即使主机上的 `/etc/hosts` 已是新 IP，向 dnsmasq 发送 `SIGHUP` 也可能只重读 jail 内的旧文件，`/proc/<pid>/root/etc/hosts` 与 mountinfo 可看到旧内容或 `/etc/hosts//deleted`。

`3.0.0-r2` 起，在识别到**唯一、受管的 OpenWrt dnsmasq 实例及其已挂载 `conf-dir`** 时：

1. CFI 在该目录写入自己的 `50-cf_ip-hosts-only.conf`，并在 `cf_ip-hosts/hosts` 保存同一份 Hosts 投影。
2. 默认配置下 drop-in 使用 `no-hosts` 停止直接读取可能失效的 `/etc/hosts` 单文件映射，再用 `addn-hosts` 加载目录中的完整投影；如果你原本显式配置了 `no-hosts`，则保留该选择，只投影 CFI 块。
3. `/etc/hosts` 本身仍保留 CFI 托管块并继续更新，供 OpenClash、Mihomo 和其他直接读取该文件的组件使用。
4. **首次安装/启用或 drop-in 丢失时允许一次 dnsmasq 重启**，因为新的 `conf-dir`/`addn-hosts` 指令需要进程重新读取主配置。此后日常优选只原子替换投影并发送 `SIGHUP`，dnsmasq PID 应保持不变。
5. 不修改 `/etc/config/dhcp`，不重启 OpenClash，不改防火墙或 DNS 转发链。重启后 CFI 启动对账会重建 `/tmp` 中丢失的运行时投影；由于 dnsmasq 的 `/tmp` conf-dir 与 drop-in 也会随重启消失，**每次路由器重启后的首次恢复可能需要再加载一次 drop-in 并重启 dnsmasq**，这不属于日常优选重启。若启动时 dnsmasq 尚未生成 conf-dir，CFI 会安排一次有界的延迟重试；无法识别多个 dnsmasq 实例、非标准配置或不可读路径时，会显示未验证/不支持，而不是猜测修改。
6. 关闭 Hosts 或卸载 CFI 时只删除上述 CFI drop-in 与 `cf_ip-hosts/` 数据，并恢复 dnsmasq 原有直接 Hosts 加载方式。仅停止 CFI 定时任务不会删除 Hosts。

如果状态显示 `dnsIntegration=unmanaged/multiple_instances`、投影缺失或 daemon namespace readback 为 `stale`，说明当前环境未满足自动管理条件。此时不要反复重启 dnsmasq；先保留状态并按[故障排查](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Troubleshooting.md)确认实际 DNS 拓扑。

排查时先确认“谁收到了查询”，再检查对应缓存。`nslookup` 只证明它向指定解析器得到了什么答案。代理内部 DNS 缓存、虚拟 IP（fake-IP） 映射、已有长连接、连接池和上游缓存都可能继续使用旧地址。

具体软件的字段和上游依据见 [代理配合](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Proxy-Integration.md)。

## 7. 安全回退

1. 先保留原节点/备用连接和原 Hosts 配置。
2. 只修改你理解的连接域名与解析路径，保留原 TLS SNI、证书验证、端口和传输参数。
3. 更新后分别检查文件、DNS、代理实际连接和授权业务。
4. 异常时先恢复代理原连接配置；需要清理 CFI 映射时，通过 Hosts 页明确删除对应行或全部行并保存。
5. 不要删除不理解的 `hosts-transaction`、preimage 或 refresh 恢复记录，也不要为了“快速恢复”清空整个 `/etc/hosts`。

更多症状见 [排障](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Troubleshooting.md)。

## Hosts 控制卡片与开关

- 顶部卡片右侧是轨道+滑块的滑动开关，只反映**已提交**的 `hosts.enabled`；停用会先弹出确认，取消时不调用 RPC。
- 启用/停用、域名保存、手动同步共用同一写操作互斥：开关请求进行中不能保存或同步，保存进行中也不能切换；不会出现“切换中保存”的竞争。
- 未保存的域名草稿会保留，但不会被开关或状态刷新自动提交或丢弃；卡片时刻区分已保存绑定与当前实际映射。
- 统计口径：**绑定域名**是已保存的有效绑定行；**当前映射记录**是 CFI 托管块中实际 IP—域名记录数，读不到时显示“—”而不是 0；“本地 DNS 检查”保留抽样语义。
- 诊断折叠改名为“检查详情”，仍然只折叠参考信息；冲突、清理失败、状态未知和残留映射警告保持可见。
