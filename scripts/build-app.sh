#!/bin/bash
# Builds build/Voxat.app (menu bar app) with SwiftPM, no Xcode needed.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Voxat.app"
# Version: $VERSION (e.g. 1.2.0) or the latest v* tag; build number: $BUILD_NUMBER or the commit count.
VERSION="${VERSION:-$(git -C "$ROOT" describe --tags --abbrev=0 --match 'v*' 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-0.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)}"
echo "Building Voxat $VERSION ($BUILD_NUMBER)"
mkdir -p "$ROOT/build"
# The driver and the icon don't depend on the compile below: build them alongside it.
"$ROOT/scripts/build-driver.sh" > "$ROOT/build/driver.log" 2>&1 &
DRIVER_PID=$!
(
  ICONSET="$ROOT/build/AppIcon.iconset"
  rm -rf "$ICONSET"; mkdir -p "$ICONSET"
  swiftc -O "$ROOT/design/render-icon.swift" -o "$ROOT/build/render-icon"
  for sz in 16 32 128 256 512; do
    "$ROOT/build/render-icon" $sz "$ICONSET/icon_${sz}x${sz}.png"
    "$ROOT/build/render-icon" $((sz*2)) "$ICONSET/icon_${sz}x${sz}@2x.png"
  done
  iconutil -c icns "$ICONSET" -o "$ROOT/build/AppIcon.icns"
) > "$ROOT/build/icon.log" 2>&1 &
ICON_PID=$!
( cd "$ROOT/app" && swift package resolve > /dev/null ) &   # fetch Swift packages while Rust compiles
RESOLVE_PID=$!

# DeepFilterNet (Rust) → dfn/target/release/libvoxat_dfn.a, linked into the app.
# DFN_PREBUILT=1 (CI cache hit): the library is already there for exactly these sources; skip cargo.
DFN_LIB="$ROOT/dfn/target/release/libvoxat_dfn.a"
if [ "${DFN_PREBUILT:-}" = 1 ] && [ -f "$DFN_LIB" ]; then
  echo "Using cached $(basename "$DFN_LIB")"
else
  ( cd "$ROOT/dfn" && MACOSX_DEPLOYMENT_TARGET=15.0 cargo build --release --locked --quiet )
fi
wait $RESOLVE_PID
cd "$ROOT/app"
swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/Voxat"

wait $DRIVER_PID || { cat "$ROOT/build/driver.log"; echo "driver build failed"; exit 1; }
wait $ICON_PID || { cat "$ROOT/build/icon.log"; echo "icon render failed"; exit 1; }
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Voxat"
ditto "$(dirname "$BIN")/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"

# Sparkle updates: feed is the latest GitHub release's appcast.xml; updates must be signed with the
# EdDSA key whose public half is in app/sparkle-public-key. No key file → updates are disabled.
FEED_URL="https://github.com/logaretm/voxat/releases/latest/download/appcast.xml"
SPARKLE_KEY="$(tr -d '[:space:]' < "$ROOT/app/sparkle-public-key" 2>/dev/null || true)"
SPARKLE_PLIST=""
if [ -n "$SPARKLE_KEY" ]; then
  SPARKLE_PLIST="  <key>SUFeedURL</key><string>$FEED_URL</string>
  <key>SUPublicEDKey</key><string>$SPARKLE_KEY</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUAutomaticallyUpdate</key><true/>"
fi
# Sentry crash reports: DSN from $SENTRY_DSN or app/sentry-dsn. None → reporting is compiled in but off.
SENTRY_DSN="${SENTRY_DSN:-$(tr -d '[:space:]' < "$ROOT/app/sentry-dsn" 2>/dev/null || true)}"
SENTRY_PLIST=""
[ -n "$SENTRY_DSN" ] && SENTRY_PLIST="  <key>SentryDSN</key><string>$SENTRY_DSN</string>"
# Debug symbols for Sentry (uploaded by the release workflow): build/Voxat.app.dSYM.
rm -rf "$ROOT/build/Voxat.app.dSYM"
dsymutil "$BIN" -o "$ROOT/build/Voxat.app.dSYM" 2>/dev/null || echo "warning: no dSYM"
# SwiftPM stamps the deployment target as the SDK version, which makes AppKit run the app in
# compatibility mode (old visual design). Stamp the real SDK so it gets the current system look.
SDK_VER="$(xcrun --show-sdk-version)"
vtool -set-build-version macos 15.0 "$SDK_VER" -replace -output "$APP/Contents/MacOS/Voxat" "$APP/Contents/MacOS/Voxat"
cp -R "$ROOT/build/VoxatMic.driver" "$APP/Contents/Resources/"
# Built-in noise removal: the DeepFilterNet3 model, plus its licenses.
cp "$ROOT/vendor/DeepFilterNet/models/DeepFilterNet3_onnx.tar.gz" "$APP/Contents/Resources/"
mkdir -p "$APP/Contents/Resources/Licenses"
cp "$ROOT/vendor/DeepFilterNet/LICENSE-MIT" "$APP/Contents/Resources/Licenses/DeepFilterNet-LICENSE-MIT.txt"
cp "$ROOT/vendor/DeepFilterNet/LICENSE-APACHE" "$APP/Contents/Resources/Licenses/DeepFilterNet-LICENSE-APACHE.txt"
cp "$ROOT/THIRD_PARTY.md" "$APP/Contents/Resources/Licenses/"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/Licenses/Voxat-LICENSE.md"
cp "$ROOT/NOTICE" "$APP/Contents/Resources/Licenses/Voxat-NOTICE.txt"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>Voxat</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>dev.awad.voxat</string>
  <key>CFBundleName</key><string>Voxat</string>
  <key>CFBundleDisplayName</key><string>Voxat</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
$SPARKLE_PLIST
$SENTRY_PLIST
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>dev.awad.voxat</string>
    <key>CFBundleURLSchemes</key><array><string>voxat</string></array>
  </dict></array>
  <key>NSMicrophoneUsageDescription</key><string>Voxat processes your microphone and feeds it to the Voxat Mic virtual device.</string>
</dict>
</plist>
PLIST
# App icon, rendered from design/render-icon.swift (in the background, above).
cp "$ROOT/build/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

# Sign: nested driver first, then the app, always with the hardened runtime so local builds
# behave like notarized releases. SIGN_IDENTITY="Developer ID Application: …" for releases;
# default "-" is ad-hoc.
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
SIGN_FLAGS=(--force --options runtime --sign "$SIGN_IDENTITY")
[ "$SIGN_IDENTITY" != "-" ] && SIGN_FLAGS+=(--timestamp)
codesign "${SIGN_FLAGS[@]}" "$APP/Contents/Resources/VoxatMic.driver"
# Sparkle: sign its helpers inside-out (as Sparkle's docs describe for non-sandboxed apps).
SPK="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
codesign "${SIGN_FLAGS[@]}" "$SPK/XPCServices/Installer.xpc"
codesign "${SIGN_FLAGS[@]}" --preserve-metadata=entitlements "$SPK/XPCServices/Downloader.xpc"
codesign "${SIGN_FLAGS[@]}" "$SPK/Autoupdate"
codesign "${SIGN_FLAGS[@]}" "$SPK/Updater.app"
codesign "${SIGN_FLAGS[@]}" "$APP/Contents/Frameworks/Sparkle.framework"
codesign "${SIGN_FLAGS[@]}" --entitlements "$ROOT/app/Voxat.entitlements" "$APP"
codesign --verify --strict --deep "$APP"
echo "Built $APP"
