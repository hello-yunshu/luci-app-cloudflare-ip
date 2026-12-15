# RC execution evidence: CFST executor order / candidate scope

Date: 2026-12-16 (Asia/Shanghai)

Baseline: `b80f490e56445e3e4761cf5aa89f23a7ccd6463c`.

Verification host: Ubuntu `192.168.3.223`, Bash 5.3.9, jq 1.8.1.
The isolated source archive and raw logs are outside the repository at
`/mnt/storage/cfi-rc-execution/` (`baseline/` for the red baseline and
`work/` for the patched copy). No production router, proxy, firewall or
Mark package state was changed.

## Red before fix

Raw baseline logs: `/mnt/storage/cfi-rc-execution/baseline/evidence/rc-execution/`.

| Test | Baseline rc | Reproduced symptom |
|---|---:|---|
| `tests/v2-candidate-scope-contract.sh` | 1 | 128-address pool failed immediately; no completeness metadata and old fixed 256 truncation contract |
| `tests/v2-candidate-scope-path-counterexample.sh` | 1 | first 256 excluded the destination-scoped redirect, while the 257th address made the full scope untrusted |
| `tests/v2-executor-contract.sh` | 1 before the missing helper was implemented | executor identity/run-record contract absent; test fixture errors were corrected separately before treating the remaining red as product evidence |
| `baseline/evidence/rc-execution/red-nonzero-csv.sh` | 1 | old `run_cfst`: client rc=1 + valid CSV led to `run_cfst rc=0 candidates=3`; log `red-nonzero-csv.log` |

The scope/path/nonzero-CSV red runs are unmodified baseline behavior. Some later red/green
iteration logs were fixture-development iterations, not additional product
failures; do not count them as independent reproductions.

## Final automated checks

The first complete serial run, with raw logs and `commands.tsv` under
`/mnt/storage/cfi-rc-execution/work/evidence/rc-execution/final/`, had 21/21
processes exit 0. A later audit run under heavier shared-host load recorded a
20-second subprocess timeout in `measurement-path-status.py` and the
exported-helper path failure in `reuse-fresh-lifecycle.sh`; both raw failures
are retained under `final2/`. The 512-route case was given a 90-second limit
(scope and assertions unchanged) and passed in isolation in 25 seconds.
`reuse-fresh` exposed a missing fallback to `$CFIP_LIB_DIR/probe-exec` in the
new HTTPS readiness check; after that one-line production fallback, it passed
in isolation. Final `status-observation-metadata.py`,
`measurement-path-status.py`, `v2-status.sh`, `v2-executor-contract.sh` and
`reuse-fresh-lifecycle.sh` reruns all exited 0. `final2-sha256.txt` binds the
production files at the start of that audit, not the last two small follow-up
edits; current source remains in the shared working tree for integrator review.

```text
bash tests/v2-candidate-scope-contract.sh
bash tests/v2-candidate-scope-path-counterexample.sh
bash tests/v2-executor-contract.sh
bash tests/v2-status.sh
python3 tests/status-observation-metadata.py
python3 tests/measurement-path-status.py
bash tests/v2-single-cfst.sh
bash tests/cfst-version-contract.sh
bash tests/cfst-install-deadline.sh
bash tests/measurement-path-evidence.sh
bash tests/measurement-proxy-guard.sh
bash tests/measurement-direct-path.sh
bash tests/v2-candidate-budget.sh
bash tests/v2-cfst-exact-input.sh
python3 tests/run-early-failure-status.py
bash tests/adaptive-run-v2-lifecycle.sh
bash tests/reuse-fresh-lifecycle.sh
bash tests/reuse-loss-semantics.sh
bash tests/rill-context-requalification-lifecycle.sh
bash tests/v2-observation.sh
bash tests/observe-candidate-resolve.sh
```

Also run successfully at the frozen shell syntax/diff review:

```text
python3 tests/ci-test-inventory.py     rc=0
shellcheck -x -S error <changed shell files and new shell tests> rc=0
bash -n <changed shell files and new shell tests> rc=0
git diff --check <changed paths> rc=0
```

After the final review edits, `v2-executor-contract.sh`, `v2-single-cfst.sh`,
`v2-candidate-scope-contract.sh`, `reuse-fresh-lifecycle.sh`,
`status-observation-metadata.py`, `measurement-path-status.py` and
`v2-status.sh` were rerun and exited 0. The integrator should still run one
final combined gate on the exact merged working tree because other agents are
editing the same `cf-ip-auto-v2` and RPC/UI files concurrently.

## Coverage and limits

- Scope persistence/read validation covers 128, 256 and 512 unique addresses,
  a 513-item overflow, actual 512 with budget 128, invalid addresses, empty
  pools, malformed/non-array JSON, v4/v6 canonicalization and duplicate text
  aliases, address-family mismatch, `ip_type`/`candidate_budget` changes,
  Reuse/selected-only history and legacy records without completeness proof.
- The real resolver counterexample proves that omitting candidate 257 can
  change an `unsupported/local_output_interception_unresolved` result into a
  false direct result.
- Executor tests prove Native/Identity standard preparation, Mark-only
  preparation without a standard download, exact Mark version matching and
  CFST/HTTPS SO_MARK preflight, full-run ordering, pre-CFST recheck
  short-circuit, nonzero exit rejection despite parseable CSV, stale-CSV
  removal, zero-exit one-row upstream output acceptance and HTTPS
  activation-failure classification.
- RPC status is additive: `cfst_executor`, `cfst_last_run`,
  `measurementScopeTotal`, `measurementScopeCheckedCount`,
  `measurementScopeComplete`, `measurementScopePoolComplete`,
  `measurementScopeLimitedHistory`, `measurementScopeConfigMatches` and
  `candidateScope`. Legacy `cfst_version` / `cfst_installed` still describe
  only the standard CFST download. `candidateScope.authoritativeIps` is empty
  unless the current complete pool passed the authority check; old records
  remain visible but are `historyOnly`.
- Integration follow-up: on real OpenWrt BusyBox, `sort -u "$rows" -o "$rows"`
  wrote the sorted IP lines to stdout. Those lines preceded the JSON captured
  by `write_status`, invalidating the status projection even though the pool
  and authoritative resolver were correct (PassWall2 run
  `1797359518-9358-23185`). The integrator replaced it with an explicit
  stdout redirection plus rename and added a one-JSON-object stdout contract.
  The fixed normalizer returned `scopeComplete=true`, `checkedCount=1`,
  `totalCount=1` for that preserved pool on the BusyBox VM. The original run's
  already-written status is not rewritten or relabelled.
- These are host-side deterministic contracts, not a real public-internet
  CFST download test, a real SO_MARK kernel test, an OpenWrt IPK/APK install
  test or a full package/CI run. Those remain NOT RUN in this task and must
  not be inferred from this evidence.
