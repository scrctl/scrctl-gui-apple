#!/bin/bash
# Opt-in local development copy only. Never patch an installed application.
set -euo pipefail
umask 077
input=${1:?path to a macOS development build}
tools=${2:?path to signed media helpers}
out=${3:?new path ending in .app}
id=${SCRCTL_DEV_IDENTITY:?set the Apple Development certificate fingerprint}
[[ "$id" =~ ^[a-fA-F0-9]{40}$ && "$out" == *.app && ! -e "$out" && ! -L "$out" ]]
[[ "$(plutil -extract CFBundleIdentifier raw "$input/Contents/Info.plist")" == org.scrctl.macos ]]
security find-identity -v -p codesigning | awk -v id="$id" \
    '$2 == toupper(id) && /"Apple Development:/ { found = 1 } END { exit !found }'
for name in media-probe negotiate; do
    [[ -x "$tools/$name" && ! -L "$tools/$name" ]]
    codesign --verify --strict -R="anchor apple generic and certificate leaf = H\"$id\"" "$tools/$name"
done
mkdir -m 700 "$out"
ditto "$input" "$out"
folder="$out/Contents/Helpers/ScrctlHP"
mkdir -p "$folder"
for name in media-probe negotiate; do
    install -m 700 "$tools/$name" "$folder/$name"
done
native="$tools/Scrctl Native.app"
if [[ -e "$native" ]]; then
    [[ -d "$native" && ! -L "$native" ]]
    [[ "$(plutil -extract CFBundleIdentifier raw "$native/Contents/Info.plist")" == org.scrctl.dev.hp-native ]]
    codesign --verify --deep --strict -R="anchor apple generic and certificate leaf = H\"$id\"" "$native"
    ditto "$native" "$out/Contents/Helpers/Scrctl Native.app"
fi
plist="$out/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string org.scrctl.dev.hp-viewer "$plist"
plutil -remove SUFeedURL "$plist" 2>/dev/null || true
sparkle="$out/Contents/Frameworks/Sparkle.framework"
if [[ -d "$sparkle" ]]; then
    for item in "$sparkle/Versions/B"/{XPCServices/Downloader.xpc,XPCServices/Installer.xpc,Updater.app,Autoupdate} "$sparkle"; do
        codesign --force --options runtime --timestamp=none --sign "$id" "$item"
    done
fi
for lib in "$out"/Contents/MacOS/*.dylib; do
    if [[ -f "$lib" ]]; then
        codesign --force --options runtime --timestamp=none --sign "$id" "$lib"
    fi
done
codesign --force --options runtime --timestamp=none --sign "$id" "$out"
codesign --verify --deep --strict "$out"
