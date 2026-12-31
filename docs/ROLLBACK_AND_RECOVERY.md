# 回滚、存储空间不足与 opkg 状态恢复

升级前和升级失败或中断后，请按本页检查。

## 1. 使用 opkg 的设备升级前（OpenWrt 24.10.x）

备份请放在 **`/usr` 之外**，例如 `/root` 或 USB 存储。空间耗尽时，`/usr/lib/opkg/status` 可能被截断。

```sh
stamp=$(date +%Y%m%d-%H%M%S)
cp -p /usr/lib/opkg/status "/root/opkg-status.$stamp"
sha256sum "/root/opkg-status.$stamp" > "/root/opkg-status.$stamp.sha256"
cp -p /etc/config/cf_ip "/root/cf_ip.$stamp"
```

将 SHA-256 校验值和备份放在一起。请把它们保存在 `/tmp` 之外。

## 2. 重刷时怎样保留历史数据

持久状态集中在 `/etc/cf_ip`。设备运行数周后的历史记录约占 1 MiB。目录中有 `status.json`、`run-history.ndjson`、`candidate-history.json`，还包括 Rill 的 `rill-state.json`、`rill-qualification.json`、`rill-evidence.json`、`rill-state-meta.json` 和 `rill-pending-feedback.json`。目录丢失后，Rill 会重新积累样本。

| 保留规则 | 生效场景 |
| --- | --- |
| Makefile 的 `conffiles` | opkg / apk 升级或回滚时保留 |
| `/lib/upgrade/keep.d/luci-app-cloudflare-ip` | `sysupgrade` 勾选「保留设置」时复制回来 |

保留规则随软件包安装，`tests/sysupgrade-keep-contract.sh` 会核对该文件。执行 `sysupgrade -n`、选择不保留设置、执行 `firstboot`、清除 `/overlay` 或直接写入覆盖旧分区的完整镜像时，需先把数据备份到 `/tmp` 之外。
```sh
stamp=$(date +%Y%m%d-%H%M%S)
cp -a /etc/cf_ip "/root/cf_ip-state.$stamp"
tar -C /etc -czf "/root/cf_ip-state.$stamp.tar.gz" cf_ip
sha256sum "/root/cf_ip-state.$stamp.tar.gz" > "/root/cf_ip-state.$stamp.sha256"
```

刷机后、第一次运行前恢复备份。

```sh
[ -d /etc/cf_ip ] || mkdir -p /etc/cf_ip
tar -C /etc -xzf "/root/cf_ip-state.$stamp.tar.gz"
/etc/init.d/cf_ip restart
```

Rill 会根据**学习上下文**判断旧数据是否有效。上下文包含 IP 类型（`ip_type`）、验证域名、测速协议和机房限制（`cfCOLO`）。即使文件保留，上下文变化也会重新开始学习。旧文件按 `*.quarantine.context.<timestamp>` 改名隔离。RPC 中的 `learningContext`、`lastResetReason` 和 `contextChangeScope` 会报告原因。

IP 类型变化会隔离依赖候选的文件。协议变化还会清除单 IP 的延迟先验。域名或机房变化会保留单 IP、网段和机房历史。模型特征维数不兼容时也会隔离，状态为 `feature_width_mismatch` 或 `invalid_or_legacy_snapshot`。

## 2.1 迁移到 Hosts 模式与回滚

迁移会把原始 `/etc/config/cf_ip` 和供人工核对的 `changes.tsv` 保存到 `/etc/cf_ip/backups/pre-upgrade-<timestamp>.<pid>/`。成功完成迁移后（包括配置无需改动时）只保留最近 3 份 `pre-upgrade-*` 备份（可用 `CFIP_MIGRATION_BACKUP_KEEP` 调整为 1–99），更早的自动清理；迁移失败回滚时不会删除旧备份，目录内的其他文件也不受影响。旧别名中有无效条目、唯一域名超过 32 个或历史数量无效时，迁移会中止并恢复原 UCI 文件和待提交改动。原字段与已有 Hosts 映射也会保留。按提示纠正数据后再重跑迁移。

只回滚 CFI 配置时，先停止定时运行，再执行以下步骤。

```sh
/etc/init.d/cf_ip stop
cp -p /etc/config/cf_ip /etc/config/cf_ip.before-rollback
cp -p /etc/cf_ip/backups/pre-upgrade-<timestamp>.<pid>/cf_ip /etc/config/cf_ip
uci commit cf_ip
```

旧代理模式会在移除 `main.mode` 的同一笔 UCI 事务中暂停。下次迁移已经看不到旧模式，因此不会再次暂停用户已重新启用的计划。

Hosts 映射有独立的恢复文件，位于 `/etc/cf_ip`，包括 `hosts-preimage`、`hosts-preimage.meta`、`hosts-transaction` 和 `hosts-transaction.refresh`。更新失败或回滚冲突时请保留这些文件。下次正常操作 Hosts 时，CFI 会在证据充分时重试恢复。发现文件被外部改动时会停止，保留当前文件和恢复记录。应用失败仍会保留可信的 `hosts-result.json`。过期缓存或格式版本为 1 的缓存不会覆盖现有映射。

