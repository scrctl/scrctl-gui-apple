#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE="$ROOT/vendor/scrctl/core"
OUT="$ROOT/apps/apple/ScrctlGuiXdb"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
archive="${XDB_MACOS_ARCHIVE:-$stage/xdb.zip}"
if [[ -z "${XDB_MACOS_ARCHIVE:-}" ]]; then
  curl -fsSL --retry 3 https://github.com/scrctl/XDeviceBridge/releases/download/v1.7.0/xdb-macos-arm64-notarized.zip -o "$archive"
fi
echo "d03b072a074b7dbea8f5df187d5d723c6edac995fff09c91e6045e7692b63ffe  $archive" | shasum -a 256 -c -
unzip -q "$archive" -d "$stage"
sdk="$stage/xdb-darwin-arm64"
XDB_LIB_DIR="$sdk/lib"
export XDB_LIB_DIR MACOSX_DEPLOYMENT_TARGET=15.0
export CFLAGS_aarch64_apple_darwin="${CFLAGS_aarch64_apple_darwin:--mmacosx-version-min=15.0}"
if command -v rustup >/dev/null 2>&1; then
  export PATH="$(dirname "$(rustup which rustc)"):$PATH"
fi

cd "$CORE"
cargo build --locked --release --target aarch64-apple-darwin -p xdb-ffi --features xdb
DYLD_LIBRARY_PATH="$XDB_LIB_DIR" cargo run --locked -p rfb-ffi-bindgen -- generate \
  --library target/aarch64-apple-darwin/release/libxdb_ffi.dylib \
  --language swift --out-dir "$stage" --no-format
# Give UniFFI its own Clang module. Two library XCFrameworks would both
# install include/module.modulemap into Xcode's shared products directory.
module="$OUT/Sources/xdb_ffiFFI"
mkdir -p "$OUT/Sources/ScrctlGuiXdb" "$module/include" "$OUT/runtime"
cp "$stage/xdb_ffiFFI.h" "$module/include/"
cp "$stage/xdb_ffiFFI.modulemap" "$module/include/module.modulemap"
printf '#include "xdb_ffiFFI.h"\n' > "$module/Bindings.c"
cp "$stage/xdb_ffi.swift" "$OUT/Sources/ScrctlGuiXdb/"
cp target/aarch64-apple-darwin/release/libxdb_ffi.a "$OUT/runtime/"

# Keep the SDK's @rpath / @loader_path names. Only ship in-process libraries.
for name in xdb_client.1 xdb_server.1 avformat.63 avcodec.63 avutil.61 swresample.7 swscale.10; do
  cp -Lf "$XDB_LIB_DIR/lib$name.dylib" "$OUT/runtime/"
done
ditto "$sdk/share/licenses/XDeviceBridge" "$OUT/runtime/XDB-Licenses"
