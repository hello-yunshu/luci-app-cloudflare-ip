#!/usr/bin/env python3
"""Resolve and download the OpenWrt 24.10 x86_64 IPK closure for a root set."""
import gzip, os, re, sys, urllib.request

IDX = "/tmp/owrt/idx"
OUT = "/tmp/owrt/pkgs"
FEEDS = {
    "targets": "targets_x86_64_packages",
    "base": "packages_x86_64_base",
    "luci": "packages_x86_64_luci",
    "packages": "packages_x86_64_packages",
}
BASES = {
    "targets": "https://downloads.openwrt.org/releases/24.10.0/targets/x86/64/packages",
    "base": "https://downloads.openwrt.org/releases/24.10.0/packages/x86_64/base",
    "luci": "https://downloads.openwrt.org/releases/24.10.0/packages/x86_64/luci",
    "packages": "https://downloads.openwrt.org/releases/24.10.0/packages/x86_64/packages",
}
# Virtual / toolchain names satisfied by the running system, never downloaded.
VIRTUAL = {
    "libc", "libgcc", "libpthread", "librt", "libdl", "libm", "libssp",
    "libstdcpp", "kernel", "libustream", "libustream-openssl", "libustream-mbedtls",
    "libustream-wolfssl", "libustream-nss", "libustream-gnutls",
    "libcrypto", "libssl", "libcurl", "libjson-c", "libjson-script",
    "libubox", "libubus", "libuci", "liblua", "libuci-lua",
    "ucode", "libucode", "libpcre", "libpcre2", "libnl",
}

def parse(path):
    pkgs = {}
    with open(path, encoding="utf-8", errors="replace") as fh:
        stanza = {}
        for line in fh:
            line = line.rstrip("\n")
            if not line:
                if stanza.get("Package"):
                    pkgs[stanza["Package"]] = stanza
                stanza = {}
                continue
            if line.startswith(" "):
                continue
            if ":" in line:
                k, v = line.split(":", 1)
                stanza[k] = v.strip()
        if stanza.get("Package"):
            pkgs[stanza["Package"]] = stanza
    return pkgs

index = {}
provides = {}
for feed, name in FEEDS.items():
    for pkg, st in parse(os.path.join(IDX, name)).items():
        st["_feed"] = feed
        index.setdefault(pkg, st)
        for cap in (st.get("Provides") or "").split():
            provides.setdefault(cap, pkg)

def dep_name(dep):
    dep = dep.strip()
    if not dep:
        return None
    # conditional dependencies: PACKAGE_foo:bar or @FOO
    if dep.startswith("@"):
        return None
    if ":" in dep:
        dep = dep.split(":", 1)[1]
    dep = dep.split("(")[0].strip()
    dep = dep.split()[0] if dep else ""
    return dep or None

roots = sys.argv[1:]
want = []
seen = set()

def resolve(name, stack):
    if name in seen:
        return
    seen.add(name)
    if name in VIRTUAL or name not in index:
        if name not in index and name not in VIRTUAL:
            print(f"UNRESOLVED {name} (from {'>'.join(stack)})", file=sys.stderr)
        return
    st = index[name]
    for dep in (st.get("Depends") or "").split(","):
        d = dep_name(dep)
        if not d:
            continue
        if d in index:
            resolve(d, stack + [name])
        elif d in provides:
            resolve(provides[d], stack + [name])
        elif d not in VIRTUAL:
            print(f"UNRESOLVED {d} (from {name})", file=sys.stderr)
    want.append(name)

for r in roots:
    resolve(r, [])

# Emit in dependency order (roots last).
os.makedirs(OUT, exist_ok=True)
lines = []
for name in want:
    st = index[name]
    url = f"{BASES[st['_feed']]}/{st['Filename']}"
    dest = os.path.join(OUT, os.path.basename(st["Filename"]))
    lines.append((name, url, dest, int(st.get("Installed-Size") or 0)))
with open("/tmp/owrt/pkgs.list", "w") as fh:
    for name, url, dest, size in lines:
        fh.write(f"{name}\t{url}\t{dest}\t{size}\n")
print(f"{len(lines)} packages, total installed {sum(s for *_, s in lines)/1024:.1f} MiB")
