#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export CFIP_WORK_DIR="$TMP/work"
mkdir -p "$CFIP_WORK_DIR/cfst"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/common.sh"
source "$ROOT/package/luci-app-cloudflare-ip/root/usr/libexec/cf-ip/cfst.sh"
cat >"$CFIP_WORK_DIR/cfst/cfst" <<'EOF_CFST'
#!/usr/bin/env bash
printf 'CloudflareSpeedTest v2.3.5\n'
EOF_CFST
chmod +x "$CFIP_WORK_DIR/cfst/cfst"
test "$(cfip_cfst_version "$CFIP_WORK_DIR/cfst/cfst")" = v2.3.5
printf '%s\n' '2.3.6' >"$CFIP_WORK_DIR/cfst/cfst_version.txt"
test "$(cfip_cfst_version "$CFIP_WORK_DIR/cfst/cfst")" = 2.3.6
printf '%s\n' 'unknown' >"$CFIP_WORK_DIR/cfst/cfst_version.txt"
test "$(cfip_cfst_version "$CFIP_WORK_DIR/cfst/cfst")" = v2.3.5
printf '%s\n' 'no version here' >"$CFIP_WORK_DIR/cfst/cfst_version.txt"
cat >"$CFIP_WORK_DIR/cfst/cfst" <<'EOF_UNKNOWN'
#!/usr/bin/env bash
printf 'CloudflareSpeedTest unknown\n'
EOF_UNKNOWN
chmod +x "$CFIP_WORK_DIR/cfst/cfst"
if cfip_cfst_version "$CFIP_WORK_DIR/cfst/cfst" >/dev/null 2>&1; then exit 1; fi
# The Mark hard-dependency package must name the remote archive explicitly. A cached
# PKG_SOURCE filename otherwise hides a 404 in clean SDK/CI downloads.
python3 - "$ROOT" <<'PY'
import pathlib, re, sys, urllib.parse
root = pathlib.Path(sys.argv[1])
mk = root / 'package/cloudflare-ip-mark/Makefile'
text = mk.read_text()
def value(name):
    match = re.search(rf'(?m)^{name}\s*:?=\s*(\S+)\s*$', text)
    assert match, f'{name} missing from {mk}'
    return match.group(1)
source = value('PKG_SOURCE')
url = value('PKG_SOURCE_URL')
url_file = value('PKG_SOURCE_URL_FILE')
assert source == 'cfst-v2.3.5.tar.gz', source
assert url_file == 'v2.3.5.tar.gz', url_file
assert source != url_file, 'cache filename must not be appended to the codeload tag URL'
assert urllib.parse.urlparse(url).scheme == 'https'
assert url == 'https://github.com/XIU2/CloudflareSpeedTest/archive/refs/tags', url
assert f'{url.rstrip("/")}/{url_file}' == \
    'https://github.com/XIU2/CloudflareSpeedTest/archive/refs/tags/v2.3.5.tar.gz'
assert value('PKG_HASH') == '50cdb7fe8fba26b5e2564772605860a5b8843b797b7f8ab58626d5e1a493b00f'
import hashlib, subprocess
expected_patch_hash = '69371f2013be9bd567df7f66c3c53e4121d646dc40ab267c8a500f8b918fab87'
for name in ('cfst-v2.3.5-so-mark.patch', 'cfip-mark-curl.c', 'cfst-mark_version.txt'):
    path = mk.parent / 'src' / name
    assert path.is_file(), f'missing Mark source {path}'
    if name.endswith('.patch'):
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        assert actual == expected_patch_hash, actual
    # A generic *.patch ignore once omitted the core SO_MARK implementation in
    # clean CI while local cached builds passed. Fail before packaging if any
    # shipped source is not present in the Git tree.
    if (root / '.git').exists():
        tracked = subprocess.run(
            ['git', '-C', str(root), 'ls-files', '--error-unmatch', str(path.relative_to(root))],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
        assert tracked, f'Mark source is not tracked by Git: {path}'
PY
echo 'CFST version and pinned Mark source URL contract passed'
