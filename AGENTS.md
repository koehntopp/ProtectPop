# ProtectPop

macOS menu bar app (SwiftUI, no dependencies). Connects to a UniFi Protect console; when a configured detection fires on a
camera, a floating live-video panel pops up, optionally with a beep.

## Build and run

- Needs only Xcode command line tools (no Xcode, no VLC, no ffmpeg). Swift 5.9+, macOS 14+.
- `./build.sh` -> `ProtectPop.app` (release build, `LSUIElement` agent app, no Dock icon). Signs with the first valid
  non-revoked "Apple Development" identity (override with `SIGN_ID=<hash>`), else ad hoc. A stable identity matters:
  Keychain "Always Allow" is tied to the code signature, so ad-hoc rebuilds re-prompt.
- `swift build` builds the bare binary; the bundle id (`com.koehntopp.ProtectPop`) and Info.plist only exist in the app.
- Run the binary directly to see logs on stderr: `ProtectPop.app/Contents/MacOS/ProtectPop --open <camera name>`.
  `--open` pops that camera up once cameras are loaded (testing aid). Logs: connection status, "first frame after N ms",
  "audio output started", stream errors.
- Do not screenshot the whole screen when testing. Find the popup's window id with `CGWindowListCopyWindowInfo`
  (owner `ProtectPop`) and `screencapture -x -l <id>`.

## Settings and persistence

- Host, popup auto-close, beep sound, mute, trigger rules: `UserDefaults` (`com.koehntopp.ProtectPop`).
- API key: Keychain (service `ProtectPop`, account `api-key`). On first launch with an empty Keychain it is imported once
  from the legacy `~/.config/protectpop/apikey` file.
- Trigger rules: set of `"<cameraId>:<detection>"` strings. Detections: motion, person, vehicle, animal, package, ring.
  Cameras not currently present keep their rules but are not shown.
- Popup frame per camera: `frame.<cameraId>` = `NSStringFromRect`, saved on move / end of live resize, restored at open and
  clamped (`Popup.clamp`) to the visible frame of the screen it overlaps most. Clamped again on screen-parameter changes.
- Beep: any `/System/Library/Sounds/*.aiff` (played with `NSSound(named:)`), empty = none. Played on each matching event,
  independent of mute.
- Mute (`Settings.muted`): global, persisted, affects stream audio only. UI: speaker button in each popup's overlay bar,
  "Mute audio" menu entry, toggle in Settings. Changes propagate to open panels through a Combine subscription in `Popups`.

## Files (Sources/ProtectPop)

- `App.swift`: `@main`, menu bar menu, `SettingsView`, `Monitor` (connect/refresh/event loop with 10 s retry).
- `Settings.swift`: `Settings` model, `Detection`, `Camera`, `Keychain` wrapper, `log()`.
- `Protect.swift`: `ProtectClient`, the Protect integration API.
- `RTSP.swift`: `RTSPClient`, SDP parsing, RTP packet parsing.
- `StreamPlayer.swift`: H.265 depacketizer + decoder feed, AAC decoder/output, `VideoView`.
- `Popups.swift`: `Popups` (one panel per camera) and `Popup` (panel, title-bar mute button, reconnect, frame persistence).

## Protect API (official integration API, API-key auth)

Base: `https://<host>/proxy/protect/integration/v1`, header `X-API-KEY`. The console uses a self-signed certificate; the
`URLSession` delegate trusts the server certificate only for the configured host.

- `GET /cameras`: id, name, state.
- `GET /cameras/{id}/rtsps-stream`: `{high, medium, low, package}`, each `rtsps://host:7441/<alias>?enableSrtp` or null.
- `POST /cameras/{id}/rtsps-stream` body `{"qualities":["low"]}` creates a stream. The app does this once when a camera
  has neither `low` nor `medium`. This changes console state (it enables an extra stream on the camera).
- `wss .../subscribe/events`: JSON text messages `{"type":"add|update","item":{...}}`. Relevant items have
  `modelKey:"event"`, `id`, `device` (camera id), `type` (`motion`, `smartDetectZone`, `ring`, ...) and, for smart
  detections, `smartDetectTypes: ["person", ...]`. Each event arrives as one `add` plus several `update`s, so
  `events()` de-duplicates on `"<eventId>:<detection>"`. Ring is documented but was not tested (no doorbell available).
- `wss .../subscribe/devices`: camera `add` / `remove` / name change triggers a camera refresh, so the settings list
  stays current without reconnecting. A ping is sent every 30 s on both sockets.
- Verified on Protect 7.3.70, UCG Fiber.

## Video path (why it is fast)

`RTSPClient` is a minimal RTSP client on `NWConnection`: TCP-interleaved RTP only (`Transport: RTP/AVP/TCP;interleaved`),
TLS with the verify block accepting any certificate (the app only ever connects to the configured console). Sequence:
DESCRIBE, SETUP per track, PLAY, then OPTIONS keepalive every 20 s, TEARDOWN on stop. The stream URL is the API's
`rtsps://` URL with `?enableSrtp` removed: RTP then travels inside TLS and no SRTP is needed (the cameras' SDP offers
SRTP crypto only when `enableSrtp` is present). The URL is cached at camera-refresh time, so opening a popup needs no
API call.

