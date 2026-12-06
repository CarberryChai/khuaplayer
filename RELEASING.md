# Releasing Khua

This document covers macOS release workflows (no iPhone or iPad release workflow exists yet). Run all commands from the repository root. The `AppStore` lane never invokes `Scripts/bundle_libs.sh`. Use `Scripts/smoke_app_store_unsigned.sh` for unsigned CI `AppStore` compile and packaging coverage; it does not replace distribution-signed archive validation.

## Immutability and security guardrails

- Never modify, copy files into, regenerate resources in, change extended attributes on, or re-sign an `.xcarchive` after `xcodebuild archive`, an app after ticket stapling, or a DMG after notarization upload.
- Never publish `Khua-notarization.dmg` (internal submission artifact only).
- Never store `.p8` API keys, EdDSA private keys, account passwords, or signing certificates in the repository. Store Notary credentials in a Keychain profile (never pass app-specific passwords on the CLI) and use Keychain or CI secrets.
- Always test the downloaded final DMG on a clean Mac or VM before publishing it or adding it to a signed Sparkle appcast.

## Version and build policy

Select the public version from actual changes, not commit or line counts:

- Increment minor and reset patch for new user-visible features (`0.2.3` -> `0.3.0`).
- Increment patch for fixes, performance work, or refactors (`0.2.3` -> `0.2.4`).
- Major-version changes (including `1.0.0`) require an explicit maintainer decision.
- Choose one public version per reviewed batch; retrying a failed build or export does not increment it, and non-shipping changes need no version bump.

Assign a positive, globally increasing build number to every build distributed for testing or release, and never reset it on version changes or rollbacks. Retrying notarization or publication of an immutable artifact keeps its numbers; distributing a replacement build requires a new build number.

Roll back code, never published version numbers or tags (e.g., replace `0.3.0` with `0.3.1` and a higher build number). Only unpublished drafts may be reassigned by explicit maintainer instruction. Never replace a published release artifact with different bytes under the same version/build.

For local builds, set `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `Apps/Mac/project.yml`; for distribution builds, pass `--marketing-version` and `--build-number` explicitly. Identify an installed app via its welcome/About version and build, not the Finder modification date. Record the source commit, version, build, validation results, checksums, and channel in the release record.

## Direct-distribution updates and Developer ID

Local `Debug`/`Release` builds activate Sparkle only when both settings are provided (`Scripts/archive_developer_id.sh` defaults to `Distribution/sparkle.json`; see [PRIVACY.md](PRIVACY.md) for update-check behavior):

```sh
KHUA_SPARKLE_FEED_URL=https://khua.app/updates/appcast.xml \
KHUA_SPARKLE_PUBLIC_ED_KEY=BASE64_PUBLIC_KEY \
  Apps/Mac/Scripts/build.sh Release
```

Generate and protect EdDSA signing keys with `ThirdParty/sparkle-min/bin`, keeping the private key outside the repository.

Use a `Developer ID Application` certificate and store Notary Service credentials once in Keychain:

```sh
xcrun notarytool store-credentials khua-notary \
  --apple-id developer@example.com \
  --team-id ABCDE12345
```

1. Create a signed release directory:

```sh
Scripts/archive_developer_id.sh \
  --identity "Developer ID Application: Developer Name (ABCDE12345)" \
  --team-id ABCDE12345 \
  --bundle-id com.example.khuaplayer \
  --marketing-version 1.0.0 \
  --build-number 1 \
  --output-dir .build/DeveloperID/Khua-1.0.0-1
```

2. Notarize and staple the app (optionally run `syspolicy_check distribution` on the stapled app where available):

```sh
Scripts/notarize_developer_id.sh \
  --release-dir .build/DeveloperID/Khua-1.0.0-1 \
  --team-id ABCDE12345 \
  --keychain-profile khua-notary
```

3. Create and sign the user-facing UDZO DMG, then notarize and staple it:

```sh
Scripts/create_developer_id_dmg.sh \
  --release-dir .build/DeveloperID/Khua-1.0.0-1 \
  --identity "Developer ID Application: Developer Name (ABCDE12345)" \
  --team-id ABCDE12345

