#!/bin/bash
# Builds VoxatMic.driver (a renamed BlackHole) with clang, no Xcode needed.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/vendor/BlackHole/BlackHole/BlackHole.c"
OUT="$ROOT/build/VoxatMic.driver"
BUNDLE_ID="dev.awad.voxat.driver"
# Fixed factory UUID so reinstalls replace cleanly.
FACTORY_UUID="5534FBE7-3302-48DE-8258-CB202803E9BF"

rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"

clang -bundle -O2 -arch arm64 -arch x86_64 -mmacosx-version-min=11.0 \
  -framework CoreAudio -framework CoreFoundation -framework Accelerate \
  -DkDriver_Name='"VoxatMic"' \
  -DkPlugIn_BundleID="\"$BUNDLE_ID\"" \
  -DkHas_Driver_Name_Format=false \
  -DkDevice_Name='"Voxat Mic"' \
  -DkDevice2_Name='"Voxat Mic Feed"' \
  -DkDevice_HasInput=true -DkDevice_HasOutput=false \
  -DkDevice2_HasInput=false -DkDevice2_HasOutput=true \
  -DkDevice2_IsHidden=true \
  -DkManufacturer_Name='"Voxat"' \
  -DkNumber_Of_Channels=1 \
  -DkCanBeDefaultSystemDevice=false \
  -DkSampleRates='44100, 48000' \
  -o "$OUT/Contents/MacOS/VoxatMic" "$SRC"

cat > "$OUT/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>English</string>
  <key>CFBundleExecutable</key><string>VoxatMic</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>VoxatMic</string>
  <key>CFBundlePackageType</key><string>BNDL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFPlugInFactories</key>
  <dict><key>$FACTORY_UUID</key><string>BlackHole_Create</string></dict>
  <key>CFPlugInTypes</key>
  <dict>
    <key>443ABAB8-E7B3-491A-B985-BEB9187030DB</key>
    <array><string>$FACTORY_UUID</string></array>
  </dict>
</dict>
</plist>
PLIST

codesign --force --sign - "$OUT"
echo "Built $OUT"
