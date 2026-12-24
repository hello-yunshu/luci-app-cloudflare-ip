#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${1:?manifest output path required}"
RESULTS="${RESULTS:?qualification job results JSON required}"
ARTIFACTS="${ARTIFACTS:-[]}"
ASSET_FILES="${ASSET_FILES:-[]}"
MARK_ASSET_FILES="${MARK_ASSET_FILES:-[]}"
MARK_CONTRACT="${MARK_CONTRACT:-null}"
RILL_EVIDENCE="${RILL_EVIDENCE:-}"
[[ -n "$RILL_EVIDENCE" ]] || RILL_EVIDENCE='{}'
if [[ -z "${PACKAGE_MIGRATION:-}" ]]; then PACKAGE_MIGRATION='{}'; fi
commit="${GITHUB_SHA:?GITHUB_SHA required}"; run_id="${GITHUB_RUN_ID:?GITHUB_RUN_ID required}"; run_attempt="${GITHUB_RUN_ATTEMPT:?GITHUB_RUN_ATTEMPT required}"
release_eligible=false
if python3 "$ROOT/scripts/qualification_jobs.py" <<<"$RESULTS" >/dev/null; then release_eligible=true; fi
jsonq -n --arg commit "$commit" --argjson runId "$run_id" --argjson runAttempt "$run_attempt" --arg generatedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --argjson jobs "$RESULTS" --argjson artifacts "$ARTIFACTS" --argjson assetFiles "$ASSET_FILES" --argjson markAssets "$MARK_ASSET_FILES" --argjson markContract "$MARK_CONTRACT" --argjson rill "$RILL_EVIDENCE" --argjson migration "$PACKAGE_MIGRATION" --argjson releaseEligible "$release_eligible" \
  '{schemaVersion:1,commit:$commit,runId:$runId,runAttempt:$runAttempt,generatedAt:$generatedAt,jobs:$jobs,artifacts:$artifacts,assetFiles:$assetFiles,markAssets:$markAssets,markContract:$markContract,rill:$rill,packageMigration:$migration,qualificationState:(if $releaseEligible then "automated-qualification" else "incomplete" end),releaseEligible:$releaseEligible}' >"$OUTPUT"
python3 "$ROOT/scripts/validate-qualification-evidence.py" "$OUTPUT" --commit "$commit"
echo "evidence manifest written: $OUTPUT"
