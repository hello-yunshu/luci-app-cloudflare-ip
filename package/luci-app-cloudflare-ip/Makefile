PKG_MAKEFILE_DIR:=$(dir $(abspath $(lastword $(MAKEFILE_LIST))))
include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-cloudflare-ip
include $(PKG_MAKEFILE_DIR)package-version.mk
PKG_RELEASE:=1
PKG_MAINTAINER:=yunshu
PKG_LICENSE:=GPL-3.0

include $(INCLUDE_DIR)/package.mk

define Package/luci-app-cloudflare-ip
  SECTION:=luci
  CATEGORY:=LuCI
  TITLE:=Cloudflare IP - Validated Cloudflare endpoint selection for OpenWrt
  # uhttpd is only used by the optional LAN Result Publisher. Do not install a
  # second web server on nginx/lighttpd systems; the publisher fails closed and
  # reports a missing runtime when it is enabled without uhttpd.
  # Transitional upgrade dependency: releases <= r4 run /etc/init.d/cf_ip stop
# from prerm-pkg, and their runtime helpers require the legacy JSON helper.
# opkg removes auto-installed orphan dependencies before running that old
# prerm, so keep it present for the r<=4 -> r6 upgrade path and through the
# 0.0.x patch releases before the next 0.1 version. Runtime code no longer
# calls it; remove it in the next 0.1 release after deciding how direct r<=4
# upgrades are handled.
DEPENDS:=+luci-base +bash +flock +curl +tar +ucode +ucode-mod-fs +ca-bundle +ca-certificates +jq +cloudflare-ip-mark-exec
  PKGARCH:=all
endef

define Package/luci-app-cloudflare-ip/description
OpenWrt plugin that selects the fastest Cloudflare IPs with
CloudflareSpeedTest, re-verifies every candidate against the real target
domains over HTTPS, and publishes the result to the hosts file and an
optional LAN endpoint. Includes Native ranking, Adaptive Measurement,
Reuse policy, Operational Health, and the optional Candidate Rill consumer
integration. Mark mode's measurement executables are supplied by the default
hard dependency cloudflare-ip-mark-exec. The Rill Runtime binary remains an
independently packaged optional dependency.
endef

define Package/luci-app-cloudflare-ip/conffiles
/etc/config/cf_ip
/etc/cf_ip
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./root ./htdocs $(PKG_BUILD_DIR)/
endef

