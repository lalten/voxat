#!/bin/bash
# Builds build/Denoise.app (menu bar app) with SwiftPM, no Xcode needed.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Denoise.app"
# Version: $VERSION (e.g. 1.2.0) or the latest v* tag; build number: $BUILD_NUMBER or the commit count.
VERSION="${VERSION:-$(git -C "$ROOT" describe --tags --abbrev=0 --match 'v*' 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-0.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)}"
echo "Building Denoise $VERSION ($BUILD_NUMBER)"
"$ROOT/scripts/build-driver.sh"
cd "$ROOT/app"
swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/Denoise"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Denoise"
ditto "$(dirname "$BIN")/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"

# Sparkle updates: feed is the latest GitHub release's appcast.xml; updates must be signed with the
# EdDSA key whose public half is in app/sparkle-public-key. No key file → updates are disabled.
FEED_URL="https://github.com/logaretm/denoise/releases/latest/download/appcast.xml"
SPARKLE_KEY="$(tr -d '[:space:]' < "$ROOT/app/sparkle-public-key" 2>/dev/null || true)"
SPARKLE_PLIST=""
if [ -n "$SPARKLE_KEY" ]; then
  SPARKLE_PLIST="  <key>SUFeedURL</key><string>$FEED_URL</string>
  <key>SUPublicEDKey</key><string>$SPARKLE_KEY</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUAutomaticallyUpdate</key><true/>"
fi
# SwiftPM stamps the deployment target as the SDK version, which makes AppKit run the app in
# compatibility mode (old visual design). Stamp the real SDK so it gets the current system look.
SDK_VER="$(xcrun --show-sdk-version)"
vtool -set-build-version macos 15.0 "$SDK_VER" -replace -output "$APP/Contents/MacOS/Denoise" "$APP/Contents/MacOS/Denoise"
cp -R "$ROOT/build/DenoiseMic.driver" "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>Denoise</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>local.denoise.app</string>
  <key>CFBundleName</key><string>Denoise</string>
  <key>CFBundleDisplayName</key><string>Denoise</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
$SPARKLE_PLIST
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>local.denoise.app</string>
    <key>CFBundleURLSchemes</key><array><string>denoise</string></array>
  </dict></array>
  <key>NSMicrophoneUsageDescription</key><string>Denoise processes your microphone and feeds it to the Denoise Mic virtual device.</string>
</dict>
</plist>
PLIST
# App icon, rendered from design/render-icon.swift.
ICONSET="$ROOT/build/AppIcon.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
swiftc -O "$ROOT/design/render-icon.swift" -o "$ROOT/build/render-icon"
for sz in 16 32 128 256 512; do
  "$ROOT/build/render-icon" $sz "$ICONSET/icon_${sz}x${sz}.png"
  "$ROOT/build/render-icon" $((sz*2)) "$ICONSET/icon_${sz}x${sz}@2x.png"
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Sign: nested driver first, then the app, always with the hardened runtime so local builds
# behave like notarized releases. SIGN_IDENTITY="Developer ID Application: …" for releases;
# default "-" is ad-hoc.
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
SIGN_FLAGS=(--force --options runtime --sign "$SIGN_IDENTITY")
[ "$SIGN_IDENTITY" != "-" ] && SIGN_FLAGS+=(--timestamp)
codesign "${SIGN_FLAGS[@]}" "$APP/Contents/Resources/DenoiseMic.driver"
# Sparkle: sign its helpers inside-out (as Sparkle's docs describe for non-sandboxed apps).
SPK="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
codesign "${SIGN_FLAGS[@]}" "$SPK/XPCServices/Installer.xpc"
codesign "${SIGN_FLAGS[@]}" --preserve-metadata=entitlements "$SPK/XPCServices/Downloader.xpc"
codesign "${SIGN_FLAGS[@]}" "$SPK/Autoupdate"
codesign "${SIGN_FLAGS[@]}" "$SPK/Updater.app"
codesign "${SIGN_FLAGS[@]}" "$APP/Contents/Frameworks/Sparkle.framework"
codesign "${SIGN_FLAGS[@]}" --entitlements "$ROOT/app/Denoise.entitlements" "$APP"
codesign --verify --strict --deep "$APP"
echo "Built $APP"
