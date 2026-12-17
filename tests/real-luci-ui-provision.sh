#!/usr/bin/env bash
set -euo pipefail

CONTAINER="${1:-cfip-ui-gate}"
PORT="${2:-18080}"
LANG_CODE="${CFIP_UI_LANG:-en}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/package/luci-app-cloudflare-ip"
TMP_IPK="$(mktemp -t cfip-ui-base-XXXXXX.ipk)"

for command in docker; do
	command -v "$command" >/dev/null || { echo "missing host command: $command" >&2; exit 1; }
done

docker exec "$CONTAINER" sh -c '
	set -eu
	for command in bash jq curl; do
		command -v "$command" >/dev/null || { echo "missing container command: $command" >&2; exit 1; }
	done
	mkdir -p /etc/cf_ip /usr/libexec/cf-ip /usr/libexec/rpcd /usr/share/cf-ip \
		/usr/share/luci/menu.d /usr/share/rpcd/acl.d \
		/www/luci-static/resources/view/cloudflare-ip \
		/www/luci-static/resources/cloudflare-ip
'

# Register the package the way a device does: opkg runs the postinst and rpcd
# picks the shipped ACL up natively. The published release ipk is used only to
# create that state; the working tree is copied over it immediately below, so
# the assertions still run against the code under test.
RELEASE_IPK_URL="${CFIP_UI_BASE_IPK_URL:-https://github.com/hello-yunshu/luci-app-cloudflare-ip/releases/download/v3.1.0-1/luci-app-cloudflare-ip_3.1.0-r1_all.ipk}"
if curl -fsSL --max-time 60 -o "$TMP_IPK" "$RELEASE_IPK_URL"; then
	docker exec "$CONTAINER" mkdir -p /tmp/pkg
	docker cp "$TMP_IPK" "$CONTAINER:/tmp/pkg/base.ipk"
	docker exec "$CONTAINER" sh -c 'opkg install --force-depends /tmp/pkg/base.ipk 2>&1 | tail -n 3'
	echo "native install: opkg installed the package control scripts and ACL"
else
	echo "native install skipped: unable to fetch the reference ipk" >&2
fi

docker cp "$PKG/htdocs/luci-static/resources/view/cloudflare-ip/." "$CONTAINER:/www/luci-static/resources/view/cloudflare-ip/"
docker cp "$PKG/htdocs/luci-static/resources/cloudflare-ip/." "$CONTAINER:/www/luci-static/resources/cloudflare-ip/"
docker cp "$PKG/root/usr/share/luci/menu.d/luci-app-cloudflare-ip.json" "$CONTAINER:/usr/share/luci/menu.d/"
docker cp "$PKG/root/usr/share/rpcd/acl.d/luci-app-cloudflare-ip.json" "$CONTAINER:/usr/share/rpcd/acl.d/"
docker cp "$PKG/root/usr/bin/cf-ip-auto-v2" "$CONTAINER:/usr/bin/cf-ip-auto"
docker cp "$PKG/root/usr/bin/cf-ip-auto-legacy" "$CONTAINER:/usr/bin/cf-ip-auto-legacy"
docker cp "$PKG/root/usr/libexec/cf-ip/." "$CONTAINER:/usr/libexec/cf-ip/"
docker cp "$PKG/root/usr/libexec/rpcd/cf_ip" "$CONTAINER:/usr/libexec/rpcd/cf_ip"
docker cp "$PKG/root/etc/config/cf_ip" "$CONTAINER:/etc/config/cf_ip"
docker cp "$PKG/root/etc/init.d/cf_ip" "$CONTAINER:/etc/init.d/cf_ip"
docker cp "$PKG/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json" "$CONTAINER:/usr/share/cf-ip/"