define Build/Compile
	mkdir -p $(PKG_BUILD_DIR)/lmo; \
	for po_dir in $(CURDIR)/po/*/; do \
		[ -d "$$$$po_dir" ] || continue; \
		lang=$$$$(basename "$$$$po_dir"); \
		[ "$$$$lang" = "templates" ] && continue; \
		[ -f "$$$$po_dir/cloudflare-ip.po" ] || continue; \
		lmo_lang="$$$$lang"; \
		[ "$$$$lmo_lang" = "zh_Hans" ] && lmo_lang="zh-cn"; \
		if [ -x "$(STAGING_DIR_HOSTPKG)/bin/po2lmo" ]; then \
			"$(STAGING_DIR_HOSTPKG)/bin/po2lmo" "$$$$po_dir/cloudflare-ip.po" "$(PKG_BUILD_DIR)/lmo/cloudflare-ip.$$$$lmo_lang.lmo" || exit 1; \
		else \
			echo "ERROR: po2lmo not found at $(STAGING_DIR_HOSTPKG)/bin; build luci-base/host first" >&2; \
			exit 1; \
		fi; \
	done; \
	for file in root/usr/bin/cf-ip-auto-v2 root/usr/libexec/rpcd/cf_ip root/usr/libexec/cf-ip/support.sh htdocs/luci-static/resources/cloudflare-ip/utils.js; do \
		sed -i 's/@PKG_VERSION@/$(PKG_VERSION)/g; s/@PKG_RELEASE@/$(PKG_RELEASE)/g; s/@PKG_FULL_VERSION@/$(PKG_VERSION)-r$(PKG_RELEASE)/g' "$(PKG_BUILD_DIR)/$$$$file" || exit 1; \
	done
endef

define Package/luci-app-cloudflare-ip/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/root/usr/bin/cf-ip-auto-v2 $(1)/usr/bin/cf-ip-auto
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) $(PKG_BUILD_DIR)/root/etc/config/cf_ip $(1)/etc/config/
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/root/etc/init.d/cf_ip $(1)/etc/init.d/
	$(INSTALL_DIR) $(1)/lib/upgrade/keep.d
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/root/lib/upgrade/keep.d/luci-app-cloudflare-ip $(1)/lib/upgrade/keep.d/
	$(INSTALL_DIR) $(1)/usr/libexec/rpcd
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/root/usr/libexec/rpcd/cf_ip $(1)/usr/libexec/rpcd/
	$(INSTALL_DIR) $(1)/usr/libexec/cf-ip
	for script in writer-lock.sh common.sh config.sh status.sh source.sh candidate-scope.sh scheduler.sh cfst.sh support.sh direct-path.sh observe.sh adaptive-measurement.sh context-policy.sh validation-probes.sh validation-targets.sh probe-exec publisher.sh rill-disabled.sh candidate-rill.sh reuse.sh operational-health.sh hosts.sh mark-install.sh; do \
		$(INSTALL_BIN) $(PKG_BUILD_DIR)/root/usr/libexec/cf-ip/$$$$script $(1)/usr/libexec/cf-ip/; \
	done
	for module in cfip-adaptive-runtime-cli.uc cfip-adaptive-runtime-plan.uc cfip-adaptive-runtime.uc cfip-adaptive.uc cfip-cfst-cli.uc cfip-cfst.uc cfip-common-cli.uc cfip-common.uc cfip-context-cli.uc cfip-context.uc cfip-core-config.uc cfip-core-program.uc cfip-core-targets.uc cfip-core-text.uc cfip-core.uc cfip-hosts-cli.uc cfip-hosts.uc cfip-install-cli.uc cfip-install.uc cfip-json.uc cfip-mark-capability.uc cfip-mark-dp.uc cfip-mark-hosts.uc cfip-mark.uc cfip-observe-cli.uc cfip-observe.uc cfip-operational.uc cfip-probes-cli.uc cfip-probes.uc cfip-publish-cli.uc cfip-publish.uc cfip-report-cli.uc cfip-report.uc cfip-reuse.uc cfip-rill-cli.uc cfip-rill-context.uc cfip-rill-core.uc cfip-rill-domain.uc cfip-rill-flow.uc cfip-rill-flowtail.uc cfip-rill-history.uc cfip-rill-ops.uc cfip-rill-qualrecord.uc cfip-rpc-cli.uc cfip-runtime-cli.uc cfip-runtime-common.uc cfip-runtime-dp-compile.uc cfip-runtime-dp.uc cfip-runtime-source.uc cfip-runtime-v2.uc cfip-scope-cli.uc cfip-scope.uc cfip-state.uc cfip-status.uc cfip-support-cli.uc cfip-support.uc cfip-validation-autodetect.uc cfip-validation-cli.uc cfip-validation-common.uc cfip-validation-filtering.uc cfip-validation-resolvers.uc cfip-validation.uc; do \
		$(INSTALL_DATA) $(PKG_BUILD_DIR)/root/usr/libexec/cf-ip/$$$$module $(1)/usr/libexec/cf-ip/; \
	done
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/root/usr/libexec/cf-ip/migrate-self-update-url.sh $(1)/usr/libexec/cf-ip/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/root/usr/libexec/cf-ip/migrate-managed-config.sh $(1)/usr/libexec/cf-ip/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/root/usr/libexec/cf-ip/upgrade-preflight $(1)/usr/libexec/cf-ip/
	$(INSTALL_DIR) $(1)/etc/apk/commit_hooks.d
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/root/etc/apk/commit_hooks.d/50-cf-ip-upgrade $(1)/etc/apk/commit_hooks.d/
	$(INSTALL_DIR) $(1)/usr/share/cf-ip
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/root/usr/share/cf-ip/candidate-rill-feature-schema-v2.json $(1)/usr/share/cf-ip/
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/root/usr/share/cf-ip/rill-runtime-compat.json $(1)/usr/share/cf-ip/
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/root/usr/share/cf-ip/yun-openwrt-feed-usign.pub $(1)/usr/share/cf-ip/
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/root/usr/share/cf-ip/yun-feed.rsa.pub $(1)/usr/share/cf-ip/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/root/etc/init.d/cf_ip_publisher $(1)/etc/init.d/
	$(INSTALL_DIR) $(1)/www/luci-static/resources/view/cloudflare-ip
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/htdocs/luci-static/resources/view/cloudflare-ip/*.js $(1)/www/luci-static/resources/view/cloudflare-ip/
	$(INSTALL_DIR) $(1)/www/luci-static/resources/cloudflare-ip
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/htdocs/luci-static/resources/cloudflare-ip/*.js $(PKG_BUILD_DIR)/htdocs/luci-static/resources/cloudflare-ip/*.css $(1)/www/luci-static/resources/cloudflare-ip/
	$(INSTALL_DIR) $(1)/usr/share/luci/menu.d
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/root/usr/share/luci/menu.d/luci-app-cloudflare-ip.json $(1)/usr/share/luci/menu.d/
	$(INSTALL_DIR) $(1)/usr/share/rpcd/acl.d
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/root/usr/share/rpcd/acl.d/luci-app-cloudflare-ip.json $(1)/usr/share/rpcd/acl.d/
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/i18n
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/lmo/*.lmo $(1)/usr/lib/lua/luci/i18n/
endef

define Package/luci-app-cloudflare-ip/preinst
#!/bin/sh
[ "$${PKG_UPGRADE:-0}" = 1 ] || exit 0
[ -n "$${IPKG_INSTROOT}" ] && exit 0
[ ! -x /etc/init.d/cf_ip ] || /etc/init.d/cf_ip stop || { echo "cf_ip stop failed; refusing package upgrade" >&2; exit 1; }
[ ! -x /etc/init.d/cf_ip_publisher ] || /etc/init.d/cf_ip_publisher stop || { echo "cf_ip_publisher stop failed; refusing package upgrade" >&2; exit 1; }
# Check the old proxy transaction journals before the package manager replaces
# their recovery code. The old writer removed a transaction only after commit
# or successful rollback, so any surviving directory must be resolved manually.
for legacy_txn in "$${CFIP_RUNTIME_DIR:-/tmp/cf_ip}"/txn-*; do
	[ -e "$$legacy_txn" ] || [ -L "$$legacy_txn" ] || continue
	echo "unresolved legacy proxy transaction: $$legacy_txn; refusing upgrade and retaining the journal for manual recovery" >&2
	exit 1
done
exit 0
endef

define Package/luci-app-cloudflare-ip/postinst
#!/bin/sh
# Offline/rootfs installs cannot run the online lifecycle.
[ -n "$${IPKG_INSTROOT}" ] && exit 0
# Each step reports its own failure instead of being swallowed by a trailing
# "exit 0": an upgrade that cannot migrate or enable must not look successful.
if [ -x /usr/libexec/cf-ip/migrate-self-update-url.sh ]; then
	/usr/libexec/cf-ip/migrate-self-update-url.sh || { echo "cf-ip self-update URL migration failed" >&2; exit 1; }
fi
if [ -x /usr/libexec/cf-ip/migrate-managed-config.sh ]; then
	/usr/libexec/cf-ip/migrate-managed-config.sh || { echo "cf-ip managed config migration failed" >&2; exit 1; }
fi
# Package managers remove obsolete payloads, but preserved overlays and
# out-of-band upgrade paths can retain the retired helper; it is no longer
# shipped or referenced by the current runtime.
rm -f /usr/bin/cf-ip-auto-legacy
if [ -x /etc/init.d/cf_ip ]; then
	/etc/init.d/cf_ip enable || { echo "cf_ip enable failed" >&2; exit 1; }
fi
if [ "$(uci -q get cf_ip.hosts.enabled 2>/dev/null)" = 1 ] && [ -x /usr/bin/cf-ip-auto ]; then
	# Migration has already validated the new binding schema. An unreadable
	# or partially migrated configuration must not reach reconciliation as an
	# empty list and remove the existing managed block.
	/usr/bin/cf-ip-auto --hosts-sync >/dev/null || { echo "cf-ip Hosts state reconciliation failed; existing mappings were not replaced by an empty fallback" >&2; exit 1; }
fi
# Do not rewrite the global LuCI language here: this package only ships its
# own zh-cn catalog and must not change another package's configuration.
rm -f /tmp/luci-indexcache.*
rm -rf /tmp/luci-modulecache/
/etc/init.d/rpcd reload 2>/dev/null || true
if [ -f /tmp/cf_ip/status.json ] && [ ! -f /etc/cf_ip/status.json ]; then
	mkdir -p /etc/cf_ip || { echo "cf-ip status migration failed: cannot create /etc/cf_ip" >&2; exit 1; }
	mv /tmp/cf_ip/status.json /etc/cf_ip/status.json || { echo "cf-ip status migration failed" >&2; exit 1; }
	if [ -f /tmp/cf_ip/env_cache.json ]; then
		mv /tmp/cf_ip/env_cache.json /etc/cf_ip/env_cache.json || { echo "cf-ip env cache migration failed" >&2; exit 1; }
	fi
fi
exit 0
endef

define Package/luci-app-cloudflare-ip/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || { \
	/etc/init.d/cf_ip stop || { echo "cf_ip stop failed; refusing package removal" >&2; exit 1; }; \
	/etc/init.d/cf_ip_publisher stop || { echo "cf_ip_publisher stop failed; refusing package removal" >&2; exit 1; }; \
	if [ "$${PKG_UPGRADE:-0}" != 1 ] && [ -x /usr/bin/cf-ip-auto ]; then /usr/bin/cf-ip-auto --hosts-disable >/dev/null || { echo "cf-ip Hosts cleanup failed; refusing package removal" >&2; exit 1; }; fi; \
	/etc/init.d/cf_ip disable || { echo "cf_ip disable failed; refusing package removal" >&2; exit 1; }; \
	rm -f /tmp/luci-indexcache.*; \
	rm -rf /tmp/luci-modulecache/; \
	exit 0; \
}
endef

$(eval $(call BuildPackage,luci-app-cloudflare-ip))

define Package/luci-app-cloudflare-ip-rill
  SECTION:=luci
  CATEGORY:=LuCI
  TITLE:=Cloudflare IP optional Rill contextual learner integration
  DEPENDS:=+luci-app-cloudflare-ip +rill-runtime
  PKGARCH:=all
endef

define Package/luci-app-cloudflare-ip-rill/description
Deprecated compatibility package.
Rill consumer integration is included in luci-app-cloudflare-ip.
This package only retains dependency compatibility for existing installations.
endef

define Package/luci-app-cloudflare-ip-rill/install
	:
endef

$(eval $(call BuildPackage,luci-app-cloudflare-ip-rill))
