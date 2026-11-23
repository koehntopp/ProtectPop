ProtectPop 1.1 adds a proper app icon.

- New app icon (shown in Finder and Get Info), generated from the same camera glyph used in the menu bar.
- Menu bar app for UniFi Protect: a floating live-video popup appears when a configured detection fires
  (motion, person, vehicle, animal, package, ring), with an optional alert sound.
- Native video: H.265 over RTSP-in-TLS decoded with VideoToolbox, no VLC or ffmpeg. First frame typically within
  a few hundred milliseconds. AAC audio with a mute button.
- Per-camera event selection, remembered window positions, start at login.
- Uses the official Protect integration API with an API key stored in the Keychain.

Requires macOS 14 or later on Apple silicon. Signed with a Developer ID certificate and notarized by Apple.
Not affiliated with Ubiquiti.
