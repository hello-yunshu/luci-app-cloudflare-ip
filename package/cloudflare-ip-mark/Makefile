# CFI SO_MARK measurement executables (default hard dependency of the main package).
# CFST is rebuilt from the pinned upstream GPL-3.0 source, never downloaded as
# an unverified prebuilt binary. The small libcurl adapter covers HTTPS pins.
include $(TOPDIR)/rules.mk

PKG_NAME:=cloudflare-ip-mark-exec
include $(TOPDIR)/package-version.mk
PKG_RELEASE:=8
PKG_SOURCE:=cfst-v2.3.5.tar.gz
PKG_SOURCE_URL:=https://github.com/XIU2/CloudflareSpeedTest/archive/refs/tags
PKG_SOURCE_URL_FILE:=v2.3.5.tar.gz
PKG_HASH:=50cdb7fe8fba26b5e2564772605860a5b8843b797b7f8ab58626d5e1a493b00f
PKG_BUILD_DIR:=$(BUILD_DIR)/CloudflareSpeedTest-2.3.5

PKG_LICENSE:=GPL-3.0-only
PKG_LICENSE_FILES:=LICENSE
PKG_MAINTAINER:=yunshu

PKG_BUILD_DEPENDS:=golang/host curl
PKG_BUILD_PARALLEL:=1

GO_PKG:=github.com/XIU2/CloudflareSpeedTest
GO_PKG_BUILD_PKG:=github.com/XIU2/CloudflareSpeedTest
GO_PKG_LDFLAGS_X:=main.version=v2.3.5-cfi-mark

include $(INCLUDE_DIR)/package.mk
include $(TOPDIR)/feeds/packages/lang/golang/golang-package.mk

# The tested CFST binary is CGO-free/static. Do not inherit the feed's default
# CGO_ENABLED=1/external linker configuration for this executable.
GO_PKG_VARS += CGO_ENABLED=0
GO_PKG_DEFAULT_LDFLAGS := -buildid '$(SOURCE_DATE_EPOCH)'

define Package/cloudflare-ip-mark-exec
  SECTION:=net
  CATEGORY:=Network
  TITLE:=CFI SO_MARK measurement executables
  URL:=https://github.com/hello-yunshu/luci-app-cloudflare-ip
  DEPENDS:=$(GO_ARCH_DEPENDS) +libcurl
  PROVIDES:=cfip-mark-exec-abi-1
endef

define Package/cloudflare-ip-mark-exec/description
  Default dependency executables used when luci-app-cloudflare-ip proves that
  an existing output exemption matches a literal packet mark. Contains a patched
  CloudflareSpeedTest v2.3.5 and a restricted HTTPS measurement adapter.
  Installation alone does not enable Mark mode or modify firewall rules; Mark
  mode still requires runtime preflight and path evidence (fail-closed).
endef

define Build/Prepare
	$(call Build/Prepare/Default)
	$(CP) ./src/cfst-v2.3.5-so-mark.patch $(PKG_BUILD_DIR)/
	(cd $(PKG_BUILD_DIR) && patch -p1 < cfst-v2.3.5-so-mark.patch)
	$(CP) ./src/cfip-mark-curl.c $(PKG_BUILD_DIR)/
endef

define Build/Compile
	grep -n 'preflightOnly' $(PKG_BUILD_DIR)/main.go
	$(call GoPackage/Build/Compile)
	$(TARGET_CC) $(TARGET_CFLAGS) $(TARGET_CPPFLAGS) $(TARGET_LDFLAGS) \
		-I$(STAGING_DIR)/usr/include -L$(STAGING_DIR)/usr/lib \
		-Wl,-rpath-link,$(STAGING_DIR)/usr/lib \
		-o $(PKG_BUILD_DIR)/cfip-mark-curl $(PKG_BUILD_DIR)/cfip-mark-curl.c -lcurl
endef

define Package/cloudflare-ip-mark-exec/install
	$(INSTALL_DIR) $(1)/usr/libexec/cf-ip
	$(INSTALL_BIN) $(GO_PKG_BUILD_BIN_DIR)/CloudflareSpeedTest $(1)/usr/libexec/cf-ip/cfst-mark
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/cfip-mark-curl $(1)/usr/libexec/cf-ip/cfip-mark-curl
	$(INSTALL_DATA) ./src/cfst-mark_version.txt $(1)/usr/libexec/cf-ip/cfst-mark_version.txt
	$(INSTALL_DIR) $(1)/usr/share/cf-ip
	$(INSTALL_DATA) ./src/mark-exec-compat.json $(1)/usr/share/cf-ip/mark-exec-compat.json
	# Existing preflight reads beside the executables; keep both records identical.
	$(INSTALL_DATA) ./src/mark-exec-compat.json $(1)/usr/libexec/cf-ip/mark-exec-compat.json
	$(INSTALL_DIR) $(1)/usr/share/doc/cloudflare-ip-mark-exec
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/LICENSE $(1)/usr/share/doc/cloudflare-ip-mark-exec/CFST-LICENSE
	$(INSTALL_DATA) ./src/cfst-v2.3.5-so-mark.patch $(1)/usr/share/doc/cloudflare-ip-mark-exec/cfst-v2.3.5-so-mark.patch
endef

$(eval $(call GoBinPackage,cloudflare-ip-mark-exec))
$(eval $(call BuildPackage,cloudflare-ip-mark-exec))
