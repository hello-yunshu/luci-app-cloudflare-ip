#!/usr/bin/env bash
# Real-container regression drill for the r4 -> current opkg upgrade path.
# Release v3.2.1-4's prerm runs /etc/init.d/cf_ip stop, whose r4 helper uses
# the legacy JSON helper.  When the new recipe drops that dependency, opkg
# removes the auto-installed helper as an orphan before the old prerm and the
# upgrade fails.  This drill installs the real r4 IPK, lets opkg auto-install
# its dependencies, upgrades to the newly built IPK pair, and requires success.
#
# usage: legacy-jq-upgrade-drill.sh --old-ipk FILE --old-mark-ipk FILE --new-main-ipk FILE [--image IMG]
set -euo pipefail

OLD=""; OLD_MARK=""; NEW_MAIN=""; IMAGE="openwrt/rootfs:x86_64-24.10.8"
while [ $# -gt 0 ]; do
	case "$1" in
		--old-ipk) OLD="$2"; shift 2 ;;
		--new-main-ipk) NEW_MAIN="$2"; shift 2 ;;
		--old-mark-ipk) OLD_MARK="$2"; shift 2 ;;
		--image) IMAGE="$2"; shift 2 ;;
		*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done
[ -f "$OLD" ] && [ -f "$OLD_MARK" ] && [ -f "$NEW_MAIN" ] || {
	echo "usage: $0 --old-ipk FILE --old-mark-ipk FILE --new-main-ipk FILE [--image IMG]" >&2
	exit 2
}

EXPECTED_VERSION="$(basename "$NEW_MAIN" | sed -n 's/^luci-app-cloudflare-ip_\(.*\)_all\.ipk$/\1/p')"
[ -n "$EXPECTED_VERSION" ] || {
	echo "unable to determine expected package version from $NEW_MAIN" >&2
	exit 2
}

WORK="$(mktemp -d)"
CONTAINER="cfip-legacy-upgrade-$$"
cleanup() {
	docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
	rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

# Build a tiny dependency-satisfying placeholder for the retired optional
# runtime manager that r4 declares. It is installed before r4 and is not the
# subject of the orphan-cleanup bug under test.
mkdir -p "$WORK/dummy/control" "$WORK/dummy/data"
cat >"$WORK/dummy/control/control" <<'EOF'
Package: rill-runtime-manager
Version: 1.0.0-r7
Architecture: all
Maintainer: test
Description: upgrade drill dependency placeholder
EOF
(tar -czf "$WORK/dummy/control.tar.gz" -C "$WORK/dummy/control" .)
(tar -czf "$WORK/dummy/data.tar.gz" -C "$WORK/dummy/data" .)
printf '2.0\n' >"$WORK/dummy/debian-binary"
(tar -czf "$WORK/rill-runtime-manager-dummy.ipk" -C "$WORK/dummy" debian-binary control.tar.gz data.tar.gz)

docker run -d --platform linux/amd64 --name "$CONTAINER" --privileged "$IMAGE" sleep infinity >/dev/null
sleep 1
docker cp "$WORK/rill-runtime-manager-dummy.ipk" "$CONTAINER:/tmp/rill-manager.ipk" >/dev/null
docker cp "$OLD" "$CONTAINER:/tmp/old.ipk" >/dev/null
docker cp "$NEW_MAIN" "$CONTAINER:/tmp/new-main.ipk" >/dev/null
docker cp "$OLD_MARK" "$CONTAINER:/tmp/old-mark.ipk" >/dev/null

set +e
docker exec -e EXPECTED_VERSION="$EXPECTED_VERSION" "$CONTAINER" sh -c '
	set -eu
	umask 022
	mkdir -p /var/lock /usr/local/bin
	cat >/usr/local/bin/wget <<"WRAPPER"
#!/bin/sh
exec /bin/uclient-fetch -T 20 "$@"
WRAPPER
	chmod +x /usr/local/bin/wget
	export PATH="/usr/local/bin:$PATH"
	i=0
	while [ "$i" -lt 4 ]; do
		opkg update >/tmp/opkg-update.log 2>&1 && break
		i=$((i + 1)); sleep 2
	done
	[ "$i" -lt 4 ]
	install_retry() {
		log="$1"; shift
		i=0
		while [ "$i" -lt 4 ]; do
			opkg install "$@" >"$log" 2>&1 && return 0
			i=$((i + 1)); sleep 2
		done
		return 1
	}
	install_retry /tmp/rill-manager.log /tmp/rill-manager.ipk
	install_retry /tmp/old-mark-install.log /tmp/old-mark.ipk
	install_retry /tmp/old-install.log /tmp/old.ipk
	opkg status jq >/tmp/jq-status.txt 2>&1
	grep -q "Status: install ok installed" /tmp/jq-status.txt
	install_retry /tmp/upgrade.log /tmp/new-main.ipk
	opkg status luci-app-cloudflare-ip | grep -q "Version: $EXPECTED_VERSION"
	/usr/bin/cf-ip-auto --version >/tmp/version.json 2>&1
	grep -q "\"package_version\":\"$EXPECTED_VERSION\"" /tmp/version.json
	opkg status jq >/tmp/jq-after.txt 2>&1
	echo "legacy upgrade drill passed: $(opkg list-installed luci-app-cloudflare-ip | tr -s " ")"
	echo "version: $(cat /tmp/version.json)"
' >"$WORK/output.txt" 2>&1
rc=$?
set -e
cat "$WORK/output.txt"
if [ "$rc" -ne 0 ]; then
	echo "legacy upgrade drill failed (rc=$rc)" >&2
	for log in old-mark-install.log old-install.log jq-status.txt upgrade.log version.json jq-after.txt; do
		if docker exec "$CONTAINER" test -f "/tmp/$log" >/dev/null 2>&1; then
			echo "=== /tmp/$log ===" >&2
			docker exec "$CONTAINER" cat "/tmp/$log" >&2 || true
		fi
	done
	exit "$rc"
fi
if grep -q 'Collected errors\|prerm script' "$WORK/output.txt"; then
	echo "legacy upgrade drill reported package-manager errors" >&2
	exit 1
fi
trap - EXIT INT TERM
cleanup
echo "PASS legacy r4 -> current opkg upgrade drill"