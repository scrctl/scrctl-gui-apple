# Single-display media check (development only)

These programs are development tools, outside every app and package
target. The negotiator uses a private macOS framework with no stable API.
Do not ship these tools. Use only an authorized, attended Apple silicon
test Mac. A virtual display can blank the physical display. Close unrelated
test sessions and check that the original display returns after disconnect.

Build on the test Mac from the Apple checkout with its Core gitlink checked
out. Keep the three binaries together in a private, newly created directory.

```sh
out=$(mktemp -d)
canvas=apps/apple/ScrctlGuiUI/Sources/ScrctlGuiCanvas
xcrun clang -O -fobjc-arc -framework Foundation scripts/mac-media/Negotiator.m -o "$out/negotiate"
xcrun swiftc -swift-version 6 -target arm64-apple-macos15.0 -O scripts/mac-media/main.swift \
    scripts/mac-media/PlaybackMarker.swift scripts/mac-media/PlaybackStats.swift "$canvas"/*.swift -o "$out/first-frame"
xcrun swiftc -parse-as-library -swift-version 6 -target arm64-apple-macos15.0 -O \
    scripts/mac-media/PlaybackMarker.swift scripts/mac-media/PlaybackSource.swift -o "$out/source-pattern"
(cd vendor/scrctl/core && cargo build --release --locked -p rfb-engine --example apple_media_probe)
cp vendor/scrctl/core/target/release/examples/apple_media_probe "$out/media-probe"
"$out/negotiate" --self-test
```

The self-test creates an offer and a peer on the same host without
requesting screen access. To test the real server, run
`"$out/media-probe" 127.0.0.1 --local-media` and accept the macOS sharing
request. No password is required by the probe. Use this only on an
isolated test desktop. Session material flows through anonymous pipes
and the local connection. The probe does not write packets or pixels to
disk. Its Metal check reads the texture into memory without opening a window.

For two-host discovery, run `"$out/media-probe" HOST` on the viewer.
This stops at the notification and socket reservation. The current RFB
guest transport does not protect media configuration records on the LAN,
so the full exchange refuses any host other than literal IPv4 loopback.

## Optional local account verification

After the three tools have been built, the following commands package a
separate development app. The output directory must belong to the tester
and must not be writable by other users. Build once per set of binaries.
The wrapper checks the hashes of its own three helpers before use.
On the developer Mac, set `SCRCTL_DEV_IDENTITY` to the full 40-digit
fingerprint of a valid Apple Development identity shown by
`security find-identity -v -p codesigning`. Use the same identity on
subsequent builds. The script no longer falls back to ad hoc signing.

```sh
scripts/mac-media/build-account.sh "$out"
app="$out/Scrctl Local Test.app"
account="$app/Contents/MacOS/LocalAccount"
open "$app"
```

When the build Mac has no development identity, use the following stages
with private build directories on each Mac. Keep the private key on the
developer Mac. Verify the provenance and hashes of the binaries before
signing and after transferring them.

1. On the developer Mac run `build-account.sh "$out" --sign-helpers` on
   the three development binaries. Send the signed files to the build Mac.
2. There run `build-account.sh "$out" --assemble` to embed their signed
   hashes and compile the launcher. Return the assembled app to the
   developer Mac without modifying the helpers.
3. Run `build-account.sh "$out" --sign-app` on the developer Mac. It checks
   each helper against the selected certificate before signing the app.
   Transfer the result back and verify with `codesign --verify --deep
   --strict "$app"` and `"$account" --verify-bundle` before opening.

The window asks for the signed-in test user's Mac password. The first
check ends at Apple RFB initialization, without requesting a framebuffer
or a virtual display. The unchecked-by-default checkbox saves a successful
login in a separate local Keychain item for this account. The launcher
provides it to its bundled child on a private pipe. It does not use
the normal GUI library or the system Screen Sharing app's saved passwords.

* `"$account" --check` repeats only the login check with the saved item.
* `"$account" --media` starts a separate single-display media test and
  can blank the physical screen. Use only during an authorized test window.
* `"$account" --playback` runs a 30-second single-display test (see below).
* `"$account" --forget` deletes only this launcher's item for the local user.

All account connections use literal 127.0.0.1, port 5900, and require
Apple account authentication. They do not downgrade to VNC password,
guest access or no authentication. A locked Keychain, changed app signature
or separated login session may require local interaction.

### Starting the check from SSH

On the M2 running macOS 27.0, running the executable directly from SSH
returned Keychain status -25308. Launching the same bundle with Launch
Services in the logged-in user's desktop session worked twice, in separate
processes, after opt-in enrollment. Neither check requested a virtual
display. This requires an available desktop and accessible login Keychain.

Run the following as the same user on the test host. Set `app` to the
existing bundle built above. Check the probe result explicitly because
`open` alone only reports launch success.

```sh
(
    umask 077
    result=$(mktemp) || exit 1
    trap 'unlink "$result"' EXIT
    open -n -W --stderr "$result" "$app" --args --check &&
        grep -Fx 'Apple account login verified; connection closed' "$result"
)
```

To start a separately authorized media test, use the same desktop
launch method with `--media` and check the decoder and Metal output.
Do not treat a successful login check as a media result.

## Continuous playback

On the test Mac, start `"$out/source-pattern"` just before launching
the signed app with `--playback` in an authorized test window. The source
uses a temporary nonactivating panel on the 1280×720 1× screen. It exits
on display removal, after 30 seconds of drawing or after 42 seconds total.
Use a desktop without another display matching those dimensions.

The probe receives for 30 seconds after the answer. It locks onto the
first successful packetization, uploads each decoded BGRA buffer, and
checks the first and last texture dimensions. Normal completion needs
at least 28 seconds between the first and last uploads. Check the
counters separately for stalls. A zero change count or zero source
draws invalidates an animated benchmark even if decoding succeeded.

* `markers` counts authenticated, ordered video RTP packets with the
  marker bit. `gaps` counts sequence discontinuities at the decoder.
* `decode_us` times only the call completing a picture. `upload_us`
  covers the texture update. These include first-use costs.
* `changes` counts changes of a valid synthetic serial sampled from
  the decoded buffer. `change_us` measures intervals between those
  uploads. `draw_to_upload_ms` uses a shared monotonic clock from the
  source drawing callback to texture upload. No viewer window is drawn.
  Draw counts need not equal captured updates. This cannot establish
  network latency, on-screen FPS or loss before server encoding.
