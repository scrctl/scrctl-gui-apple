# Single-display media check (development only)

The production Mac High Performance (Experimental) protocol uses Core through
UniFFI. No CLI, viewer subprocess, SSH relay or private negotiator is required.
Use the normal Apple build instructions at the repository root. The historical
measurements below describe the individual builds named in each section.

These programs are development tools built separately from the app and package targets. The negotiator uses a private macOS framework with no stable API.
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
so a direct full exchange requires literal IPv4 loopback. For the
protected two-host development transport see below.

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

## Two Macs over an SSH-protected connection

Use the same helper build on an Apple silicon viewer. The server needs
Screen Sharing, a trusted SSH login with TCP forwarding to its loopback
port 5900, and a working `/usr/bin/python3`. This is a development
transport, not native Apple LAN control encryption. The first SSH
channel carries the RFB control stream. A second channel runs a
session-scoped loopback UDP reader on the server. It returns length-framed
SRTP without access to the negotiated keys. No service is installed.
There is no audio output. The viewer negotiates and decodes locally.

To build a dedicated signed test launcher, run the account packaging
steps above through `--assemble`. On the signing Mac, before `--sign-app`
and with the helpers unchanged, set these non-secret Info.plist values:

```sh
plist="$out/Scrctl Local Test.app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string org.scrctl.dev.lan-media "$plist"
plutil -replace CFBundleName -string "Scrctl LAN Test" "$plist"
plutil -insert TestHost -string "$LAN_IPV4" "$plist"
plutil -insert TestUser -string "$SSH_USER" "$plist"
# Only if this same Mac was previously trusted under another address:
if [ -n "${KNOWN_HOST_IPV4:-}" ]; then
    plutil -insert TestHostKeyAlias -string "$KNOWN_HOST_IPV4" "$plist"
fi
scripts/mac-media/build-account.sh "$out" --sign-app
mv "$out/Scrctl Local Test.app" "$out/Scrctl LAN Test.app"
open "$out/Scrctl LAN Test.app"
```

The launcher uses its own endpoint-specific opt-in Keychain entry. Do
not pass a password to the shell. Start `source-pattern 720p` on the
server immediately before launching the viewer through Launch Services
as above with `--playback 720p`. Use the same argument on both Macs.
Repeat with `1080p` and `4k` sequentially. Check the decoder exit status,
the four reference bars, changes of frame number, final Metal readback
and display restoration. A cross-host test does not report draw-to-upload
latency because the two monotonic clocks have different origins. At 4K,
one marker closes a coded strip. After all four strips are available,
the server may omit unchanged strips. Run `source-pattern 4k --sparse`
on the server with the same `--playback 4k` viewer to exercise this.
The GUI also flushes the last pending desktop after 24 ms of pipe
inactivity if there is no following timestamp. A sequence discontinuity
invalidates the strip cache and requires random access again.

In a 30 s two-Mac SDR run, the sparse animation produced 1,790 texture
uploads from 3,884 markers, with 1,756 different serials. The full-height
animation produced 1,642 uploads and 1,642 serials from 6,570 markers.
Both had zero decoder input sequence gaps, zero decode errors and four
correct reference bars. Intervals of 100 ms or more between serial
changes occurred 44 times for sparse content and never for the full
pattern. These are upload timings, not physical presentation timings.
A static input panel without serials previously stalled at six uploads
in 88 ms. With sparse reuse it reached 1,241 uploads spanning 29.826 s.
That panel cannot satisfy the numbered animation check.

A loss test omitted one entire strip immediately before decoding, after
150 uploads on a full-height 4K pattern. Two runs delivered 7,188 and
7,022 marker packets to the test filter in 30 seconds. Neither produced
a subsequent complete desktop. A single non-incremental RFB refresh at
marker 800 in the second run did not restore video. These were deliberate
local omissions, not measured network loss. Neither the filter nor the
refresh trial is in the viewer. A separate synthetic test uses real HEVC
black and white strips to verify seams, sparse reuse and recovery on the
next complete fragmented IDR. Those initial runs predate active feedback.

