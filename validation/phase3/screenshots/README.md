# Phase 3 visual evidence

Real LuCI on isolated OpenWrt 24.10.8 r29233, LuCI 26.342.72844~3e7785d. Captures were taken from the installed `41c0480` package candidate. Later verified baselines `c1e4b4d` and `51e420e` did not change `hosts.js`, `settings.js`, `hosts.sh` or the CSS bytes used here; subsequent changes were probe execution, packaging/CI and evidence. Browser Playwright/Chromium 153 on macOS, locale zh-CN. No production router was used.

| Theme | Mode | View | Width | Actual dark DOM | Scroll width | File | SHA-256 |
|---|---|---|---:|---:|---:|---|---|
| LuCI Bootstrap | light | hosts | 1440 | false | 1440 | `bootstrap-light-hosts-1440-details.png` | `5e33bf9f123488806aa38e8b146e199b23f8daf8e34d4acfed48f4b5f6beb198` |
| LuCI Bootstrap | light | settings | 1440 | false | 1440 | `bootstrap-light-settings-1440-details.png` | `63211364f76ee5ffd6ef92062943d82ef826a5396453b739957d1c086cb845bf` |
| LuCI Bootstrap | light | hosts | 375 | false | 375 | `bootstrap-light-hosts-375.png` | `68a58d6ee3d94e0cc60e3a548e973a19d2e7d7ae1d2b5cad4548119ba4ae7439` |
| Vantage 1.3.8 | light | hosts | 1440 | false | 1440 | `vantage-light-hosts-1440-details.png` | `b19b1d8485978c3241e6101adf5d06743334a82af27870be2d0b02c7167446cc` |
| Vantage 1.3.8 | light | settings | 1440 | false | 1440 | `vantage-light-settings-1440-details.png` | `da899e6ac97a3c99110bac71f86bf35cec7f4fca2d6d38f8b2520c1d07d6c225` |
| Vantage 1.3.8 | dark | hosts | 1440 | true | 1440 | `vantage-dark-hosts-1440-details.png` | `655a86a8bc0053730eafd5a0e3ad83d1d440e11efcadfb3f68a898de1b92381d` |
| Vantage 1.3.8 | dark | settings | 1440 | true | 1440 | `vantage-dark-settings-1440-details.png` | `58f8a9fcdcc27f6f2c7fc0e5b3d5a913230e2a95fb44ca9b5556de65dc893042` |
| Vantage 1.3.8 | light | hosts | 375 | false | 375 | `vantage-light-hosts-375.png` | `0a425833b2ed9cef35fac3905b18d9e58f958ef52f55f880ee960261461f4716` |

All eight selected captures had no uncaught post-login page errors in their final runner and `documentElement.scrollWidth == viewport.width`. The 1440px Hosts and Settings captures include an opened details disclosure. Vantage light/dark modes were reached through the real `#vt-theme` button and checked against `html[data-darkmode]`; an earlier shared-context run that produced duplicate light/dark images was discarded. Bootstrap images were taken after the real CFI IPK and zh-cn LMO installation.

## Other themes / limits

- Bootstrap 768/320px views were also opened in earlier runs but are not selected as final PNG evidence.
- Aurora 1.4.0 emitted `"%s/%s.js%s".format is not a function` because its login/blank-page template omitted `cbi.js`; this was an upstream theme defect. Aurora **1.4.4-r20261209** fixes it. Real login and CFI Hosts/Settings light/dark 1440 captures now pass with `formatErrors=0`; see [../aurora/README.md](../aurora/README.md). Earlier 1.4.0 PARTIAL result is superseded by that fix, not erased from the historical report.
- English long-copy sampling, 125%/200% zoom, unsaved/dirty, failure/residual and mapping-enabled populated states are not covered by this set. Do not infer those states passed.
