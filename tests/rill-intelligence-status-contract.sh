#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
grep -Eq 'evidenceAggregate' "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/cfip-status.uc"
grep -Eq 'confidenceLevel|confidenceReasons|nativeRillTop1Agreement|rillTop3Overlap' "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/cfip-status.uc"
grep -rEq 'currentContextFingerprint|contextChangedAt|holdoutFailures|comparableDecisions' "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/candidate-rill.sh" "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/cfip-rill-flow.uc" "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/cfip-rill-domain.uc"
echo 'Intelligence status and diagnostics contract passed'
