# Phase 3 E environment inventory

Recorded 2026-12-15. No production router was accessed or modified. Investigation
was confined to QEMU user-mode networks on `windows-ubuntu` (192.168.3.223).
Paths below are on that host unless marked MacBook. Temporary test password is
`cfi-phase3-test`; the private key and images stay outside this repository.

## Ready-to-use clean UI VM (for the final CFI package and visual matrix)

- OpenWrt **24.10.8 r29233-443ec4032a**, x86_64, kernel **6.6.144**, LuCI/base
  **26.205.85413~cac97ed**, bootstrap **26.205.85413~cac97ed**.
- Independent disk: `/mnt/storage/cfi-phase3-env/ui2410/disk.img`.
- No CFI package, rill package, OpenClash, PassWall or PassWall2. Bash 5.2.37,
  jq 1.8.1, curl 8.23.0, tar, flock, CA bundles and zh-cn base translation are
  installed. Overlay had 74.0 MB free after theme installation.
- Aurora **1.4.0-r20260920** and Vantage **1.3.8-r1** installed successfully.
  Current theme is Aurora; language is `zh_cn`.
- SSH from 223:

  ```sh
  ssh -i /mnt/storage/cfi-phase3-env/assets/cfi_ed25519 \
    -o IdentitiesOnly=yes -p 12260 root@127.0.0.1
  ```

  Password fallback: `root` / `cfi-phase3-test`.
- LuCI on 223: <http://127.0.0.1:18160/cgi-bin/luci/>. From a MacBook:

  ```sh
  ssh -N -L 18160:127.0.0.1:18160 windows-ubuntu
  ```

  Then open the same local URL. Playwright reached the real Aurora login page;
  unauthenticated HTTP 403 is expected. A login screenshot and browser metadata
  are under `/tmp/cfi-phase3-env/` on the MacBook.
- Serial is raw TCP `127.0.0.1:18161` (not a telnet negotiation port).
- Start: `/mnt/storage/cfi-phase3-env/ui2410/start.sh`. Stop with `poweroff`
  over SSH, or signal the PID in `ui2410/qemu.pid`. All forwards bind 127.0.0.1.
- Cold copy:
  `/mnt/storage/cfi-phase3-env/snapshots/ui2410-clean-base.img`, SHA256
  `fd9cab6e0a9cc17cf3aebff3078a5c1b106a44a69cda09529f8be2c74c3495c5`.
  Start a copy with its own `start.sh` after copying the directory and changing
  all forwarded ports and MAC addresses. The snapshot was taken before the
  final restart but after all listed packages and credentials were present.

Do not share this disk with the proxy investigation. `vm2410` is a separate,
stopped investigation disk; its package database was read back without
duplicate stanzas. OpenClash 0.48.002, dnsmasq-full, Aurora and Vantage had
`install user installed` records. No rill-runtime-manager stanza was present
there. Its earlier forced package operations are not a clean baseline.

## OpenWrt 25.12 / APK VM

- **25.12.6 r33311-981c978eff**, x86_64, kernel **6.12.112**, apk-tools 3.0.5,
  LuCI/base and bootstrap **26.288.56989~75a306d**.
- SSH port **12250**, LuCI **18150**, serial **18151**; same key/password and
  start script `/mnt/storage/cfi-phase3-env/apk2512/start.sh`.
- `apk update` succeeded: 11,254 distinct packages. Aurora
  **1.4.0-r20260920** and Vantage **1.3.8-r1** APKs installed successfully with
  `apk add --allow-untrusted`; overlay had 78.4 MB free.
- Official feed provides sing-box **1.13.21-r2**, kmod-nft-tproxy
  **6.12.112-r1**, and v2ray geo data. HomeProxy and the four third-party LuCI
  applications are not in that feed.

## Proxy/package availability and real completion

