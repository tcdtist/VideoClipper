#!/usr/bin/env bash
set -euo pipefail

# Build VideoClipper.app using macOS Command Line Tools (no Xcode / xcodegen required).
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/VideoClipper.app"
BINARY_OUT="$BUILD_DIR/VideoClipper"
ICONSET_SRC="$ROOT_DIR/VideoClipper/Assets.xcassets/AppIcon.appiconset"
ICONSET_TMP="$BUILD_DIR/AppIcon.iconset"
PLIST_SRC="$ROOT_DIR/scripts/Info.plist"
TARGET="${TARGET:-arm64-apple-macosx15.0}"

mkdir -p "$BUILD_DIR"

echo "==> Validating Info.plist..."
plutil -lint "$PLIST_SRC"

echo "==> Generating AppIcon.icns..."
rm -rf "$ICONSET_TMP"
mkdir -p "$ICONSET_TMP"
cp "$ICONSET_SRC/icon_16.png"     "$ICONSET_TMP/icon_16x16.png"
cp "$ICONSET_SRC/icon_16@2x.png"  "$ICONSET_TMP/icon_16x16@2x.png"
cp "$ICONSET_SRC/icon_32.png"     "$ICONSET_TMP/icon_32x32.png"
cp "$ICONSET_SRC/icon_32@2x.png"  "$ICONSET_TMP/icon_32x32@2x.png"
cp "$ICONSET_SRC/icon_128.png"    "$ICONSET_TMP/icon_128x128.png"
cp "$ICONSET_SRC/icon_128@2x.png" "$ICONSET_TMP/icon_128x128@2x.png"
cp "$ICONSET_SRC/icon_256.png"    "$ICONSET_TMP/icon_256x256.png"
cp "$ICONSET_SRC/icon_256@2x.png" "$ICONSET_TMP/icon_256x256@2x.png"
cp "$ICONSET_SRC/icon_512.png"    "$ICONSET_TMP/icon_512x512.png"
cp "$ICONSET_SRC/icon_512@2x.png" "$ICONSET_TMP/icon_512x512@2x.png"
iconutil -c icns "$ICONSET_TMP" -o "$BUILD_DIR/AppIcon.icns"

echo "==> Compiling Swift sources ($TARGET)..."
SWIFT_FILES=()
while IFS= read -r file; do
    SWIFT_FILES+=("$file")
done < <(find "$ROOT_DIR/VideoClipper" -name '*.swift' | sort)

swiftc \
    -target "$TARGET" \
    -swift-version 6 \
    -default-isolation MainActor \
    -O \
    -framework AppKit \
    -framework SwiftUI \
    -framework AVFoundation \
    -framework CoreGraphics \
    -framework CoreMedia \
    -framework UniformTypeIdentifiers \
    "${SWIFT_FILES[@]}" \
    -o "$BINARY_OUT"

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BINARY_OUT" "$APP_BUNDLE/Contents/MacOS/VideoClipper"
cp "$PLIST_SRC" "$APP_BUNDLE/Contents/Info.plist"
cp "$BUILD_DIR/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
chmod +x "$APP_BUNDLE/Contents/MacOS/VideoClipper"

echo "==> Ad-hoc signing..."
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Build succeeded:"
du -sh "$APP_BUNDLE"
