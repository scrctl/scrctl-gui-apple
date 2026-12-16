#!/usr/bin/env bash
set -euo pipefail
app="$(cd "$1" && pwd)"
lib="$app/Contents/Frameworks"
test ! -e "$lib/xdb_ffiFFI.framework"
test -s "$app/Contents/Resources/XDB-Licenses/LICENSE"
for name in xdb_client.1 xdb_server.1 avformat.63 avcodec.63 avutil.61 swresample.7 swscale.10; do
  lipo "$lib/lib$name.dylib" -verify_arch arm64
done
otool -L "$app/Contents/MacOS/Scrctl" | grep -F '@rpath/libxdb_server.1.dylib'
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
cd "$(dirname "$0")/../.."
xcrun swiftc -swift-version 6 -parse-as-library -import-objc-header apps/macos/XdbRuntime.h \
  apps/macos/Sources/XdbRuntime.swift apps/macos/Sources/XdbGeometry.swift scripts/ci/XdbRuntimeCheck.swift \
  -L "$lib" -lxdb_client.1 -lxdb_server.1 -Xlinker -rpath -Xlinker "$lib" -o "$stage/check-xdb"
"$stage/check-xdb"
