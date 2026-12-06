# Repository layout

Khua separates product targets (`Apps/Mac`, `Apps/Mobile`) from shared engines (`Modules/`) and OS adapters (`Platform/`); see [`Apps/Mac/project.yml`](Apps/Mac/project.yml), [`Apps/Mobile/project.yml`](Apps/Mobile/project.yml), and [`Scripts/lib/runtime_source.py`](Scripts/lib/runtime_source.py) for canonical source ownership.

## Build and check entry points

Run from the repository root (`Scripts/build.sh` forwards to the Mac build):

```bash
# macOS
./Apps/Mac/Scripts/build.sh Debug
./Apps/Mac/Scripts/build.sh Release
./Scripts/run.sh
python3 Scripts/l10n.py check --full
./Scripts/check_public_repo.sh

# iOS (iOS 27.0+ / arm64)
./Scripts/build_ios_deps.sh
./Apps/Mobile/Scripts/build.sh simulator
./Apps/Mobile/Scripts/build.sh device
./Apps/Mobile/Scripts/build.sh test
```

Mac build products live under `.build/` and Release builds deploy to root `Khua.app`; iOS build products live under `.build-ios/`. For signing, notarization, and App Store workflows, see [RELEASING.md](RELEASING.md).
