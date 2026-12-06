#!/bin/bash
# Build a self-signed (ad-hoc) Release Khua.app archive + signed Sparkle 2
# appcast.xml, optionally publishing both assets to a GitHub Release via gh.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: Scripts/publish_github_release.sh --tag TAG [options]

Options:
  --tag TAG                   Release tag (required, e.g. v0.7.1)
  --marketing-version VER     CFBundleShortVersionString (default: Apps/Mac/project.yml)
  --build-number NUM          CFBundleVersion integer (default: Apps/Mac/project.yml)
  --notes TEXT_OR_FILE        Release notes string or path to a markdown/text file
  --repo OWNER/REPO           Target GitHub repository (default: CarberryChai/khuaplayer)
  --ed-key-file PATH          Private EdDSA key file (optional; defaults to Keychain account)
  --output-dir PATH           Output directory (default: .build/GitHubRelease/<tag>)
  --publish                   Create GitHub Release with gh and upload assets
  --dry-run                   Build and verify locally without touching GitHub (default)
  -h, --help                  Show this help message
EOF
}

die() {
  echo "error: $*" >&2
  exit 2
}

require_arg() {
  [ "$#" -ge 2 ] && [ -n "$2" ] || die "missing value for $1"
}

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$ROOT"

TAG=""
MARKETING_VERSION=""
BUILD_NUMBER=""
NOTES_INPUT=""
REPO="CarberryChai/khuaplayer"
DEFAULT_KEY_FILE="$HOME/.config/khua/sparkle_ed25519.key"
ED_KEY_FILE="${KHUA_SPARKLE_ED_KEY_FILE:-}"
if [ -z "$ED_KEY_FILE" ] && [ -f "$DEFAULT_KEY_FILE" ]; then
  ED_KEY_FILE="$DEFAULT_KEY_FILE"
fi
OUTPUT_DIR=""
DO_PUBLISH=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tag)
      require_arg "$@"
      TAG="$2"
      shift 2
      ;;
    --marketing-version)
      require_arg "$@"
      MARKETING_VERSION="$2"
      shift 2
      ;;
    --build-number)
      require_arg "$@"
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --notes)
      require_arg "$@"
      NOTES_INPUT="$2"
      shift 2
      ;;
    --repo)
      require_arg "$@"
      REPO="$2"
      shift 2
      ;;
    --ed-key-file)
      require_arg "$@"
      ED_KEY_FILE="$2"
      shift 2
      ;;
    --output-dir)
      require_arg "$@"
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --publish)
      DO_PUBLISH=1
      shift
      ;;
    --dry-run)
      DO_PUBLISH=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[ -n "$TAG" ] || die "--tag is required"

XCODEGEN="${XCODEGEN:-/opt/homebrew/bin/xcodegen}"
[ -x "$XCODEGEN" ] || XCODEGEN="$(command -v xcodegen 2>/dev/null || true)"
[ -n "$XCODEGEN" ] && [ -x "$XCODEGEN" ] || die "xcodegen is required"

if [ -z "$MARKETING_VERSION" ]; then
  MARKETING_VERSION="$(sed -n 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}/\1/p' Apps/Mac/project.yml | head -n 1)"
fi
if [ -z "$BUILD_NUMBER" ]; then
  BUILD_NUMBER="$(sed -n 's/^[[:space:]]*CURRENT_PROJECT_VERSION:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}/\1/p' Apps/Mac/project.yml | head -n 1)"
fi
[ -n "$MARKETING_VERSION" ] || die "failed to resolve MARKETING_VERSION"
[[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]] && [ "$BUILD_NUMBER" -gt 0 ] || \
  die "build number must be a positive integer: $BUILD_NUMBER"

SPARKLE_CONFIG="$ROOT/Distribution/sparkle.json"
[ -f "$SPARKLE_CONFIG" ] || die "missing $SPARKLE_CONFIG"
SPARKLE_FEED_URL="${KHUA_SPARKLE_FEED_URL:-$(plutil -extract feedUrl raw -o - "$SPARKLE_CONFIG")}"
SPARKLE_PUBLIC_ED_KEY="${KHUA_SPARKLE_PUBLIC_ED_KEY:-$(plutil -extract publicKey raw -o - "$SPARKLE_CONFIG")}"
KEYCHAIN_ACCOUNT="$(plutil -extract keychainAccount raw -o - "$SPARKLE_CONFIG")"
[ -n "$SPARKLE_FEED_URL" ] && [ -n "$SPARKLE_PUBLIC_ED_KEY" ] || \
  die "feedUrl and publicKey must be non-empty"

if [ -z "$OUTPUT_DIR" ]; then
  OUTPUT_DIR="$ROOT/.build/GitHubRelease/$TAG"
fi
STAGE_DIR="$OUTPUT_DIR/stage"
rm -rf "$OUTPUT_DIR"
mkdir -p "$STAGE_DIR"

echo "==> Verifying pinned dependencies"
./Scripts/build_ffmpeg_min.sh
./Scripts/build_subtitle_libs.sh
./Scripts/build_sparkle.sh

echo "==> Generating Xcode project for Sparkle release channel"
export KHUA_ENABLE_SPARKLE=true
export KHUA_SPARKLE_FEED_URL="$SPARKLE_FEED_URL"
export KHUA_SPARKLE_PUBLIC_ED_KEY="$SPARKLE_PUBLIC_ED_KEY"
"$XCODEGEN" generate --spec Apps/Mac/project.yml --project Apps/Mac --quiet

