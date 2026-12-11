# Rollback, ENOSPC and opkg status recovery

Use this before any package upgrade and after any failed/aborted upgrade.
Container evidence: `docs/audits/next-release-evidence/phase-i/stable-gate-drills.md`.

## 1. Before upgrading (opkg / OpenWrt 24.10.x)

Store the backup **outside `/usr`** (for example `/root` or a USB path), because
an ENOSPC can leave `/usr/lib/opkg/status` truncated.

```sh
stamp=$(date +%Y%m%d-%H%M%S)
cp -p /usr/lib/opkg/status "/root/opkg-status.$stamp"
sha256sum "/root/opkg-status.$stamp" > "/root/opkg-status.$stamp.sha256"
cp -p /etc/config/cf_ip "/root/cf_ip.$stamp"
```

Keep the SHA256 beside the backup. Do not store it only in `/tmp`.

## 2. State that survives a rebuild (and what does not)

`/etc/cf_ip` is the only stateful directory (about 1 MiB on a device with
weeks of history). It holds `status.json`, `run-history.ndjson`,
`candidate-history.json`, and the Rill learner: `rill-state.json`,
`rill-qualification.json`, `rill-evidence.json`, `rill-state-meta.json`
(lineage + context fingerprint) and `rill-pending-feedback.json`. Losing it
restarts Rill collection from zero.

Two independent mechanisms keep it:

| Path | Mechanism | Covers |
| --- | --- | --- |
| `conffiles` in the Makefile | opkg/apk never rewrites it | package upgrade/rollback |
| `/lib/upgrade/keep.d/luci-app-cloudflare-ip` | sysupgrade copies it back | `sysupgrade` with "keep settings" |

The keep.d rule ships from
`package/luci-app-cloudflare-ip/root/lib/upgrade/keep.d/luci-app-cloudflare-ip`
and is pinned by `tests/sysupgrade-keep-contract.sh`. Earlier releases carried
the file on the device without it existing in the tree, so a clean rebuild would
have dropped it and silently stopped keeping the state.

What still loses data:

- `sysupgrade -n`, "do not keep settings", `firstboot`, or wiping the overlay
  (`/overlay`) — the keep list is not consulted, the directory is gone.
- Flashing a full image over the existing overlay instead of `sysupgrade`.

Back up before any of those, outside `/tmp`:

```sh
stamp=$(date +%Y%m%d-%H%M%S)
cp -a /etc/cf_ip "/root/cf_ip-state.$stamp"
tar -C /etc -czf "/root/cf_ip-state.$stamp.tar.gz" cf_ip
sha256sum "/root/cf_ip-state.$stamp.tar.gz" > "/root/cf_ip-state.$stamp.sha256"
```

Restore after the flash, before the first run:

```sh
[ -d /etc/cf_ip ] || mkdir -p /etc/cf_ip
tar -C /etc -xzf "/root/cf_ip-state.$stamp.tar.gz"
/etc/init.d/cf_ip restart
```

Keeping the bytes is necessary but not sufficient: Rill also rotates lineage
when the **learning context** changes, because a model trained for one context
is not valid for another. The fingerprint covers `ip_type`, the target domain
list, the speedtest protocol, and any `cfCOLO` restriction. Changing any of them
(even during an upgrade that preserved the files) starts the model over;
superseded files are renamed `*.quarantine.context.<timestamp>`, never deleted,
and `learningContext` / `lastResetReason` / `contextChangeScope` in the RPC
payload report it. How much is superseded depends on the dimension that moved:
an `ip_type` change drops every candidate-dependent file, a protocol change
additionally drops the per-IP latency priors, and a domain or colo change keeps
the per-IP, prefix and colo histories because they still describe the same
endpoints. A state file whose feature width no longer matches the runtime is
likewise quarantined as `feature_width_mismatch` or
`invalid_or_legacy_snapshot`.

## 2.1 Hosts-only migration and rollback

The managed-config migration keeps the original `/etc/config/cf_ip` bytes in a
new directory named `/etc/cf_ip/backups/pre-upgrade-<timestamp>.<pid>/` and a
human-readable `changes.tsv`. Invalid mixed legacy aliases, more than 32
unique domains, or an invalid historical count abort the whole migration and
restore the pre-run UCI file and pending delta. The original legacy fields and
the existing managed Hosts block remain in place. Correct the reported values,
then rerun the migration/package configuration; do not delete the old fields
manually as a substitute for a successful migration.

To roll back only the CFI configuration after stopping the scheduled run:

```sh
/etc/init.d/cf_ip stop
cp -p /etc/config/cf_ip /etc/config/cf_ip.before-rollback
cp -p /etc/cf_ip/backups/pre-upgrade-<timestamp>.<pid>/cf_ip /etc/config/cf_ip
uci commit cf_ip
```

Old proxy mode is paused in the same UCI transaction that removes `main.mode`.
A later migration therefore sees no old mode and does not pause a configuration
the user explicitly re-enabled. There is no external pause marker to remove.

