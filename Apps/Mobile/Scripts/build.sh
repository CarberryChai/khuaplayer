#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT="$(cd "$APP_DIR/../.." && pwd)"
cd "$ROOT"

ACTION="${1:-simulator}"
CONFIG="${2:-Debug}"
SIM_DEVICE="${KHUA_IOS_SIMULATOR:-iPhone 18 Pro}"
DERIVED="$ROOT/.build-ios"

if [ ! -d "$ROOT/ThirdParty/ios/Frameworks/FFmpeg.xcframework" ] || \
   [ ! -d "$ROOT/ThirdParty/ios/Frameworks/LibSMB2.xcframework" ]; then
    echo "==> Building missing iOS third-party frameworks..."
    "$ROOT/Scripts/build_ios_deps.sh"
fi

echo "==> Generating Apps/Mobile/KhuaMobile.xcodeproj"
xcodegen generate --spec "$APP_DIR/project.yml" --project "$APP_DIR"

case "$ACTION" in
    simulator)
        echo "==> Building KhuaMobile ($CONFIG / iphonesimulator)"
        xcodebuild \
            -project "$APP_DIR/KhuaMobile.xcodeproj" \
            -scheme KhuaMobile \
            -configuration "$CONFIG" \
            -sdk iphonesimulator \
            -destination "generic/platform=iOS Simulator" \
            -derivedDataPath "$DERIVED" \
            build
        echo "==> Built: $DERIVED/Build/Products/${CONFIG}-iphonesimulator/KhuaMobile.app"
        ;;
    device)
        echo "==> Building KhuaMobile ($CONFIG / iphoneos unsigned)"
        xcodebuild \
            -project "$APP_DIR/KhuaMobile.xcodeproj" \
            -scheme KhuaMobile \
            -configuration "$CONFIG" \
            -sdk iphoneos \
            -destination "generic/platform=iOS" \
            -derivedDataPath "$DERIVED" \
            CODE_SIGNING_ALLOWED=NO \
            CODE_SIGNING_REQUIRED=NO \
            CODE_SIGN_IDENTITY="" \
            build
        echo "==> Built: $DERIVED/Build/Products/${CONFIG}-iphoneos/KhuaMobile.app"
        ;;
    test)
        echo "==> Running KhuaMobileTests ($CONFIG / $SIM_DEVICE)"
        xcodebuild \
            -project "$APP_DIR/KhuaMobile.xcodeproj" \
            -scheme KhuaMobile \
            -configuration "$CONFIG" \
            -sdk iphonesimulator \
            -destination "platform=iOS Simulator,name=${SIM_DEVICE}" \
            -derivedDataPath "$DERIVED" \
            test
        ;;
    *)
        echo "Usage: $0 [simulator|device|test] [Debug|Release]" >&2
        exit 2
        ;;
esac
