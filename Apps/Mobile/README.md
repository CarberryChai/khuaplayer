# Khua for iOS and iPadOS (`Apps/Mobile/`)

Khua Mobile runs the shared `Modules/MediaCore` demuxer, VideoToolbox/FFmpeg decode, Dolby Vision RPU reconstruction, Metal HDR/EDR renderer, and `AudioRingCore` audio stack alongside `Modules/NetworkIO` on **iOS / iPadOS 27.0+** (`arm64`). It provides a private app vault with optional Face ID lock, LAN SMB2/WebDAV/HTTP streaming, and USB import.

Desktop-only features — subtitles (`libass`, `Modules/Captions`), Motion+ (`Modules/VideoEnhancement`), Picture-in-Picture, and background timeline thumbnailing — are intentionally excluded on mobile.

## Build and test

Run from the repository root (`Scripts/build_ios_deps.sh` runs automatically when frameworks are missing; override the test simulator via `KHUA_IOS_SIMULATOR`):

```bash
./Apps/Mobile/Scripts/build.sh simulator
./Apps/Mobile/Scripts/build.sh device
./Apps/Mobile/Scripts/build.sh test
```

See [REPOSITORY_LAYOUT.md](../../REPOSITORY_LAYOUT.md) for cross-platform boundaries.
