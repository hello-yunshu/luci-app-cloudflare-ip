#!/usr/bin/env bash
# Build the pinned host ucode binary used by host-only CI contracts.
set -euo pipefail

install="${1:?usage: build-host-ucode.sh <install-prefix>}"
runner_tmp="${RUNNER_TEMP:-/tmp}"
ucode_commit=be92ebd706339fd4a848b88ee516b1ac4eb62ef8
src="$runner_tmp/ucode-src"
build="$runner_tmp/ucode-build"

rm -rf "$src" "$build" "$install"
git clone --quiet https://github.com/jow-/ucode.git "$src"
git -C "$src" checkout --quiet --detach "$ucode_commit"
test "$(git -C "$src" rev-parse HEAD)" = "$ucode_commit"
# GCC 15 turns discarded-qualifiers into an error under ucode's -Werror.
cmake -S "$src" -B "$build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$install" \
  -DCMAKE_C_FLAGS="-Wno-error=discarded-qualifiers -Wno-error=incompatible-pointer-types -Wno-error=int-conversion -Wno-error=implicit-function-declaration" \
  -DDIGEST_SUPPORT=OFF \
  -DZLIB_SUPPORT=OFF \
  -DRESOLV_SUPPORT=OFF \
  -DUBUS_SUPPORT=OFF \
  -DUCI_SUPPORT=OFF \
  -DUNIT_TESTING=OFF
cmake --build "$build" --parallel 2
cmake --install "$build"
mv "$install/bin/ucode" "$install/bin/ucode.real"
cat > "$install/bin/ucode" <<WRAPPER
#!/bin/sh
# GNU getopt permutes argv on glibc hosts and would consume CFI script options
# such as --file as ucode options; scope POSIXLY_CORRECT to this process only.
export POSIXLY_CORRECT=1
exec "$install/bin/ucode.real" "\$@"
WRAPPER
chmod +x "$install/bin/ucode"
LD_LIBRARY_PATH="$install/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$install/bin/ucode" -e 'print("ucode host build ok\n")'
if [ -n "${GITHUB_ENV:-}" ]; then
  echo "CFIP_UCODE_BIN=$install/bin/ucode" >> "$GITHUB_ENV"
  echo "LD_LIBRARY_PATH=$install/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" >> "$GITHUB_ENV"
fi
if [ -n "${GITHUB_PATH:-}" ]; then
  echo "$install/bin" >> "$GITHUB_PATH"
fi
