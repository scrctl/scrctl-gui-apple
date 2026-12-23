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
for lang in zh-Hans zh-Hant; do
  dir="$app/Contents/Resources/$lang.lproj"
  plutil -extract 'Mac High Performance (Experimental)' raw "$dir/Localizable.strings" >/dev/null
  plutil -extract NSLocalNetworkUsageDescription raw "$dir/InfoPlist.strings" >/dev/null
done
