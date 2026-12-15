# 让代理节点使用优选 IP

适用于 3.0.0 Hosts Only（含 `3.0.0-r2`）。请先完成[第一次测速](Getting-Started)，并保留一个已经能正常连接的节点。本例只适用于**原节点本身就通过 Cloudflare 接入**，并且能用优选 IP 到达同一项服务的情况。2.x 及更早的 PassWall/OpenClash 自动节点写入教程只适用于对应历史版本；CFI 3.x 不会自动修改这些客户端。

## 先看懂它怎么生效

路由器上有一张本地域名表，文件名是 `/etc/hosts`。CFI 可以在里面写一条对应关系，例如 **`cf-a.home.arpa` → `192.0.2.20`**。代理在打开新连接时查询 `cf-a.home.arpa`，如果它读到了这条记录，就会连接到该 IP。建立连接后，TLS 仍使用原来的服务域名来匹配证书。

```text
CFI 测速并验证 → 将优选 IP 写入本地域名表
                                      ↓
代理的备用节点 → 查询 cf-a.home.arpa → 拿到优选 IP → 发起连接
```

这里的 IP 和原节点域名都是演示值。操作时使用你自己的配置，优选 IP 由 CFI 写入。

| 你要填写的地方 | 本例如何填写 |
| --- | --- |
| CFI 设置里的 **验证域名** | 填你实际使用且可以通过 HTTPS 访问的 Cloudflare 站点域名。CFI 用它检查候选 IP。 |
| CFI 的 **Hosts** 页面 | 添加本地名称 `cf-a.home.arpa`，IP 数量填 **1**。 |
| 代理软件里备用节点的 **服务器地址** | 把示例中的原地址 `node.example.com` 改为 `cf-a.home.arpa`。代码配置中这个字段常叫 `server` 或 `address`。 |
| 备用节点的 **TLS 服务器名称** | 示例原值是 `node.example.com`，测试时仍用这个值。界面也可能叫 **SNI**。实际使用时保留你原来的值。 |

如果原节点的 TLS 服务器名称留空，代理可能默认使用原服务器地址。先确认原连接实际使用哪个名称，再决定是否显式填回。无法确认时，先保留原配置。端口、账号、证书校验、WebSocket 的主机名等沿用原节点配置。

## 跟着做一次