The Hosts block has a separate transaction: `hosts-preimage`,
`hosts-preimage.meta`, `hosts-transaction`, and `hosts-transaction.refresh`
under `/etc/cf_ip`. Do not delete these files after a failed update or rollback
conflict. CFI retries provable recovery on the next normal Hosts entry; if the
file changed externally it stops and preserves both the current file and
journal. A trusted `hosts-result.json` is independent from `/etc/hosts`: an
application failure does not erase the validated snapshot, and a stale or
schema-1 cache is never used to overwrite current mappings.

A surviving old-proxy `txn-*` directory under the actual CFI engine runtime
directory must be resolved before upgrade. The engine and standalone checker
use `${CFIP_RUNTIME_DIR:-/tmp/cf_ip}` (`/tmp/cf_ip` by default). The init/RPC
scripts also have a separate `CF_IP_RUNTIME_DIR` lock/status setting; do not
substitute that for the engine path. Before stopping CFI, use `ps w` to find old
engine PIDs and inspect each relevant process environment and launch command:

```sh
cfi_pid=12345   # replace with a real engine PID; repeat for every engine process
[ -r "/proc/$cfi_pid/environ" ] || { echo 'cannot inspect CFI environment' >&2; exit 1; }
tr '\0' '\n' <"/proc/$cfi_pid/environ" | grep '^CFIP_RUNTIME_DIR=' || true
```

Also inspect `/etc/init.d/cf_ip` and `/usr/libexec/rpcd/cf_ip` for explicit
engine-environment overrides. If `CFIP_RUNTIME_DIR` is absent and there is no
such override, the default is `/tmp/cf_ip`. Set `runtime_dir` only to the
confirmed old engine runtime:

```sh
runtime_dir=/tmp/cf_ip   # replace with the confirmed actual old engine path
export CFIP_RUNTIME_DIR="$runtime_dir"
```

If the override or actual path cannot be established, stop rather than checking
only `/tmp/cf_ip`.

For an old APK without `/etc/apk/commit_hooks.d/50-cf-ip-upgrade`, the new hook
cannot protect the first upgrade retroactively. If it also lacks
`/usr/libexec/cf-ip/upgrade-preflight`, do not make installing the new APK a
prerequisite for obtaining the checker: steps 1–3 extract it independently from
the same verified package. This applies to `2.6.0-r2` and to `2.7.2-r2`/`r3`/`r4`
builds made before the guard was added; inspect actual package contents rather
than inferring coverage from the release number. The following is an operator
runbook, not unattended first-upgrade protection.

1. Obtain the exact APK that will be installed from a trusted source and its
   published SHA-256. Do not construct an unpublished release URL. Set
   `expected_sha256` to that digest; the digest binds both the intended version
   and its bytes, so stop if no trusted digest is available. If the APK has not
   already been downloaded, a configured, trusted repository can provide it
   without installation. Download by package name, then select the single
   resulting APK:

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

   If the APK was already downloaded, set `apk_file` to its exact path and run
   the same `sha256sum -c` check. On a device with the trusted signing key,
   `apk verify "$apk_file"` must also succeed. An independently SHA-256-verified
   local/unsigned APK may use `--allow-untrusted` where shown below; that option
   only suppresses signature rejection and does not establish trust. Run the
   remaining steps in the same root shell or set `apk_file`, `runtime_dir` and
   `CFIP_RUNTIME_DIR` again after reopening it.

2. Stop the old CFI run normally and leave it stopped. Stop the LAN publisher
   too. Remove only CFI's managed cron entry through the old init script; do not
   assume `stop` waits for a cron-started run. Confirm that no CFI engine,
   speedtest, probe, RPC run or publisher process remains:

   ```sh
   /etc/init.d/cf_ip stop || exit 1
   /etc/init.d/cf_ip_publisher stop || exit 1
   ps w | grep -E '[c]f-ip-auto|[c]fst|[c]url.*(cloudflare|cf_ip)|[c]f_ip/publish|[r]ill-runtime' &&
       { echo 'Possible CFI process remains; inspect it before upgrading' >&2; exit 1; }
   ```

   This pattern is a aid, not proof that every helper is gone: inspect any match
   and use the service status, writer lock/PID records and process tree to
   confirm quiescence. Also check that cron will not start another run. If a
   run was already active, let the normal stop/recovery path finish and repeat
   the process check; do not use `kill -9` to interrupt an in-flight transaction.
   If a CFI process remains or the state is uncertain, stop the upgrade. Keep
   CFI stopped through installation and post-install checks: no start, restart,
   manual sync, RPC run or cron invocation may recreate a transaction between
   the check and the APK commit. If that exclusion cannot be maintained, do not
   proceed; repeat this step and the transaction check immediately before
   installation.

