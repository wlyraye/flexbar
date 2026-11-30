#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' App/Resources/Info.plist)"
SIGN_IDENTITY="${RELEASE_SIGN_IDENTITY:--}"
RELEASE_DERIVED="build/ReleaseDerivedData"
DIST_DIR="build/release"
STAGE_DIR="$DIST_DIR/dmg-stage"
DMG_NAME="FlexBar-v${VERSION}.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
SUMS_PATH="$DIST_DIR/SHA256SUMS.txt"

echo "Building FlexBar v${VERSION} (Release, arm64, identity=${SIGN_IDENTITY})..."
rm -rf "$RELEASE_DERIVED" "$DIST_DIR"
mkdir -p "$STAGE_DIR"

xcodegen generate --quiet
xcodebuild \
    -project FlexBar.xcodeproj \
    -scheme FlexBar \
    -configuration Release \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$RELEASE_DERIVED" \
    CODE_SIGN_IDENTITY="$SIGN_IDENTITY" \
    CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM="" \
    -quiet \
    build

APP_PATH="$RELEASE_DERIVED/Build/Products/Release/FlexBar.app"
if [[ ! -d "$APP_PATH" ]]; then
    echo "Error: Release app not found at $APP_PATH" >&2
    exit 1
fi

echo "Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "$APP_PATH"

echo "Staging DMG contents..."
ditto "$APP_PATH" "$STAGE_DIR/FlexBar.app"
ln -s /Applications "$STAGE_DIR/Applications"

echo "Creating $DMG_PATH..."
hdiutil create \
    -volname "FlexBar ${VERSION}" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH" >/dev/null

(
    cd "$DIST_DIR"
    shasum -a 256 "$DMG_NAME" > "$(basename "$SUMS_PATH")"
)

rm -rf "$STAGE_DIR"

echo "Release artifacts ready:"
ls -lh "$DMG_PATH" "$SUMS_PATH"
cat "$SUMS_PATH"
