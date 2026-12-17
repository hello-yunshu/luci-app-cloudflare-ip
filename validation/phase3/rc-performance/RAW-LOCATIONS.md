# Raw evidence locations

## Repository

All paths below are under `validation/phase3/rc-performance/`.

- `summary.json`: machine-readable medians, ranges, RSS, trace counts and OpenWrt observations.
- `raw/resolver-measurements.jsonl`: 36 valid resolver timing/resource samples (2 versions × 3 cases × 2 budgets × 3 reps).
- `raw/status-measurements.jsonl`: 40 valid `--status` timing/resource samples (2 versions × 2 histories × 2 budgets × 5 reps).
- `raw/resolver-traces.jsonl`: successful resolver execve counts. Duplicate Native 128 rows from overlapping pilot/formal runners are retained; summary uses the last complete row per key.
- `raw/status-traces.jsonl`: 7 completed status execve traces.
- `raw/openwrt-summary.json`: four nonzero-clock OpenWrt observations (n=1 each).
- `raw/identity9912-result.json`: final-only synthetic PassWall2 GID 9912 eligibility/route result.
- `raw/*-runtime-files.sha256`: complete package runtime manifests for the tested snapshots.
- `raw/runtime-manifest-sha256.txt`, `raw/fixture-sha256.txt`: manifest and fixture/history hashes.
- `raw/environment.txt`: Ubuntu host/tool versions and archive hashes.

## Ubuntu `windows-ubuntu`

Working evidence root: `/tmp/cfi-perf-results/`.

- `formal1/measurements.jsonl`, `formal1/time logs under runs/`, `formal1/out.json under runs/`.
- `formal1/traces.jsonl`, `formal1/traces/<version-case-budget>/execve.trace`.
- `status-formal2/measurements.jsonl`, `status-formal2/runs/`.
- `status-traces1/traces.jsonl`, `status-traces1/<version-history-budget>/execve.trace`.
- `status-traces1/final-full-512/execve.trace`: **partial** trace after the 180 s subprocess timeout; 511 completed `route get` execve calls were counted from the prefix. It is not a complete-run process total.
- `baseline-runtime-files.sha256`, `final-runtime-files.sha256`, `environment.txt`.
- Invalid pilot retained outside formal data: `invalid-status-pilot1/`.

Test roots and shared fixtures:

- `/tmp/cfi-perf-baseline/`, `/tmp/cfi-perf-final/`.
- `/tmp/cfi-perf-common/pool-{128,512}.json`, `status-{128,512}.json`, `run-history.ndjson`, `identity/`, `probe-exec`, `mark-bin/`.
- `/tmp/cfi-perf-bin/ip` and `uci`: same read-only C fixture, selected by basename.
- Source archives: `/tmp/cfi-perf-archives/cfi-perf-{baseline,final}.tar.gz`.

## OpenWrt ui2410 VM

Accessed only through the existing isolated VM port on `windows-ubuntu`; no new packages or firewall/UCI writes.

- `/tmp/cfi-perf-openwrt/`: extracted runtime, public NFT fixtures, candidate pools and runner.
- `/tmp/cfi-perf-openwrt/{baseline,final}-{daddr_scope,openclash,mark_only}-128.json`: initial zero-nanosecond-clock runs; mode/proven/route counts valid, time values invalid and excluded.
- `/tmp/cfi-perf-openwrt/timed-*`: `/proc/uptime`-based timing runs copied into `raw/openwrt-summary.json`.
- No GNU time `-v` and no strace was installed on the VM.

The remote `/tmp` files are ephemeral. The repository JSONL and manifests are the durable selected evidence; full strace logs and large status responses are intentionally not committed.
