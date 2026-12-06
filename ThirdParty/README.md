# Third-party dependencies

macOS dependencies are locked in [`deps.lock.json`](deps.lock.json); iOS and iOS Simulator dependencies (`libsmb2`, plus `dav1d`, `speex`, and `ffmpeg` built via `Scripts/build_ios_deps.sh`) are locked in [`deps.ios.lock.json`](deps.ios.lock.json).

All third-party libraries are built from checksum-pinned source archives with no Homebrew runtime fallback. Building requires Xcode plus `xcodegen`, `meson`, `ninja`, `cmake`, and `pkg-config`.

## Platform boundaries and reproducibility

Never share or reuse built prefixes across macOS, iOS, and iOS Simulator even when CPU architectures match; keep platform artifacts isolated.

FFmpeg static archives embed absolute configure and toolchain paths, so different checkout locations or Xcode installations can produce different archive bytes even with identical locked inputs.

## FFmpeg and license obligations

FFmpeg is configured LGPL-only with `--disable-everything` and explicit playback allowlists; no GPL component is enabled. See [downstream patch lifecycle](../Scripts/patches/README.md) for patch maintenance and external-fixture validation rules.

When updating any locked dependency, copy its upstream license texts verbatim into `ThirdParty/Licenses/`, and update both [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md) and `ThirdParty/Licenses/THIRD_PARTY_NOTICES.txt`. Binary distributors remain responsible for preserving bundled notices and providing corresponding source or relinking materials where required.