| Item | Actual result / source |
|---|---|
| OpenClash | `luci-app-openclash` **0.48.002**, official GitHub Release IPK installed on the separate investigation VM after replacing dnsmasq with dnsmasq-full; service remained `inactive`. APK also downloaded. Core was not downloaded/started. |
| PassWall | LuCI **26.12.13-r1** IPK and 25.12+ APK downloaded from `Openwrt-Passwall/openwrt-passwall` release `26.12.13-1`. Initial dependency check lacked chinadns-ng, dns2socks, tcping; no successful install claimed. Dependency source: `Openwrt-Passwall/openwrt-passwall-packages` at `c3dc849a…`. |
| PassWall2 | **26.12.1-r1** IPK installed successfully on independent `proxy2410` after official deps plus release x86_64 tcping 0.3, geoview 0.2.9 and geo data. APK downloaded. Init script exists; service was not started and no node configured. |
| HomeProxy | ImmortalWrt 24.10.4 feed package **26.300.08316~d72e293**, SHA256 `d3405f8a18db48b8af8135885253e4ee8392ba4306030047299f964a9827ef30`, depends on sing-box/firewall4/kmod-nft-tproxy/ucode-mod-digest. Install did **not** complete: first insufficient overlay, then `--force-space` filled it and damaged that disposable VM. It is stopped; do not reuse. Upstream HEAD `fadaa676…` has no binary release. |
| Independent cores | Official 24.10.8 feed: sing-box **1.12.22-r1**, xray-core **25.1.30-r1**, v2ray-core **5.30.0-r1**. 25.12: sing-box **1.13.21-r2**. Latest upstream assets found: mihomo **v1.19.35**, sing-box **1.14.9**, Xray **26.11.9**; not installed/run. |

No subscription, real node, credential, DNS/firewall change to a production
device, or proxy traffic test was used.

## Shortest final-package install commands

Copy the final artifact to 223 first, then pipe it over SSH (OpenWrt does not
provide SFTP by default). For an IPK on ui2410:

```sh
cat /path/to/luci-app-cloudflare-ip_*.ipk | ssh -i "$KEY" -p 12260 \
  -o IdentitiesOnly=yes root@127.0.0.1 'cat >/tmp/cfi.ipk'
ssh -i "$KEY" -p 12260 root@127.0.0.1 \
  'opkg install /tmp/cfi.ipk'
```

If the real `rill-runtime-manager` package is not installed, install that
exact dependency first. `--force-depends` is only for a deliberately isolated
UI-only inspection, not integration acceptance.

For the 25.12 VM use port 12250 and `apk add --allow-untrusted /tmp/cfi.apk`.

## Themes and browser

- Aurora light/dark: set LuCI media/theme to `aurora`, then set
  `localStorage['aurora.theme']` to `light` or `dark` before page scripts run;
  verify `html[data-darkmode]`.
- Vantage has a real `#vt-theme` control and light/dark/auto preferences; its
  script is `/www/luci-static/resources/menu-vantage.js`. Verify both light and
  dark rather than assuming OS emulation alone covers the toggle.
- Existing `tests/real-luci-ui-visual.cjs` assumes Docker for its `shell()` and
  only models bootstrap/Aurora. For QEMU, adapt only an external runner or wrap
  that command through SSH; do not edit `tests/real-luci*` for this task.
- MacBook Playwright used:
  `NODE_PATH=/Users/yunshu/Documents/GitHub/ClassCore/node_modules`
  (Playwright 1.63.0, cached Chromium 153). A minimal connectivity script is
  `browser-smoke.cjs`.

Evidence root on 223: `/mnt/storage/cfi-phase3-env/evidence/`; downloads and
hashes are in `downloads/`, `assets/`, and `snapshots/`. Screenshots from the
final matrix should remain in `/mnt/storage/cfi-phase3-env/screenshots/` or the
MacBook `/tmp`, with a text manifest. Do not commit VM images, packages, keys,
large logs or screenshots covered by `*.png`.
