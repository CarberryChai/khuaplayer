# Khua for iOS and iPadOS (`Apps/Mobile/`)

Khua Mobile brings the shared `Modules/MediaCore` demuxer, hardware VideoToolbox / FFmpeg decode pipeline, Dolby Vision RPU reconstruction, Metal HDR/EDR renderer, and `AudioRingCore` audio stack to **iOS / iPadOS 27.0+** (`arm64`).

## Features

- **Local Media Library**
  - Browse media stored in the app's `Documents/` folder (also exposed in the iOS Files app via `UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace`).
  - Import videos and audio from the Files app (`UIDocumentPicker` / `.fileImporter`), Photos library (`PhotosPicker`), or "Open in Khua" (`onOpenURL`).
  - Manage files directly (swipe to delete, pull to refresh).
- **Files-Style Network Servers & Streams**
  - **SMB2/3 (`libsmb2`)**: LAN Bonjour discovery (`_smb._tcp` via `NWBrowser`), manual connection with Guest or Registered User credentials stored in Keychain, share enumeration (`IPC$` `NetrShareEnum`), directory drill-down, and chunked random-access streaming (`512 KiB` LRU cache, `smb2_pread_async` + abort polling).
  - **WebDAV (`URLSession`)**: `PROPFIND` (`Depth: 1`) directory browsing with Basic Authentication and byte-range playback.
  - **Direct HTTP / HTTPS URLs**: Custom headers (`Authorization`, `User-Agent`) and byte-range / streaming playback via `SPHttpRangeByteSource`.
- **Touch Playback Experience**
  - Full-screen Metal video canvas (`SPMetalRenderer` + `SPIOSDisplayEnvironment`), auto-hiding transport HUD, double-tap ±10s seek, coarse keyframe scrubbing with precise seek on release, playback speed (`0.5x`–`2.0x`), audio track selection, aspect ratio modes, XDR boost toggle on EDR displays, background audio playback, and `MPNowPlayingInfoCenter` / Lock Screen remote commands.

## Intentionally Excluded Scope

Per product requirements, the mobile build omits desktop-only modules at compile time (`SP_ENHANCE=0 SP_SUBTITLES=0 SP_THUMBNAILER=0`):

- Subtitle rendering & generation (`libass`, `Modules/Captions`)
- Motion+ frame interpolation (`Modules/VideoEnhancement`)
- Picture-in-Picture (PiP)
- Background timeline thumbnail scanning (`SPTimelineThumbnailer`; scrubbing uses fast coarse keyframe seeking)

## Build and Test

Run from the repository root:

```bash
# 1. Build iOS third-party static xcframeworks (dav1d, speex, ffmpeg, libsmb2)
./Scripts/build_ios_deps.sh

# 2. Build for iOS Simulator (arm64)
./Apps/Mobile/Scripts/build.sh simulator

# 3. Build unsigned for iOS Device (arm64)
./Apps/Mobile/Scripts/build.sh device

# 4. Run unit tests on iPhone 17 Pro Simulator
./Apps/Mobile/Scripts/build.sh test
```

Edit [project.yml](project.yml) rather than the generated `KhuaMobile.xcodeproj`, which is ignored by Git. See [the repository layout](../../REPOSITORY_LAYOUT.md) for cross-platform module boundaries.