Scripts/notarize_developer_id_dmg.sh \
  --release-dir .build/DeveloperID/Khua-1.0.0-1 \
  --team-id ABCDE12345 \
  --keychain-profile khua-notary
```

Publishing the `Khua.zip` produced during app notarization is optional (ZIP files cannot carry stapled tickets themselves, though the contained app is stapled). Publish the final versioned `Khua-<version>.dmg` via your release host.

## Mac App Store

### Prerequisites

- Non-beta Xcode accepted by App Store Connect with the macOS 26.4 SDK or later (confirm Apple's current submission requirements).
- Paid Apple Developer Program membership, an Apple Distribution certificate, Mac App Store provisioning profiles (or permission for Xcode to manage them), and a matching App Store Connect record.
- Registered explicit App IDs for `<bundle-id>`, `<bundle-id>.QuickLook`, `<bundle-id>.MediaCore`, and `<bundle-id>.CaptionsUI`. Release scripts never infer the bundle identifier from `Apps/Mac/project.yml`.

### 1. Archive

Choose a fresh `--archive-path` (`Scripts/archive_app_store.sh` refuses to overwrite). Omit `--allow-provisioning-updates` when signing assets are already installed:

```sh
Scripts/archive_app_store.sh \
  --team-id ABCDE12345 \
  --bundle-id com.example.khuaplayer \
  --marketing-version 1.0.0 \
  --build-number 1 \
  --archive-path .build/AppStore/Khua-1.0.0-1.xcarchive \
  --allow-provisioning-updates
```

### 2. Export or upload

Choose a fresh `--export-path` and set `--destination` to `export` or `upload`:

```sh
# Local package export
Scripts/export_app_store.sh \
  --archive-path .build/AppStore/Khua-1.0.0-1.xcarchive \
  --export-path .build/AppStore/Khua-1.0.0-1-export \
  --destination export \
  --team-id ABCDE12345 \
  --bundle-id com.example.khuaplayer \
  --marketing-version 1.0.0 \
  --build-number 1 \
  --allow-provisioning-updates

# Interactive upload (signed in to Xcode)
Scripts/export_app_store.sh \
  --archive-path .build/AppStore/Khua-1.0.0-1.xcarchive \
  --export-path .build/AppStore/Khua-1.0.0-1-upload \
  --destination upload \
  --team-id ABCDE12345 \
  --bundle-id com.example.khuaplayer \
  --marketing-version 1.0.0 \
  --build-number 1 \
  --allow-provisioning-updates

# CI upload via App Store Connect API key (all three flags all-or-none; enables provisioning updates)
Scripts/export_app_store.sh \
  --archive-path .build/AppStore/Khua-1.0.0-1.xcarchive \
  --export-path .build/AppStore/Khua-1.0.0-1-upload \
  --destination upload \
  --team-id ABCDE12345 \
  --bundle-id com.example.khuaplayer \
  --marketing-version 1.0.0 \
  --build-number 1 \
  --api-key-path /secure/path/AuthKey_KEYID.p8 \
  --api-key-id KEYID \
  --api-issuer-id 00000000-0000-0000-0000-000000000000
```

### App Store Connect checklist

- Confirm app name, primary language, category, age rating, content-rights answer, description, keywords, screenshots, support URL, and copyright.
- Confirm the public privacy-policy URL and App Privacy answers match `PrivacyInfo.xcprivacy` and the shipped code.
- Answer export compliance for all first- and third-party code.
- Explain local media selection and the Quick Look extension in App Review notes, providing representative media if needed.
- Verify any In-App Purchase is restorable, tested in Sandbox/TestFlight, visible to review, and submitted with its metadata/screenshot, and that Paid Apps Agreement, banking, and tax info are active.

Use TestFlight before selecting a build for production review. Mac App Store archives do not use the Developer ID/notarization pipeline.

## Apple references

- [Distributing an app for beta testing and releases](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases)
- [Creating distribution-signed code for macOS](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac)
- [Uploading builds to App Store Connect](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds/)
- [Configuring the macOS App Sandbox](https://developer.apple.com/documentation/xcode/configuring-the-macos-app-sandbox)
- [Adding a privacy manifest](https://developer.apple.com/documentation/bundleresources/adding-a-privacy-manifest-to-your-app-or-third-party-sdk)
- [App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)
