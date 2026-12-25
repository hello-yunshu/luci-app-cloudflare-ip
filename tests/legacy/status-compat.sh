#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/_helpers.sh"
status_source="$PKG/root/usr/libexec/cf-ip/cfip-status.uc"
grep -Fq 'running:' "$status_source"
grep -Fq 'active_run:' "$status_source"
grep -Fq 'env: { tar:' "$status_source"
echo 'status compatibility fields remain readable'