The ordered SSH path now requests a new random-access picture over
SRTCP on loss of reference. In a follow-up, the test-only decoder
filter dropped one strip after 150, 576 and 1,130 uploads in the same
4K session. Each gap triggered a single PLI. Complete decode resumed
after 98/165/52 ms and a changed frame number reached Metal upload
after 110/168/58 ms. The same check with three single-picture losses
at 1080p took 144/129/37 ms to decode and 151/131/41 ms to upload.
Both runs finished with zero decode errors and restored the physical
display. The filter was after authentication and is absent from the
shipped sources. This does not measure actual screen presentation or
simulate network reordering. The standalone playback test shares the
GUI decoder, but exercises its own pipe to the helper.

### Development GUI

Use an unmodified development build from the same commit, not a release
installation. The high-performance branch CI retains an unsigned GUI
for one day. Check the run and artifact provenance before local signing.
With the same signed tools and Apple Development identity, run:

```sh
scripts/mac-media/package-viewer.sh "$debug_app" "$out" "$out/Scrctl HP.app"
open "$out/Scrctl HP.app"
```

Quick Connect uses direct LAN for High Performance. The SSH relay above
is a diagnostic tool. It is separate from the library's optional SSH
tunnel in Edit Connection → Security. These settings are unchanged.
Close the window or choose Disconnect to end the session.

The viewer starts read-only. After an account login choose Enable Control
in the toolbar. Guest sessions stay read-only. The input view handles
only the foreground session. It maps the visible aspect-fit rectangle
to remote pixels, ignores clicks on the bars and clamps drags. Focus loss,
Stop Control and input EOF release held keys and buttons. Local system
shortcuts still take precedence. When the decoder loses its reference
picture, the viewer suspends input and waits up to five seconds for a
complete desktop. The selected control mode survives video loss. Input resumes
after the main Metal canvas presents a complete replacement and the local
mouse buttons and modifiers are released. Input during the pause is never
replayed. The Mac requests another draw of the latest complete frame every
100 ms while the main canvas is visible and presentation is pending. After
50 visible retries without confirmation the session fails with a reconnect
prompt. A hidden window does not consume the retry budget. Run
`SCRCTL_TEST_WINDOW=1 swift test --filter CanvasRecoveryTests` from
`apps/apple/ScrctlGuiUI` in a logged-in Mac GUI session to exercise static
frames, missed invalidations, hide/show, cancellation and timeout.
An unchanged desktop alone does not start
the recovery timer. This path sends physical key events,
without IME text composition or clipboard synchronization.

For the offscreen event check on macOS, use a development shell:

```sh
xcrun swiftc -swift-version 6 -parse-as-library scripts/mac-media/InputCheck.swift \
    apps/macos/Sources/MacHighPerformanceInput.swift -o "$out/input-check"
"$out/input-check"
```

The test invokes AppKit view methods on synthetic events. It does not
post system input or establish a connection.

### Experimental system-view direct connection

`NativeViewer.m` hosts a system `SSSessionView` in a separate signed
AppKit process. This experiment asks the system to manage the connection,
authentication, media and rendering. It does not implement Apple's native
encrypted transport in the Rust engine. The SSH viewer and its PLI tests
are independent. The private APIs are unsupported and may change. Keep
the helper out of all production and distribution builds.

On the test build Mac, compile in an isolated directory. On the signing
Mac, verify the resulting binary against the build hash, then use the
same Apple Development identity as the other helpers.

```sh
xcrun clang -Wall -Werror -O -fobjc-arc -framework Cocoa \
  scripts/mac-media/NativeViewer.m -o "$out/native-viewer"
shasum -a 256 "$out/native-viewer"
# After verification on the development signing Mac
# For updates, first export SCRCTL_PREVIOUS_NATIVE_APP pointing at the installed test app.
scripts/mac-media/package-native.sh "$out/native-viewer" "$out/Scrctl Native.app"
```

