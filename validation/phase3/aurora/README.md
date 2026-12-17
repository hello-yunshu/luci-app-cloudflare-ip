# Aurora 1.4.0 anomaly and 1.4.4 verification

## Root cause of the original error

The original `"%s/%s.js%s".format is not a function` was a **theme template
defect**, not a CFI JavaScript error. `String.prototype.format` is defined by
LuCI `cbi.js`; Aurora 1.4.0 loaded that file only outside `blank_page`, while
LuCI still bootstraps `new LuCI(...)` on anonymous/login and other blank pages.

- Upstream issue: <https://github.com/eamonxg/luci-theme-aurora/issues/104>
- Fix commit: `1e0488f3e521e965a18e6ee7735085f01dd07019`
- Fixed release installed here: **Aurora 1.4.4-r20261209**. Its
  `header.ut` unconditionally emits `cbi.js?v=1.4.4`.

No CFI source change was made for Aurora.

## Real browser verification

Environment: isolated ui2410, OpenWrt 24.10.8, LuCI
26.342.72844~3e7785d, Aurora 1.4.4, Chromium/Playwright on macOS, viewport
1440×1000, locale zh-CN. The test root password was reset only on this
disposable VM; the credential is not stored in the repository.

For both light and dark modes:

- anonymous login page: `typeof ''.format == "function"`, `cbi.js` loaded,
  `formatErrors=0`;
- real login succeeded;
- CFI Hosts and Settings both rendered, `formatErrors=0`, no page errors or
  console errors on the authenticated CFI pages;
- all six PNGs below were actually captured.

The anonymous login response is still HTTP 403 before authentication and an
`uci/get Access denied` RPC may be logged. That is expected anonymous LuCI
behavior and is not the original `String.format` defect.

## Files

Machine-readable states, event lists, SHA-256 and image dimensions:
[screenshots/aurora-fixed-results.json](../screenshots/aurora-fixed-results.json).

Runner: [environment/aurora-fixed-browser.cjs](../environment/aurora-fixed-browser.cjs).
It requires `CFIP_UI_PASSWORD` in the environment and contains no credential.

| Mode | Page | PNG | SHA-256 |
|---|---|---|---|
| light | login | `aurora-fixed-login-light-1440.png` | `3947557ce62114d11399794be8d304beb85ad5860378bb78b87f2fc255c66431` |
| dark | login | `aurora-fixed-login-dark-1440.png` | `c76924fcf404fe23a09a78dc338fa0612945739a44cde8d7e46b466b2c22d2af` |
| light | Hosts | `aurora-fixed-hosts-light-1440.png` | `5234b17a0421f75ccf974def1044a58f17e6f414bc93923cde3400836444695b` |
| dark | Hosts | `aurora-fixed-hosts-dark-1440.png` | `a1d7833022f09d057eb7d32e3015bd73b9a873878dfea8304f9ca6541a07aeaa` |
| light | Settings | `aurora-fixed-settings-light-1440.png` | `d0c37e32934721ac814a264caeea5604609d4d4965238e5e177bee1211313bd7` |
| dark | Settings | `aurora-fixed-settings-dark-1440.png` | `8de113d10c2e362e17b4bd89ea1776375e8d0c25f66bb147339166579e60e06d` |

The JSON and this table were checked against the final PNG SHA-256 values. The
JSON is authoritative for capture state and browser events.

This covers 1440px light/dark only; 375px, English long copy, zoom and unsaved
failure states were not part of this Aurora fix verification.
