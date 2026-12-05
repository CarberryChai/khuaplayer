# Repository layout

Khua separates product-specific source from shared media engines, networking modules, and platform implementations.

```text
Apps/
  Mac/
    project.yml           Mac XcodeGen project definition
    project.sparkle.yml   Optional direct-distribution updater configuration
    Scripts/build.sh      Mac product build entry point
    Info.plist            Main app metadata
    UI/                   AppKit windows, controls, menus, and product behavior
    Resources/            Mac localization, icons, and privacy manifest
    Support/              Swift bridging header
    QuickLook/            Finder preview extension and its configuration
    CaptionsHost/         Mac subtitle tasks, presentation, and download adapters
    CaptionsUI/           Lazily loaded SwiftUI language-download host
  Mobile/
    project.yml           iOS XcodeGen project definition (KhuaMobile + KhuaMobileMediaCore)
    Scripts/build.sh      iOS simulator, unsigned device, and unit-test build entry point
    Info.plist            iOS metadata, File Sharing, Background Audio, Bonjour & UTTypes
    UI/                   SwiftUI library, server browser, direct URL, and touch player views
    Storage/              Local Documents library, saved servers, and Keychain credentials
    Tests/                iOS unit tests (WebDAV XML parsing, stores, SPMediaSource)
    Resources/            iOS asset catalog and bundled LGPL-2.1 license notice for libsmb2
    Support/              iOS Swift/ObjC bridging header
Modules/
  MediaCore/
    Core/                 Demuxer, MediaByteSource abstraction, queue, and resilience helpers
    Bridge/               Media interfaces, SPMediaSource, decoders, and SPPlayerCore
    Audio/                Shared lock-free SPAudioRingCore DSP/ring/clock core
    Rendering/            Shared Metal renderer (macOS & iOS)
    Shaders/              Playback shaders
  NetworkIO/              Chunked range cache, HTTP/WebDAV & SMB2 byte sources, LAN discovery
  Captions/               Subtitle models, formats, scheduling, and transcription (macOS only)
  VideoEnhancement/       Motion+ planning, frame generation, and lazy Metal kernels (macOS only)
Platform/
  macOS/
    Audio/                Mac CoreAudio HAL output adapter
    Rendering/            Mac NSScreen / AppKit display environment
  iOS/
    Audio/                iOS AVAudioSession + RemoteIO output adapter
    Rendering/            iOS UIScreen / CADisplayLink display environment
Scripts/                  Repository tools, Mac & iOS dependency recipes, and release tools
ThirdParty/               Dependency locks (deps.lock.json, deps.ios.lock.json), licenses, artifacts
Design/                   Editable app-icon source and static exports
```

## Build and release entry points

Run these commands from the repository root:

```bash
# macOS
./Apps/Mac/Scripts/build.sh Debug
./Apps/Mac/Scripts/build.sh Release
./Scripts/run.sh
python3 Scripts/l10n.py check --full

# iOS (iOS 27.0+ / arm64)
./Scripts/build_ios_deps.sh
./Apps/Mobile/Scripts/build.sh simulator
./Apps/Mobile/Scripts/build.sh device
./Apps/Mobile/Scripts/build.sh test
```

The root `Scripts/build.sh` is an `exec` compatibility wrapper for the Mac build. Edit `Apps/Mac/project.yml` (and `project.sparkle.yml`) for Mac changes, and `Apps/Mobile/project.yml` for iOS changes; generated `.xcodeproj` directories are ignored and should not be edited directly.

Mac build products live under `.build/` and deploy release builds to root `Khua.app`. iOS build products live under `.build-ios/` (ignored by Git). Signing, archive, App Store smoke checks, notarization, and DMG tools remain in `Scripts/`; see [RELEASING.md](RELEASING.md).

## Compilation boundaries

- **macOS (`KhuaPlayer` + `KhuaPlayerMediaCore` + `KhuaPlayerCaptionsUI` + `KhuaPlayerQuickLook`)**: compiles with `SP_ENHANCE=1 SP_SUBTITLES=1 SP_THUMBNAILER=1`, linking `Platform/macOS`, `Modules/VideoEnhancement`, `Modules/Captions`, and macOS `ThirdParty/*-min` static libs + `libass`.
- **iOS (`KhuaMobile` + `KhuaMobileMediaCore`)**: compiles with `SP_ENHANCE=0 SP_SUBTITLES=0 SP_THUMBNAILER=0 SP_NETWORK_IO=1`, linking `Platform/iOS`, `Modules/MediaCore`, `Modules/NetworkIO`, and `ThirdParty/ios/Frameworks/{FFmpeg,LibSMB2}.xcframework`. Subtitles, Motion+, PiP, and timeline thumbnails are excluded on iOS.
