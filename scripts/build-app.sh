#!/bin/bash
# Builds build/Denoise.app (menu bar app) with SwiftPM, no Xcode needed.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Denoise.app"
"$ROOT/scripts/build-driver.sh"
cd "$ROOT/app"
swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/Denoise"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Denoise"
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
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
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

codesign --force --sign - "$APP"
echo "Built $APP"
