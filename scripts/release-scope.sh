#!/usr/bin/env bash
# Decide whether a successful CI commit should promote a GitHub Release.
# Prints "true" or "false" on stdout and an explanation on stderr.
set -euo pipefail

sha=""
tag=""
release_exists=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --sha)
      sha="${2:-}"
      shift 2
      ;;
    --tag)
      tag="${2:-}"
      shift 2
      ;;
    --release-exists)
      release_exists="${2:-}"
      shift 2
      ;;
    *)
      echo "unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [[ -z "$sha" || -z "$tag" || ( "$release_exists" != "0" && "$release_exists" != "1" ) ]]; then
  echo "usage: release-scope.sh --sha <commit> --tag <tag> --release-exists <0|1>" >&2
  exit 2
fi

if ! changed=$(git diff-tree --no-commit-id --name-only -r "${sha}^" "$sha"); then
  echo "unable to inspect commit $sha" >&2
  exit 2
fi

release_needed=false
while IFS= read -r path; do
  [[ -n "$path" ]] || continue
  case "$path" in
    docs/* | README | README.* | LICENSE | .gitignore | .github/*) ;;
    *)
      release_needed=true
      ;;
  esac
done <<< "$changed"

if [[ "$release_exists" == "1" ]]; then
  if [[ "$release_needed" == "false" ]]; then
    echo "documentation/CI-only change for already released $tag: release promotion is a clean no-op" >&2
  fi
else
  # A green CI run that qualifies a package version with no published Release
  # must promote even when the latest commit only adjusted docs or CI: the
  # previous version-producing commit may have failed CI while this tree
  # carries the pending package version.
  echo "package version $tag is not published yet: release promotion required" >&2
  release_needed=true
fi

printf '%s\n' "$release_needed"