- Video track: **H.265/HEVC** (not H.264), RFC 7798. `StreamPlayer` handles single NAL, aggregation (type 48) and
  fragmentation units (type 49). VPS/SPS/PPS come from the SDP `sprop-*` (and in-band changes rebuild the format
  description), so decoding starts at the first IRAP frame without waiting for in-band parameter sets. Access units become
  length-prefixed (4-byte) samples fed to `AVSampleBufferDisplayLayer.sampleBufferRenderer` (VideoToolbox hardware
  decode) with `DisplayImmediately`, i.e. no timeline and no buffering. Frames before the first keyframe are dropped; a
  failed renderer is flushed and resynced at the next keyframe.
- Audio track: AAC-hbr (RFC 3640, 13-bit size, 3-bit index, 16 kHz mono, config `1408`) decoded with `AVAudioConverter`,
  played via `AVAudioEngine` + `AVAudioPlayerNode`. The camera also offers Opus; it is ignored. Audio is neither decoded
  nor scheduled while muted. A/V are not synchronised (live alert view, not playback).
- Stream choice: lowest available of low, medium, high. Measured on this setup: first frame 80-700 ms after the panel is
  created, depending on camera/keyframe timing. Time to first frame is logged.
- Reconnect: if the RTSP connection drops while a panel is open it retries after 2 s (3 s after a setup failure).
- Window style (`Popup` in `Popups.swift`): video-first. Titled non-activating `NSPanel` with `fullSizeContentView`,
  transparent title bar, hidden title, `isMovableByWindowBackground`; the video view fills the window. A 28 pt translucent
  overlay bar (camera name, status text, mute button) and the three traffic-light buttons sit on top and fade (0.2 s)
  unless the mouse is over the window (`HoverView` tracking area) or the popup needs attention (connecting, reconnecting,
  error). After the first frame the chrome stays 1.5 s, then fades. Dragging anywhere on the video moves the window.
- Gotchas: the first frame can only appear at a keyframe, so the GOP length of the camera bounds startup time. Panels are
  non-activating, floating, on all Spaces. Window aspect follows the video: `StreamPlayer.onSize` reports the coded size and
  `Popup.applyAspect` sets the frame-based `panel.aspectRatio` (16:9 until known). With `fullSizeContentView` frame size
  equals content size, so do not use `contentAspectRatio` (it left a 19 pt black bar).

## Event loop (`Monitor`)

Connect: build client, fetch cameras (parallel, ensures a low stream), then run the events task and the device-change
task in one task group. If either throws or ends, the group is cancelled, the status shows the error and it retries after
10 s. Popup for a matching rule: beep, then `Popups.show`; if the camera's panel is already open only its auto-close timer
is re-armed. Auto-close 0 = never.

## Limits and ideas

- Local network permission: first launch may prompt (macOS 15+); `NSLocalNetworkUsageDescription` is set.
- No launch-at-login issues, no automated tests (verification so far: manual runs against a real console).
- libvlc/VLC and the private (cookie + username/password) Protect API were used in earlier iterations and removed.

## App icon, menu bar icon and start at login

- App icon: `Assets/ProtectPop.icns` (all sizes 16-512 @1x/@2x), generated by `Assets/make_icon.py` from the
  git-ignored `security-cameras.svg` (an embedded 708x706 PNG). The script turns the black glyph into an alpha
  mask, drops stray guide lines from the source export, and composites it on a slate-blue gradient; `iconutil`
  builds the `.icns`. `build.sh` copies it to `Contents/Resources` and Info.plist sets `CFBundleIconFile`.
  The icon is only visible in Finder / Get Info (the app is `LSUIElement`, so no Dock icon). Regenerate with
  `python3 Assets/make_icon.py` (needs the SVG source and Pillow).
- Menu bar icon: `Assets/menubar.png` (2x, black glyph, alpha derived from the source darkness: the source PNG had an opaque white background), cropped from the user-supplied
  `security-cameras.svg` (which is just an embedded 708x706 PNG). `build.sh` copies it to `Contents/Resources`;
  `MenuIcon` loads it as a template image and falls back to an SF Symbol when run without the bundle.
- Start at login: Settings > General toggle uses `SMAppService.mainApp` (register/unregister); the state is read from the
  system, not stored. Works best when the app lives in /Applications; if macOS asks, approve it in System Settings >
  General > Login Items. Errors are shown under the toggle.

## Release pipeline

- `./release.sh <version> [--publish]`: builds with `VERSION`, signs with the Developer ID Application identity
  (`--options runtime --timestamp`), zips with `ditto`, notarizes with `xcrun notarytool submit --wait` (App Store Connect API key from
  `~/.appstoreconnect/config.json`, as in the thenagain project; fallback: keychain profile `ProtectPop`), staples, re-zips, runs `spctl --assess`, and with `--publish` creates the GitHub release `v<version>`
  from `RELEASE_NOTES.md` via `gh`.
- No entitlements file: not sandboxed (distributed outside the Mac App Store). The hardened runtime needs none of the
  exception entitlements (no JIT, no microphone, no library injection).
- `README.md` screenshots live in `docs/`. The popup screenshot is blurred on purpose (it shows a real home camera);
  regenerate it by capturing the popup window right after the first frame (chrome visible) and blurring the video area.
- `--settings` opens the Settings window at launch; Settings also opens automatically when host or key is missing.
- The build is arm64 only (`swift build` on Apple silicon without Xcode cannot make a universal binary).
- `security-cameras.svg` (icon source, an embedded PNG) is git-ignored; `Assets/menubar.png` is the shipped derivative.
