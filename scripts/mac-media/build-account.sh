#!/bin/bash
# Sign the three helpers before embedding their hashes. For split builds,
# run both signing stages on the developer Mac with the same certificate.
set -euo pipefail
umask 077
out=$(cd "${1:?supply a private build directory}" && pwd -P)
cd "$(dirname "$0")"
app="$out/Scrctl Local Test.app"
stage=${2:---all}
case "$stage" in
    --all|--sign-helpers|--assemble|--sign-app) ;;
    *) echo 'Unknown build stage' >&2; exit 2 ;;
esac
if [[ "$stage" != --assemble ]]; then
    identity=${SCRCTL_DEV_IDENTITY:?Set the SHA-1 fingerprint of your Apple Development certificate}
    [[ "$identity" =~ ^[[:xdigit:]]{40}$ ]] || exit 2
    identity=$(printf '%s' "$identity" | tr '[:lower:]' '[:upper:]')
    security find-identity -v -p codesigning | awk -v id="$identity" \
        '$2 == id && /"Apple Development:/ { found = 1 } END { exit !found }'
fi

sign_dev() {
    codesign --force --options runtime --timestamp=none --sign "$identity" "$1"
    codesign --verify --strict "$1"
}
finish_app() {
    for name in media-probe negotiate first-frame; do
        codesign --verify --strict -R="anchor apple generic and certificate leaf = H\"$identity\"" "$app/Contents/MacOS/$name"
    done
    sign_dev "$app"
    codesign --verify --deep --strict "$app"
}

if [[ "$stage" == --sign-app ]]; then
    finish_app
    exit
fi
if [[ "$stage" != --assemble ]]; then
    for name in media-probe negotiate first-frame; do
        [[ -f "$out/$name" && ! -L "$out/$name" ]]
        sign_dev "$out/$name"
    done
    if [[ "$stage" == --sign-helpers ]]; then exit; fi
fi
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
    -O -module-cache-path "${SCRCTL_MODULE_CACHE:-$out/modules}" LocalAccount.swift "$tmp/HelperHashes.swift" -o "$bin/LocalAccount"
if [[ "$stage" == --all ]]; then
    finish_app
    "$bin/LocalAccount" --verify-bundle
fi