For updates, stage in a fresh directory. Compare the certificate, bundle
ID and designated requirement against the previous app before replacing
it in the same location. Keep the old version if the packaging check
fails. macOS decides whether to reuse a saved login. This helper never
reads the other test app's keychain item or accepts a password argument.

Run `package-viewer.sh` with that same tools directory to enable **Quick
Connect → Native Direct**. Only the development bundle checks for the
optional nested app. To isolate the helper, use
`open -n "$out/Scrctl Native.app" --args "$test_lan_ipv4"`. The sole
argument is a private IPv4 address. Local network permission may be
required. Use the system sign-in UI and select one high-performance SDR
display. Close the test window after the check and verify restoration of
the built-in display.

For this probe, connection alone is insufficient. Check for a virtual
display, active AVConference stream and a positive first-frame count
together, then separately verify visible updates. The count tracks stream
startup, not frame rate. The helper bounds the wait for the first video
frame to 12 s from observing a virtual AVConference stream, including
reconnects. It does not time out a user entering credentials.

#### Direct test on December 16, 2026

The macOS 27.2.1 (26B131) viewer initially failed with errno 65 despite
Terminal reaching the same server. Relaunching the identical signed app
with local network access reached the system sign-in UI. In the first
attempt the system reported high-performance support but stopped in
display configuration. The system app passes a ScreenSharingUI
`SSDisplayConfiguration` to `SSConnectionOptions`. On this build
`-[SSSession getVirtualDisplaysCount]` maps display type 1 to a single
virtual display. The revised probe provides this configuration and uses
`connectToURL:withOptions:` with a preselected address.

With the new configuration the system reused the login, opened direct
TCP and media UDP sockets, and the M2 host switched to a 3840×2160
virtual display (1920×1080 logical at 60 Hz). The system reported
`virtual=1 avc=1`, but the first-frame count remained zero. During the
same connection, avconferenced logged a failed authorization check for
`vcMediaStreamSetSessionConfig` with `entitlementStatus=2`. The system
viewer path did not deliver video. No private entitlements were added.
Closing this probe restored the built-in 2560×1600 display. The separate
SSH transport decodes media in Scrctl and does not rely on this service.

A follow-up with the same certificate, designated requirement, bundle
identifier and installation path reached virtual video setup with no
further user input. After 12 s with no first frame the probe closed the
session automatically. Before dismissing the timeout alert, TCP was
already closed and the remote built-in display was back at 2560×1600.
The first launch after replacement still returned errno 65 on this
machine. Relaunching the unchanged binary connected. A matching signing
identity alone does not establish that local network access will work.

### Single-window GUI checks on December 16, 2026

On build 7253d1f (Core 9099706), the development viewer was signed with
the same Apple Development identity after verifying the CI artifact.
A test-only copy of the Rust helper omitted one complete authenticated
strip after the preceding marker, on request. Three times, with Control
enabled before each omission, the helper observed both an SRTCP PLI
write and an input release 60, 50 and 51 ms after the omitted marker,
respectively. Each time, the window returned to View Only with Enable
Control available. These intervals measure feedback and control release,
not time to a visible recovered frame. The injector was never packaged
in a distribution build.

On the same M2 host and M2 Max client, a separate 30-second sequence
drew 1,800 numbered patterns per run. A ScreenCaptureKit observer sampled
the central code in one viewer window at a time, with no induced losses.
Only increasing serials with valid checksums count. Measure intervals
between their presentation timestamps, including gaps across unreadable
codes. No window contents were saved.

