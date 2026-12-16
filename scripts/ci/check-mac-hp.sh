#!/usr/bin/env bash
# Reject legacy viewer/probe packaging before signing or uploading an artifact.
set -euo pipefail
app="${1:?Pass the path to Scrctl.app}"
exe="$app/Contents/MacOS/Scrctl"
test -x "$exe"
lipo "$exe" -verify_arch arm64
if find "$app/Contents" \( -name ScrctlHP -o -name scrctl-hp -o -name apple_media_probe \
    -o -name media-probe -o -name negotiate -o -name first-frame \) -print | grep .; then
  echo 'Unexpected standalone media program in Scrctl.app' >&2
  exit 1
fi
if otool -L "$exe" | grep -F '/AVConference.framework/'; then
  echo 'Production HP must use Core negotiation' >&2
  exit 1
fi
test -s "$app/Contents/Resources/zh-Hans.lproj/Localizable.strings"
plutil -extract 'Mac High Performance (Experimental)' raw "$app/Contents/Resources/zh-Hans.lproj/Localizable.strings" >/dev/null