echo "==> Building Release (ver=$MARKETING_VERSION, build=$BUILD_NUMBER)"
xcodebuild \
  -project Apps/Mac/KhuaPlayer.xcodeproj \
  -scheme KhuaPlayer \
  -configuration Release \
  -derivedDataPath "$ROOT/.build" \
  MARKETING_VERSION="$MARKETING_VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  REGISTER_WITH_LAUNCH_SERVICES=NO \
  build

SOURCE_APP="$ROOT/.build/Build/Products/Release/Khua.app"
[ -d "$SOURCE_APP" ] || die "Release build product missing: $SOURCE_APP"

./Scripts/bundle_libs.sh "$SOURCE_APP"
"$ROOT/Scripts/verify_app_bundle.sh" "$SOURCE_APP"

CLEAN_ROOT="$(mktemp -d)"
cleanup() {
  rm -rf "$CLEAN_ROOT"
}
trap cleanup EXIT

CLEAN_APP="$CLEAN_ROOT/Khua.app"
ditto --norsrc --noextattr --noqtn "$SOURCE_APP" "$CLEAN_APP"
xattr -cr "$CLEAN_APP" 2>/dev/null || true
codesign --verify --deep --strict "$CLEAN_APP" || die "codesign verification failed on clean copy"

ARCHIVE_BASE="Khua-$MARKETING_VERSION-b$BUILD_NUMBER"
ARCHIVE_NAME="$ARCHIVE_BASE.zip"
ARCHIVE_STAGE_PATH="$STAGE_DIR/$ARCHIVE_NAME"
ditto -c -k --sequesterRsrc --keepParent "$CLEAN_APP" "$ARCHIVE_STAGE_PATH"

RELEASE_NOTES="Khua $MARKETING_VERSION (build $BUILD_NUMBER)"
if [ -n "$NOTES_INPUT" ]; then
  if [ -f "$NOTES_INPUT" ]; then
    RELEASE_NOTES="$(cat "$NOTES_INPUT")"
  else
    RELEASE_NOTES="$NOTES_INPUT"
  fi
fi
printf '%s\n' "$RELEASE_NOTES" > "$STAGE_DIR/$ARCHIVE_BASE.md"

echo "==> Generating signed Sparkle appcast.xml"
GENERATE_APPCAST="$ROOT/ThirdParty/sparkle-min/bin/generate_appcast"
[ -x "$GENERATE_APPCAST" ] || die "missing $GENERATE_APPCAST"

APPCAST_ARGS=(
  --download-url-prefix "https://github.com/$REPO/releases/download/$TAG/"
  --link "https://github.com/$REPO"
  --embed-release-notes
  --maximum-deltas 0
)
if [ -n "$ED_KEY_FILE" ]; then
  [ -f "$ED_KEY_FILE" ] || die "EdDSA key file not found: $ED_KEY_FILE"
  APPCAST_ARGS+=(--ed-key-file "$ED_KEY_FILE")
else
  APPCAST_ARGS+=(--account "$KEYCHAIN_ACCOUNT")
fi
"$GENERATE_APPCAST" "${APPCAST_ARGS[@]}" "$STAGE_DIR"

STAGE_APPCAST="$STAGE_DIR/appcast.xml"
[ -f "$STAGE_APPCAST" ] || die "generate_appcast failed to emit appcast.xml"

FINAL_ARCHIVE="$OUTPUT_DIR/$ARCHIVE_NAME"
FINAL_APPCAST="$OUTPUT_DIR/appcast.xml"
mv "$ARCHIVE_STAGE_PATH" "$FINAL_ARCHIVE"
mv "$STAGE_APPCAST" "$FINAL_APPCAST"
rm -rf "$STAGE_DIR"

grep -Fq "sparkle:edSignature=" "$FINAL_APPCAST" || \
  die "appcast.xml is missing archive sparkle:edSignature"
grep -Fq "sparkle-signatures:" "$FINAL_APPCAST" || \
  die "appcast.xml is missing feed sparkle-signatures block"
grep -Fq "https://github.com/$REPO/releases/download/$TAG/$ARCHIVE_NAME" "$FINAL_APPCAST" || \
  die "appcast.xml is missing expected GitHub Release enclosure URL"

if [ "$DO_PUBLISH" -eq 1 ]; then
  command -v gh >/dev/null 2>&1 || die "gh CLI is required for --publish"
  gh auth status >/dev/null 2>&1 || die "gh CLI is not authenticated (run gh auth login)"
  if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    die "GitHub Release $TAG already exists on $REPO"
  fi
  echo "==> Publishing GitHub Release $TAG on $REPO"
  gh release create "$TAG" "$FINAL_ARCHIVE" "$FINAL_APPCAST" \
    --repo "$REPO" \
    --title "Khua $MARKETING_VERSION ($BUILD_NUMBER)" \
    --notes "$RELEASE_NOTES"
  echo "==> Published: https://github.com/$REPO/releases/tag/$TAG"
else
  echo "==> Dry-run complete (nothing pushed or published):"
  echo "    Archive : $FINAL_ARCHIVE"
  echo "    Appcast : $FINAL_APPCAST"
  echo "    To publish live later:"
  echo "    ./Scripts/publish_github_release.sh --tag $TAG --marketing-version $MARKETING_VERSION --build-number $BUILD_NUMBER --publish"
fi