升级前应先处理旧 CFI 引擎目录里的所有 `txn-*`。引擎和独立检查工具使用 `${CFIP_RUNTIME_DIR:-/tmp/cf_ip}`。服务启动脚本和 RPC 的 `CF_IP_RUNTIME_DIR` 是另一个设置。停止旧 CFI 前，先用 `ps w` 找到旧引擎的进程，核对启动命令和环境。

```sh
cfi_pid=12345   # replace with a real engine PID; repeat for every engine process
[ -r "/proc/$cfi_pid/environ" ] || { echo 'cannot inspect CFI environment' >&2; exit 1; }
tr '\0' '\n' <"/proc/$cfi_pid/environ" | grep '^CFIP_RUNTIME_DIR=' || true
```

同时检查 `/etc/init.d/cf_ip` 和 `/usr/libexec/rpcd/cf_ip` 是否为引擎指定了其他目录。没有设置 `CFIP_RUNTIME_DIR` 且没有覆盖时，默认目录为 `/tmp/cf_ip`。请把 `runtime_dir` 指向已确认的旧引擎目录。

```sh
runtime_dir=/tmp/cf_ip   # replace with the confirmed actual old engine path
export CFIP_RUNTIME_DIR="$runtime_dir"
```

如果无法确定实际目录，请暂停升级。

### 第一次旧 APK 升级

旧 APK 若没有 `/etc/apk/commit_hooks.d/50-cf-ip-upgrade`，新包的安装前检查无法保护这次旧版升级。如果设备里也没有 `/usr/libexec/cf-ip/upgrade-preflight`，按以下步骤从**将要安装的同一个已校验 APK** 离线提取检查工具。适用情况包括检查加入前构建的 `2.6.0-r2` 和 `2.7.2-r2`、`r3`、`r4`。请以包内容为准。这次检查由操作者手动执行。

1. 从可信渠道取得要安装的 APK 和发布的 SHA-256，把摘要填入 `expected_sha256`。拿不到可信摘要时先暂停。如果尚未下载，可从已配置的可信软件源按包名下载并选定唯一的 APK。

   ```sh
   expected_sha256='<paste trusted 64-hex SHA-256 here>'
   mkdir -p /root/cfi-fetch || exit 1
   apk fetch -o /root/cfi-fetch luci-app-cloudflare-ip || exit 1
   apk_file=
   for candidate in /root/cfi-fetch/luci-app-cloudflare-ip-*.apk; do
       [ -f "$candidate" ] || continue
       [ -z "$apk_file" ] || { echo 'multiple CFI APKs; select one' >&2; exit 1; }
       apk_file=$candidate
   done
   [ -n "$apk_file" ] || exit 1
   basename "$apk_file"
   printf '%s  %s\n' "$expected_sha256" "$apk_file" | sha256sum -c - || exit 1
   ```

   如果已经下载，把 `apk_file` 设为确切路径，并用同样的 `sha256sum -c` 校验。设备有可信签名密钥时，`apk verify "$apk_file"` 也必须通过。独立核对过 SHA-256 的本地或未签名 APK 才适用下文的 `--allow-untrusted`，该参数只跳过签名拒绝。在同一个 root 终端执行剩余命令，或重新打开后再次设置 `apk_file`、`runtime_dir` 和 `CFIP_RUNTIME_DIR`。

2. 正常停止旧 CFI 和局域网发布服务，并保持停止。通过旧启动脚本清理 CFI 自己管理的定时项，随后确认没有 CFI 引擎、测速、探测、RPC 运行或发布进程。

   ```sh
   /etc/init.d/cf_ip stop || exit 1
   /etc/init.d/cf_ip_publisher stop || exit 1
   ps w | grep -E '[c]f-ip-auto|[c]fst|[c]url.*(cloudflare|cf_ip)|[c]f_ip/publish|[r]ill-runtime' &&
       { echo 'Possible CFI process remains; inspect it before upgrading' >&2; exit 1; }
   ```

   上面的匹配只是筛查。请检查每个匹配项，结合服务状态、写入锁、PID 记录和进程树确认全部停止，并核对定时任务是否可能再次启动。如果运行尚未结束，等待正常停止或恢复流程完成，再查进程。避免用 `kill -9` 打断正在进行的事务。

   安装和安装后检查期间继续保持停止，避免启动、重启、手动同步、RPC 或定时运行在检查结束后创建新事务。无法保证时，应暂停，并在安装前重新停止服务和检查事务。

