#!/bin/bash
# Developer helper only. Keep authentication and rendering inside the system view.
set -euo pipefail
umask 077
binary=${1:?path to native-viewer built from NativeViewer.m}
app=${2:?new output path ending in .app}
identity=${SCRCTL_DEV_IDENTITY:?set the Apple Development certificate fingerprint}
[[ "$identity" =~ ^[a-fA-F0-9]{40}$ && "$app" == *.app && ! -e "$app" && ! -L "$app" ]]
[[ -f "$binary" && -x "$binary" && ! -L "$binary" ]]
security find-identity -v -p codesigning | awk -v id="$identity" \
    '$2 == toupper(id) && /"Apple Development:/ { found = 1 } END { exit !found }'
mkdir -m700 "$app"
mkdir -p "$app/Contents/MacOS"
install -m700 "$binary" "$app/Contents/MacOS/native-viewer"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.scrctl.dev.hp-native</string>
<key>CFBundleExecutable</key><string>native-viewer</string>
<key>CFBundleName</key><string>Scrctl Native</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>NSLocalNetworkUsageDescription</key><string>Connect to the selected Mac to test screen sharing.</string>
</dict></plist>
PLIST
codesign --force --options runtime --timestamp=none --sign "$identity" "$app"
requirement="identifier \"org.scrctl.dev.hp-native\" and anchor apple generic and certificate leaf = H\"$identity\""
codesign --verify --deep --strict -R="$requirement" "$app"
if [[ -n "${SCRCTL_PREVIOUS_NATIVE_APP:-}" ]]; then
    old=$SCRCTL_PREVIOUS_NATIVE_APP
    [[ -d "$old" && ! -L "$old" ]]
    codesign --verify --deep --strict -R="$requirement" "$old"
    previous=$(codesign -dr - "$old" 2>&1 | grep '^designated => ')
    current=$(codesign -dr - "$app" 2>&1 | grep '^designated => ')
    [[ -n "$previous" && "$previous" == "$current" ]] || {
        echo 'Native viewer identity changed. Keep the previous installation.' >&2
        exit 1
    }
fi
