# 升级、备份与恢复

完整、已核实的运维流程在仓库文档 [ROLLBACK_AND_RECOVERY.md](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/ROLLBACK_AND_RECOVERY.md)。本页只给普通用户决策顺序，不重新实现包迁移或事务系统。

## 1. 升级前先确认版本和备份

1. 阅读目标版本发布说明，确认包格式（24.10 IPK / 25.12+ APK）、架构、SHA-256 和是否包含新版 Hosts 迁移。
2. 备份 `/etc/config/cf_ip`、设备配置备份以及 CFI 状态目录中的必要恢复证据。不要把私网地址、节点订阅、密钥或完整日志发布到公开 issue。
3. 记录当前是否处于：旧代理模式、Hosts 托管、未决迁移、Hosts 更新失败、DNS 刷新待处理或 Rill 预览版冲突。
4. 不要在测速、迁移或 Hosts 事务进行中强制断电、`kill -9` 或反复安装/卸载。

## 2. 旧代理模式升级后的“暂停一次”

从 PassWall、PassWall2、OpenClash、HomeProxy 等旧模式迁移时，CFI 会保留测速参数、候选来源、cron、Hosts 与 Rill 设置，并可能**暂停一次自动优选**。原因有两类：没有可迁移的真实验证域名，或旧代理节点写入模式已退役。即使验证域名成功迁入，旧代理模式也不会被盲目恢复。

`3.0.0-r2` 起，概览会显示具体暂停原因、旧模式、验证域名是否由旧代理段迁入，以及 `/etc/cf_ip/backups/pre-upgrade-*` 备份位置（每次迁移成功结束后仅保留最近 3 份）。该提示只记录原因码和路径，不复制订阅、节点或密钥。

升级后：

1. 检查 **Verification Domains**，填入你确认有权使用、真实可访问的 HTTPS 目标。
2. 如果准备让代理使用 Hosts 别名，另行确认节点连接域名、TLS SNI/servername 和解析链；不要把它们与验证域名混为一谈。
3. 检查 Hosts 现有绑定、外部冲突和当前 DNS 健康。
4. 可先手动运行并确认结果；随后在概览点击 **Confirm and resume**，或显式启用定时服务。配置校验、cron 安装和初始状态写入成功后，暂停提示才会清除；Hosts 运行时若尚未就绪，会单独显示当前健康异常并执行有限的启动恢复，不会被迁移提示掩盖。
5. 重复执行迁移不会再次暂停已经明确重新启用的配置，也不会仅凭 UCI `enabled=1` 提前清除上一条暂停通知；只有启动校验、cron 安装和初始状态写入成功后才清除。如果仍显示暂停提示，查看具体迁移原因和启动日志，不要反复删除状态文件。

`3.0.0-r1 → 3.0.0-r2` 属于同一 Hosts schema 的软件包修复升级，保留 `/etc/config/cf_ip`、`/etc/cf_ip` 结果/历史/Rill 状态与备份。首次运行新版 Hosts 同步时可能进行一次 dnsmasq 重启以加载新 drop-in，之后日常更新不需要重启；路由器重启后 `/tmp` 中的 conf-dir/drop-in 需要重建，首次启动恢复仍可能进行一次 dnsmasq 重启。

非法或超限的旧绑定、损坏配置、无法无损解析的 UCI 可能被迁移拒绝并保留旧字段/备份。此时应按错误码修正或恢复备份，不能通过删除证据让迁移“继续”。

## 3. 旧 APK 首次升级前，先检查旧事务

新版本的 APK 提交前检查 **不能追溯保护尚未安装该检查的旧 APK**。如果旧系统也没有 `/usr/libexec/cf-ip/upgrade-preflight`，不能先安装新包再运行它。

正确顺序：

1. 从**将要安装的同一个可信 APK** 离线提取检查工具，或执行文档中的只读 `txn-*` 循环。
2. 正常停止旧 CFI 和 publisher，确认没有引擎、CFST、探测、RPC run 或定时任务会重新启动。
3. 确认实际引擎运行时：默认 `${CFIP_RUNTIME_DIR:-/tmp/cf_ip}`，不要把 init/RPC 的另一个 `CF_IP_RUNTIME_DIR` 锁路径误当成引擎事务目录。
4. 检查未决 `txn-*`。发现任何未决旧代理事务时，**停止升级**，保留恢复记录和旧包，按旧版恢复说明处理。
5. 保持旧运行停止，完成同一 APK 的校验和安装；检查与安装之间不要重新启动 CFI 或手动同步。