3. 从**同一个已校验的 APK** 解出检查工具到新建的临时目录。解包目标应与系统根目录分开，以免在检查前覆盖旧恢复程序。用实际引擎目录运行检查。

   ```sh
   stage="$(mktemp -d /root/cfi-preflight.XXXXXX)" || exit 1
   mkdir "$stage/root" || exit 1
   apk extract --allow-untrusted --destination "$stage/root" "$apk_file" || exit 1
   CFIP_RUNTIME_DIR="$runtime_dir" \
       "$stage/root/usr/libexec/cf-ip/upgrade-preflight" || exit 1
   ```

   可以正常验证签名时，省略 `--allow-untrusted`。没有 `txn-*` 时退出码为 0。发现旧事务时返回 1，并保留全部恢复记录。

   也可以直接执行等效的只读检查。

   ```sh
   found=0
   for txn in "$runtime_dir"/txn-*; do
       [ -e "$txn" ] || [ -L "$txn" ] || continue
       printf 'unresolved legacy proxy transaction: %s\n' "$txn" >&2
       found=1
   done
   [ "$found" -eq 0 ] || {
       echo 'Stop the APK upgrade; retain and recover the old journals first.' >&2
       exit 1
   }
   ```

   两种检查都保留 `txn-*` 和内容原样。发现未完成事务时，**暂停安装新 APK**。保留旧软件包、恢复记录和对应日志，记录路径，查看旧 UCI、YAML 和状态快照，并用旧版本完成或验证恢复。证实事务已结束后，才按旧版流程归档。升级流程会保留这些恢复记录。

4. CFI 仍停止且没有新运行时，才安装同一个已校验的本地 APK。

   ```sh
   apk add --allow-untrusted "$apk_file"
   ```

   软件包能够通过正常信任校验时，省略 `--allow-untrusted`。如果用 `apk upgrade`，也应在停止服务、重新核验后执行。安装后检查包脚本输出和服务状态，再允许 CFI 启动。包管理器返回成功之后，仍需核对配置迁移和 Hosts 映射。

APK 3.0.5 容器测试中，包的安装前后脚本报错时，新文件仍可能已替换，命令返回非零。位于 `/etc/apk/commit_hooks.d/` 的提交前检查则会在文件替换前终止 APK 操作，测试中退出码为 99。新版检查已安装时，旧事务会阻止明确指定 CFI 的操作，也会在无法排除 CFI 时阻止 `apk upgrade` 或 `apk fix`。与 CFI 无关的 `apk add nano` 不会被这项规则拦住。

升级前仍应主动检查事务。IPK 和旧包管理器也有迁移与安装脚本中的检查。旧 APK 第一次升级，应执行上面的离线检查。如果直到包脚本失败后才发现旧事务，先暂停后续升级，保留恢复记录，并按下文恢复旧包和备份。

## 3. 升级失败或空间不足后

1. 用 `df -k /usr` 查看剩余空间，先清理缓存或下载文件，为恢复操作留出空间。
2. 原子替换状态数据库。

```sh
cp -p /root/opkg-status.$stamp /usr/lib/opkg/status.new
sync
mv /usr/lib/opkg/status.new /usr/lib/opkg/status
sha256sum -c /root/opkg-status.$stamp.sha256 --status || \
  { echo 'backup checksum mismatch' >&2; exit 1; }
```

3. 确认 opkg 可以读取数据库。

```sh
opkg list-installed >/dev/null
```

   如果有解析错误，或软件包列表为空，请暂停后续安装。

4. 重新执行原来的安装操作。

```sh
opkg install --force-reinstall /tmp/luci-app-cloudflare-ip_<version>_all.ipk
```

如果需要降级，opkg 会拒绝直接安装更旧的版本，并显示 `Not downgrading package ...`。可使用以下命令。

```sh
opkg install --force-downgrade /tmp/luci-app-cloudflare-ip_<older>_all.ipk
```

## 4. 软件包文件已经部分替换时

状态备份对应旧软件包，而 `/usr` 可能已有新文件。恢复状态和腾出空间后，对目标版本执行 `--force-reinstall`，再核对安装结果。

```sh
opkg list-installed | grep luci-app-cloudflare-ip
/usr/bin/cf-ip-auto --status
uci show cf_ip | head
```

升级和回滚会保留 UCI 配置。新版默认配置放在 `/etc/config/cf_ip-opkg`。

## 5. 使用 APK 的设备（OpenWrt 25.12 及以上）

备份已安装软件包的数据库和 CFI 配置。

```sh
cp -p /lib/apk/db/installed "/root/apk-installed.$stamp"
cp -p /etc/config/cf_ip "/root/cf_ip.$stamp"
```

腾出空间后，先恢复数据库，再重装 APK。

```sh
cp -p "/root/apk-installed.$stamp" /lib/apk/db/installed
apk add --allow-untrusted /tmp/luci-app-cloudflare-ip-<version>.apk
```

25.12.5 容器中的 APK 回滚、空间不足和断电模拟共通过 7 项测试，记录位于 `/audit-p1-p2-20261106/p1-1-apk-summary.txt`。

## 6. 验证范围

`tests/opkg-status-recovery.sh` 会截断数据库，确认 opkg 拒绝读取，再恢复备份并核对软件包数量。测试在 `publisher-runtime` CI 作业的临时 24.10.8 根文件系统中执行。

真实设备的闪存损坏、安全恢复模式、实际断电，以及设备故障后的 APK 数据库恢复，仍需实机验证。