3. Extract the checker from the **same verified APK** that will be installed
   into a fresh staging directory. Never extract it over `/`: that can replace
   old recovery code before the journal is checked. Then run it with the actual
   runtime directory:

   ```sh
   stage="$(mktemp -d /root/cfi-preflight.XXXXXX)" || exit 1
   mkdir "$stage/root" || exit 1
   apk extract --allow-untrusted --destination "$stage/root" "$apk_file" || exit 1
   CFIP_RUNTIME_DIR="$runtime_dir" \
       "$stage/root/usr/libexec/cf-ip/upgrade-preflight" || exit 1
   ```

   Omit `--allow-untrusted` when normal signature verification is available.
   The checker exits 0 only when it finds no `txn-*`; it exits 1 and retains every
   journal when one exists.

   The equivalent read-only check, without extraction, is:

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

   Neither check removes `txn-*` or modifies a journal. Preserve the journal and
   relevant old logs/status as recovery evidence. If a transaction is present,
   **do not install the new APK**. Keep the old package and journal, record the
   paths, inspect the old UCI/YAML/state snapshots, and finish or verify recovery
   with the previous package version. Only after the transaction is provably
   settled should its directory be archived away under the old recovery
   procedure. CFI neither deletes the journal nor restores removed proxy adapters
   during upgrade.

4. Install that same verified local APK only while CFI remains stopped and no
   new run has appeared:

   ```sh
   apk add --allow-untrusted "$apk_file"
   ```

   Omit `--allow-untrusted` for a normally trusted APK. Use the equivalent
   verified `apk upgrade` operation only under the same stopped/rechecked
   conditions; do not let a broad upgrade pull in CFI unexpectedly. This install
   command must not be treated as the first source of the checker: steps 1–3
   happen before it. After installation, inspect the package script output and
   service state before allowing CFI to start again; a successful
   package-manager exit alone does not prove that migration or Hosts
   reconciliation succeeded.

APK 3.0.5 package pre/post script failure is not a rollback guarantee: in the
isolated 3.0.5 upgrade drill, failing pre/post scripts were logged as errors,
the payload was still replaced, and the command returned non-zero. The
`/etc/apk/commit_hooks.d/` `pre-commit` hook is a separate, fatal transaction
gate: it aborts before package files are replaced, and a non-zero hook status
fails the APK commit (observed exit 99). Once a package containing the hook is
installed, a journal blocks explicit CFI package arguments and conservatively
blocks `apk upgrade`/`apk fix` when it cannot exclude CFI; an unrelated
`apk add nano` does not contain an explicit CFI argument and is not blocked.
This argument heuristic is not a guarantee for every operation that could
replace CFI; repeat the explicit preflight before upgrades. Managed-config
migration and package preinst retain defensive checks for IPK and older package
managers, but they do not retroactively protect the first old-APK transaction
before the new hook is installed.

If an unresolved journal is discovered only after an APK package script fails,
stop further upgrades, keep the journal and restore the previous package/files
from backup as described below.

## 3. After a failed upgrade or ENOSPC

1. Free space first (`df -k /usr`); restoring into a full filesystem fails the
   same way. Remove caches/downloads, not package files you still need.
2. Restore the status database atomically:

```sh
cp -p /root/opkg-status.$stamp /usr/lib/opkg/status.new
sync
mv /usr/lib/opkg/status.new /usr/lib/opkg/status
sha256sum -c /root/opkg-status.$stamp.sha256 --status || \
  { echo 'backup checksum mismatch' >&2; exit 1; }
```

3. Verify opkg can read the database:

```sh
opkg list-installed >/dev/null
```

Any parse error or empty list means stop; do not run another install.

4. Re-run the intended action:

```sh
opkg install --force-reinstall /tmp/luci-app-cloudflare-ip_<version>_all.ipk
```

For a rollback to an older version, opkg refuses a plain downgrade
(`Not downgrading package ...`). Use:

```sh
opkg install --force-downgrade /tmp/luci-app-cloudflare-ip_<older>_all.ipk
```

## 4. If the package files were partially replaced

The status backup describes the old package set, while `/usr` may contain new
files. After restoring the status and freeing space, `--force-reinstall` the
version you want, then verify:

```sh
opkg list-installed | grep luci-app-cloudflare-ip
/usr/bin/cf-ip-auto --status
uci show cf_ip | head
```

The UCI config is preserved across upgrade/rollback; the new defaults appear as
`/etc/config/cf_ip-opkg`.

## 5. APK / OpenWrt 25.12+

Back up the installed database and config:

```sh
cp -p /lib/apk/db/installed "/root/apk-installed.$stamp"
cp -p /etc/config/cf_ip "/root/cf_ip.$stamp"
```

After freeing space, restore the database, then reinstall the APK:

```sh
cp -p "/root/apk-installed.$stamp" /lib/apk/db/installed
apk add --allow-untrusted /tmp/luci-app-cloudflare-ip-<version>.apk
```

APK rollback, ENOSPC and power-loss drills passed in the 25.12.5 container
(`/audit-p1-p2-20261106/p1-1-apk-summary.txt`, 7/7 PASS); real-device flash
behaviour and a real power cut remain device-level work.

## 6. Evidence

`tests/opkg-status-recovery.sh` truncates the database, asserts it is rejected,
restores the pre-upgrade backup, and asserts opkg lists the same package count.
It runs in the `publisher-runtime` CI job against a disposable 24.10.8 rootfs.

**Not covered:** real flash corruption, failsafe mode, a real power cut, and
restoring the APK database after a real device failure. These remain
device-level work.