| Viewer | Remote pixels | Window (pt) | Valid changes/s | p50 / p95 / max interval (ms) |
| --- | --- | --- | ---: | --- |
| Scrctl SSH HP | 3840×2160 | 1120×700 | 49.9 | 17 / 36 / 291 |
| System Screen Sharing HP | 3840×2160 HiDPI | 1920×1132 | 50.6 | 17 / 35 / 141 |
| Scrctl Standard | 2560×1600 | 1120×760 | 3.1 | 280 / 507 / 560 |

The same source drawing used a scaled coordinate system for HiDPI and
the physical screen. One trial per viewer, different window sizes and
desktop scaling, and partial updates or compression affecting code
recognition limit this comparison. These are verified changes in the
sampled region, not decoder rates or end-to-end latency. The built-in
2560×1600 display was restored after each HP connection.

Follow-up regression: queue an interruption and two complete frames
before consuming any events. The newest frame must still carry the interruption and its original time.
With the synthetic 3840×544 IDRs from HEVCRTPDecoderTests, assemble four
strips, skip one picture order and pause after the next intact strip.
Over 1.8 s of silence the reader issued three bounded requests. Supplying
the remaining three strips produced a complete frame carrying the new
epoch even when the interruption itself had been coalesced.

### Direct LAN in Scrctl for macOS

Use the arm64 Release app from CI. Core negotiates and receives media
in process. The earlier helper and relay tests are historical comparisons.
Choose Mac High Performance (Experimental) on a trusted LAN. This protocol
cannot verify the remote Mac's identity. Supply a private IPv4 address,
Mac account and single SDR display size. The remote panel may go dark
until disconnect. There is no automatic fallback.

Quick Connect takes the password in its own form. For a saved profile,
cancel the library's standard authentication sheet and verify that no
viewer or socket opened. Reopen, enter the password once and connect.
The new viewer consumes a single-use request within 15 seconds. The route
never includes the password. Opening the same active tile must raise the
viewer without prompting again. After a failure, Reconnect uses the same
authentication sheet. Disconnect closes the viewer and clears its route.

For a clipboard check, enable control and select Clipboard → Use Shared
Clipboard in the focused viewer. The switch starts off. Only changes made
after enabling are automatically offered. Use Send Local Clipboard for a
pre-existing text selection. Verify UTF-8 in both directions, including
Chinese, with an empty scratch document on each Mac. The limit is 4088
UTF-8 bytes per message. Losing focus, stopping control, a video interruption
or disconnecting revokes sharing. Check that switching back does not
re-enable it or accept late events. These are manual acceptance steps.

The earlier direct tests below used the selected negotiation helper, Scrctl's own control and
media transport, VideoToolbox and Metal. It does not use the experimental
system-view client. A signed test window on macOS 27.2.1 connected to
macOS 27.0 without a relay, with TCP 5900 and UDP 5901 on the media
process. Same numbered-pattern methodology as above, 1120×700 pt window,
one trial per size.

| SDR | Valid changes/s | p50 / p95 / max interval (ms) | Gaps over 100 ms |
| --- | ---: | --- | ---: |
| 1280×720 | 46.56 | 17 / 36 / 109 | 25 |
| 3840×2160 | 43.91 | 17 / 38 / 138 | 20 |

After updating the input state at the control record switch, a separate
exclusive 4K fixture recorded two left presses, one right, one middle,
three drag events, four releases and one space down/up pair. Center
landed at (1920,1080), quarter at (960,541) and drag ended at (2880,1618).
The first run had no clicks and possible concurrent mouse activity.
During a subsequent animation control returned to View Only once. This
does not identify the cause of the interruption. In that build a lost reference
always required explicit Enable Control after video recovery. The built-in
display returned to 2560×1600. Direct UDP fault injection and long
duration stability are still pending. No private helper is shipped in
the ordinary CI artifact.

The follow-up 4K UDP receiver waits up to 12 ms or 64 queued packets when
a known sequence skips ahead or a later strip interrupts an unfinished
one. Ordered packets bypass the queue. Synthetic tests cover late
fragments crossing a strip boundary, wrap, sparse updates and expiry.
A wholly missing strip or reversed complete strips without a detectable
sequence gap still require the decoder's picture-order checks and PLI.


