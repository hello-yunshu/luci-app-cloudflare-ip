#!/usr/bin/env bash
_CFI_TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
_CFI_TEST_ROOT="$_CFI_TEST_DIR"
while [ ! -f "$_CFI_TEST_ROOT/scripts/jsonq.py" ] && [ "$_CFI_TEST_ROOT" != "/" ]; do
    _CFI_TEST_ROOT="$(dirname "$_CFI_TEST_ROOT")"
done
export PATH="$_CFI_TEST_ROOT/scripts:$PATH"
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
RESULTS='{"host-contract":{"result":"failure"}}' \
  GITHUB_SHA=0123456789012345678901234567890123456789 GITHUB_RUN_ATTEMPT=1 GITHUB_RUN_ID=123 \
  bash "$ROOT/tests/evidence-manifest.sh" "$TMP/manifest.json"
jsonq -e '.releaseEligible==false and .rill=={} and .qualificationState=="incomplete" and (has("stableSourceArchiveSha256")|not)' "$TMP/manifest.json" >/dev/null
RESULTS='{"host-contract":{"result":"failure"}}' PACKAGE_MIGRATION='{"schemaVersion":1}' \
  GITHUB_SHA=0123456789012345678901234567890123456789 GITHUB_RUN_ATTEMPT=1 GITHUB_RUN_ID=124 \
  bash "$ROOT/tests/evidence-manifest.sh" "$TMP/manifest-with-migration.json"
jsonq -e '.packageMigration.schemaVersion==1 and .releaseEligible==false' "$TMP/manifest-with-migration.json" >/dev/null
echo 'Evidence manifest default JSON contract passed'