if [ -n "${CFIP_UI_LMO:-}" ]; then
	LMO_LANG="${CFIP_UI_LMO_LANG:-$LANG_CODE}"
	[ "$LMO_LANG" = "zh_cn" ] && LMO_LANG="zh-cn"
	docker exec "$CONTAINER" mkdir -p /usr/lib/lua/luci/i18n
	docker cp "$CFIP_UI_LMO" "$CONTAINER:/usr/lib/lua/luci/i18n/cloudflare-ip.$LMO_LANG.lmo"
fi

PKG_VERSION="$(cat "$ROOT/VERSION")"
PKG_RELEASE="$(sed -n 's/^PKG_RELEASE:=//p' "$PKG/Makefile" | head -n1)"
PKG_FULL_VERSION="$PKG_VERSION-r$PKG_RELEASE"

docker exec "$CONTAINER" sh -c "
	set -eu
	chmod +x /usr/bin/cf-ip-auto /usr/bin/cf-ip-auto-legacy /usr/libexec/rpcd/cf_ip /etc/init.d/cf_ip
	for script in /usr/libexec/cf-ip/*.sh; do chmod +x \"\$script\"; done
	sed -i 's|@PKG_VERSION@|$PKG_VERSION|g; s|@PKG_RELEASE@|$PKG_RELEASE|g; s|@PKG_FULL_VERSION@|$PKG_FULL_VERSION|g' \
		/usr/bin/cf-ip-auto /usr/libexec/rpcd/cf_ip /www/luci-static/resources/cloudflare-ip/utils.js
	uci set uhttpd.main.listen_http='127.0.0.1:$PORT'
	uci set uhttpd.main.listen_https=''
	uci set uhttpd.main.ubus_prefix='/ubus'
	uci set luci.main.mediaurlbase='/luci-static/bootstrap'
	uci set luci.main.lang='$LANG_CODE'
	uci commit uhttpd
	uci commit luci
	rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache
	# A stock device ships a root login entry with wildcard ACLs. Without it the
	# session logs in but every uci/get returns -32002 Access denied, so the view
	# never renders. Assert the entry rather than assuming the image has it.
	uci -q get rpcd.@login[0] >/dev/null 2>&1 || uci add rpcd login >/dev/null
	uci set rpcd.@login[0].username='root'
	# No password option: rpcd then verifies the system credential written to
	# /etc/shadow below. The read/write lists are ACL *group names*, so the
	# package group has to be named explicitly; a literal '*' grants nothing.
	uci -q delete rpcd.@login[0].read
	uci add_list rpcd.@login[0].read='luci-base'
	uci add_list rpcd.@login[0].read='luci-app-cloudflare-ip'
	uci -q delete rpcd.@login[0].write
	uci add_list rpcd.@login[0].write='luci-base'
	uci add_list rpcd.@login[0].write='luci-app-cloudflare-ip'
	uci commit rpcd
	/etc/init.d/rpcd restart >/dev/null 2>&1
	/etc/init.d/uhttpd restart >/dev/null 2>&1
"

# Even after a native opkg install the container image gives the root session no
# usable uci ACL, so the view still dies on uci/get -32002. A stock device grants
# root a wildcard session; reproduce that breadth with a group that exists only
# inside this disposable container. The package's own ACL file stays untouched.
TMP_ACL="$(mktemp -t cfip-ui-acl-XXXXXX.json)"
cat > "$TMP_ACL" <<'ACL'
{"ui-gate-root": {"description": "container-only wildcard for the disposable UI session", "read": {"ubus": "*", "uci": "*", "file": {"*": ["*"]}}, "write": {"ubus": "*", "uci": "*"}}}
ACL
docker cp "$TMP_ACL" "$CONTAINER:/usr/share/rpcd/acl.d/zz-ui-gate-root.json"
rm -f "$TMP_ACL"
docker exec "$CONTAINER" sh -c '
	set -eu
	uci -q delete rpcd.@login[0].read
	uci add_list rpcd.@login[0].read="ui-gate-root"
	uci -q delete rpcd.@login[0].write
	uci add_list rpcd.@login[0].write="ui-gate-root"
	uci commit rpcd
	/etc/init.d/rpcd restart >/dev/null 2>&1
	/etc/init.d/uhttpd restart >/dev/null 2>&1
'

# Report the ACL that the running rpcd actually serves, so a later Access denied
# is attributable to the session and not to the page.
docker exec "$CONTAINER" sh -c 'uci -q show rpcd 2>&1' || true

# Report what the daemon actually exposes so a /ubus 404 is attributable.
docker exec "$CONTAINER" sh -c 'ubus list 2>&1 | head -n 5; uci -q get uhttpd.main.ubus_prefix 2>&1' || true

: "${CFIP_UI_PASSWORD:?set a disposable password for the isolated UI container}"
if command -v openssl >/dev/null && HASH="$(openssl passwd -6 -salt cfi-ui "$CFIP_UI_PASSWORD" 2>/dev/null)"; then
	:
else
	HASH="$(docker exec -e CFIP_UI_PASSWORD="$CFIP_UI_PASSWORD" "$CONTAINER" sh -c 'openssl passwd -6 -salt cfi-ui "$CFIP_UI_PASSWORD"')"
fi
docker exec "$CONTAINER" sh -c "sed -i 's|^root:[^:]*:|root:$HASH:|' /etc/shadow"

for attempt in 1 2 3 4 5 6 7 8 9 10; do
	status="$(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/cgi-bin/luci/" 2>/dev/null || true)"
	if [ "$status" = 200 ] || [ "$status" = 302 ] || [ "$status" = 403 ]; then
		# A page that only shows its loader means the static stack is broken.
		# Report the asset status codes so that failure names the missing file
		# instead of timing out on an invisible login form.
		asset_failures=0
		# uhttpd's ubus endpoint only answers JSON-RPC POST; a GET is not a
		# usable probe. Ask it to list the bus and require a JSON-RPC reply.
		ubus_code="$(curl -sS --max-time 5 -o /tmp/ubus-probe -w '%{http_code}' \
			-X POST -H 'Content-Type: application/json' \
			-d '{"jsonrpc":"2.0","id":1,"method":"list","params":{}}' \
			"http://127.0.0.1:$PORT/ubus/" 2>/dev/null || true)"
		ubus_body="$(head -c 120 /tmp/ubus-probe 2>/dev/null | tr '\n' ' ')"
		echo "ubus endpoint -> $ubus_code | $ubus_body"
		case "$ubus_code:$ubus_body" in
			200:*jsonrpc*) ;;
			*)
				# Every LuCI view is filled in through /ubus/; without a working
				# ubus endpoint the module loads but the page stays empty, which
				# looks like a missing heading rather than a transport failure.
				echo "LuCI RPC endpoint is not usable: /ubus/ -> $ubus_code | $ubus_body" >&2
				exit 1
				;;
		esac
		for asset in /luci-static/resources/luci.js /luci-static/bootstrap/cascade.css \
			/cgi-bin/luci/admin/translations/$LANG_CODE; do
			probe="$(curl -sS --max-time 3 -o /tmp/cfip-asset -w '%{http_code} %{content_type} %{size_download}' \
				"http://127.0.0.1:$PORT$asset" 2>/dev/null || true)"
			echo "asset $asset -> $probe | $(head -c 60 /tmp/cfip-asset 2>/dev/null | tr '\n' ' ')"
			code="${probe%% *}"
			case "$asset" in
				/luci-static/resources/luci.js) [ "$code" = 200 ] || asset_failures=1 ;;
			esac
		done
		if [ "$asset_failures" -ne 0 ]; then
			echo "LuCI static assets are not served from the container" >&2
			exit 1
		fi
		echo "provisioned $CONTAINER on 127.0.0.1:$PORT lang=$LANG_CODE"
		exit 0
	fi
	sleep 1
done
echo "uhttpd did not become ready on 127.0.0.1:$PORT" >&2
exit 1
