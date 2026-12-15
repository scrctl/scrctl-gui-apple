#!/bin/bash
# Run on the test Mac with the three development binaries in $1.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
out=$(cd "$1" && pwd)
app="$out/Scrctl Local Test.app"
mkdir "$app"
bin="$app/Contents/MacOS"
mkdir -p "$bin"
tmp=$(mktemp -d "$out/build-account.XXXXXXXX")
trap 'rm -f "$tmp/HelperHashes.swift"; rmdir "$tmp"' EXIT
{
    echo 'enum HelperHashes { static let files = ['
    for name in media-probe negotiate first-frame; do
        install -m 700 "$out/$name" "$bin/$name"
        digest=$(shasum -a 256 "$bin/$name" | cut -d ' ' -f 1)
        printf '    "%s": "%s",\n' "$name" "$digest"
    done
    echo '] }'
} > "$tmp/HelperHashes.swift"
cat > "$app/Contents/Info.plist" <<'END'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.scrctl.dev.local-media</string>
<key>CFBundleName</key><string>Scrctl Local Test</string>
<key>CFBundleExecutable</key><string>LocalAccount</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
END
xcrun swiftc -parse-as-library -swift-version 6 -target arm64-apple-macos15.0 \
    -O -module-cache-path "$out/modules" LocalAccount.swift "$tmp/HelperHashes.swift" -o "$bin/LocalAccount"
codesign --force --options runtime --sign - "$app"
codesign --verify --deep --strict "$app"
"$bin/LocalAccount" --verify-bundle
