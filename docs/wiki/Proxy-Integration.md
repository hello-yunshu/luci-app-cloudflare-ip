> 适用：开发分支 codex/hosts-only-safety-fixes（基线 2ca8252，后续源码可能继续变化）。最新正式 Release v2.7.2-4 可能仍是旧代理模式，安装前请核对 Release 说明与实际界面。

# 与 OpenClash、PassWall、HomeProxy 等代理软件配合

这篇教程说明如何把 CFI 的 Hosts 结果**手工、可回退地**用于代理节点连接域名。代理软件是独立消费者：CFI 不读写节点订阅，不改代理配置，不重启代理核心，也不改写 dnsmasq、MosDNS、OpenClash 或其他 DNS 服务的配置；它只对满足条件的本机 dnsmasq 重载 Hosts，并做有限的 DNS 抽样。

> **没有“所有代理软件均已兼容”的结论。** 不同版本、核心、协议和 DNS 模式可能采用不同解析路径。本文只提供核对方法和有条件的配置建议；未在真实代理组合上逐一实测，不构成兼容性认证，也不保证提速或节点一定可用。

开始前请先阅读 [Hosts 与 DNS](Hosts-and-DNS)，并准备：

- 一个**备用节点**，不要直接修改唯一可用节点；
- 原节点地址、端口、TLS、传输层和 DNS 设置的脱敏备份；
- 路由器与代理软件的管理权限，以及短暂断网、重连代理的心理准备；
- 能查看实际运行配置和日志的方法。不要把完整订阅、UUID、密码、私钥或控制器密钥发到公开 issue。

## 跳到你用的软件

