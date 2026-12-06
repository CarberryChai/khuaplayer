# Contributing

Keep changes focused on the shipping player or its public build pipeline, preserve the `SP` internal symbol prefix unless an ABI-level rename is required, and do not rename bundle identifiers or internal `KhuaPlayer` modules to change visible branding. See [REPOSITORY_LAYOUT.md](REPOSITORY_LAYOUT.md) for source ownership and build entry points.

## Localization workflow

Add user-facing Mac strings to `Apps/Mac/Resources/Localizable.xcstrings` (English source). When translations are incomplete:

```bash
python3 Scripts/l10n.py status
python3 Scripts/l10n.py export <directory>
# Translate each locale file, reduce entries to {key: translated_string}, then:
python3 Scripts/l10n.py merge <directory>
python3 Scripts/l10n.py check --full
```

## Verification

Run on an Apple silicon Mac with Xcode and the macOS 26.4 SDK or later:

```bash
./Scripts/check_public_repo.sh
./Apps/Mac/Scripts/build.sh Release
./Scripts/verify_app_bundle.sh .build/Build/Products/Release/Khua.app
```

For iOS changes, also run `./Apps/Mobile/Scripts/build.sh test`. Note in your pull request which media formats and OS versions were exercised; extended media fixtures and benchmark suites are maintained outside this repository.
