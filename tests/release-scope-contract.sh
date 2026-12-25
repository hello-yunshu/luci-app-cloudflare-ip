#!/usr/bin/env bash
# Regression contract for release scope: a green CI run whose tree still
# carries an unpublished package version must promote even when the latest
# commit only touched docs or CI files.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCOPE="$ROOT/scripts/release-scope.sh"
WORKFLOW="$ROOT/.github/workflows/release.yml"

test -x "$SCOPE"
grep -Fq 'scripts/release-scope.sh' "$WORKFLOW"
grep -Fq 'gh release view' "$WORKFLOW"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
git init -q
git config user.email contract@example.invalid
git config user.name contract

git commit -q --allow-empty -m base
mkdir -p docs .github/workflows
echo 'doc' > docs/note.md
echo '# readme' > README.md
echo 'name: CI' > .github/workflows/ci.yml
echo 'ignored' > .gitignore
git add -A
git commit -q -m 'docs and CI only'
docs_sha=$(git rev-parse HEAD)

out=$(bash "$SCOPE" --sha "$docs_sha" --tag v3.2.1-5 --release-exists 1)
test "$out" = false
out=$(bash "$SCOPE" --sha "$docs_sha" --tag v3.2.1-5 --release-exists 0)
test "$out" = true

echo 'script' > release-helper.txt
git add release-helper.txt
git commit -q -m 'scripts only'
scripts_sha=$(git rev-parse HEAD)
out=$(bash "$SCOPE" --sha "$scripts_sha" --tag v3.2.1-5 --release-exists 1)
test "$out" = true

echo 'package' > package-change.txt
git add package-change.txt
git commit -q -m 'package change'
package_sha=$(git rev-parse HEAD)
out=$(bash "$SCOPE" --sha "$package_sha" --tag v3.2.1-5 --release-exists 1)
test "$out" = true

echo 'release scope contract passed'