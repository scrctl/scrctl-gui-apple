# ScrctlGui

Open-source remote desktop client for macOS, iOS and iPadOS, built on a shared Rust core.

Select Sunshine, enter the host and base port (default 47989), then approve the PIN on the host to launch or resume an app. Up to four gamepads are supported with a compatible virtual gamepad driver on the host.

## Downloads

- **macOS** — [GitHub Releases](https://github.com/scrctl/scrctl-gui-apple/releases).
- **iOS and iPadOS** — [Join the TestFlight beta](https://testflight.apple.com/join/xsCBXjPM).

## Status

Implemented:

- RFB 3.3/3.7/3.8 client with VNC password and Apple DH authentication (macOS Screen Sharing)
- Raw, CopyRect, RRE, Hextile, ZRLE, zlib and Tight/JPEG decoding into a BGRA framebuffer
- Client-side cursor rendering on macOS (hover-driven pointer) and Android (Cursor and PointerPos pseudo-encodings); iOS keeps the server-composited cursor
- Per-connection Tight JPEG quality selection (the Android quality menu), paced update requests, and automatic quality adaptation under slow or congested links
- The Android client requests only the visible framebuffer region and samples it at the on-screen pixel density, so 6K Retina hosts stay sharp when zoomed and within the app heap; Apple clients sample wide framebuffers to a 2560-pixel target to keep texture and memory use bounded
- TCP and SSH (`direct-tcpip`) transports; SSH jump hosts with password or private-key auth. Android has an encrypted key manager, macOS selects keys directly from `~/.ssh`, and iOS imports private keys into the Keychain (Settings → SSH Keys)
- Native SwiftUI apps for macOS and iOS/iPadOS with a Metal canvas
- Compose Material 3 app for Android
- Apple Screen Sharing 3.889 sessions: AES-encrypted pointer/keyboard input, Apple clipboard messages, display-list pseudo-encodings, display switching, and drag-and-drop file upload
- File transfer: Android upload picker and remote-path download with progress; drag-and-drop upload on the Apple apps
- Userspace WireGuard transport (`rfb-tunnel` + `TunnelDialer`) with Android wg-quick config import; OpenVPN and WireGuard runtime acceptance are pending
- Apple Adaptive DCT (1011): type-0/type-2 decoding validated against live 3.889 streams and negotiated first; type-1 coefficient refinement and explicit/sequential cache reads tested against synthetic Screens 5.9 vectors. Unsupported copy references fall back to standard encodings with a full refresh

Planned:

- [ ] macOS Screen Sharing guest requests. Offer a request option in the connection authentication prompt without requiring a remote Mac username or password. The remote Mac must allow screen control requests, and its user must approve before the session starts. Verify approval, denial, cancellation, and the message shown when guest requests are disabled on a real Mac.

## Mac High Performance (Experimental)

On an Apple silicon Mac, select **Mac High Performance (Experimental)** in Quick Connect or a saved connection. Enable Screen Sharing on a compatible remote Mac. Enter its private IPv4 address and Mac account on a trusted LAN. Select one SDR display at 720p, 1080p or 4K. The physical display may go dark during sharing. Check that it returns after disconnecting.

- Direct connections require TCP control and UDP media. Configured tunnels are never silently bypassed. The connection cannot authenticate the remote host. Use a trusted network only. Saved profiles use the library’s Authentication Required sheet. A password is valid for one launch. Opening the same active profile brings its window forward.
- Sessions open in view-only mode. Enable control to opt into clipboard sharing for subsequent text changes up to 4088 UTF-8 bytes. Changing windows disables sharing. Check the control state after recovering from a video interruption.
- Core handles negotiation and transport in process. VideoToolbox and Metal decode and display the image locally. No separate CLI is required. Mobile playback, audio, HDR and multiple displays are not available yet.

## Metal presentation on iPhone

Build 387 on iPhone 13 mini (Core `67f4e1a`) connected to an M2 Max as the only client. Both modes received Adaptive DCT on the same 3008 × 1692 external display at High quality with manual live streaming. The Mac played the same 60 Hz numbered animation. A temporary instrumented build read one marker row from each drawable and matched its presentation timestamp to the source draw. Each mode ran once, with seconds 5–37 used for comparison.

| Metric | Software | Metal |
|---|---:|---:|
| Visible marker changes per second | 37.0 | 42.0 |
| First presentation of changed marker, P50 | 191–196 ms | 177–183 ms |
| First presentation of changed marker, P90 | 241–247 ms | 227–233 ms |
| Interval between changes, P90 | 50 ms | 33 ms |
| Holds over 100 ms | 29 | 32 |

Of 1,345 changed markers in the Metal run, 348 first appeared on a drawable sampling the decoder texture directly. The others used the pixel upload path. The ordinary signed build was also checked separately using its diagnostics panel. Typical latency was lower in this comparison, while long holds persisted. The software sample includes one backward marker transition. Software decoding remains the default.

A subsequent attribution run on Core `94461b9` joined presented drawable IDs to Core frame sequences and rectangle types. In the 32-second baseline, 313 of 974 first presentations of distinct markers sampled a decoder texture directly. Fallbacks comprised 603 partial DCT base updates, 54 refinements and four full base updates without a usable surface. All 661 requested sequences were newer than the last published native surface. Build 387 lacked these per-frame records.

A temporary prototype accepted tile-aligned partial base rectangles of at least 65,536 pixels. In its 32-second window, all 326 direct presentations out of 459 distinct marker transitions came from full base rectangles. The other transitions comprised 115 partial base rectangles below the cutoff and 18 refinements. The new path accounted for zero transitions in that window. Visible marker changes measured 14.3/s versus 30.4/s at baseline, with a different mix of incoming updates. These runs do not justify integrating the prototype.

### GPU patch composition experiment

An iPhone 13 mini used Metal decoding with baseline build 392 (A) and patch composition build 393 (B), both on Core `94461b9`. Runs in B1, A1, A2, B2 order used the same M2 Max, 3008 × 1692 display, High quality, manual live mode and 60 Hz numbered animation. Connections were checked before, during and after each run. With the diagnostics panel off, drawable presentations were matched to source markers over seconds 5–37. Visible-image age was sampled every 100 ms. Copy rates use complete counter intervals within the window and decimal MB/s.

| Run | CPU full | CPU patch | GPU full copy | Visible changes/s | Visible age P90 (ms) | Holds >100 ms | Longest hold (ms) |
|---|---:|---:|---:|---:|---:|---:|---:|
| A1 | 144.9 | 13.1 | 0.0 | 31.8 | 248–248 | 45 | 317 |
| A2 | 100.9 | 3.7 | 0.0 | 25.0 | 239–239 | 47 | 683 |
| B1 | 0.0 | 23.8 | 798.1 | 40.0 | 212–212 | 16 | 183 |
| B2 | 4.2 | 51.3 | 892.3 | 42.0 | 188–188 | 12 | 133 |

A native-resolution desktop seed occupies 20.36 MB. Counters measure logical pixel bytes. Physical memory traffic was unmeasured and server rectangle mixes could vary between runs. With diagnostics enabled in separate 32-second runs, the baseline showed 42.8 visible changes/s and the candidate showed 21.3 and 20.0. The candidate waits for outstanding GPU work before its diagnostic fingerprint readback.

### Asynchronous diagnostics fingerprints

QA build 395 used experimental commit `0ce45dd` and recorded drawable presentation times and animation markers on the iPhone 13 mini. The same Apple Adaptive DCT connection replayed the animation four times with diagnostics on, off, off, then on. All four runs had direct clock calibration over seconds 5–32. The last run lacked direct calibration after the planned 37-second endpoint, so the table uses the same 27-second window throughout. All 271 visible-age samples per run had identifiable markers. The widest clock-offset interval was 6.9 ms. The rate counts visible marker transitions. Visible age includes the time a picture remains displayed after presentation.

| Panel | Visible changes/s | Visible age P50 (ms) | Visible age P90 (ms) | Holds >100 ms | Longest hold (ms) |
|---|---:|---:|---:|---:|---:|
| On | 39.0 | 143–159 | 226–243 | 35 | 167 |
| Off | 38.8 | 151–168 | 234–251 | 38 | 183 |
| Off | 37.8 | 175 | 259 | 47 | 200 |
| On | 38.7 | 182 | 249 | 39 | 217 |

The panel reported live values in both enabled runs. The drop to roughly 20–21 visible changes/s previously observed with diagnostics enabled on build 393 did not recur. Long holds remained. Preliminary runs that fell back to ZRLE or overlapped movement of the phone, wireless debugging loss and retransmissions on the old VNC connection were excluded. Server output and network conditions can still vary within one connection.

## Background streaming on iPhone and iPad

A temporary loss of focus releases input. When the scene enters the background, VNC stops requesting pixels and withdraws active frame subscriptions. Returning requests a full refresh of the current viewport. The server may still send in-flight data or cursor updates.

For Mac High Performance, Sunshine, direct SPICE and Proxmox, Scrctl keeps the session screen and closes the media transport when it can reopen it. Returning may require authentication. Sunshine resumes only the same running app on the paired host. A new transport may recreate virtual devices. One-use viewer tickets and ongoing transfers can prevent suspension. iOS can still terminate a background app or its sockets.

## Foreground connection recovery on iPhone

An iPhone 13 mini displayed numbered color markers from a temporary standard RFB server. After two frames about 320 ms apart, the server left the old TCP connection open and silent in both directions while continuing to accept new connections. Build 389 still showed the old marker after more than 60 seconds of silence. Build 396 (Apple GUI `b007613`, same Core) established a second connection after 38.2 seconds of silence. The phone displayed its new color and marker. With the new desktop held still, the server answered one full refresh with identical pixels and the connection remained healthy for the following 41 seconds of observation. In a separate healthy session, confirming a manual disconnect produced EOF and no new connection during the next 12 seconds.

This device test covered an unresponsive foreground session with a reachable server. A physical handoff between Wi-Fi access points was not reproduced under controlled conditions.

## Layout

```
vendor/scrctl/core/crates/rfb-proto/     sans-I/O RFB messages and Apple DH auth
vendor/scrctl/core/crates/rfb-codec/     rectangle decoders
vendor/scrctl/core/crates/rfb-tunnel/    userspace WireGuard tunnel
vendor/scrctl/core/crates/rfb-engine/    handshake, session loop, framebuffer
vendor/scrctl/core/crates/rfb-io/        TCP and SSH transports
vendor/scrctl/core/crates/rfb-ffi/       UniFFI surface
apps/apple/ScrctlGuiUI/  shared SwiftUI views and Metal canvas
apps/apple/ScrctlGuiCore/ generated Swift bindings (XCFramework built locally)
apps/apple/ScrctlGuiClient/ UniFFI session adapter
apps/macos/                macOS app shell
apps/ios/                  iOS/iPadOS app shell
```

## Build

Core:

```sh
git submodule update --init
cd vendor/scrctl/core
cargo test
cargo clippy --workspace --all-targets -- -D warnings
```

Apple (requires Xcode, xcodegen and Rust Apple targets). Build the FFI package once, then the apps:

```sh
git submodule update --init
./scripts/build-apple-core.sh

cd apps/macos
xcodegen generate
xcodebuild -project ScrctlGui.xcodeproj -scheme ScrctlGui \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
```

The iOS app builds the same way; signing and installation are handled separately.

For a signed and notarized macOS build (requires a Developer ID identity and a
`notarytool` keychain profile):

```sh
DEVELOPER_ID_IDENTITY="Developer ID Application: ..." ./scripts/notarize-macos.sh <notarytool-profile>
```

See [scrctl-gui-android](https://github.com/scrctl/scrctl-gui-android) for the Android client.

## License

AGPL-3.0. See [LICENSE-AGPL](LICENSE-AGPL).

## Updates

macOS checks GitHub Releases and let you choose a channel in Settings:

- **Release** — stable `vX.Y.Z` releases only
- **Pre-release** — the newest release including betas (the rolling `snapshot` tag is excluded)
- **Snapshot** — the rolling development pre-release tagged `snapshot`

The `Snapshot` workflow (manual dispatch) builds and publishes:

- `ScrctlGui-snapshot-macos.zip` — unsigned until notarization credentials are configured

Stable releases attach a macOS archive. iOS and iPadOS beta builds are distributed through TestFlight.

The `Build` environment holds the macOS Apple ID notarization secrets (`NOTARY_APPLE_ID`, `NOTARY_APP_PASSWORD`), the variables `SIGNING_IDENTITY` / `SIGNING_TEAM_ID`, and the `APPLE_CERTIFICATE_P12_BASE64` / `APPLE_CERTIFICATE_PASSWORD` secrets. Without the certificate secrets the snapshot macOS build is packaged unsigned.

## XDB · macOS

macOS on Apple silicon includes the XDeviceBridge 1.7.0 client, server and media libraries. The build verifies the release archive (or a local copy supplied via XDB_MACOS_ARCHIVE) by SHA-256. Choose Nearby → Set Up iPhone or iPad to pair, then explicitly prepare a developer image if needed. The app keeps its own pairing records under Application Support/org.scrctl.macos/XDB. The SDK uses an unauthenticated random loopback port during discovery, setup and mirroring. Enable nearby discovery only on a trusted Mac. The iOS app does not include XDB.
