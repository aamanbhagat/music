#!/bin/bash
# Build a release copy of the Mac app and package it for installing by hand:
#
#   dist/Cadence-<version>-mac.dmg    drag-to-Applications disk image (Apple Silicon)
#   dist/SHA256SUMS.txt
#
# The app is not signed with an Apple Developer ID, so macOS asks for
# confirmation the first time it is opened (see docs/INSTALL.md).
# Run on a Mac with Xcode, rustup and xcodegen. Pass --skip-core to reuse a
# Rust core that scripts/build-xcframework.sh has already built.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build/package"
DIST="$ROOT/dist"
VERSION="$(sed -n 's/^ *MARKETING_VERSION: *"\(.*\)"/\1/p' "$ROOT/apple/project.yml" | head -1)"
[[ -n "$VERSION" ]] || { echo "could not read the version from apple/project.yml" >&2; exit 1; }

if [[ "${1:-}" != "--skip-core" ]]; then
  "$ROOT/scripts/build-xcframework.sh"
fi

cd "$ROOT/apple"
xcodegen generate

rm -rf "$BUILD" "$DIST"
mkdir -p "$BUILD" "$DIST"

echo "==> Building the Mac app ($VERSION)"
# The Rust core is built for Apple Silicon only, so build that architecture.
if ! xcodebuild build -project Cadence.xcodeproj -scheme Cadence -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$BUILD/derived" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO >"$BUILD/xcodebuild.log" 2>&1; then
  { grep -E "error:|BUILD FAILED" "$BUILD/xcodebuild.log" | sort -u | tail -60
    echo "--- end of build log ---"
    tail -30 "$BUILD/xcodebuild.log"; } >&2
  exit 1
fi
APP="$BUILD/derived/Build/Products/Release/Cadence.app"
[[ -d "$APP" ]] || { echo "app not found at $APP" >&2; exit 1; }

# Apple Silicon refuses to run code with no signature at all; an ad-hoc
# signature needs no account and satisfies it.
codesign --force --deep --sign - "$APP"
# macOS only loads a share extension that runs in the App Sandbox, which is
# declared in its signature. Sign it with its entitlements, then sign the
# app again so the app's seal covers the extension's new signature.
APPEX="$APP/Contents/PlugIns/CadenceShareMac.appex"
[[ -d "$APPEX" ]] || { echo "share extension not found at $APPEX" >&2; exit 1; }
codesign --force --sign - \
  --entitlements "$ROOT/apple/ShareExtension/macOS/CadenceShareMac.entitlements" "$APPEX"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"

STAGE="$BUILD/dmg"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
DMG="$DIST/Cadence-$VERSION-mac.dmg"
hdiutil create -volname "Cadence" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

(cd "$DIST" && shasum -a 256 ./*.dmg > SHA256SUMS.txt && cat SHA256SUMS.txt)
echo "Done: $DMG"
echo "App:  $STAGE/Cadence.app"
