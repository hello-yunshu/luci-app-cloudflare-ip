# Offline package preflight

Collect the qualification manifest and public IPK/APK from one exact CI run and attempt. Use `scripts/download-qualification-artifact.py` to check the source workflow head SHA and select attempt-scoped artifact names. Keep the downloaded metadata and migration details. Put only the two public package files in a separate release directory.

Run against the exact tested commit recorded in the manifest:

```sh
python3 scripts/release-preflight.py qualification.json release \
  --commit TESTED_COMMIT --run-id RUN_ID --run-attempt ATTEMPT \
  --apk-bin /absolute/path/to/local/apk --output preflight-receipt.json
```

The supplied apk tool must be available locally. An offline Docker adapter must use an already present image, `--pull never`, `--network none`, and a read-only package mount. The command does not download packages or create tags, Releases, feeds, or uploads. It rejects an existing receipt path so a failed rerun cannot leave an older receipt looking current.

The same strict qualification and actual metadata/byte validator used by release collection checks required jobs, SHA/run/attempt, Runtime pins, generic migration matrices, public package identity, size and SHA-256. A successful receipt records the manifest and package digests. Missing or modified package bytes and mismatched provenance fail without a success receipt.

A PR workflow can test a merge commit distinct from its head SHA. Preserve both identities: the run API identifies its source head; qualification records the actual tested commit. Prove tree equality explicitly when using that result for the head. A later source change requires fresh qualification. Preflight does not complete device acceptance or authorize publication. Migration tests with fixture dependencies and offline package roots do not prove online init/procd behavior.

Current CI also runs `tests/release-preflight-real.py` against the same run's two public SDK packages. Its positive path uses real metadata readers; isolated mutations must reject wrong provenance, ineligible manifests, path traversal, swapped hashes, Runtime pin changes, same-size byte changes, extra packages, and symlinks. Canonical packages are never mutated. The job prefetches the APK inspector image, then uses `CFIP_APK_OFFLINE=1` for no-pull, network-disabled metadata inspection. A failure prevents a successful qualification job.
