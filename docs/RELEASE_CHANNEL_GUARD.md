# Release channel policy — expected behavior

`release-channel.json` is the single source of truth for the publication channel. `release.yml` promotes **both** channels automatically on `main`:

| Channel | Published as | `make_latest` |
|---|---|---|
| `prerelease` | GitHub prerelease | `false` |
| `stable` | full GitHub Release | `true` |

Automatic promotion replaced the manual Stable Gate on **2026-11-23** by owner decision. Only the manual promotion step was removed — the exact-SHA qualification manifest and the immutable tag guard remain mandatory for both channels, so nothing is published that failed verification.

## What a red `Build and Release` run means now

Every failure is a real problem. There is no longer an "expected red run" state.

| Job | Meaning when it fails |
|---|---|
| `changes` | commit classification failed |
| `check-qualification` | channel unsupported/unparsable, qualification manifest invalid or missing, or release not eligible for the exact SHA |
| `collect` | asset download, checksum or release-asset contract failed |
| `release` | tag collision / immutability guard failed, or asset upload failed |

## Rules

- Do **not** bypass or comment out the qualification or tag-immutability checks.
- Do **not** hand-edit `release-channel.json` to make a failing run pass.
- Changing channel is a policy change: update `release-channel.json` **and** `tests/release-channel-contract.sh` together, so the contract test keeps matching the workflow.
- A tag is immutable: `scripts/guard-release-tag.sh` refuses to reuse a tag that points at a different SHA.
- A docs-only push is a clean no-op (`changes` classifies `docs/*`, `README*`, `LICENSE`, `.gitignore` as non-release).
