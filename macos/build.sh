#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="CamDeck"
SOURCE_FILE="$ROOT_DIR/macos/src/main.m"
PLIST_TEMPLATE="$ROOT_DIR/macos/Resources/Info.plist.in"
DIST_DIR="$ROOT_DIR/dist"
BUILD_DIR="$ROOT_DIR/.camdeck-build/release"

VERSION="${VERSION:-$(python3 -c 'import sys; sys.path.insert(0, "src"); import camdeck; print(camdeck.__version__)' 2>/dev/null || echo "1.1.0")}"
BUILD_NUMBER="${BUILD_NUMBER:-$VERSION}"
UNIVERSAL=0
MAKE_DMG=0
MAKE_ZIP=0
SIGN_IDENTITY="${CODESIGN_IDENTITY:--}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --universal) UNIVERSAL=1 ;;
        --dmg) MAKE_DMG=1 ;;
        --zip) MAKE_ZIP=1 ;;
        --version) VERSION="$2"; shift ;;
        --build-number) BUILD_NUMBER="$2"; shift ;;
        --dist) DIST_DIR="$2"; shift ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
    shift
done

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR" "$DIST_DIR"

APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

INFO_PLIST="$APP_BUNDLE/Contents/Info.plist"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@BUILD_NUMBER@/$BUILD_NUMBER/g" "$PLIST_TEMPLATE" > "$INFO_PLIST"

ICON_FILE="$ROOT_DIR/macos/Resources/AppIcon.icns"
if [[ -f "$ICON_FILE" ]]; then
    cp "$ICON_FILE" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

COMMON_FLAGS=(
    -fobjc-arc
    -O2
    -mmacosx-version-min=12.0
    -Wall
    -Wextra
    -Wno-unused-parameter
    -Wno-deprecated-declarations
    "-DCAMDECK_VERSION=\"$VERSION\""
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$INFO_PLIST"
    -framework AppKit
    -framework AVFoundation
    -framework CoreMedia
    -framework CoreMediaIO
    -framework CoreVideo
    -framework QuartzCore
    -framework IOKit
    -framework CoreImage
    -framework ImageIO
)

EXECUTABLE="$APP_BUNDLE/Contents/MacOS/$APP_NAME"

if [[ "$UNIVERSAL" -eq 1 ]]; then
    echo "Building Universal Binary (arm64 + x86_64) for $APP_NAME $VERSION..."
    /usr/bin/xcrun clang -arch arm64 "${COMMON_FLAGS[@]}" "$SOURCE_FILE" -o "$BUILD_DIR/${APP_NAME}_arm64"
    /usr/bin/xcrun clang -arch x86_64 "${COMMON_FLAGS[@]}" "$SOURCE_FILE" -o "$BUILD_DIR/${APP_NAME}_x86_64"
    /usr/bin/lipo -create -output "$EXECUTABLE" "$BUILD_DIR/${APP_NAME}_arm64" "$BUILD_DIR/${APP_NAME}_x86_64"
    ARCH_TAG="universal"
else
    HOST_ARCH="$(uname -m)"
    echo "Building native ($HOST_ARCH) for $APP_NAME $VERSION..."
    /usr/bin/xcrun clang -arch "$HOST_ARCH" "${COMMON_FLAGS[@]}" "$SOURCE_FILE" -o "$EXECUTABLE"
    ARCH_TAG="$HOST_ARCH"
fi

chmod +x "$EXECUTABLE"

echo "Signing $APP_BUNDLE with identity: $SIGN_IDENTITY"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    /usr/bin/codesign --force --deep --sign - "$APP_BUNDLE"
else
    /usr/bin/codesign --force --deep --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
fi

echo "Built: $APP_BUNDLE"

if [[ "$MAKE_ZIP" -eq 1 ]]; then
    ZIP_PATH="$DIST_DIR/${APP_NAME}-${VERSION}-macos-${ARCH_TAG}.zip"
    rm -f "$ZIP_PATH"
    /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"
    echo "Packaged ZIP: $ZIP_PATH"
fi

if [[ "$MAKE_DMG" -eq 1 ]]; then
    DMG_STAGE="$BUILD_DIR/dmg-stage"
    DMG_PATH="$DIST_DIR/${APP_NAME}-${VERSION}-macos-${ARCH_TAG}.dmg"
    rm -rf "$DMG_STAGE" "$DMG_PATH"
    mkdir -p "$DMG_STAGE"
    cp -R "$APP_BUNDLE" "$DMG_STAGE/"
    ln -s /Applications "$DMG_STAGE/Applications"
    /usr/bin/hdiutil create \
        -volname "$APP_NAME $VERSION" \
        -srcfolder "$DMG_STAGE" \
        -ov \
        -format UDZO \
        "$DMG_PATH"
    echo "Packaged DMG: $DMG_PATH"
fi