### Direct 4K interruption follow-up (2026-12-16)

Set `SCRCTL_HP_RECOVERY_TRACE=1` for the development viewer to log the
first decoder interruption per recovery and time to complete decode.
The control trace measures time from interruption to main-thread
confirmation of a presented replacement. A presentation timeout is logged separately.
The elapsed time includes any time the window was obscured.
Neither timing measures source-to-glass latency. Use the numbered animation and monitor window focus separately.

* With the original control policy, 47 interruptions across diagnostic
  connections began with 31 per-lane RTP gaps, 15 incomplete strips and
  one marker-order mismatch. No decoder failure was the first signal.
  Complete decode took 29.9–64.1 ms (median 47.7 ms).
* In a separate paired header comparison during that investigation,
  599 of 57,201 video packets observed at the sender had no receiver
  match in the common window. Neither capture reported kernel drops.
  This cannot locate the loss or explain every strip mismatch.
* With the new policy, the direct single-window development harness
  exercised five 30-second 4K SDR animation runs on one connection.
  The first returned to View Only without focus telemetry. After one
  manual enable, 17 consecutive recoveries including intervals between
  runs retained control in 64–100 ms. The remote target received two
  left presses, one right press, four drag events, three releases and
  one space down/up pair after recovery. In run five the viewer lost
  focus before a gap and correctly required manual enable.
* These were natural interruptions. Long-duration operation, a repeat
  in the final integrated viewer and the first fallback remain open.
  The target returned to its 2560×1600 built-in display.

### Integrated 4K viewer follow-up (2026-12-16)

The development package from 4055995 with Core 226281b and the Apple
negotiator ran seven 30-second foreground animation trials on a single
direct connection. The sampled area showed 51.0–51.5 validated changes
per second. Nine consecutive recoveries retained control in 61–94 ms.
One subsequent complete decode took 579 ms and exceeded the 250 ms
control limit while the window remained key. Three earlier inactive
fallbacks had an explicit inactive trace. These do not explain any
fallback from an older build that lacked reason tracing.

After manual re-enable, another trial and the input target retained
control across five recoveries. The target recorded two left presses,
one right press, four drag events, three releases and one space down/up
pair. The built-in display returned to 2560×1600 after disconnect.

Core 9a9dce1 includes the subsequent picture-loss pacing fix and an
optional Rust negotiator. See core/README.md in the submodule for the
probe commands and validation limits. For an independent developer
test, sign portable_negotiate as the negotiate helper instead of building
Negotiator.m. The first direct 720p run received a media reply before
the client login session ended. A later test with the same viewer and
the Rust helper confirmed 720p and 4K playback. See the
[Core measurement notes](https://github.com/scrctl/scrctl/blob/f86d2fe/core/README.md#portable-sdr-negotiation-and-feedback-pacing-december-16-2026)
for recovery timings and limits. The current product uses the in-process HpSession API. The reference tools described here are never shipped.

### 4K surface handoff (December 16, 2026)

On the M2 test Mac, two synthetic 3840×2160 BGRA desktops were alternated
in a Release build. After 10 warmups, the same pair was passed to two
renderers 120 times each, alternating order. The comparison forced one
renderer through the previous full upload. Median / p95 elapsed time inside
updateFullFrame was 2.736 / 2.885 ms for the upload and 0.023 / 0.031 ms
for direct IOSurface binding. The final snapshot bytes were identical.
This excludes strip assembly, network, decoding, GPU execution and presentation.
The main canvas and mirrors retain the pixel buffer until their GPU work
finishes. Cropped 1088-line content and ordinary CPU buffers still use the
stride-aware upload.

The HEVC tests exercise three successive missing strip tails, including
one late marker. Each outage must re-arm PLI, keep incomplete desktops
out of the renderer and reconstruct all four strips before recovery.