可复制的完整命令、SHA-256 校验和 `apk extract` 示例见 [第一次旧 APK 升级前的独立检查](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/ROLLBACK_AND_RECOVERY.md) 中“第一次旧 APK 升级”一节。

后续已安装检查的版本中，恢复记录会在明确 CFI 包事务或保守的 `apk upgrade` / `apk fix` 边界触发阻断；普通无关 `apk add nano` 不应仅因全局检查被拦截。检查命令参数的规则不是所有 APK 操作的万能保证，升级前仍应主动执行升级前检查。

## 4. 如何查看 Hosts 恢复记录

Hosts 自有事务与旧代理 `txn-*` 是不同层次。常见文件位于 `/etc/cf_ip`：

- `hosts-preimage` / `hosts-preimage.meta`：更新前内容和所有权信息；
- `hosts-transaction`：已提交替换与回滚所需的哈希记录；
- `hosts-transaction.refresh`：文件已替换但 DNS reload 仍待处理的标记；
- `hosts-block.sha256`：CFI 托管 block 的所有权指纹。

状态含义：

- **rolledBack / recoveryState=verified**：回滚已完成并读回验证。
- **rollback_failed / rollback_conflict / recoveryState=failed**：回滚失败或外部修改使自动回滚无法证明安全。保留现场，不要假定文件未变。
- **recoveryState=unknown**：没有足够证据确认文件状态。只读检查实际 Hosts、所有权和日志后再决定下一步。
- **not_required**：操作完成，不需要回滚；不代表 DNS 或客户端已验证。

下一次正常 Hosts 入口会尝试可证明的恢复。外部文件已改变时，CFI 会停止而不是覆盖外部编辑。不要把“删除恢复记录”当成通用修复。

## 5. 备份与恢复顺序

1. 优先恢复可证明的旧配置和旧软件包版本，而不是在新版本上反复清状态。
2. 如果升级前备份了 `/etc/config/cf_ip`，先停止定时任务，再恢复配置并检查迁移是否会再次执行。
3. 如果 `/etc/hosts` 被外部修改或回滚冲突，先备份当前文件和恢复记录，再由能核对内容的管理员决定是否合并。
4. 恢复后检查：UCI 能读、CFI 状态可读、Hosts block 所有权一致、没有未决事务、验证域名仍有效。
5. 只有在确认没有活动进程和未决写入后，才按完整恢复文档处理旧状态文件；不要删除 Rill 学习数据、候选历史或恢复记录来掩盖网络/DNS 问题。
6. **3.x 降回 2.7.x 时，不要只降级软件包。** 新版 `hosts.binding` 列表、验证域名和状态 schema 与旧版并不完全双向兼容。先停止 CFI 定时任务和运行，备份当前 `/etc/config/cf_ip`、`/etc/cf_ip` 与 `/etc/hosts`，再恢复升级前与目标旧包匹配的配置副本，然后安装旧包。若旧版没有 CFI DNS drop-in 管理逻辑，需在确认 CFI Hosts 已禁用/清理后，检查 `/tmp/dnsmasq.*/cf_ip-hosts/` 与 `50-cf_ip-hosts-only.conf` 是否仍存在；不要删除其他插件的 conf 文件。必要时由管理员恢复升级前 dnsmasq 配置并重启一次 dnsmasq。

## 6. Rill 运行环境升级冲突

CFI 只接受正式版 `rill-runtime` channel。旧 `rill-runtime-preview` 不会被自动卸载，可能显示迁移冲突并使 Rill 停用，但原生模式优选仍可用。

按 [运行时兼容性](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/RUNTIME_COMPATIBILITY.md) 明确移除旧预览版，再安装匹配的正式版包。安装运行环境不等于启用 Rill，也不等于开启辅助模式。

## 7. 何时不应继续升级

- 无法确认实际 runtime 路径或仍有活动 CFI 进程；
- 存在未决 `txn-*`、Hosts 回滚失败/冲突，或无法解释的 Hosts 外部修改；
- 可信 APK 哈希、发布版本资产或包架构不匹配；
- 磁盘空间不足、配置无法无损读取，或升级备份不可用；
- 期望通过升级解决 DNS/代理缓存问题，但尚未确认解析链。

先保留证据并按 [排障](https://github.com/hello-yunshu/luci-app-cloudflare-ip/blob/main/docs/wiki/Troubleshooting.md) 定位。生产路由器上的停机、重启、DNS 刷新和防火墙操作应由了解现场影响的管理员执行。