- [OpenClash / Mihomo](#4-openclash--mihomo)
- [PassWall / PassWall2](#5-passwall-与-passwall2)
- [HomeProxy / sing-box](#6-homeproxy-与其他-sing-box-客户端)
- [dnsmasq、MosDNS 和 DNS 缓存](#7-mosdnsdnsmasq-与缓存)
- [怎么确认连接已生效](#8-验证清单与更新后的操作)
- [怎么改回原来的连接](#9-完整回退)

## 1. 先分清四个“域名”

这是全章最重要的一步。改错字段可能导致 TLS 握手失败、伪装 Host 错误，或把别名错误地填进证书名称。

| 概念 | 用途 | 本次怎么处理 |
| --- | --- | --- |
| **真实验证域名** | CFI 对每个候选 IP 发起真实 HTTPS 验证时使用的目标，即 `main.validation_domains` | 填你有权使用、真实可访问的 HTTPS 域名，例如 `<你实际使用的有效 HTTPS 域名>`。它决定候选资格，不是 Hosts 别名，也不从节点配置自动读取 |
| **节点连接域名 / `server` / `address`** | 代理核心实际解析并连接的节点服务器名称 | 只有这里改成 CFI 管理的名称，且实际解析器尊重该映射，Hosts 才可能影响节点底层连接 |
| **TLS SNI / `servername` / `tls_sni`** | TLS 握手中的服务器名称指示，参与证书和服务端配置匹配 | 原则上保留原值，**不要把 Hosts 别名盲目填入 SNI**。原为空时还要核对核心是否会回退使用 `server`，因为修改 `server` 可能间接改变 SNI |
| **Hosts 别名** | `/etc/hosts` 或核心 hosts 映射的查找键，例如 `cf-a.home.arpa` | 只作为本地地址映射名称，不必等于验证域名或 SNI。每个别名从同一共享合格结果池请求自己的 N 个地址 |

另外，以下字段也不要一概而论：

- HTTP `Host`、WebSocket `Host`、gRPC authority、XHTTP/HTTPUpgrade 等字段，只有原配置本身需要某个固定值时才保持原值；不要把 SNI 机械复制到所有字段。
- `port`、UUID/密码、加密方式、传输协议、ALPN、REALITY 参数、证书固定等保持原样。
- 不要为了让连接成功而新增“跳过证书验证 / allow insecure”。本次操作不要求关闭 TLS 验证；原有安全设置也不应在排障时顺手放宽。
- CFI 的 HTTPS 验证通过，只说明该 IP 对**真实验证目标**满足探测条件，不等于代理协议握手、账号权限或节点业务质量一定正常。

### 直接 IP 与 Hosts 无关

如果原节点 `server` 已经是 `192.0.2.10` 这类 IP 字面量（仅为文档示例，不可用作节点或测速目标），域名 Hosts 对它完全不起作用。若希望由 CFI Hosts 管理连接地址，而不是手工把 `server` 改成某个优选 IP，就需显式把 `server` 改为域名，并满足以下任一方式：

1. **优先测试专用别名**：如 `cf-a.home.arpa`，由 CFI 管理其映射；原 SNI、HTTP Host 等保持正确值。
2. 使用节点原有域名：只有在该名称没有外部 Hosts 冲突、你理解共享影响，并且代理解析链确实查询 CFI 映射时才可行。CFI 不会覆盖托管块之外的同名条目。

改 `server` 不只是改 DNS，也可能改变核心自动推导的 SNI、Host 或路由匹配。无法确认这些派生行为时，先停止，不要用生产节点试错。

## 2. 推荐操作顺序：原连接 → 新连接 → 只读检查 → 验证

### 第一步：记录原连接方式

在代理软件中复制一份备用节点，并记录原配置：

```text
原 server/address：<原节点域名或 IP>
原端口与协议：保持不变，不在文档中记录凭据
原 TLS SNI/servername：<原值；若为空，记录“空”并核对核心默认行为>
原传输层 Host/authority：<原值；若为空，记录“空”>
节点专用 DNS / 域名策略：<原界面值或“未单独设置”>
客户端 DNS 模式：<例如 dnsmasq 转发、直连核心、MosDNS、fake-ip；未知就写未知>
```

同时确认代理核心名称和版本，例如 Mihomo、Xray、sing-box，以及 LuCI 插件版本。只看“OpenClash”或“PassWall”这个外壳名称不足以判断解析行为。

### 第二步：建立 CFI 映射

1. 在 CFI 基本设置中填好真实验证域名，并完成一次可信优选。
2. 在 Hosts 页添加测试别名，例如 `cf-a.home.arpa`，先请求 **1 个 IP**；确认 Hosts 已写入且没有外部冲突。
3. 如需多个别名，理解它们都来自同一共享结果池：甲请求 1、乙请求 2，不会创建两个独立测速任务或负载均衡器。
4. 保存配置与“同步当前优选结果”不是一回事；手动同步只应用当前可信结果，不会启动测速。等待新结果时，旧映射通常继续保留，不会被静默扩写成新地址。

### 第三步：只修改备用节点的连接地址

将备用节点的 `server/address` 从原值改为 `cf-a.home.arpa`。按下表核对：

| 项目 | 建议 |
| --- | --- |
| `server/address` | 仅备用节点改为 `cf-a.home.arpa` |
| TLS `servername/SNI` | 原值需要保留时，显式保持原值；原为空且会随 `server` 改变时，按实际核心文档处理 |
| 证书校验、指纹、REALITY 等 | 不改变，不关闭验证 |
| HTTP/WS/gRPC/XHTTP 等 Host 或 authority | 仅保留原协议和服务端要求的值，不统一替换为别名 |
| 端口、账号、传输与加密参数 | 不变 |
| 代理 DNS | 先不做“大改”；根据后文对应软件章节核对节点解析器 |

保存并应用代理配置属于代理软件自己的操作，可能重连现有会话；CFI 不会替你执行。

### 第四步：理解新的解析链

```text
节点 server = cf-a.home.arpa
        │
        ▼
代理核心的“节点域名解析”路径
        │
        ├─ 核心静态 hosts / 顶层 hosts
        ├─ 系统 /etc/hosts（需该版本支持并启用）
        ├─ 节点专用 DNS、proxy-server-nameserver、domain_resolver
        └─ dnsmasq / MosDNS / 其他上游 DNS
        │
        ▼
底层实际连接 IP ──► 原端口、原代理协议、原 TLS SNI 与传输参数

客户端查询网站域名是另一条路径：
LAN 客户端 → dnsmasq / MosDNS / 代理核心 / 外部 DoH … → 真实 IP 或 fake-IP
```

这两条路径可能相交，也可能完全独立。`nslookup` 查到了别名，不代表代理核心的节点解析器使用同一结果；客户端拿到 fake-IP，也不等于节点 `server` 被解析成了 fake-IP。

| 检查层 | 要回答的问题 | 能证明什么 |
| --- | --- | --- |
| CFI 托管块 | `/etc/hosts` 中是否确实有该别名和期望地址 | 只证明文件写入及读回 |
| 指定 DNS 查询 | 被查询的解析器对 A/AAAA 返回什么 | 只证明该次、该服务器、该类型的查询 |
| 核心节点解析 | 节点出站使用哪个解析器、是否命中 hosts、连接哪个 IP | 才接近“节点是否采用新映射” |
| TLS/业务连接 | SNI、证书、协议握手和授权请求是否成功 | 证明该次实际业务可用，不证明所有客户端都生效 |

## 3. 只读检查命令

以下命令优先在 OpenWrt 路由器上执行。不同固件的 BusyBox、`nslookup`、`ss`、`dig` 和日志工具可能不同；不存在的命令不要通过盲目安装一堆软件来替代判断。

### 3.1 查看 CFI 实际托管块

```sh
sed -n '/# BEGIN CFI MANAGED HOSTS/,/# END CFI MANAGED HOSTS/p' /etc/hosts
```

也可以在 CFI 的 Hosts 页查看“当前 CFI 托管映射”。分享输出前遮蔽实际 IP。若显示“映射状态未知”，不要把它当成空列表，也不要删除 CFI journal 或恢复文件。

### 3.2 查询你明确指定的 DNS 服务器

若确认本机 dnsmasq 监听在 `127.0.0.1:53`，可执行：

```sh
nslookup -type=A cf-a.home.arpa 127.0.0.1
nslookup -type=AAAA cf-a.home.arpa 127.0.0.1
```

没有 IPv6 映射时，AAAA 查询无结果并不异常。若 DNS 不是本机 53，或查询被重定向到代理核心，上述命令不能代表真实链路。

如已安装支持指定端口的 `dig`，可查询实际 DNS 端口；先把 `DNS_PORT` 替换为你确认过的监听端口：

```sh
DNS_PORT=5333  # 仅为示例，请改成实际端口
dig +time=2 +tries=1 @127.0.0.1 -p "$DNS_PORT" A cf-a.home.arpa
```

**`nslookup` 只证明你指定的那台 DNS 如何回答，不证明 libc、Go 解析器、代理核心、浏览器或其他客户端也使用它。** 多地址返回顺序、轮询和故障切换由具体实现决定，CFI 不承诺顺序或负载均衡。

### 3.3 查看 dnsmasq 进程参数（只读）

```sh
pidof dnsmasq
for p in $(pidof dnsmasq); do
  tr '\0' ' ' <"/proc/$p/cmdline"
  echo
done
```

输出用于识别 `--no-hosts`、`--addn-hosts`、配置文件和 ujail 包装。不要直接向不明 PID 发送信号，也不要重启整个路由器。

CFI 当前实现只自动识别并重载满足条件的单个本机 dnsmasq：排除 `--no-hosts`，检查可读配置中的 `no-hosts`，然后向真实 dnsmasq 进程发送 `SIGHUP`。它不接管 MosDNS、OpenClash 或其他 DNS 缓存。

CFI 的“本地 DNS 抽样通过”也有范围：依赖 `/etc/resolv.conf` 首选服务器为回环地址、`nslookup` 可用等条件；默认最多抽样 8 个有实际映射的域名，并分别比较存在的 A/AAAA 期望。它不是每个域名、每个客户端、每个代理核心的全量验证。旧映射的抽样结果会在映射变化后失效。

### 3.4 查看监听与日志（可选）

```sh
cat /etc/resolv.conf
```

如已安装 `ss`：

```sh
ss -lntup
```

端口只能作为线索。例如 dnsmasq、Mihomo、HomeProxy/sing-box 的 DNS 端口可能被固件或插件修改，不能仅凭网上教程认定某个端口一定属于谁。

随后查看代理核心自己的解析/出站连接日志。临时调试日志可能包含域名和地址，分享前必须脱敏；检查完按代理软件的官方方法恢复原日志级别。

## 4. OpenClash / Mihomo

### 4.1 先确认核心与运行配置

本文核对的上游边界：

- Mihomo 文档站为滚动文档；源码行为以 **v1.19.34**（2026-11-11 发布）为核对样本。
- OpenClash 以 **v0.48.002** 及对应源码快照为样本；你的插件、Mihomo 或 Smart 核心可能不同。
- OpenClash 是 LuCI 管理外壳，不代表所有菜单、覆写模块和核心字段在你的版本中都相同。

在实际生成的配置中查找 `proxies[].server`、`dns`、顶层 `hosts`、`proxy-server-nameserver` 和 `nameserver-policy`，不要只看订阅原文或某个临时 YAML。

### 4.2 `use-hosts` 与 `use-system-hosts` 不是一回事

依据当前 Mihomo 文档和 v1.19.34 源码：

| 配置 | 核对结果 |
| --- | --- |
| 顶层 `hosts:` | Mihomo 自己的域名到 IP/域名映射，支持通配符；它不是 CFI 写入的 `/etc/hosts` 托管块，也不会随 CFI 自动更新 |
| `dns.use-hosts` | 控制是否由 Mihomo DNS 回应配置中的顶层 `hosts`；当前文档和 v1.19.34 默认值为 `true`。不要把它理解为“读取系统 `/etc/hosts`”的总开关 |
| `dns.use-system-hosts` | 控制主机查找是否额外查询系统 hosts；当前文档和 v1.19.34 默认值为 `true`。源码中还存在 `DISABLE_SYSTEM_HOSTS` 环境变量开关，因此不能只看 YAML 就宣称必然生效 |
| `dns.proxy-server-nameserver` | 仅用于解析代理节点域名；为空时按 `nameserver-policy`、`nameserver`、`fallback` 等配置处理。`proxy-server-nameserver-policy` 又只在前者非空时生效 |

v1.19.34 的公共主机查找路径会先搜索 `DefaultHosts`，节点出站使用独立选择的 `ProxyServerHostResolver`。因此，在该版本且 `use-system-hosts: true`、未被环境变量禁用时，节点 `server` 查找可以使用系统 hosts；`proxy-server-nameserver` 是 hosts 未命中后的上游路径，不能简单理解为“填了公共 DNS 就一定绕过 hosts”。

但这不是所有版本、Smart 核心或 OpenClash 补丁的统一保证。若实际核心行为不同，以该版本源码和连接日志为准。

### 4.3 最小配置建议与覆盖风险

如果核对后确认需要显式启用系统 hosts，只需在 Mihomo 的 `dns:` 段保留：

```yaml
dns:
  use-system-hosts: true
```

**不要把这段当成可覆盖整份配置的万能片段。** 它不要求你同时开启 `use-hosts`，也不保证 OpenClash 的生成器会保留手改值。应通过你所用 OpenClash 版本提供的覆写/自定义配置机制操作，并在应用后重新检查实际运行 YAML。订阅更新、配置切换或 OpenClash 覆写重建可能覆盖直接修改的生成文件。

如果改用顶层 `hosts:`，就必须自行维护其中的地址；复制一次 CFI 当前 IP 后，它不会在 CFI 下次优选时自动更新。因此本教程优先使用系统 `/etc/hosts` 中的专用别名，而不是手工复制易过期的 IP。

### 4.4 fake-IP、缓存与 SNI

- fake-IP 主要影响交给 Mihomo DNS 的客户端查询。节点核心解析自己的 `server` 时，不一定经过同一个 fake-IP 应答流程。
- 如果客户端访问的**目标网站域名**被分配 fake-IP，`nslookup` 看不到 CFI 的真实地址并不奇怪。只有在你明确需要让该域名获得真实 IP 时，才按当前版本官方方法调整 `fake-ip-filter`；这会同时改变路由和 DNS 行为，不是节点 Hosts 教程的必做步骤。
- `profile.store-fake-ip`、DNS 缓存、既有连接、连接池和上游 TTL 都可能让旧映射继续存在。若 OpenClash 界面提供清理 DNS/Fake-IP 缓存功能，先阅读该版本说明并理解影响，再自行操作；不要无差别重启路由器。
- Mihomo 的 VMess/VLESS 等协议使用 `servername`，通用 TLS 文档还描述 `sni/servername`。文档明确说明部分字段为空时会使用 `server`，所以把 `server` 改成 `cf-a.home.arpa` 前，必须确认原 SNI 是否会被连带改变。

官方参考：[Mihomo DNS](https://wiki.metacubex.one/config/dns/)、[顶层 hosts](https://wiki.metacubex.one/config/dns/hosts/)、[代理通用字段](https://wiki.metacubex.one/config/proxies/)、[TLS 字段](https://wiki.metacubex.one/config/proxies/tls/)、[VLESS 字段](https://wiki.metacubex.one/config/proxies/vless/)、[Mihomo v1.19.34](https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.34)、[该版本主机查找源码](https://github.com/MetaCubeX/mihomo/blob/v1.19.34/component/resolver/host.go)、[OpenClash v0.48.002](https://github.com/vernesong/OpenClash/tree/v0.48.002)；访问日期均为 **2026-12-12**。

## 5. PassWall 与 PassWall2

PassWall 和 PassWall2 是两个独立项目，不能把其中一个的界面或生成配置直接套到另一个。它们又可使用 Xray、sing-box 等不同核心，协议专属字段更多。

本文核对了两者 **26.12.1-1** 标签及 2026-12 月 main 源码：

- Xray 节点类型中可见 `address`（支持域名）、`tls_serverName`（SNI Domain）、`domain_resolver`（节点地址为域名时使用的 DNS）、`domain_resolver_dns` / `domain_resolver_dns_https` 和 `domain_strategy`。
- 这些字段是否显示，取决于节点协议、核心类型、版本和依赖；sing-box 节点不能照搬 Xray 的字段名。
- PassWall 的该标签 Xray DNS 生成代码中可见 `useSystemHosts = true`；PassWall2 对应基础 DNS 片段没有看到同样的默认值。即使存在该默认值，也不能据此推断所有协议、所有核心或节点专用解析器都一定使用 `/etc/hosts`。

### 实际操作

1. 复制备用节点，在“节点地址 / Address”中填写 `cf-a.home.arpa`。
2. 找到该节点的 TLS SNI 与“域名 DNS 解析 / Domain DNS Resolve”等设置。名称以你的版本为准；找不到时不要认定它不存在，也不要凭其他版本截图乱填。
3. 查看应用后生成的核心配置，重点核对：
   - 节点出站的 `address/server`、`serverName` 或 sing-box 的 `server_name`；
   - Xray 的 `dns.hosts`、`dns.useSystemHosts`、`dns.servers`，以及节点/`sockopt` 相关域名解析设置；
   - sing-box 的 `dns.servers`、DNS 规则和出站 `domain_resolver`。
4. 如果节点显式使用 UDP/TCP/DoH 等独立 DNS，不能用路由器对 dnsmasq 的查询代替节点解析证据。是否先经过核心 hosts，由该核心版本和生成配置决定。
5. 若 PassWall/PassWall2 自己接管 dnsmasq、DNS 转发或 fake DNS，客户端查询链还可能再变一层。CFI 不会修改这些设置，也不会替你同步其中的静态 hosts。

Xray 官方 DNS 文档说明：内置 DNS 会先检查 `hosts`，未命中再查询 DNS 服务器；`useSystemHosts` 用于把系统 hosts 附加到内置 DNS 的 hosts；`localhost` 则表示使用本机预设 DNS，并不等于“所有查询都由 Xray 内置 DNS 处理”。其缓存、乐观缓存和 `queryStrategy` 也会影响结果。Xray 文档是滚动资料，不代表 PassWall 捆绑的具体 Xray 版本，务必同时查看实际核心版本。

官方源码与文档：[PassWall Xray 节点字段](https://github.com/Openwrt-Passwall/openwrt-passwall/blob/26.12.1-1/luci-app-passwall/luasrc/model/cbi/passwall/client/type/2_xray.lua)、[PassWall Xray DNS 生成](https://github.com/Openwrt-Passwall/openwrt-passwall/blob/26.12.1-1/luci-app-passwall/luasrc/passwall/util_xray.lua)、[PassWall2 Xray 节点字段](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/26.12.1-1/luci-app-passwall2/luasrc/model/cbi/passwall2/client/type/2_xray.lua)、[PassWall2 Xray DNS 生成](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/26.12.1-1/luci-app-passwall2/luasrc/passwall2/util_xray.lua)、[Xray DNS](https://xtls.github.io/config/dns.html)、[Xray 传输配置](https://xtls.github.io/config/transport.html)；访问日期 **2026-12-12**。

## 6. HomeProxy 与其他 sing-box 客户端

### 6.1 HomeProxy 不能直接推定已读取 CFI Hosts

HomeProxy 是 ImmortalWrt 生态中的 sing-box 管理界面，版本随软件源和固件变化。本文核对了其 master 提交 `fadaa676104f`（2026-10-02）：

- 节点界面有 `address`、`tls_sni`、`tls_insecure` 等字段；
- 配置生成脚本包含 `default-dns`（所核对默认路径为上游 UDP DNS）、`system-dns`（`type: local`）、DNS 规则和路由默认域名解析器；
- 该快照**没有默认加入 `type: hosts` 的 DNS 服务**。

`system-dns` 这个名字不等于“显式 hosts 解析已启用”。sing-box 的 `local` 服务器使用本地/系统解析机制，在不同平台和实现上可能经过 Go 或系统接口；不能仅凭名称保证读取 `/etc/hosts`。同样，HomeProxy 界面是否能添加 hosts 类型服务器、是否能给单个节点指定 resolver，取决于你的版本，不能根据本文虚构固定菜单。

先记录：

```sh
# 按实际包管理器二选一，不要同时混用：
opkg status luci-app-homeproxy 2>/dev/null
apk info -v luci-app-homeproxy 2>/dev/null
sing-box version
```

若 `sing-box` 不在 PATH，使用 HomeProxy 实际核心路径或在 LuCI 状态页核对版本。

### 6.2 sing-box 需要“hosts 服务 + 被解析路径选中”

sing-box 自 **1.12.0** 起提供 `type: hosts` DNS 服务：

- `path` 默认包含 `/etc/hosts`，也可列出其他 hosts 文件；
- `predefined` 可定义核心自己的静态映射；
- 仅添加 hosts 服务还不够，DNS 规则、`final` 或出站/端点的 `domain_resolver` 必须实际选中它；
- 自 1.12 起，旧 DNS 服务器格式和出站域名策略经历迁移；1.14 又调整了 `domain_resolver`、缓存等行为。旧教程中的 `address: local`、`domain_strategy` 或 DNS 出站规则不能不加版本判断地复制。

官方“Use hosts if available”示例在 1.14 前后使用不同规则字段：1.14.0 标签页使用 `preferred_by: "hosts"`，较早示例使用 `ip_accept_any`。应直接照你实际核心版本的官方示例理解，而不是把两种字段混用。

一个 hosts 服务声明本身类似：

```json
{
  "type": "hosts",
  "tag": "cfi-hosts",
  "path": ["/etc/hosts"]
}
```

这**不是完整配置**。不要把全局 `final` 改成只有 hosts，否则其他域名可能无法递归解析。更稳妥的方向是：仅让测试节点的 `server` 域名通过官方推荐的“hosts 优先、未命中继续正常解析”规则，或在充分理解后果时给该出站指定合适的 `domain_resolver`。节点域名之外的全局 DNS 不应被一起改坏。

如果 HomeProxy 图形界面不支持这些字段，不要直接改订阅生成的临时文件并误以为升级后仍会保留。是否自行维护 sing-box 覆盖配置、如何与 HomeProxy 的生成流程共存，需要你按该版本能力决定；CFI 不提供这种集成，也不会在 HomeProxy 更新后替你修复。

官方参考：[sing-box Hosts 服务](https://sing-box.sagernet.org/configuration/dns/server/hosts/)、[DNS 总览与缓存](https://sing-box.sagernet.org/configuration/dns/)、[Local DNS](https://sing-box.sagernet.org/configuration/dns/server/local/)、[出站 Dial Fields / domain_resolver](https://sing-box.sagernet.org/configuration/shared/dial/)、[版本迁移](https://sing-box.sagernet.org/migration/)、[HomeProxy 节点源码](https://github.com/immortalwrt/homeproxy/blob/fadaa676104f/htdocs/luci-static/resources/view/homeproxy/node.js)、[HomeProxy 配置生成源码](https://github.com/immortalwrt/homeproxy/blob/fadaa676104f/root/etc/homeproxy/scripts/generate_client.uc)；访问日期 **2026-12-12**。

### 6.3 其他 Xray/sing-box 类客户端

同样按三层核对：

1. 节点 `server` 是域名还是 IP；
2. 节点出站使用哪个域名解析器，是否配置 `domain_resolver`、`sockopt.domainStrategy` 或类似字段；
3. 核心是否启用自己的 hosts、系统 hosts，或只把查询转发给上游。

桌面/手机客户端还可能有系统 DNS、浏览器安全 DNS、VPN/TUN 和内置 DNS 缓存。路由器 `/etc/hosts` 通常不会自动被远端设备上的代理核心读取；不要把本教程直接套用到所有设备。

## 7. MosDNS、dnsmasq 与缓存

### 7.1 dnsmasq 读取系统 Hosts，但可被禁用或转发链绕过

dnsmasq 默认加载 `/etc/hosts`，也可用 `--addn-hosts` 读取额外文件；`--no-hosts` 会禁止读取默认 `/etc/hosts`。来自 hosts 的本地应答默认 TTL 为 0，通常可避免客户端长期缓存，但这不是所有下游缓存的保证。

常见路径：

- **客户端 → dnsmasq**：若 dnsmasq 未禁用 hosts，它通常能直接回答 CFI 别名，不必转发给 MosDNS 或上游。
- **客户端 → dnsmasq → MosDNS → 上游**：dnsmasq 若已在本地命中 hosts，通常无需把该别名转发；是否如此仍取决于实际配置和查询类型。
- **客户端 → MosDNS，或防火墙把 DNS 直接重定向到 MosDNS/代理核心**：可能完全绕过 dnsmasq 和 `/etc/hosts`。
- **代理核心自己解析节点域名**：可能根本不经过上述 DNS 服务。

因此，“dnsmasq 能查到”与“MosDNS 能查到”“代理核心会使用”必须分别验证。

### 7.2 MosDNS 的 hosts 插件不是系统 Hosts 同步器

MosDNS v5 的 `hosts` 插件可通过 `entries` 或 `files` 加载静态映射，但官方明确提示：**该插件使用的格式与普通 Linux/Windows hosts 文件不同**。它也不会因为 CFI 写了 `/etc/hosts` 就自动获得同一份映射；文件在插件启动/加载时读取，更新后如何重载取决于你的 MosDNS 包和配置管理方式。不要直接把 CFI 托管块复制进 MosDNS 并期待可用。

MosDNS 的 `cache` 插件会缓存 DNS 应答，`lazy_cache_ttl` 还可能在过期后先返回旧应答并后台刷新；`dump_file` 可在重启时载入缓存。`forward` 则把请求发给配置的上游。若缓存或转发位于 hosts 规则之前，或者请求根本没有进入包含 hosts 的 sequence，结果都可能仍是旧地址或上游答案。检查你的配置顺序、缓存标签和上游，不要一上来清空全部缓存。

官方参考：[dnsmasq man page](https://thekelleys.org.uk/dnsmasq/docs/dnsmasq-man.html)（页面更新于 2025-02-05）、[MosDNS v5 可执行插件：cache/hosts/forward](https://irine-sistiana.gitbook.io/mosdns-wiki/mosdns-v5/ru-he-pei-zhi-mosdns/ke-zhi-xing-cha-jian)、[MosDNS 仓库 v5.3.4](https://github.com/IrineSistiana/mosdns/tree/v5.3.4)；访问日期 **2026-12-12**。MosDNS 的 OpenWrt 打包版本、启动脚本和重载方式不在上述上游通用文档保证范围内。

### 7.3 为什么更新后仍是旧 IP

即使 `/etc/hosts` 已更新，以下对象仍可能暂时保留旧地址：

- 代理核心自己的 DNS 缓存或 fake-IP 映射；
- MosDNS、dnsmasq、上游 DNS 或客户端缓存；
- 浏览器安全 DNS、系统解析器和连接池，以及已有 TCP/TLS/HTTP/2/WebSocket/gRPC 连接和代理会话；
- 节点 IP 切换后尚未重建的底层连接。

处理顺序应是：先确认当前托管块，再查实际解析器，再查核心日志和现有连接。确需清缓存或重连时，只使用对应软件的官方/界面方法，并理解会影响哪些设备；不要无差别重启路由器、删除整个 DNS 配置或清除不明数据。

## 8. 验证清单与更新后的操作

### 首次验证

按顺序勾选：

- [ ] 备用节点的 `server` 是 `cf-a.home.arpa`，不是误填的 SNI 或验证域名。
- [ ] 原 TLS SNI、证书校验、端口、协议和传输 Host 已逐项核对；没有关闭 TLS 验证。
- [ ] CFI 托管块中存在该别名，数量、地址族和冲突状态符合预期。
- [ ] 对**实际会被使用的解析器**完成 A/AAAA 查询，而不是只查了任意一台 DNS。
- [ ] 代理核心日志显示节点域名解析命中预期路径，底层连接地址与当前映射相符；若日志不显示地址，不要编造结论。
- [ ] 发起一次你授权的普通连接和节点测试，TLS/证书、协议与业务均正常。
- [ ] 记录的是“哪条路径、哪个核心版本、什么模式下验证通过”，而不是“所有代理均兼容”。

### 下一次 CFI 更新后

1. 在 CFI 页确认产生了新的可信结果，Hosts 状态为已写入、部分应用、冲突或等待中的哪一种。
2. 重新读取托管块；不要只看“最近操作时间”。
3. 如有 DNS 警告，区分“文件已写入”“本地抽样不一致/未验证”“客户端未生效”。
4. 让代理建立新连接，必要时按代理软件自己的方式处理其缓存或旧会话。
5. 若订阅或代理覆写刚更新，重新检查自定义 DNS、hosts、fake-IP-filter 和节点 `server` 是否被重建。

别名不变时，通常不需要每次修改节点字段；但核心和现有连接是否立即采用新 IP 是另一回事。若 CFI 没有获得新的兼容结果，旧映射会保留，这不代表新一轮测速成功。

## 9. 完整回退

1. **恢复节点地址**：在代理软件中把备用节点的 `server/address` 改回备份中的原域名或 IP，其他字段保持原值，然后按该软件流程应用。
2. **撤销本次代理侧改动**：恢复原节点 DNS、`domain_resolver`、`proxy-server-nameserver`、fake-IP-filter 或覆写项；只撤销你自己改过的内容。
3. **移除 CFI 测试别名**：在 CFI Hosts 页删除 `cf-a.home.arpa` 所在行并保存。明确删除全部行只清理 CFI 托管块；在基本设置中关闭 Hosts 并保存，也会按当前实现处理 CFI 自有映射。
4. **检查外部条目**：若存在 CFI 块之外的同名 hosts 记录，它不是 CFI 写入的，不要删除不明行；由其配置所有者处理。
5. **重新建立授权测试连接**：确认原节点恢复。不要把重启路由器或清空所有缓存当作默认回退步骤。
6. 若出现“回滚未确认”“映射状态未知”、托管块标记损坏或恢复 journal 冲突，停止反复保存和手工删除，转到 [排障](Troubleshooting) 与升级恢复文档，先保护现场。

## 10. 测量路径干预与代理使用的关系

CFI 的候选探测会用 `curl --resolve` 把验证域名固定到候选 IP，并清除常见 HTTP(S)_PROXY 环境变量、使用 `--noproxy '*'`，同时仍进行正常 TLS 证书与目标验证。它会检查观测到的 `remote_ip` 是否与固定候选一致，也会对有限的本机 OUTPUT 443 REDIRECT/DNAT 迹象做候选范围相关的只读检查。

但这不是万能识别器：

- 透明代理、TPROXY、策略路由、NAT、IPv6 路径、命名地址集合和未知防火墙规则都可能无法完整判定；
- 没发现规则或缺少 `remote_ip`，**不等于已经证明直连**；
- CFI 的测量目标是路由器发起的、到 Cloudflare 候选和真实验证域名的 HTTPS 请求，不是你通过某个代理节点访问业务网站的完整链路；
- CFI 的 `remote_ip` 证据也不能代替代理节点日志中的 `server` 解析地址。

发现明确干预或必需证据无效时，本轮不会把它当成普通质量失败继续发布新排名、训练数据或 Hosts 映射；Reuse 验证遇到阻断也不会继续回退 CFST。通常会保留上一份可信结果和映射，但如果页面同时报告应用失败、回滚失败或状态未知，应以实际状态为准。

你可以在自己拥有或获授权的网络中检查透明代理、策略路由、防火墙和 DNS 重定向，确认测量流量是否符合预期。CFI 不会自动停掉代理、修改防火墙、添加旁路或绕过组织的安全控制。无法确认测量环境时，不要把测速结果当作直连质量证据，也不要为了跑分关闭安全控制。

## 11. 版本与资料边界

以上官方链接的访问日期均为 **2026-12-12**。Mihomo、sing-box、Xray、OpenClash、PassWall/PassWall2、HomeProxy 和 MosDNS 都可能继续变化：

- 滚动文档不一定对应实际二进制；插件字段取决于版本、协议和核心，HomeProxy 必须记录本机包版本，sing-box 1.12/1.14 等迁移也可能使旧示例失效；
- fake-IP、缓存、节点专用解析器和系统 hosts 的优先级由实际配置共同决定。

本文没有操作真实代理账户、订阅或节点，也没有对上述组合作实机兼容测试。若界面或生成配置与本文不同，以对应版本官方源码、文档和日志为准；无法核实时保留原状，并到 [排障](Troubleshooting) 收集脱敏证据。

继续阅读：[快速开始](Getting-Started) · [Hosts 与 DNS](Hosts-and-DNS) · [排障](Troubleshooting)。
