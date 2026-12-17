#!/usr/bin/env bash
# Install one final CFI package into a dedicated disposable VM.
# Run on windows-ubuntu (192.168.3.223), or set REMOTE_ROOT/KEY accordingly.
set -euo pipefail

VM="${1:?usage: install-final.sh ui2410|apk2512 /path/to/cfi.package}"
PACKAGE="${2:?missing package path}"
ROOT="${CFIP_ENV_ROOT:-/mnt/storage/cfi-phase3-env}"
KEY="${CFIP_SSH_KEY:-$ROOT/assets/cfi_ed25519}"

case "$VM" in
  ui2410) port=12260; suffix=ipk ;;
  apk2512) port=12250; suffix=apk ;;
  *) echo "unknown VM: $VM" >&2; exit 2 ;;
esac

[[ -f "$PACKAGE" ]] || { echo "package not found: $PACKAGE" >&2; exit 2; }
ssh_opts=(-i "$KEY" -o BatchMode=yes -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=15 -p "$port" root@127.0.0.1)

cat "$PACKAGE" | ssh "${ssh_opts[@]}" "cat >/tmp/cfi-final.$suffix"
if [[ "$suffix" == ipk ]]; then
  ssh "${ssh_opts[@]}" "opkg install /tmp/cfi-final.ipk"
else
  ssh "${ssh_opts[@]}" "apk add --allow-untrusted /tmp/cfi-final.apk"
fi
