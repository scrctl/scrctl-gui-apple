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
# Package the archive as a library slice like rfb-ffi. With a framework
# slice Xcode embeds a resource-only shell after stripping the static binary.
mkdir -p "$stage/headers"
cp "$stage/xdb_ffiFFI.h" "$stage/headers/"
cp "$stage/xdb_ffiFFI.modulemap" "$stage/headers/module.modulemap"
xcodebuild -create-xcframework \
  -library target/aarch64-apple-darwin/release/libxdb_ffi.a -headers "$stage/headers" \
  -output "$stage/XdbCore.xcframework"

mkdir -p "$OUT/Sources/ScrctlGuiXdb" "$OUT/runtime"
cp "$stage/xdb_ffi.swift" "$OUT/Sources/ScrctlGuiXdb/"
rm -rf "$OUT/XdbCore.xcframework"
mv "$stage/XdbCore.xcframework" "$OUT/"
# Keep the SDK's @rpath / @loader_path names. Only ship in-process libraries.
for name in xdb_client.1 xdb_server.1 avformat.63 avcodec.63 avutil.61 swresample.7 swscale.10; do
  cp -Lf "$XDB_LIB_DIR/lib$name.dylib" "$OUT/runtime/"
done
ditto "$sdk/share/licenses/XDeviceBridge" "$OUT/runtime/XDB-Licenses"