1. 在 **Hosts** 页顶部的 Hosts 映射卡片启用 Hosts，再在同一页添加 `cf-a.home.arpa`，数量填 **1**，保存后查看实际映射。已有测速结果时，也可以在 **手动同步** 中点击 **同步当前优选结果**。停用 Hosts 只会移除 CFI 托管的映射，域名配置会保留。 [绑定操作详解](Hosts-and-DNS#第一次绑定)
2. 在代理软件中复制原节点，命名为 **优选测试**。按下面对应软件的例子改这份副本。先保留原节点供随时切回。
3. 选中 **优选测试**，发起一次新连接。在代理软件的日志或连接详情里找**连接节点的 IP**，和 CFI 页面显示的映射对照。网页能打开、路由器能查到别名，分别只能说明业务可访问、这次名称查询成功。还要确认软件确实选了测试节点，以及连接节点用的 IP 与 CFI 一致。

## 按你用的软件修改

### OpenClash 示例

在 OpenClash 使用的配置里复制一个正常节点。若原节点的 TLS 服务器名称已经明确写在 `servername`，保留它。下面仅展示要对照的两行，其他节点配置照旧。

| 字段 | 原节点示例 | 优选测试节点 |
| --- | --- | --- |
| `server` | `node.example.com` | `cf-a.home.arpa` |
| `servername`（如原协议使用此字段） | `node.example.com` | `node.example.com` |

如果用的是支持系统 Hosts 查找的 Mihomo 核心，在**实际生效配置**的 `dns:` 下检查 `use-system-hosts: true`。如需修改，用当前 OpenClash 版本支持的覆写方式，只改这一项。应用后，在控制面板选择 **优选测试**，再检查新连接。 [OpenClash 与 Mihomo 技术说明](#4-openclash--mihomo)

### PassWall 和 PassWall2 示例

在节点列表保存一份名为 **优选测试** 的副本。把副本的**节点地址**从原地址改为 `cf-a.home.arpa`。如果原来的 TLS 服务器名称为 `node.example.com`，副本也用这个值。保存后，选用该副本测试。

如果界面有**节点域名解析**之类的设置，先保留原设置做一次测试。若路由器能查到别名、测试节点却报域名解析失败，检查该节点是否通过独立 DNS 查询。公网 DNS 通常查不到路由器自己设置的本地名称。请按当前版本的说明核对节点的解析方式，测试失败就切回原节点。 [PassWall 与 PassWall2 技术说明](#5-passwall-与-passwall2)

### HomeProxy 示例

在节点页面复制原节点，把测试副本的**地址**改成 `cf-a.home.arpa`，TLS 服务器名称沿用原值。先检查你用的版本是否支持让**该节点**通过能读取路由器 Hosts 的方式查询地址，再选择测试副本并发起新连接。如果界面无法指定节点的查询方式，而且测试时无法解析别名，切回原节点。3.x CFI 写入这条映射后，HomeProxy 仍需要自己的核心读取它。 [HomeProxy 与 sing-box 技术说明](#6-homeproxy-与其他-sing-box-客户端)

## 怎么看成功了没有

| 你看到的现象 | 先检查哪里 |
| --- | --- |
| CFI 页面没有显示该别名和 IP | 看 Hosts 页是否提示等待测速结果、同名冲突或应用失败。 |
| CFI 已写入，代理说找不到域名 | 检查代理查询节点域名时使用的 DNS 是否能读到路由器的本地映射。 |
| 日志显示已连到优选 IP，但证书校验失败 | 核对原节点的 TLS 服务器名称是否被别名替换，以及该 IP 是否确实能到达原服务。切回原节点保持可用。 |
| 测试节点能打开网页，日志也显示连接节点的 IP 与 CFI 一致 | 这次新连接已使用优选 IP。以例子来说，日志里连接节点的 IP 应为 `192.0.2.20`。 |
| CFI 下一次换了 IP，代理还在用旧地址 | 例如新映射变为 `192.0.2.21`，节点仍填 `cf-a.home.arpa`。让代理建立新连接，再看是否连到新 IP。还用旧 IP 时检查代理自己的解析缓存和连接复用。 |

任何一步无法确认时，都可以先切回原节点。测试结束后若要撤销，删除测试副本，并在 CFI 的 **Hosts** 页删除该测试绑定后保存。 [更多排障](Troubleshooting) · [完整回退步骤](#9-完整回退)

## 技术参考

以下内容适合需要核对实际配置、域名查询路径或连接日志时查阅。版本、核心和 DNS 设置会影响结果，示例需在自己的环境中验证。

## 3. 只读检查命令

以下命令优先在 OpenWrt 路由器上执行。不同固件的 BusyBox、`nslookup`、`ss`、`dig` 和日志工具可能不同；不存在的命令不要通过盲目安装一堆软件来替代判断。

### 3.1 查看 CFI 实际托管块

```sh
sed -n '/# BEGIN CFI MANAGED HOSTS/,/# END CFI MANAGED HOSTS/p' /etc/hosts
```

也可以在 CFI 的 Hosts 页查看“当前 CFI 托管映射”。分享输出前遮蔽实际 IP。若显示“映射状态未知”，不要把它当成空列表，也不要删除 CFI 恢复记录或恢复文件。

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

CFI 3.0.0-r2 在唯一受管的 OpenWrt dnsmasq `conf-dir` 中使用独立 drop-in 和目录 Hosts 投影，以规避 ujail 对 `/etc/hosts` 的旧 inode 绑定。首次启用可能需要一次 dnsmasq 重启；日常更新向真实 dnsmasq 进程发送 `SIGHUP`，不重启 OpenClash。它不接管 MosDNS、OpenClash 或其他 DNS 缓存，也不保证多个 dnsmasq 实例或非标准配置可被自动管理。详见 [Hosts 与 DNS](Hosts-and-DNS#61-openwrt-2512-ujail-与-etchosts-旧-inode)。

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

### 4.4 虚拟 IP（fake-IP）、缓存与 SNI

- 虚拟 IP（fake-IP） 主要影响交给 Mihomo DNS 的客户端查询。节点核心解析自己的 `server` 时，不一定经过同一个虚拟 IP（fake-IP） 应答流程。
- 如果客户端访问的**目标网站域名**被分配虚拟 IP（fake-IP），`nslookup` 看不到 CFI 的真实地址并不奇怪。只有在你明确需要让该域名获得真实 IP 时，才按当前版本官方方法调整 `fake-ip-filter`；这会同时改变路由和 DNS 行为，不是节点 Hosts 教程的必做步骤。
- `profile.store-fake-ip`、DNS 缓存、既有连接、连接池和上游 TTL 都可能让旧映射继续存在。若 OpenClash 界面提供清理 DNS 或虚拟 IP 缓存功能，先阅读该版本说明并理解影响，再自行操作；不要无差别重启路由器。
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

`system-dns` 这个名字不等于“显式 hosts 解析已启用”。sing-box 的 `local` 服务器使用本地/系统解析机制，在不同平台和实现上可能经过 Go 或系统接口；不能仅凭名称保证读取 `/etc/hosts`。同样，HomeProxy 界面是否能添加 hosts 类型服务器、是否能给单个节点指定解析器，取决于你的版本，不能根据本文虚构固定菜单。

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

官方参考：[dnsmasq 手册](https://thekelleys.org.uk/dnsmasq/docs/dnsmasq-man.html)（页面更新于 2025-02-05）、[MosDNS v5 可执行插件：cache/hosts/forward](https://irine-sistiana.gitbook.io/mosdns-wiki/mosdns-v5/ru-he-pei-zhi-mosdns/ke-zhi-xing-cha-jian)、[MosDNS 仓库 v5.3.4](https://github.com/IrineSistiana/mosdns/tree/v5.3.4)；访问日期 **2026-12-12**。MosDNS 的 OpenWrt 打包版本、启动脚本和重载方式不在上述上游通用文档保证范围内。

### 7.3 为什么更新后仍是旧 IP

即使 `/etc/hosts` 已更新，以下对象仍可能暂时保留旧地址：

- 代理核心自己的 DNS 缓存或虚拟 IP（fake-IP） 映射；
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
3. **移除 CFI 测试别名**：在 CFI Hosts 页删除 `cf-a.home.arpa` 所在行并保存。明确删除全部行只清理 CFI 托管块；在 Hosts 页顶部卡片停用 Hosts 也会移除 CFI 自有映射并保留域名配置。
4. **检查外部条目**：若存在 CFI 块之外的同名 hosts 记录，它不是 CFI 写入的，不要删除不明行；由其配置所有者处理。
5. **重新建立授权测试连接**：确认原节点恢复。不要把重启路由器或清空所有缓存当作默认回退步骤。
6. 若出现“回滚未确认”“映射状态未知”、托管块标记损坏或恢复记录冲突，停止反复保存和手工删除，转到 [排障](Troubleshooting) 与升级恢复文档，先保护现场。

## 10. 测量路径干预与代理使用的关系

CFI 3.1.0 把原来主要面向 OpenClash 的“绕过代理”升级为通用的测量直连层（Measurement Direct Path）。它不接管代理软件，也不修改代理节点；只在测速前判断本机现有网络规则会不会把测量流量带走，并尽量复用规则里已经存在的直连豁免。

### 10.1 直连机制

| 机制 | 含义 | 当前状态 |
| --- | --- | --- |
| Native | 本机 OUTPUT 规则不拦截候选地址的测量流量，使用普通套接字 | 已实现 |
| Identity | 规则要求某个 UID/GID 豁免，测量子进程切换到该身份后执行 | 已实现，身份来自实际规则并二次校验 |
| Mark | 规则只按 socket mark / packet mark 放行 | 可选 `cloudflare-ip-mark-exec` 执行器；仅在规则值、完整防火墙路径、候选路由和两个客户端预检均通过时启用，否则 unsupported |
| Combined | 需要同时满足多个豁免条件 | 仅保留状态，不自动组合 |
| Unsupported | 无法建立可信直连路径 | 停止发布新结果并说明原因 |
| Disabled | 用户关闭“绕过代理” | 使用普通套接字，仍验证 HTTPS 目标 |

测得路径首选 `nft -j list ruleset` 的结构化结果：CFI 跟踪本机 `output` hook 的基础链及其 `jump/goto/return`，结合候选地址范围判断规则是否适用，并识别规则中的 `meta skuid/skgid` 或带掩码的 mark。没有可用的规则清单时，CFI 不会假装已经证明直连，而是以“未验证”状态继续，并在发布前再次检查；只有出现明确的拦截证据才停止。

### 10.2 统一测量执行器

以下测量统一经过 `probe-exec` 的直连上下文：

- CFST TCP 初筛、HTTP 初筛与下载测速；
- 真实 HTTPS 目标验证，包括 IPv4 / IPv6 候选；
- Reuse 当前 IP 复验；
- Adaptive Measurement；
- Rill 候选采样、Holdout 验证，以及用于评价 IP 质量的主动测量。

候选来源下载、CFST 更新、Rill Runtime 更新、软件包下载和 LAN 结果发布**不**强制走直连，避免把“更新测速核心”误当成测量请求，也避免影响其他设备。

### 10.3 生命周期

1. 启动时做一次初步判断；候选池就绪后，按实际候选范围做权威判断并记录规则指纹。
2. 测量完成后、发布新结果前再次比对直连机制和规则指纹。
3. 代理重载、防火墙重载或规则变化导致指纹不一致时，本轮不发布；保留上一份可信结果与 Hosts 映射。
4. 路径异常不会记为普通 IP 质量失败，也不会产生 Rill 学习奖励或负样本。

「设置 → 测量与排序 → 绕过代理」默认开启，旧配置缺少 `cf_ip.main.bypass_proxy` 时同样开启。关闭后仍会清除代理环境变量、验证 HTTPS 目标并阻止已识别的目标重定向，只是不再要求直连证明。

开关下方会显示一个轻量的测量路径状态区，数据来自只读的 `cf_ip status`：

- **直连条件已通过**：本机 OUTPUT 规则与路由检查通过，可尝试直连测速；
- **暂无法确认直连**：本轮不会发布不可信结果，诊断详情会给出原因码的中文说明；
- **尚未检查 / 无法获取测量路径状态**：可以点击 **重新检查**，它只重读状态，不启动 CFST、不改防火墙、不重启代理，也不清除未保存的表单；
- **设置尚未应用**：修改过 `bypass_proxy` 或 `ip_type` 但还没保存应用时，旧的检查结果不会被当作当前配置已通过；
- **代理绕过保护已关闭**：状态区收起为简短说明，测速可能受透明代理影响。

“直连条件已通过”只代表本机规则检查通过，不等于端到端直连已验证，也不等于本轮已经获得可信测量证据。测量前后的实际证据与规则指纹仍由运行阶段检查。

### 10.4 证据边界

- 规则分析只覆盖能够可靠判定的常见本机 OUTPUT/策略路由场景，不是完整的 nftables 模拟器；未知规则保留“不确定”，不会直接判成直连或拦截。
- `curl remote_ip` 与候选一致、`ip route get` 正常，都只是证据之一，不能单独证明端到端直连。
- TUN、VPN、多 WAN、复杂策略路由可能无法可靠确认；此时应报告 `Unsupported`，而不是把网络异常当成 Cloudflare IP 质量下降。
- CFI 不停止代理、不移除或改写第三方防火墙规则、不添加需要持久化的临时规则，也不改变其他设备的流量路径。
- 只检测到 packet mark 时不会写成“已绕过代理”。标准 CFST/curl 不能由父进程代设套接字标记；只有安装固定源码构建的可选 CFI Mark 执行包，并通过实际 `SO_MARK` 预检、完整规则复核和同 Mark 候选路由检查后才进入 `mode=mark`。缺少执行包、权限不足、掩码/策略无法解释或 BusyBox 无法给出可靠的 fwmark 路由证据时，均停止发布。该包不修改第三方规则，也不代表所有代理品牌、PPPoE、多 WAN 或 conntrack-mark 场景已兼容。

### 10.5 已验证与未验证范围

| 范围 | 结论 |
| --- | --- |
| 无代理的规则夹具、Native 判定 | 自动化测试通过 |
| 进程身份（GID/UID）豁免、降权失败拒绝测速 | 自动化测试与隔离网络命名空间内核行为验证通过 |
| 带掩码的 mark、仅 mark 环境 | 可选执行包已在隔离 Linux netns 与 OpenWrt 24.10.8/musl 完成真实 CFST/HTTPS 验证；未安装执行包时仍报告 `unsupported`。真实插件仅 PassWall2 特定 REDIRECT 模式完成 Mark 代表验证 |
| OpenClash 实机 | mihomo v1.19.35 本机代理模式：GID 65534 身份豁免、真实 HTTPS/CFST 与前后指纹检查通过；仅代表该隔离环境和模式 |
| PassWall2 实机 | 26.12.1 + Xray 的特定 REDIRECT 模式：Mark 255 直连、普通/错误 Mark 254 进代理、真实 HTTPS/CFST 与前后指纹检查通过；不覆盖全部核心和模式 |
| HomeProxy 实机 | 26.300.08316 + 实际运行 sing-box 1.12.22 的特定 `redirect_tproxy`/global 模式已通过代表验证：Mark 100 直连、普通流量进入 redirect，精确 scope HTTPS/CFST 与前后指纹检查通过；其他模式未覆盖 |
| PassWall 实机 | 26.12.13 + Xray 26.11.9 的特定 REDIRECT 模式已通过代表验证：Mark 255/255 直连、普通 HTTPS 经 redirect 成功、真实 CFST 1/1；Xray 25.1.30 因 `unknown config id: tunnel` 不兼容该生成配置。其他核心/模式未覆盖 |
| TUN、VPN、多 WAN、IPv6 复杂拓扑 | **尚未验证**，按 `Unsupported` 保守处理 |
| 临时防火墙规则方案 | **明确不支持**，未作为默认路径 |

如果页面显示“暂无法建立可信直连路径”，先查看概览中的原因：

- `local_output_interception_unresolved`：本机 OUTPUT 链重定向了测量流量，但没有找到适用的身份豁免。检查代理软件的“本机代理/透明代理”设置，或改用仍保留身份豁免的运行模式。
- `socket_mark_not_enforceable`：规则只按 mark 放行，但缺少经过验证的 CFI Mark 执行能力，或预检未通过。安装匹配架构的 `cloudflare-ip-mark-exec`，或改用已证明的 UID/GID 豁免、关闭本机透明代理后测量；仅有 mark 检测值不代表可执行直连。
- `legacy_iptables_interception`：检测到旧 xtables 本机重定向。CFI 不修改这些规则，请自行调整代理软件或豁免测量身份。
- `family_unusable`：所选地址族没有可用直连路由，可先只测另一侧。
- `measurement_path_changed`：测速期间规则变化，本轮结果已丢弃；确认代理稳定后重试。

无法确认时，不要把测速结果当作直连质量证据，也不要为了跑分关闭安全控制。CFI 只在你拥有或获授权的网络中辅助判断，不绕过组织强制实施的网络安全控制。


## 11. 版本与资料边界

以上官方链接的访问日期均为 **2026-12-12**。Mihomo、sing-box、Xray、OpenClash、PassWall/PassWall2、HomeProxy 和 MosDNS 都可能继续变化：

- 滚动文档不一定对应实际二进制；插件字段取决于版本、协议和核心，HomeProxy 必须记录本机包版本，sing-box 1.12/1.14 等迁移也可能使旧示例失效；
- 虚拟 IP（fake-IP）、缓存、节点专用解析器和系统 Hosts 的优先级由实际配置共同决定。

第三阶段仅在隔离环境对 OpenClash 与 PassWall2 的下列代表模式取得真实数据面证据，未操作真实代理账户或订阅，也未覆盖上述全部组合。若界面或生成配置与本文不同，以对应版本官方源码、文档和日志为准；无法核实时保留原状，并到 [排障](Troubleshooting) 收集脱敏证据。

继续阅读：[快速开始](Getting-Started) · [Hosts 与 DNS](Hosts-and-DNS) · [排障](Troubleshooting)。

## 3.1.0 第二阶段：测量直连的判定边界

本阶段继续坚持“不停止代理、不改第三方规则、不做全局放行”。测量直连只复用防火墙中**已经存在**的进程身份豁免：

- 只有能完整证明的规则才放行。未知条件上的 `jump`/`goto`、Mark 写入、无法建模的动作，以及 `ip daddr !=` 取反、多个目的条件、IPv6 前缀和“仅部分候选命中”的豁免，都会保守返回 `uncertain`，不会因为“看不懂”而当作不拦截。
- 某个候选被豁免不代表整个候选池安全。只有覆盖本次候选范围的豁免才被接受；否则停止发布，保留上一份可信结果。
- 绕过代理开启时，权威阶段必须得到 `proven=true` 才会进入 CFST、排名、学习或 Hosts 发布。防火墙不可读、规则无法判断或候选范围未定都会停止这次运行。
- 普通 PPPoE WAN（`pppoe-wan` / `pppN`）按正常出口处理；只有 TUN、WireGuard、Tailscale 等明确隧道设备才被视为不可用出口。
- **Mark-only 执行已增加可选实现**：CFST v2.3.5 的最小 `SO_MARK` 补丁与受限 HTTPS 适配器已在隔离 Linux netns 和 OpenWrt 24.10.8/musl 完成 TCP/HTTP/IPv4/IPv6、nft 计数器、错误 Mark 和权限不足验证。产品仅在安装 `cloudflare-ip-mark-exec` 且完整路径可证明时使用；未安装或无法可靠查询 fwmark 策略路由时仍报告 `socket_mark_not_enforceable` / `mark_execution_not_proven` / `route_evidence_uncertain`。真实 OpenClash、PassWall、PassWall2、HomeProxy 的具体模式、下载测速、复杂 WAN 与包生命周期以第三阶段验证报告为准，不能由原型结果推定。
