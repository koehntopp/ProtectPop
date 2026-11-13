# ProtectPop

A macOS menu bar app that pops up a live camera feed the moment a UniFi Protect detection fires.

<p align="center"><img src="docs/popup.png" width="520" alt="Popup window with the camera name and mute button over the video (video blurred for this screenshot)"></p>

- **Event popups**: choose per camera which events open a window: motion, person, vehicle, animal, package, ring.
- **Fast**: a small built-in RTSP client feeds H.265 straight to VideoToolbox. No VLC, no ffmpeg. The first frame usually
  shows within a few hundred milliseconds, and the smallest available stream is used.
- **Mac-like window**: video fills the window; the name, mute button and window buttons fade in when you hover. Drag it
  anywhere; it remembers its position per camera and stays on screen.
- **Audio**: optional stream audio with a mute button in the window and the menu, plus an optional alert sound chosen
  from the macOS system sounds.
- **Stays current**: the camera list updates when cameras are added, removed or renamed.
- **Start at login** toggle in Settings.

<p align="center"><img src="docs/settings.png" width="420" alt="Settings window"></p>

## Install

1. Download `ProtectPop-1.0.zip` from the [latest release](../../releases/latest), unzip it and move `ProtectPop.app`
   to `/Applications`. It is signed and notarized.
2. Create an API key in your console's Integrations settings (UniFi OS, Control Plane > Integrations).
3. Open ProtectPop. Settings opens on first launch: enter the console's IP address or name and the API key, click
   Connect, then tick the events you want per camera.

Requires macOS 14 or later on Apple silicon. macOS will ask once for local network access (the console is on your LAN)
and for Keychain access to the stored API key.

## Notes

- The API key is stored in the macOS Keychain. Nothing is sent anywhere except to your console. No telemetry.
- The console's certificate is self-signed, so ProtectPop accepts it for the host you configure and only that host.
- If a camera has no low or medium quality RTSPS stream, ProtectPop asks the console to create a low one through the API.
  This enables an extra stream on that camera.
- Tested with Protect 7.3.70 on a UCG Fiber and two cameras. Ring events are supported by the API but untested.

## Build from source

Needs only the Xcode command line tools (Swift 5.9 or later).

```bash
./build.sh                      # builds ProtectPop.app, signed with a local development identity if available
./release.sh 1.0                # Developer ID sign, notarize, staple, zip
./release.sh 1.0 --publish      # also create the GitHub release
```

`release.sh` needs a Developer ID Application certificate and notarization credentials: either an App Store Connect API
key described in `~/.appstoreconnect/config.json` (`keyID`, `issuerID`, `keyPath`), or a notarytool keychain profile
created with `xcrun notarytool store-credentials ProtectPop --apple-id <apple id> --team-id <team id>`.

Technical details (protocol handling, video pipeline, settings, gotchas) are in [AGENTS.md](AGENTS.md).

## Disclaimer

ProtectPop is an independent project and is not affiliated with or endorsed by Ubiquiti Inc. UniFi and UniFi Protect
are trademarks of Ubiquiti Inc.

## License

MIT, see [LICENSE](LICENSE).
