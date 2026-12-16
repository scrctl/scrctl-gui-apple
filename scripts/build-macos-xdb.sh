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
framework="$stage/xdb_ffiFFI.framework"
mkdir -p "$framework/Versions/A/"{Headers,Modules,Resources}
ln -s A "$framework/Versions/Current"
for component in Headers Modules Resources xdb_ffiFFI; do
  ln -s "Versions/Current/$component" "$framework/$component"
done
cp "$stage/xdb_ffiFFI.h" "$framework/Headers/"
# A framework keeps this module map separate from the existing RFB headers.
sed 's/^module /framework module /' "$stage/xdb_ffiFFI.modulemap" > "$framework/Modules/module.modulemap"
cp target/aarch64-apple-darwin/release/libxdb_ffi.a "$framework/xdb_ffiFFI"
cat > "$framework/Resources/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.scrctl.xdb-ffi</string>
<key>CFBundleExecutable</key><string>xdb_ffiFFI</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
</dict></plist>
PLIST
xcodebuild -create-xcframework -framework "$framework" -output "$stage/XdbCore.xcframework"

mkdir -p "$OUT/Sources/ScrctlGuiXdb" "$OUT/runtime"
cp "$stage/xdb_ffi.swift" "$OUT/Sources/ScrctlGuiXdb/"
rm -rf "$OUT/XdbCore.xcframework"
mv "$stage/XdbCore.xcframework" "$OUT/"
# Keep the SDK's @rpath / @loader_path names. Only ship in-process libraries.
for name in xdb_client.1 xdb_server.1 avformat.63 avcodec.63 avutil.61 swresample.7 swscale.10; do
  cp -Lf "$XDB_LIB_DIR/lib$name.dylib" "$OUT/runtime/"
done
ditto "$sdk/share/licenses/XDeviceBridge" "$OUT/runtime/XDB-Licenses"
